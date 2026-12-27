#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

TMP_ROOT="$(mktemp -d)"
cleanup() {
  rm -rf -- "$TMP_ROOT"
}
trap cleanup EXIT

APPS_DIR="$TMP_ROOT/Applications"
PROD_APP="$APPS_DIR/Vele.app"
NEXT_APP="$APPS_DIR/Vele-next.app"
PREV_APP="$APPS_DIR/Vele.prev.app"
export VELE_PREV_APP="$PREV_APP"
ACCEPT_DIR="$TMP_ROOT/accept"
ACCEPT_RESULT="$ACCEPT_DIR/accept-result.json"
STUB_PATH_DIR="$TMP_ROOT/stub-path"
STUB_BIN_DIR="$TMP_ROOT/stub-bin"

mkdir -p \
  "$PROD_APP/Contents/MacOS" \
  "$ACCEPT_DIR" \
  "$STUB_PATH_DIR" \
  "$STUB_BIN_DIR"

# Synthetic production app v1
printf '#!/bin/sh\necho prod-v1\n' > "$PROD_APP/Contents/MacOS/Vele"
chmod +x "$PROD_APP/Contents/MacOS/Vele"
printf 'prod-v1-marker\n' > "$PROD_APP/Contents/marker"
cat > "$PROD_APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key>
  <string>org.vele.app</string>
</dict></plist>
EOF

# Synthetic next binary v2
printf '#!/bin/sh\necho next-v2\n' > "$STUB_BIN_DIR/Vele"
chmod +x "$STUB_BIN_DIR/Vele"

# Stub swift so bundle.sh works cleanly on Ubuntu CI and macOS without building
cat > "$STUB_PATH_DIR/swift" <<'EOF'
#!/bin/sh
set -eu
for arg in "$@"; do
  if [ "$arg" = "--show-bin-path" ]; then
    printf '%s\n' "$STUB_BIN_DIR"
    exit 0
  fi
done
exit 0
EOF
chmod +x "$STUB_PATH_DIR/swift"

sha256_file() {
  python3 - "$1" <<'PY'
import hashlib, sys
h = hashlib.sha256()
with open(sys.argv[1], "rb") as f:
    for chunk in iter(lambda: f.read(65536), b""):
        h.update(chunk)
print(h.hexdigest())
PY
}

assert_prod_untouched() {
  local context="$1"
  if [ ! -f "$PROD_APP/Contents/marker" ] || [ "$(cat "$PROD_APP/Contents/marker")" != "prod-v1-marker" ]; then
    echo "FAIL ($context): VELE_APP marker was modified or missing" >&2
    exit 1
  fi
  if [ "$(sha256_file "$PROD_APP/Contents/MacOS/Vele")" != "$PROD_SHA" ]; then
    echo "FAIL ($context): VELE_APP binary changed" >&2
    exit 1
  fi
  if [ -e "$PREV_APP" ]; then
    echo "FAIL ($context): Vele.prev.app should not exist yet" >&2
    exit 1
  fi
}

PROD_SHA="$(sha256_file "$PROD_APP/Contents/MacOS/Vele")"
EXPECTED_NEXT_SHA="$(sha256_file "$STUB_BIN_DIR/Vele")"

# 1. deploy-next.sh installs org.vele.app.next to VELE_NEXT_APP and never touches VELE_APP
PATH="$STUB_PATH_DIR:$PATH" \
STUB_BIN_DIR="$STUB_BIN_DIR" \
VELE_APP="$PROD_APP" \
VELE_NEXT_APP="$NEXT_APP" \
  "$REPO_ROOT/scripts/deploy-next.sh"

if [ ! -x "$NEXT_APP/Contents/MacOS/Vele" ]; then
  echo "FAIL (deploy-next): next binary not installed" >&2
  exit 1
fi
if [ "$(sha256_file "$NEXT_APP/Contents/MacOS/Vele")" != "$EXPECTED_NEXT_SHA" ]; then
  echo "FAIL (deploy-next): next binary sha256 mismatch" >&2
  exit 1
fi
if ! grep -q '<string>org.vele.app.next</string>' "$NEXT_APP/Contents/Info.plist"; then
  echo "FAIL (deploy-next): next Info.plist missing org.vele.app.next" >&2
  exit 1
fi
assert_prod_untouched "deploy-next normal"

# 1b. deploy-next.sh refuses when VELE_NEXT_APP points at VELE_APP
if PATH="$STUB_PATH_DIR:$PATH" \
   STUB_BIN_DIR="$STUB_BIN_DIR" \
   VELE_APP="$PROD_APP" \
   VELE_NEXT_APP="$PROD_APP" \
   "$REPO_ROOT/scripts/deploy-next.sh" 2>/dev/null; then
  echo "FAIL (deploy-next guard): expected non-zero exit when VELE_NEXT_APP == VELE_APP" >&2
  exit 1
fi
assert_prod_untouched "deploy-next same-path guard"

reject_deploy() {
  if PATH="$STUB_PATH_DIR:$PATH" STUB_BIN_DIR="$STUB_BIN_DIR" \
     VELE_APP="$1" VELE_NEXT_APP="$2" "$REPO_ROOT/scripts/deploy-next.sh" 2>/dev/null; then
    echo 'FAIL: deploy accepted overlapping bundles' >&2
    exit 1
  fi
  assert_prod_untouched 'overlapping bundles'
}
reject_deploy "$PROD_APP" "$PROD_APP/Contents/Nested.app"
mkdir "$PROD_APP/Contents/Nested.app"
reject_deploy "$PROD_APP/Contents/Nested.app" "$PROD_APP"
reject_deploy "$APPS_DIR/Fresh.app" "$APPS_DIR/fresh.app"
ln -s "$APPS_DIR" "$TMP_ROOT/alias"
reject_deploy "$PROD_APP" "$TMP_ROOT/alias/Vele.app"
if [[ "$APPS_DIR/vele.app" -ef "$PROD_APP" ]]; then
  reject_deploy "$PROD_APP" "$APPS_DIR/vele.app"
fi

# 2. promote.sh refuses when pass=false and leaves VELE_APP untouched
cat > "$ACCEPT_RESULT" <<EOF
{
  "pass": false,
  "checks": [{"name": "exit 0", "pass": false, "detail": "exitCode=1"}],
  "binarySha256": "${EXPECTED_NEXT_SHA}",
  "selftest": "${ACCEPT_DIR}/selftest.json"
}
EOF

if VELE_APP="$PROD_APP" \
   VELE_NEXT_APP="$NEXT_APP" \
   VELE_ACCEPT_RESULT="$ACCEPT_RESULT" \
   "$REPO_ROOT/scripts/promote.sh" 2>/dev/null; then
  echo "FAIL (promote pass=false): expected non-zero exit" >&2
  exit 1
fi
assert_prod_untouched "promote pass=false"

# 3. promote.sh refuses when binarySha256 does not match and leaves VELE_APP untouched
WRONG_SHA="0000000000000000000000000000000000000000000000000000000000000000"
cat > "$ACCEPT_RESULT" <<EOF
{
  "pass": true,
  "checks": [{"name": "exit 0", "pass": true, "detail": "exitCode=0"}],
  "binarySha256": "${WRONG_SHA}",
  "selftest": "${ACCEPT_DIR}/selftest.json"
}
EOF

if VELE_APP="$PROD_APP" \
   VELE_NEXT_APP="$NEXT_APP" \
   VELE_ACCEPT_RESULT="$ACCEPT_RESULT" \
   "$REPO_ROOT/scripts/promote.sh" 2>/dev/null; then
  echo "FAIL (promote sha mismatch): expected non-zero exit" >&2
  exit 1
fi
assert_prod_untouched "promote sha mismatch"

# 4. promote.sh refuses missing accept-result.json and non-boolean pass
if VELE_APP="$PROD_APP" \
   VELE_NEXT_APP="$NEXT_APP" \
   VELE_ACCEPT_RESULT="$ACCEPT_DIR/does-not-exist.json" \
   "$REPO_ROOT/scripts/promote.sh" 2>/dev/null; then
  echo "FAIL (promote missing result): expected non-zero exit" >&2
  exit 1
fi
assert_prod_untouched "promote missing result"

cat > "$ACCEPT_RESULT" <<EOF
{
  "pass": "true",
  "checks": [],
  "binarySha256": "${EXPECTED_NEXT_SHA}",
  "selftest": "${ACCEPT_DIR}/selftest.json"
}
EOF

if VELE_APP="$PROD_APP" \
   VELE_NEXT_APP="$NEXT_APP" \
   VELE_ACCEPT_RESULT="$ACCEPT_RESULT" \
   "$REPO_ROOT/scripts/promote.sh" 2>/dev/null; then
  echo "FAIL (promote string pass): expected non-zero exit" >&2
  exit 1
fi
assert_prod_untouched "promote string pass"

# 5. promote.sh succeeds when pass=true and binarySha256 matches, preserving Vele.prev.app
cat > "$ACCEPT_RESULT" <<EOF
{
  "pass": true,
  "checks": [{"name": "exit 0", "pass": true, "detail": "exitCode=0"}],
  "binarySha256": "${EXPECTED_NEXT_SHA}",
  "selftest": "${ACCEPT_DIR}/selftest.json"
}
EOF

export VELE_APP="$PROD_APP" VELE_NEXT_APP="$NEXT_APP" VELE_ACCEPT_RESULT="$ACCEPT_RESULT"
for backup in "$PROD_APP/Contents/Backup.app" "$TMP_ROOT/alias/Vele.app" "$NEXT_APP"; do
  if VELE_PREV_APP="$backup" "$REPO_ROOT/scripts/promote.sh" 2>/dev/null; then
    echo 'FAIL: promotion accepted overlapping backup' >&2
    exit 1
  fi
  assert_prod_untouched 'overlapping backup'
done
if [[ "$APPS_DIR/vele.app" -ef "$PROD_APP" ]]; then
  if VELE_PREV_APP="$APPS_DIR/vele.app" "$REPO_ROOT/scripts/promote.sh" 2>/dev/null; then
    exit 1
  fi
  assert_prod_untouched 'case alias backup'
fi

# Replace the candidate between validation and copying.
cat > "$STUB_PATH_DIR/cp" <<'EOF'
#!/bin/sh
set -eu
printf 'changed\n' > "$VELE_NEXT_APP/Contents/MacOS/Vele"
exec /bin/cp "$@"
EOF
chmod +x "$STUB_PATH_DIR/cp"
if PATH="$STUB_PATH_DIR:$PATH" "$REPO_ROOT/scripts/promote.sh" 2>/dev/null; then
  echo 'FAIL: installed an unverified staged copy' >&2
  exit 1
fi
grep -qx 'changed' "$NEXT_APP/Contents/MacOS/Vele"
assert_prod_untouched 'candidate changed during copy'
cp "$STUB_BIN_DIR/Vele" "$NEXT_APP/Contents/MacOS/Vele"
"$REPO_ROOT/scripts/promote.sh"

if [ "$(sha256_file "$PROD_APP/Contents/MacOS/Vele")" != "$EXPECTED_NEXT_SHA" ]; then
  echo "FAIL (promote success): VELE_APP binary was not replaced with next binary" >&2
  exit 1
fi
if ! grep -q '<string>org.vele.app</string>' "$PROD_APP/Contents/Info.plist"; then
  echo "FAIL (promote success): promoted Info.plist does not have org.vele.app" >&2
  exit 1
fi
if grep -q '<string>org.vele.app.next</string>' "$PROD_APP/Contents/Info.plist"; then
  echo "FAIL (promote success): promoted Info.plist still has org.vele.app.next" >&2
  exit 1
fi
if [ ! -d "$PREV_APP" ] || [ "$(sha256_file "$PREV_APP/Contents/MacOS/Vele")" != "$PROD_SHA" ]; then
  echo "FAIL (promote success): Vele.prev.app does not preserve previous binary" >&2
  exit 1
fi
if [ "$(cat "$PREV_APP/Contents/marker")" != "prod-v1-marker" ]; then
  echo "FAIL (promote success): Vele.prev.app missing previous marker" >&2
  exit 1
fi

echo "PASS promote_gate_test.sh"
