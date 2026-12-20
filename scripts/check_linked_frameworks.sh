#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -ne 1 ]; then
  echo "Usage: $0 <app>" >&2
  exit 1
fi

binary="$1/Contents/MacOS/Vele"
if ! otool -L "$binary" | grep -E '^[[:space:]]+.*/AVKit\.framework/'; then
  echo "Error: Vele must link AVKit.framework" >&2
  exit 1
fi
