// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Pigeon",
    platforms: [.iOS(.v26)],
    products: [
        .library(name: "Pigeon", targets: ["Pigeon"]),
    ],
    dependencies: [
        .package(url: "https://github.com/pointfreeco/swift-snapshot-testing", from: "1.19.0"),
        .package(url: "https://github.com/gonzalezreal/swift-markdown-ui", from: "2.4.1"),
    ],
    targets: [
        .target(name: "PigeonKit"),
        .target(name: "StandInCore", dependencies: ["PigeonKit"], resources: [.copy("Resources/sunset.png")]),
        .target(
            name: "PigeonUI",
            dependencies: [
                "PigeonKit",
                .product(name: "MarkdownUI", package: "swift-markdown-ui", condition: .when(platforms: [.iOS])),
            ],
            resources: [.copy("Resources/AppIcon.png")]
        ),
        .target(name: "Pigeon", dependencies: ["PigeonUI"]),
        .testTarget(name: "PigeonKitTests", dependencies: ["PigeonKit", "StandInCore"]),
        .testTarget(
            name: "PigeonScreens",
            dependencies: [
                "PigeonUI",
                "StandInCore",
                .product(
                    name: "SnapshotTesting",
                    package: "swift-snapshot-testing",
                    condition: .when(platforms: [.iOS])
                ),
            ]
        ),
    ]
)
