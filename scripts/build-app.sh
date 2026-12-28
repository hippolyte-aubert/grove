#!/bin/bash
# Builds dist/Grove.app. Usage: scripts/build-app.sh [debug|release]
# Set GROVE_GITHUB_CLIENT_ID to bake in an OAuth app client ID for browser sign-in.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/sdk.sh
CONFIG="${1:-release}"
APP=dist/Grove.app
swift build -c "$CONFIG" --product Grove
swift build -c "$CONFIG" --product grove-mcp
BIN="$(swift build -c "$CONFIG" --product Grove --show-bin-path)/Grove"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Grove"
cp "$(dirname "$BIN")/grove-mcp" "$APP/Contents/MacOS/grove-mcp"  # tools for AI agents, see README
if [ ! -f .build/Grove.icns ]; then
  swift scripts/icon.swift .build/Grove.iconset && iconutil -c icns .build/Grove.iconset -o .build/Grove.icns
fi
cp .build/Grove.icns "$APP/Contents/Resources/"
PLIST="$APP/Contents/Info.plist"
cat > "$PLIST" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>app.grove.Grove</string>
  <key>CFBundleName</key><string>Grove</string>
  <key>CFBundleExecutable</key><string>Grove</string>
  <key>CFBundleIconFile</key><string>Grove</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
P
[ -n "${GROVE_GITHUB_CLIENT_ID:-}" ] && plutil -insert GroveGitHubClientID -string "$GROVE_GITHUB_CLIENT_ID" "$PLIST"
codesign --force --sign - "$APP/Contents/MacOS/grove-mcp"
codesign --force --sign - "$APP"
echo "Built $APP"
