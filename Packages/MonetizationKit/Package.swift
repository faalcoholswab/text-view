// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MonetizationKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "MonetizationKit", type: .static, targets: ["MonetizationKit"])],
    targets: [
        .target(name: "MonetizationKit"),
        .testTarget(name: "MonetizationKitTests", dependencies: ["MonetizationKit"]),
    ],
    swiftLanguageVersions: [.v5]
)
