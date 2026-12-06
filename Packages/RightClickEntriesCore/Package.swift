// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "RightClickEntriesCore",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "RightClickEntriesCore", targets: ["RightClickEntriesCore"]),
    ],
    targets: [
        .target(name: "CMembership"),
        // Compiler warnings fail the build (the app's project.yml does the same).
        .target(
            name: "RightClickEntriesCore", dependencies: ["CMembership"],
            swiftSettings: [.treatAllWarnings(as: .error)]),
        .testTarget(
            name: "RightClickEntriesCoreTests", dependencies: ["RightClickEntriesCore"],
            swiftSettings: [.treatAllWarnings(as: .error)]),
    ]
)
