// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "RemoteKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "RemoteKit", type: .static, targets: ["RemoteKit"])],
    dependencies: [.package(path: "../ReaderCore")],
    targets: [
        .target(name: "RemoteKit", dependencies: [.product(name: "ReaderCore", package: "ReaderCore")]),
        .testTarget(name: "RemoteKitTests", dependencies: [
            "RemoteKit", .product(name: "ReaderCore", package: "ReaderCore"),
        ]),
    ],
    swiftLanguageVersions: [.v5]
)
