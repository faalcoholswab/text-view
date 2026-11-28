// swift-tools-version:5.9
import PackageDescription

// Exercise the two real packages together without creating a production package edge.
let package = Package(
    name: "RemoteStreamingIntegration",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(path: "../../Packages/ArchiveKit"),
        .package(path: "../../Packages/ReaderCore"),
        .package(path: "../../Packages/RemoteKit")
    ],
    targets: [
        .testTarget(name: "RemoteStreamingIntegrationTests", dependencies: ["ArchiveKit", "ReaderCore", "RemoteKit"])
    ]
)
