// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Snip",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "SnipCore", targets: ["SnipCore"]),
        .library(name: "SnipApp", targets: ["SnipApp"]),
        .executable(name: "Snip", targets: ["Snip"]),
    ],
    targets: [
        .target(
            name: "SnipCore",
            path: "Sources/SnipCore"
        ),
        .target(
            name: "SnipApp",
            dependencies: ["SnipCore"],
            path: "Sources/SnipApp"
        ),
        .executableTarget(
            name: "Snip",
            dependencies: ["SnipApp"],
            path: "Sources/SnipMain"
        ),
        .testTarget(
            name: "SnipTests",
            dependencies: ["SnipCore", "SnipApp"],
            path: "Tests/SnipTests"
        ),
    ]
)
