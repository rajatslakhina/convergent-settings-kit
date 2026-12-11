// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "ConvergentSettings",
    // Only the platforms CI builds: macOS (swift build / swift test) and iOS (xcodebuild).
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "ConvergentSettings", targets: ["ConvergentSettings"]),
    ],
    targets: [
        .target(name: "ConvergentSettings"),
        .testTarget(name: "ConvergentSettingsTests", dependencies: ["ConvergentSettings"]),
    ]
)
