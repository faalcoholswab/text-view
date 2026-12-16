// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "TransferKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "TransferKit", type: .static, targets: ["TransferKit"])],
    dependencies: [.package(path: "../ReaderCore")],
    targets: [
        .target(name: "TransferKit", dependencies: [.product(name: "ReaderCore", package: "ReaderCore")]),
        .testTarget(name: "TransferKitTests", dependencies: ["TransferKit"]),
    ],
    swiftLanguageVersions: [.v5]
)
