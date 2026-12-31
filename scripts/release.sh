#!/bin/bash
# Builds dist/release/Grove-VERSION.zip for Apple silicon and Intel Macs. Usage: scripts/release.sh VERSION
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/sdk.sh
export GROVE_VERSION="${1:?Usage: scripts/release.sh VERSION}"
OUT=dist/release BIN=.build/universal
rm -rf "$OUT" "$BIN"; mkdir -p "$OUT" "$BIN"

# Without full Xcode, SwiftPM builds one architecture at a time.
pids=()
for arch in arm64 x86_64; do
  ( for product in Grove grove-mcp; do
      swift build -c release --triple "$arch-apple-macosx14.0" --scratch-path ".build/release-$arch" --product $product
    done ) >"$BIN/$arch.log" 2>&1 & pids+=($!)
done
for pid in "${pids[@]}"; do wait "$pid" || { grep -h "error" "$BIN"/*.log; exit 1; }; done

for product in Grove grove-mcp; do
  lipo -create .build/release-{arm64,x86_64}/release/$product -output "$BIN/$product"
  strip -S -x "$BIN/$product"  # debug information contains paths from the build machine
done
GROVE_BIN_DIR="$BIN" GROVE_APP="$OUT/Grove.app" scripts/build-app.sh release
ditto -c -k --keepParent "$OUT/Grove.app" "$OUT/Grove-$GROVE_VERSION.zip"
# Grove refuses updates that aren't signed. macOS asks before the key is used: choose Allow.
swift scripts/sign-release.swift sign "$GROVE_VERSION" "$OUT/Grove-$GROVE_VERSION.zip" || echo "NOT SIGNED: don't publish this as an update." >&2
( cd "$OUT" && shasum -a 256 "Grove-$GROVE_VERSION.zip" | tee "Grove-$GROVE_VERSION.zip.sha256" )
