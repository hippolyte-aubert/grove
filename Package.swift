// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Grove",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "GroveCore"),
        .executableTarget(name: "Grove", dependencies: ["GroveCore"]),
        .executableTarget(name: "grove-mcp", dependencies: ["GroveCore"]),
        .testTarget(name: "GroveCoreTests", dependencies: ["GroveCore", "grove-mcp"]),
    ]
)
