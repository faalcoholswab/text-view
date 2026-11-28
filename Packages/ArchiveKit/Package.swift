// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ArchiveKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "ArchiveKit", type: .static, targets: ["ArchiveKit"])],
    targets: [
        .target(name: "CZlib", linkerSettings: [.linkedLibrary("z")]),
        .target(name: "ArchiveKit", dependencies: ["CZlib"]),
        .testTarget(name: "ArchiveKitTests", dependencies: ["ArchiveKit", "CZlib"]),
    ],
    swiftLanguageVersions: [.v5]
)
