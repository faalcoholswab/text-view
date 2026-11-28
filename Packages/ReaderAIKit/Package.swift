// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ReaderAIKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "ReaderAIKit", type: .static, targets: ["ReaderAIKit"])],
    targets: [
        .target(name: "ReaderAIKit"),
        .testTarget(name: "ReaderAIKitTests", dependencies: ["ReaderAIKit"]),
    ],
    swiftLanguageVersions: [.v5]
)
