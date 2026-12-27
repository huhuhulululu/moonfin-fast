#!/usr/bin/env bash
set -euo pipefail

VELE_APP="${VELE_APP:-$HOME/Applications/Vele.app}"
VELE_NEXT_APP="${VELE_NEXT_APP:-$HOME/Applications/Vele-next.app}"
VELE_ACCEPT_DIR="${VELE_ACCEPT_DIR:-$HOME/Library/Logs/Vele/accept}"
ACCEPT_RESULT="${1:-${VELE_ACCEPT_RESULT:-$VELE_ACCEPT_DIR/accept-result.json}}"

if [[ "$VELE_APP" != /* ]]; then
  VELE_APP="$PWD/$VELE_APP"
fi
if [[ "$VELE_NEXT_APP" != /* ]]; then
  VELE_NEXT_APP="$PWD/$VELE_NEXT_APP"
fi

VELE_PREV_APP="${VELE_PREV_APP:-$(dirname "$VELE_APP")/Vele.prev.app}"
if [[ "$VELE_PREV_APP" != /* ]]; then
  VELE_PREV_APP="$PWD/$VELE_PREV_APP"
fi

for app_path in "$VELE_APP" "$VELE_NEXT_APP" "$VELE_PREV_APP"; do
  if [[ "${app_path##*/}" != ?*.app || -L "$app_path" ]]; then
    echo "Error: invalid .app bundle path: $app_path" >&2
    exit 1
  fi
done

if [ ! -d "$VELE_NEXT_APP" ]; then
  echo "Error: next app bundle does not exist: $VELE_NEXT_APP" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/deploy-next.sh"
check_bundle_paths "$VELE_APP" "$VELE_NEXT_APP" "$VELE_PREV_APP"

EXPECTED_SHA="$(python3 - "$ACCEPT_RESULT" <<'PY'
import json
import os
import re
import sys

result_path = sys.argv[1]

if not os.path.isfile(result_path):
    sys.stderr.write(f"Error: acceptance result not found: {result_path}\n")
    sys.exit(1)

try:
    with open(result_path, "r", encoding="utf-8") as f:
        data = json.load(f)
except Exception as exc:
    sys.stderr.write(f"Error: failed to parse acceptance result: {exc}\n")
    sys.exit(1)

if not isinstance(data, dict):
    sys.stderr.write("Error: acceptance result must be a JSON object\n")
    sys.exit(1)

if data.get("pass") is not True:
    sys.stderr.write("Error: refusing promote because accept-result.json does not have pass=true\n")
    sys.exit(1)

expected_sha = data.get("binarySha256")
if not isinstance(expected_sha, str) or not re.fullmatch(r"[0-9a-fA-F]{64}", expected_sha):
    sys.stderr.write("Error: refusing promote because binarySha256 is missing or invalid\n")
    sys.exit(1)

print(expected_sha.lower())
PY
)"

verify_binary() {
  python3 - "$1" "$EXPECTED_SHA" <<'PY'
import hashlib
import sys
from pathlib import Path

app = Path(sys.argv[1])
expected_sha = sys.argv[2]
binary = app / "Contents" / "MacOS" / "Vele"
if not binary.is_file() or any(p.is_symlink() for p in (app, binary.parent.parent, binary.parent, binary)):
    sys.exit("Error: missing or linked bundle binary")

h = hashlib.sha256()
with binary.open("rb") as f:
    for chunk in iter(lambda: f.read(65536), b""):
        h.update(chunk)
actual_sha = h.hexdigest()

if actual_sha != expected_sha:
    sys.exit("Error: refusing promote because binarySha256 mismatch")
PY
}

verify_binary "$VELE_NEXT_APP"

TARGET_DIR="$(dirname "$VELE_APP")"
mkdir -p "$TARGET_DIR"

STAGE_DIR="$(mktemp -d "$TARGET_DIR/.Vele.promote.XXXXXX")"
cleanup() {
  rm -rf -- "$STAGE_DIR"
}
trap cleanup EXIT

STAGE_APP="$STAGE_DIR/Vele.app"
cp -R "$VELE_NEXT_APP" "$STAGE_APP"
verify_binary "$STAGE_APP"

INFO_PLIST="$STAGE_APP/Contents/Info.plist"
if [ -L "$INFO_PLIST" ]; then
  echo 'Error: refusing linked Info.plist' >&2
  exit 1
fi
if [ -f "$INFO_PLIST" ]; then
  python3 - "$INFO_PLIST" <<'PY'
import sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as f:
    text = f.read()
updated = text.replace("<string>org.vele.app.next</string>", "<string>org.vele.app</string>")
if updated != text:
    with open(path, "w", encoding="utf-8") as f:
        f.write(updated)
PY
fi

HAD_PREV=0
if [ -d "$VELE_APP" ]; then
  rm -rf -- "$VELE_PREV_APP"
  mv -- "$VELE_APP" "$VELE_PREV_APP"
  HAD_PREV=1
fi

if ! mv -- "$STAGE_APP" "$VELE_APP"; then
  if [ "$HAD_PREV" -eq 1 ] && [ -d "$VELE_PREV_APP" ] && [ ! -e "$VELE_APP" ]; then
    mv -- "$VELE_PREV_APP" "$VELE_APP" || true
  fi
  echo "Error: failed to move promoted bundle into $VELE_APP" >&2
  exit 1
fi

if [ "$HAD_PREV" -eq 1 ]; then
  echo "Promoted $VELE_NEXT_APP to $VELE_APP (previous app saved at $VELE_PREV_APP)"
else
  echo "Promoted $VELE_NEXT_APP to $VELE_APP"
fi
