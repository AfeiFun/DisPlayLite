// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DisPlayLite",
    platforms: [.macOS("14.2")],
    targets: [
        .target(
            name: "CBridge",
            path: "Sources/CBridge",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("CoreGraphics"),
            ]
        ),
        .executableTarget(
            name: "DisPlayLite",
            dependencies: ["CBridge"],
            path: "Sources/DisPlayLite",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
