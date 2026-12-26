// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "KokonaCore",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "KokonaCore", targets: ["KokonaCore"])
    ],
    targets: [
        .target(
            name: "KokonaCore",
            path: "Sources/KokonaCore"
        ),
        .testTarget(
            name: "KokonaCoreTests",
            dependencies: ["KokonaCore"],
            path: "Tests/KokonaCoreTests"
        )
    ]
)
