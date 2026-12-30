// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "VibeCut",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "VibeCutCore"),
        .testTarget(name: "VibeCutCoreTests", dependencies: ["VibeCutCore"])
    ]
)
