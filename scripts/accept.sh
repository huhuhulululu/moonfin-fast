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

# Validate output containment and remove only verified owned outputs before any early failure.
python3 - \
  "$VELE_ACCEPT_DIR" \
  "$VELE_ACCEPT_RESULT" \
  "$VELE_SELFTEST_JSON" \
  "$VELE_SNAPSHOT_PNG" <<'PY'
import os
from pathlib import Path
import stat
import sys

accept_dir_raw, result_raw, selftest_raw, snapshot_raw = sys.argv[1:5]


def strip_trailing_sep(path: str) -> str:
    return path.rstrip(os.sep) or os.sep


def validate_accept_dir(raw: str) -> tuple:
    if not raw or not raw.strip():
        raise ValueError("VELE_ACCEPT_DIR is empty")
    abs_dir = strip_trailing_sep(os.path.abspath(raw))
    if os.path.islink(abs_dir):
        raise ValueError(f"VELE_ACCEPT_DIR must not be a symlink: {raw}")
    if os.path.lexists(abs_dir) and not os.path.isdir(abs_dir):
        raise ValueError(f"VELE_ACCEPT_DIR is not a directory: {raw}")
    return abs_dir, os.path.realpath(abs_dir)


def validate_owned_output(accept_abs: str, accept_real: str, raw: str, label: str) -> str:
    if not raw or not raw.strip():
        raise ValueError(f"{label} is empty")
    if raw.endswith(os.sep):
        raise ValueError(f"{label} must be a file path: {raw}")
    abs_path = strip_trailing_sep(os.path.abspath(raw))
    base = os.path.basename(abs_path)
    if base in ("", ".", ".."):
        raise ValueError(f"{label} has invalid filename: {raw}")
    if os.path.islink(abs_path):
        raise ValueError(f"{label} must not be a symlink: {raw}")
    if os.path.lexists(abs_path) and os.path.isdir(abs_path):
        raise ValueError(f"{label} must not be a directory: {raw}")

    parent_real = os.path.realpath(os.path.dirname(abs_path))
    target_real = os.path.join(parent_real, base)
    if os.path.commonpath([accept_real, target_real]) != accept_real or target_real == accept_real:
        raise ValueError(f"{label} must stay inside VELE_ACCEPT_DIR: {raw}")
    if os.path.islink(target_real):
        raise ValueError(f"{label} must not be a symlink: {raw}")
    if os.path.lexists(target_real) and os.path.isdir(target_real):
        raise ValueError(f"{label} must not be a directory: {raw}")

    rel_real = os.path.relpath(target_real, accept_real)
    cur = accept_real
    for part in Path(rel_real).parts:
        cur = os.path.join(cur, part)
        if os.path.islink(cur):
            raise ValueError(f"{label} traverses a symlink: {raw}")

    if os.path.commonpath([accept_abs, abs_path]) == accept_abs:
        rel_abs = os.path.relpath(abs_path, accept_abs)
        cur = accept_abs
        for part in Path(rel_abs).parts:
            cur = os.path.join(cur, part)
            if os.path.islink(cur):
                raise ValueError(f"{label} traverses a symlink: {raw}")

    return target_real


def remove_if_owned_regular(path: str) -> None:
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        return
    if stat.S_ISREG(st.st_mode):
        os.unlink(path)


try:
    accept_abs, accept_real = validate_accept_dir(accept_dir_raw)
except ValueError as exc:
    sys.stderr.write(f"Error: {exc}\n")
    sys.exit(1)

errors = []
validated = {}
for label, raw in (
    ("VELE_ACCEPT_RESULT", result_raw),
    ("VELE_SELFTEST_JSON", selftest_raw),
    ("VELE_SNAPSHOT_PNG", snapshot_raw),
):
    try:
        validated[label] = validate_owned_output(accept_abs, accept_real, raw, label)
    except ValueError as exc:
        errors.append(str(exc))

# Always clear a verified owned accept-result so early errors never leave a stale pass.
if "VELE_ACCEPT_RESULT" in validated:
    remove_if_owned_regular(validated["VELE_ACCEPT_RESULT"])

if not errors and len(set(validated.values())) != 3:
    errors.append("VELE_ACCEPT_RESULT, VELE_SELFTEST_JSON, and VELE_SNAPSHOT_PNG must be distinct paths")

if errors:
    for err in errors:
        sys.stderr.write(f"Error: {err}\n")
    sys.exit(1)

remove_if_owned_regular(validated["VELE_SELFTEST_JSON"])
remove_if_owned_regular(validated["VELE_SNAPSHOT_PNG"])
PY

NEXT_BIN="$VELE_NEXT_APP/Contents/MacOS/Vele"
if [ ! -f "$NEXT_BIN" ] || [ ! -x "$NEXT_BIN" ]; then
  echo "Error: next app binary not found or not executable: $NEXT_BIN" >&2
  exit 1
fi

python3 - \
  "$SELFTEST_TIMEOUT" \
  "$MAX_FAILED_IMAGES" \
  "$MAX_LAYOUT_CONFLICTS" \
  "$MAX_FIRST_PAINT_MS" <<'PY'
import math
import sys

timeout_raw, max_failed_raw, max_layout_raw, max_first_paint_raw = sys.argv[1:5]

try:
    timeout = float(timeout_raw)
    if not math.isfinite(timeout) or timeout <= 0:
        raise ValueError("must be > 0")
except ValueError:
    sys.stderr.write(f"Error: invalid SELFTEST_TIMEOUT: {timeout_raw}\n")
    sys.exit(1)

for name, raw in (
    ("MAX_FAILED_IMAGES", max_failed_raw),
    ("MAX_LAYOUT_CONFLICTS", max_layout_raw),
):
    try:
        val = int(raw)
        if val < 0:
            raise ValueError("must be >= 0")
    except ValueError:
        sys.stderr.write(f"Error: invalid {name}: {raw}\n")
        sys.exit(1)

if max_first_paint_raw.strip() != "":
    try:
        val = int(max_first_paint_raw)
        if val < 0:
            raise ValueError("must be >= 0")
    except ValueError:
        sys.stderr.write(f"Error: invalid MAX_FIRST_PAINT_MS: {max_first_paint_raw}\n")
        sys.exit(1)
PY

mkdir -p \
  "$VELE_ACCEPT_DIR" \
  "$(dirname "$VELE_ACCEPT_RESULT")" \
  "$(dirname "$VELE_SELFTEST_JSON")" \
  "$(dirname "$VELE_SNAPSHOT_PNG")"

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

RUNNER_PID=""
RUN_META="$(mktemp "${TMPDIR:-/tmp}/vele-accept-run.XXXXXX")"
cleanup() {
  if [ -n "$RUNNER_PID" ] && kill -0 "$RUNNER_PID" 2>/dev/null; then
    kill -TERM "$RUNNER_PID" 2>/dev/null || true
    wait "$RUNNER_PID" 2>/dev/null || true
  fi
  if [ -n "$RUN_META" ] && [ -f "$RUN_META" ]; then
    rm -f -- "$RUN_META"
  fi
}
trap cleanup EXIT
trap 'cleanup; trap - EXIT; exit 130' INT
trap 'cleanup; trap - EXIT; exit 143' TERM

python3 - \
  "$NEXT_BIN" \
  "$VELE_SELFTEST_JSON" \
  "$VELE_SNAPSHOT_PNG" \
  "$SELFTEST_TIMEOUT" >"$RUN_META" <<'PY' &
import os
import signal
import subprocess
import sys
import tempfile
import time

next_bin, selftest_path, snapshot_path, timeout_raw = sys.argv[1:5]
timeout = float(timeout_raw)
grace = min(5.0, max(0.5, timeout * 0.25))
wait_limit = timeout + grace

cancelled = None


def on_signal(signum, _frame):
    global cancelled
    cancelled = signum


signal.signal(signal.SIGTERM, on_signal)
signal.signal(signal.SIGINT, on_signal)


def stop_child(proc: subprocess.Popen) -> None:
    if proc.poll() is not None:
        return
    for sig, wait_secs in ((signal.SIGTERM, 1.0), (signal.SIGKILL, None)):
        try:
            os.killpg(proc.pid, sig)
        except (ProcessLookupError, PermissionError):
            pass
        try:
            proc.send_signal(sig)
        except ProcessLookupError:
            pass
        try:
            proc.wait(timeout=wait_secs)
            return
        except subprocess.TimeoutExpired:
            continue


# Capture the filesystem timestamp floor before launching the candidate.
snap_dir = os.path.dirname(os.path.abspath(snapshot_path))
fd, probe_path = tempfile.mkstemp(prefix=".accept-clock.", dir=snap_dir)
try:
    os.close(fd)
    run_start_ns = os.stat(probe_path).st_mtime_ns
finally:
    try:
        os.unlink(probe_path)
    except OSError:
        pass

proc = subprocess.Popen(
    [
        next_bin,
        "--selftest",
        selftest_path,
        "--snapshot",
        snapshot_path,
        "--selftest-timeout",
        timeout_raw,
    ],
    stdout=sys.stderr,
    start_new_session=True,
)

timed_out = 0
exit_code = 1
deadline = time.monotonic() + wait_limit
try:
    while True:
        if cancelled is not None:
            stop_child(proc)
            sys.exit(128 + cancelled)
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            timed_out = 1
            stop_child(proc)
            exit_code = 124
            break
        try:
            exit_code = proc.wait(timeout=min(0.05, remaining))
            break
        except subprocess.TimeoutExpired:
            continue
finally:
    stop_child(proc)

sys.stdout.write(f"{proc.pid} {exit_code} {timed_out} {run_start_ns}\n")
sys.stdout.flush()
PY
RUNNER_PID=$!

set +e
wait "$RUNNER_PID"
RUNNER_EXIT=$?
set -e
RUNNER_PID=""

if [ "$RUNNER_EXIT" -ne 0 ]; then
  echo "Error: acceptance candidate runner exited unexpectedly (status=$RUNNER_EXIT)" >&2
  exit 1
fi

read -r APP_PID_DONE SELFTEST_EXIT TIMED_OUT RUN_START_NS < "$RUN_META"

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
  "$VELE_ACCEPT_DIR" \
  "$SELFTEST_EXIT" \
  "$TIMED_OUT" \
  "$RUN_START_NS" \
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
import errno
import json
import os
from pathlib import Path
import stat
import struct
import sys
import tempfile
import zlib

(
    accept_dir_raw,
    selftest_exit_raw,
    timed_out_raw,
    run_start_ns_raw,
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
timed_out = int(timed_out_raw) != 0
run_start_ns = int(run_start_ns_raw)
layout_conflicts = int(layout_conflicts_raw)
max_failed_images = int(max_failed_images_raw)
max_layout_conflicts = int(max_layout_conflicts_raw)

accept_dir_abs = accept_dir_raw.rstrip(os.sep) or os.sep
accept_dir_real = os.path.realpath(accept_dir_abs)

MAX_SNAPSHOT_FILE_BYTES = 128 * 1024 * 1024
MAX_DECODED_BYTES = 256 * 1024 * 1024
PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"
VALID_BIT_DEPTHS = {
    0: (1, 2, 4, 8, 16),
    2: (8, 16),
    3: (1, 2, 4, 8),
    4: (8, 16),
    6: (8, 16),
}
CHANNELS_BY_COLOR_TYPE = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}
ADAM7_PASSES = (
    (0, 8, 0, 8),
    (4, 8, 0, 8),
    (0, 8, 4, 8),
    (2, 4, 0, 4),
    (0, 4, 2, 4),
    (1, 2, 0, 2),
    (0, 2, 1, 2),
)


def ensure_inside_accept_dir(raw_path: str) -> str:
    abs_path = os.path.abspath(raw_path.rstrip(os.sep) or os.sep)
    if os.path.islink(abs_path):
        raise ValueError("path must not be a symlink")
    parent_real = os.path.realpath(os.path.dirname(abs_path))
    target_real = os.path.join(parent_real, os.path.basename(abs_path))
    if os.path.commonpath([accept_dir_real, target_real]) != accept_dir_real or target_real == accept_dir_real:
        raise ValueError("path escapes VELE_ACCEPT_DIR")
    rel = os.path.relpath(target_real, accept_dir_real)
    cur = accept_dir_real
    for part in Path(rel).parts:
        cur = os.path.join(cur, part)
        if os.path.islink(cur):
            raise ValueError("path traverses a symlink")
    return target_real


def open_owned_regular(raw_path: str):
    target_real = ensure_inside_accept_dir(raw_path)
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(target_real, flags)
    except OSError as exc:
        if exc.errno == errno.ENOENT:
            raise FileNotFoundError("file missing") from exc
        if exc.errno in (errno.ELOOP, errno.EMLINK):
            raise ValueError("must not be a symlink") from exc
        raise
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise ValueError("not a regular file")
        return fd, st
    except Exception:
        os.close(fd)
        raise


def validate_png(data: bytes) -> tuple:
    if not data.startswith(PNG_SIGNATURE):
        raise ValueError("invalid PNG signature")

    offset = len(PNG_SIGNATURE)
    total = len(data)
    ihdr = None
    saw_plte = False
    saw_idat = False
    idat_closed = False
    saw_iend = False
    idat_parts = []

    while offset < total:
        if saw_iend:
            raise ValueError("trailing data after IEND")
        if offset + 12 > total:
            raise ValueError("truncated PNG chunk header")
        length = struct.unpack_from(">I", data, offset)[0]
        if length > 0x7FFFFFFF:
            raise ValueError("invalid PNG chunk length")
        chunk_type = data[offset + 4 : offset + 8]
        if not all(65 <= b <= 90 or 97 <= b <= 122 for b in chunk_type):
            raise ValueError("invalid PNG chunk type")
        chunk_end = offset + 12 + length
        if chunk_end > total:
            raise ValueError("truncated PNG chunk data")
        chunk_data = data[offset + 8 : offset + 8 + length]
        expected_crc = struct.unpack_from(">I", data, offset + 8 + length)[0]
        actual_crc = zlib.crc32(chunk_type + chunk_data) & 0xFFFFFFFF
        if actual_crc != expected_crc:
            raise ValueError("PNG chunk CRC mismatch")
        offset = chunk_end

        if ihdr is None:
            if chunk_type != b"IHDR" or length != 13:
                raise ValueError("first PNG chunk must be valid IHDR")
            width, height, bit_depth, color_type, comp, filt, interlace = struct.unpack(
                ">IIBBBBB", chunk_data
            )
            if width == 0 or height == 0 or width > 0x7FFFFFFF or height > 0x7FFFFFFF:
                raise ValueError("invalid PNG dimensions")
            if comp != 0 or filt != 0 or interlace not in (0, 1):
                raise ValueError("unsupported PNG header parameters")
            if color_type not in VALID_BIT_DEPTHS or bit_depth not in VALID_BIT_DEPTHS[color_type]:
                raise ValueError("invalid PNG color type or bit depth")
            ihdr = (width, height, bit_depth, color_type, interlace)
            continue

        if chunk_type == b"IHDR":
            raise ValueError("duplicate IHDR chunk")
        if chunk_type == b"PLTE":
            if saw_idat or saw_plte:
                raise ValueError("misplaced or duplicate PLTE chunk")
            _, _, bit_depth, color_type, _ = ihdr
            if color_type in (0, 4):
                raise ValueError("PLTE not allowed for grayscale PNG")
            if length == 0 or length % 3 != 0 or length > 768:
                raise ValueError("invalid PLTE chunk length")
            if color_type == 3 and (length // 3) > (1 << bit_depth):
                raise ValueError("PLTE exceeds bit depth")
            saw_plte = True
        elif chunk_type == b"IDAT":
            if idat_closed:
                raise ValueError("non-contiguous IDAT chunks")
            saw_idat = True
            idat_parts.append(chunk_data)
        elif chunk_type == b"IEND":
            if length != 0:
                raise ValueError("non-empty IEND chunk")
            saw_iend = True
        else:
            if saw_idat:
                idat_closed = True

    if ihdr is None or not saw_idat or not saw_iend:
        raise ValueError("incomplete PNG structure")

    width, height, bit_depth, color_type, interlace = ihdr
    if color_type == 3 and not saw_plte:
        raise ValueError("indexed PNG missing PLTE chunk")

    bpp = CHANNELS_BY_COLOR_TYPE[color_type] * bit_depth
    if interlace == 0:
        stride = 1 + (width * bpp + 7) // 8
        pass_shapes = [(height, stride)]
        expected_len = height * stride
    else:
        pass_shapes = []
        expected_len = 0
        for x0, xs, y0, ys in ADAM7_PASSES:
            pw = (width - x0 + xs - 1) // xs if width > x0 else 0
            ph = (height - y0 + ys - 1) // ys if height > y0 else 0
            if pw > 0 and ph > 0:
                stride = 1 + (pw * bpp + 7) // 8
                pass_shapes.append((ph, stride))
                expected_len += ph * stride

    if expected_len > MAX_DECODED_BYTES:
        raise ValueError("decoded PNG exceeds size limit")

    idat_bytes = b"".join(idat_parts)
    try:
        decompressor = zlib.decompressobj()
        raw = decompressor.decompress(idat_bytes, expected_len + 1)
        if decompressor.unconsumed_tail:
            raise ValueError("decompressed PNG exceeds expected size")
        raw += decompressor.flush()
    except zlib.error as exc:
        raise ValueError(f"corrupt PNG image stream: {exc}") from exc

    if not decompressor.eof or decompressor.unused_data:
        raise ValueError("invalid PNG zlib stream termination")
    if len(raw) != expected_len:
        raise ValueError("decoded PNG scanline size mismatch")

    pos = 0
    for rows_in_pass, stride in pass_shapes:
        for _ in range(rows_in_pass):
            if raw[pos] > 4:
                raise ValueError("invalid PNG scanline filter")
            pos += stride

    return width, height


def check_snapshot(path: str) -> tuple:
    try:
        fd, st = open_owned_regular(path)
    except FileNotFoundError:
        return False, "snapshot PNG missing"
    except Exception as exc:
        return False, f"invalid snapshot path: {exc}"

    try:
        if st.st_size <= 0:
            return False, "snapshot PNG is empty"
        if st.st_size > MAX_SNAPSHOT_FILE_BYTES:
            return False, "snapshot PNG exceeds size limit"
        if st.st_mtime_ns < run_start_ns:
            return False, "snapshot PNG is stale (older than run start)"
        with os.fdopen(fd, "rb") as f:
            fd = -1
            data = f.read(MAX_SNAPSHOT_FILE_BYTES + 1)
    finally:
        if fd >= 0:
            os.close(fd)

    if len(data) == 0:
        return False, "snapshot PNG is empty"
    try:
        width, height = validate_png(data)
    except ValueError as exc:
        return False, f"malformed PNG: {exc}"
    return True, f"valid PNG {width}x{height} ({len(data)} bytes)"


selftest = None
selftest_error = None
try:
    st_fd, _ = open_owned_regular(selftest_path)
    try:
        with os.fdopen(st_fd, "r", encoding="utf-8") as f:
            st_fd = -1
            selftest = json.load(f)
    finally:
        if st_fd >= 0:
            os.close(st_fd)
except FileNotFoundError:
    selftest_error = "selftest JSON missing"
except Exception as exc:
    selftest_error = str(exc)

checks = []


def add_check(name: str, passed: bool, detail: str) -> None:
    checks.append({"name": name, "pass": bool(passed), "detail": detail})
    status = "PASS" if passed else "FAIL"
    print(f"{status} {name} ({detail})")


# 1. exit 0 (and not timed out)
if timed_out:
    add_check("exit 0", False, f"timed out (exitCode={selftest_exit})")
else:
    add_check("exit 0", selftest_exit == 0, f"exitCode={selftest_exit}")

same_process = isinstance(selftest, dict) and selftest.get("pid") == int(pid_raw)
same_binary = bool(binary_sha256) and same_process and selftest.get("binarySha256") == binary_sha256 == final_sha256
add_check("binarySha256", same_binary, "matched running process" if same_binary else "process or binary mismatch")

# 2. fresh, decodable PNG snapshot
snap_ok, snap_detail = check_snapshot(snapshot_path)
add_check("snapshot", snap_ok, snap_detail)

# 3. window.visible
if isinstance(selftest, dict) and isinstance(selftest.get("window"), dict):
    win = selftest["window"]
    visible = win.get("visible") is True
    w = win.get("width", 0)
    h = win.get("height", 0)
    add_check("window.visible", visible, f"visible={str(visible).lower()}, {w}x{h}")
else:
    add_check("window.visible", False, selftest_error or "missing window object")

# 4. home refresh
if isinstance(selftest, dict) and isinstance(selftest.get("home"), dict):
    home = selftest["home"]
    if "refreshFailures" not in home:
        add_check("home refresh", False, "missing home.refreshFailures")
    else:
        refresh_failures = home["refreshFailures"]
        if isinstance(refresh_failures, list) and len(refresh_failures) == 0:
            add_check("home refresh", True, "refreshFailures=[]")
        elif isinstance(refresh_failures, list):
            items = ", ".join(str(item) for item in refresh_failures)
            add_check("home refresh", False, f"refreshFailures=[{items}]")
        else:
            add_check(
                "home refresh",
                False,
                f"invalid home.refreshFailures type ({type(refresh_failures).__name__})",
            )
else:
    add_check("home refresh", False, selftest_error or "missing home object")

# 5. rows >= 1
rows = None
if isinstance(selftest, dict) and isinstance(selftest.get("home"), dict):
    r = selftest["home"].get("rows")
    if isinstance(r, list):
        rows = r

if rows is not None:
    add_check("rows >= 1", len(rows) >= 1, f"rows={len(rows)}")
else:
    add_check("rows >= 1", False, selftest_error or "missing home.rows")

# 6. sum(failedImages) <= MAX_FAILED_IMAGES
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

# 7. layout conflicts <= MAX_LAYOUT_CONFLICTS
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

# 8. firstPaintMs <= MAX_FIRST_PAINT_MS (when set)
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

safe_result_path = ensure_inside_accept_dir(result_path)
result_dir = os.path.dirname(safe_result_path)
os.makedirs(result_dir, exist_ok=True)
fd, tmp_path = tempfile.mkstemp(prefix=".accept-result.", suffix=".tmp", dir=result_dir)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(payload, f, indent=2, sort_keys=True)
        f.write("\n")
    os.replace(tmp_path, safe_result_path)
except Exception:
    try:
        os.unlink(tmp_path)
    except OSError:
        pass
    raise

sys.exit(0 if overall_pass else 1)
PY
