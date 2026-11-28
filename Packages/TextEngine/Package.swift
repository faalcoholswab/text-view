// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "TextEngine",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "TextEngine", type: .static, targets: ["TextEngine"])],
    targets: [
        .target(name: "TextEngine", resources: [.copy("Resources/LegacyMappings.bin")]),
        .testTarget(name: "TextEngineTests", dependencies: ["TextEngine"]),
    ],
    swiftLanguageVersions: [.v5]
)
