// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RightClickToolsCore",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "RightClickToolsCore", targets: ["RightClickToolsCore"]),
    ],
    targets: [
        .target(name: "CMembership"),
        .target(name: "RightClickToolsCore", dependencies: ["CMembership"]),
        .testTarget(name: "RightClickToolsCoreTests", dependencies: ["RightClickToolsCore"]),
    ]
)
