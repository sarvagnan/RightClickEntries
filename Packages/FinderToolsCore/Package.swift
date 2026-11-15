// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FinderToolsCore",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "FinderToolsCore", targets: ["FinderToolsCore"]),
    ],
    targets: [
        .target(name: "CMembership"),
        .target(name: "FinderToolsCore", dependencies: ["CMembership"]),
        .testTarget(name: "FinderToolsCoreTests", dependencies: ["FinderToolsCore"]),
    ]
)
