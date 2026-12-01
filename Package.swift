// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "CommandoreCore", platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "CommandoreCore", targets: ["CommandoreCore"]),
        .library(name: "CollectorResources", targets: ["CollectorResources"])
    ],
    targets: [
        .target(name: "CommandoreCore"),
        .target(name: "CollectorResources", path: "collector", exclude: ["tests"],
                sources: ["CollectorResources.swift"], resources: [.copy("wokintosh_agent.py")]),
        .testTarget(name: "CommandoreCoreTests", dependencies: ["CommandoreCore"]),
        .testTarget(name: "CollectorResourceTests", dependencies: ["CommandoreCore", "CollectorResources"])
    ], swiftLanguageModes: [.v5]
)
