#!/usr/bin/env bash
set -euo pipefail

VELE_APP="${VELE_APP:-$HOME/Applications/Vele.app}"
VELE_NEXT_APP="${VELE_NEXT_APP:-$HOME/Applications/Vele-next.app}"
BUNDLE_ID="org.vele.app.next"

if [[ "$VELE_APP" != /* ]]; then
  VELE_APP="$PWD/$VELE_APP"
fi
if [[ "$VELE_NEXT_APP" != /* ]]; then
  VELE_NEXT_APP="$PWD/$VELE_NEXT_APP"
fi

if [[ "${VELE_NEXT_APP##*/}" != ?*.app || -L "$VELE_NEXT_APP" || ( -e "$VELE_NEXT_APP" && ! -d "$VELE_NEXT_APP" ) ]]; then
  echo "Error: VELE_NEXT_APP must be a non-symlink .app directory path: $VELE_NEXT_APP" >&2
  exit 1
fi

python3 - "$VELE_APP" "$VELE_NEXT_APP" <<'PY'
import os
import sys

prod_raw, next_raw = sys.argv[1], sys.argv[2]
prod_abs = os.path.abspath(prod_raw)
next_abs = os.path.abspath(next_raw)
prod_real = os.path.realpath(prod_raw)
next_real = os.path.realpath(next_raw)

if prod_abs == next_abs or prod_real == next_real:
    sys.stderr.write(
        f"Error: VELE_NEXT_APP ({next_raw}) must not resolve to VELE_APP ({prod_raw})\n"
    )
    sys.exit(1)
PY

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$(dirname "$VELE_NEXT_APP")"

"$SCRIPT_DIR/bundle.sh" "$BUNDLE_ID" "$VELE_NEXT_APP"
echo "Deployed $BUNDLE_ID to $VELE_NEXT_APP"
