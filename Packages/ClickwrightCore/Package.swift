// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ClickwrightCore",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "ClickwrightCore", targets: ["ClickwrightCore"]),
    ],
    targets: [
        .target(name: "CMembership"),
        .target(name: "ClickwrightCore", dependencies: ["CMembership"]),
        .testTarget(name: "ClickwrightCoreTests", dependencies: ["ClickwrightCore"]),
    ]
)
