// swift-tools-version:5.9
import PackageDescription

// SwiftPM labels programs with the oldest macOS they run on instead of the SDK they were built with, and
// macOS gives apps labelled that way its older controls. scripts/sdk.sh passes the real version on.
let sdkLabel: [LinkerSetting] = Context.environment["GROVE_SDK_VERSION"].map {
    [.unsafeFlags(["-platform_version", "macos", "14.0", $0].flatMap { ["-Xlinker", $0] })]
} ?? []

let package = Package(
    name: "Grove",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "GroveCore"),
        .executableTarget(name: "Grove", dependencies: ["GroveCore"], linkerSettings: sdkLabel),
        .executableTarget(name: "grove-mcp", dependencies: ["GroveCore"]),
        .testTarget(name: "GroveCoreTests", dependencies: ["GroveCore", "grove-mcp"]),
    ]
)
