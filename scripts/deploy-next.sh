#!/usr/bin/env bash

# Shared by deployment and promotion before either changes any bundle.
check_bundle_paths() {
  python3 - "$@" <<'PY'
from itertools import permutations
from pathlib import Path
import sys
import unicodedata

def folded(path):
    return unicodedata.normalize("NFD", str(path)).casefold()

def contains(root, other):
    for ancestor in (other, *other.parents):
        if root == ancestor:
            return True
        try:
            if root.samefile(ancestor):
                return True
        except FileNotFoundError:
            # On first install there is no inode to compare on case-insensitive volumes.
            if folded(root) == folded(ancestor):
                return True
    return False

for left, right in permutations(map(Path, sys.argv[1:]), 2):
    if contains(left, right) or contains(left.resolve(), right.resolve()):
        sys.exit("Error: app bundle paths must be distinct and cannot contain one another")
PY
}

if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then
  return 0
fi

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

check_bundle_paths "$VELE_APP" "$VELE_NEXT_APP"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$(dirname "$VELE_NEXT_APP")"

"$SCRIPT_DIR/bundle.sh" "$BUNDLE_ID" "$VELE_NEXT_APP"
echo "Deployed $BUNDLE_ID to $VELE_NEXT_APP"
