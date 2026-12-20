#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -ne 2 ]; then
  echo "Usage: $0 <bundle-id> <out.app>" >&2
  exit 1
fi

BUNDLE_ID="$1"
OUT_APP="$2"
if [[ "$OUT_APP" != /* ]]; then
  OUT_APP="$PWD/$OUT_APP"
fi

if [[ "${OUT_APP##*/}" != ?*.app || -L "$OUT_APP" || ( -e "$OUT_APP" && ! -d "$OUT_APP" ) ]]; then
  echo "Error: expected an output directory ending in .app" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

cd "$REPO_ROOT"
swift build -c release
BIN_DIR="$(swift build -c release --show-bin-path)"
BIN_PATH="$BIN_DIR/Vele"

if [ ! -x "$BIN_PATH" ]; then
  echo "Error: release binary not found at $BIN_PATH" >&2
  exit 1
fi

rm -rf -- "$OUT_APP"
mkdir -p "$OUT_APP/Contents/MacOS"
cp "$BIN_PATH" "$OUT_APP/Contents/MacOS/Vele"
chmod +x "$OUT_APP/Contents/MacOS/Vele"

cat > "$OUT_APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key>
  <string>Vele</string>
  <key>CFBundleIdentifier</key>
  <string>${BUNDLE_ID}</string>
  <key>CFBundleName</key>
  <string>Vele</string>
  <key>CFBundleDisplayName</key>
  <string>Vele</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>15.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsLocalNetworking</key>
    <true/>
  </dict>
</dict>
</plist>
EOF
