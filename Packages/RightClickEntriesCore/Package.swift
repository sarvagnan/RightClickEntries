// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RightClickEntriesCore",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "RightClickEntriesCore", targets: ["RightClickEntriesCore"]),
    ],
    targets: [
        .target(name: "CMembership"),
        .target(name: "RightClickEntriesCore", dependencies: ["CMembership"]),
        .testTarget(name: "RightClickEntriesCoreTests", dependencies: ["RightClickEntriesCore"]),
    ]
)
