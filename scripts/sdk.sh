# Sourced by the other scripts. Without full Xcode, the macOS 27 SDK can't build
# SwiftUI (its @State macro plugin ships only with Xcode), so use the 26 SDK if present.
CLT=/Library/Developer/CommandLineTools
if [ -z "${SDKROOT:-}" ] && [ "$(xcode-select -p 2>/dev/null)" = "$CLT" ] && [ -d "$CLT/SDKs/MacOSX26.sdk" ]; then
  export SDKROOT="$CLT/SDKs/MacOSX26.sdk"
fi
# Package.swift labels the app with this, so macOS gives it the current controls.
export GROVE_SDK_VERSION="$(xcrun --sdk "${SDKROOT:-macosx}" --show-sdk-version)"
