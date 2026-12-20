#!/usr/bin/env bash
set -euo pipefail

VELE_NEXT_APP="${VELE_NEXT_APP:-$HOME/Applications/Vele-next.app}"
VELE_ACCEPT_DIR="${VELE_ACCEPT_DIR:-$HOME/Library/Logs/Vele/accept}"
VELE_ACCEPT_RESULT="${VELE_ACCEPT_RESULT:-$VELE_ACCEPT_DIR/accept-result.json}"
VELE_SELFTEST_JSON="${VELE_SELFTEST_JSON:-$VELE_ACCEPT_DIR/selftest.json}"
VELE_SNAPSHOT_PNG="${VELE_SNAPSHOT_PNG:-$VELE_ACCEPT_DIR/snapshot.png}"
SELFTEST_TIMEOUT="${SELFTEST_TIMEOUT:-40}"
MAX_FAILED_IMAGES="${MAX_FAILED_IMAGES:-0}"
MAX_LAYOUT_CONFLICTS="${MAX_LAYOUT_CONFLICTS:-0}"
MAX_FIRST_PAINT_MS="${MAX_FIRST_PAINT_MS:-}"

NEXT_BIN="$VELE_NEXT_APP/Contents/MacOS/Vele"
rm -f -- "$VELE_ACCEPT_RESULT"
if [ ! -x "$NEXT_BIN" ]; then
  echo "Error: next app binary not found or not executable: $NEXT_BIN" >&2
  exit 1
fi

mkdir -p \
  "$VELE_ACCEPT_DIR" \
  "$(dirname "$VELE_ACCEPT_RESULT")" \
  "$(dirname "$VELE_SELFTEST_JSON")" \
  "$(dirname "$VELE_SNAPSHOT_PNG")"

rm -f -- "$VELE_SELFTEST_JSON" "$VELE_SNAPSHOT_PNG"

binary_sha256() {
  python3 - "$NEXT_BIN" <<'PY'
import hashlib
import sys

h = hashlib.sha256()
with open(sys.argv[1], "rb") as f:
    for chunk in iter(lambda: f.read(65536), b""):
        h.update(chunk)
print(h.hexdigest())
PY
}

BINARY_SHA256="$(binary_sha256)"
LOG_START="$(date '+%Y-%m-%d %H:%M:%S')"

APP_PID=""
cleanup() {
  if [ -n "$APP_PID" ] && kill -0 "$APP_PID" 2>/dev/null; then
    kill "$APP_PID" 2>/dev/null || true
    wait "$APP_PID" 2>/dev/null || true
  fi
}
trap cleanup INT TERM

"$NEXT_BIN" \
  --selftest "$VELE_SELFTEST_JSON" \
  --snapshot "$VELE_SNAPSHOT_PNG" \
  --selftest-timeout "$SELFTEST_TIMEOUT" &
APP_PID=$!

set +e
wait "$APP_PID"
SELFTEST_EXIT=$?
set -e
APP_PID_DONE="$APP_PID"
APP_PID=""

FINAL_SHA256="$(binary_sha256 2>/dev/null || true)"
PREDICATE="processID == ${APP_PID_DONE} AND subsystem == \"com.apple.AppKit\" AND category == \"Layout\" AND eventMessage CONTAINS \"Unable to simultaneously satisfy constraints\""
if ! LAYOUT_CONFLICTS="$(/usr/bin/log show --style ndjson --info --debug \
  --start "$LOG_START" --predicate "$PREDICATE" 2>/dev/null | python3 -c '
import json
import sys

needle = "Unable to simultaneously satisfy constraints"
count = 0
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        obj = json.loads(line)
    except json.JSONDecodeError:
        sys.exit(1)
    if isinstance(obj, dict) and needle in str(obj.get("eventMessage", "")):
        count += 1
print(count)
')"; then
  LAYOUT_CONFLICTS=-1
fi

python3 - \
  "$SELFTEST_EXIT" \
  "$VELE_SELFTEST_JSON" \
  "$VELE_SNAPSHOT_PNG" \
  "$VELE_ACCEPT_RESULT" \
  "$BINARY_SHA256" \
  "$LAYOUT_CONFLICTS" \
  "$MAX_FAILED_IMAGES" \
  "$MAX_LAYOUT_CONFLICTS" \
  "$MAX_FIRST_PAINT_MS" \
  "$APP_PID_DONE" \
  "$FINAL_SHA256" <<'PY'
import json
import os
import sys
import tempfile

(
    selftest_exit_raw,
    selftest_path,
    snapshot_path,
    result_path,
    binary_sha256,
    layout_conflicts_raw,
    max_failed_images_raw,
    max_layout_conflicts_raw,
    max_first_paint_raw,
    pid_raw,
    final_sha256,
) = sys.argv[1:]

selftest_exit = int(selftest_exit_raw)
layout_conflicts = int(layout_conflicts_raw)
max_failed_images = int(max_failed_images_raw)
max_layout_conflicts = int(max_layout_conflicts_raw)

selftest = None
selftest_error = None
if os.path.isfile(selftest_path):
    try:
        with open(selftest_path, "r", encoding="utf-8") as f:
            selftest = json.load(f)
    except Exception as exc:
        selftest_error = str(exc)
else:
    selftest_error = "selftest JSON missing"

checks = []

def add_check(name: str, passed: bool, detail: str) -> None:
    checks.append({"name": name, "pass": bool(passed), "detail": detail})
    status = "PASS" if passed else "FAIL"
    print(f"{status} {name} ({detail})")

# 1. exit 0
add_check("exit 0", selftest_exit == 0, f"exitCode={selftest_exit}")

same_process = isinstance(selftest, dict) and selftest.get("pid") == int(pid_raw)
same_binary = same_process and selftest.get("binarySha256") == binary_sha256 == final_sha256
add_check("binarySha256", same_binary, "matched running process" if same_binary else "process or binary mismatch")

# 2. window.visible
if isinstance(selftest, dict) and isinstance(selftest.get("window"), dict):
    win = selftest["window"]
    visible = win.get("visible") is True
    w = win.get("width", 0)
    h = win.get("height", 0)
    add_check("window.visible", visible, f"visible={str(visible).lower()}, {w}x{h}")
else:
    add_check("window.visible", False, selftest_error or "missing window object")

# 3. rows >= 1
rows = None
if isinstance(selftest, dict) and isinstance(selftest.get("home"), dict):
    r = selftest["home"].get("rows")
    if isinstance(r, list):
        rows = r

if rows is not None:
    add_check("rows >= 1", len(rows) >= 1, f"rows={len(rows)}")
else:
    add_check("rows >= 1", False, selftest_error or "missing home.rows")

# 4. sum(failedImages) <= MAX_FAILED_IMAGES
if rows is not None:
    try:
        total_failed = sum(int(row["failedImages"]) for row in rows)
        add_check(
            f"failedImages <= {max_failed_images}",
            total_failed <= max_failed_images,
            f"failedImages={total_failed}",
        )
    except Exception as exc:
        add_check(f"failedImages <= {max_failed_images}", False, f"invalid row data: {exc}")
else:
    add_check(f"failedImages <= {max_failed_images}", False, selftest_error or "missing home.rows")

# 5. layout conflicts <= MAX_LAYOUT_CONFLICTS
if layout_conflicts >= 0:
    add_check(
        f"layout conflicts <= {max_layout_conflicts}",
        layout_conflicts <= max_layout_conflicts,
        f"conflicts={layout_conflicts}",
    )
else:
    add_check(
        f"layout conflicts <= {max_layout_conflicts}",
        False,
        "unified log query unavailable or failed",
    )

# 6. firstPaintMs <= MAX_FIRST_PAINT_MS (when set)
if max_first_paint_raw.strip() != "":
    max_first_paint = int(max_first_paint_raw)
    timing = selftest.get("timing") if isinstance(selftest, dict) else None
    first_paint = timing.get("firstPaintMs") if isinstance(timing, dict) else None
    if isinstance(first_paint, int) and not isinstance(first_paint, bool) and first_paint >= 0:
        add_check(
            f"firstPaintMs <= {max_first_paint}",
            first_paint <= max_first_paint,
            f"firstPaintMs={first_paint}",
        )
    else:
        add_check(
            f"firstPaintMs <= {max_first_paint}",
            False,
            f"invalid firstPaintMs={first_paint!r}",
        )

overall_pass = all(c["pass"] for c in checks)

payload = {
    "pass": overall_pass,
    "checks": checks,
    "binarySha256": binary_sha256,
    "selftest": os.path.abspath(selftest_path),
    "snapshot": os.path.abspath(snapshot_path),
}

result_dir = os.path.dirname(os.path.abspath(result_path))
os.makedirs(result_dir, exist_ok=True)
fd, tmp_path = tempfile.mkstemp(prefix=".accept-result.", suffix=".tmp", dir=result_dir)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(payload, f, indent=2, sort_keys=True)
        f.write("\n")
    os.replace(tmp_path, result_path)
except Exception:
    try:
        os.unlink(tmp_path)
    except OSError:
        pass
    raise

sys.exit(0 if overall_pass else 1)
PY
