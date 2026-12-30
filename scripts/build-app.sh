#!/bin/bash
# Builds dist/Grove.app. Usage: scripts/build-app.sh [debug|release]
# Set GROVE_GITHUB_CLIENT_ID, or GROVE_GITLAB_CLIENT_ID for gitlab.com, to bake in the app used for browser sign-in.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/sdk.sh
CONFIG="${1:-release}"
APP="${GROVE_APP:-dist/Grove.app}"
VERSION="${GROVE_VERSION:-1.4.1}"
# GROVE_BIN_DIR holds programs that are already built, see release.sh.
if [ -z "${GROVE_BIN_DIR:-}" ]; then
  swift build -c "$CONFIG" --product Grove
  swift build -c "$CONFIG" --product grove-mcp
  GROVE_BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$GROVE_BIN_DIR/Grove" "$APP/Contents/MacOS/Grove"
cp "$GROVE_BIN_DIR/grove-mcp" "$APP/Contents/MacOS/grove-mcp"  # tools for AI agents, see README
if [ ! -f .build/Grove.icns ]; then
  swift scripts/icon.swift .build/Grove.iconset && iconutil -c icns .build/Grove.iconset -o .build/Grove.icns
fi
cp .build/Grove.icns LICENSE "$APP/Contents/Resources/"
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
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict></plist>
P
[ -n "${GROVE_GITHUB_CLIENT_ID:-}" ] && plutil -insert GroveGitHubClientID -string "$GROVE_GITHUB_CLIENT_ID" "$PLIST"
[ -n "${GROVE_GITLAB_CLIENT_ID:-}" ] && plutil -insert GroveGitLabClientID -string "$GROVE_GITLAB_CLIENT_ID" "$PLIST"
codesign --force --sign - "$APP/Contents/MacOS/grove-mcp"
codesign --force --sign - "$APP"
echo "Built $APP"
