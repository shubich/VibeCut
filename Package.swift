// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "VibeCut",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "VibeCut", targets: ["VibeCut"])],
    targets: [
        .target(name: "VibeCutCore"),
        .executableTarget(name: "VibeCut", dependencies: ["VibeCutCore"]),
        .testTarget(name: "VibeCutCoreTests", dependencies: ["VibeCutCore"])
    ]
)
