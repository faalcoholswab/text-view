// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ReaderCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "ReaderCore", type: .static, targets: ["ReaderCore"])],
    targets: [
        .target(name: "ReaderCore"),
        .testTarget(name: "ReaderCoreTests", dependencies: ["ReaderCore"]),
    ],
    swiftLanguageVersions: [.v5]
)
