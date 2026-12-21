// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "SlideChick",
    platforms: [.macOS(.v14)],
    dependencies: [
        // Updates: checks slidechick.com/appcast.xml, downloads and installs new versions.
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0"),
    ],
    targets: [
        .executableTarget(
            name: "SlideChick",
            dependencies: [.product(name: "Sparkle", package: "Sparkle")],
            path: "Sources/SlideChick",
            swiftSettings: [.swiftLanguageMode(.v5)],
            // Sparkle.framework is copied into SlideChick.app/Contents/Frameworks by the build
            // scripts; a bare `swift build` binary finds it beside itself.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
                                           "-Xlinker", "-rpath", "-Xlinker", "@executable_path"])]
        )
    ]
)
