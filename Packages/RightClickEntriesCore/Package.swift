// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "RightClickEntriesCore",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "RightClickEntriesCore", targets: ["RightClickEntriesCore"]),
        // Release tooling, not part of the app: scripts/release.sh writes appcast.xml with it.
        .executable(name: "make-appcast", targets: ["make-appcast"]),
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
        .target(name: "Appcast", swiftSettings: [.treatAllWarnings(as: .error)]),
        .executableTarget(name: "make-appcast", dependencies: ["Appcast"], swiftSettings: [.treatAllWarnings(as: .error)]),
        .testTarget(name: "AppcastTests", dependencies: ["Appcast"], swiftSettings: [.treatAllWarnings(as: .error)]),
    ]
)
