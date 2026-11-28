// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "SlideChick",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "SlideChick",
            path: "Sources/SlideChick",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
