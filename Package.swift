// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "FleetBridge", platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .executable(name: "fleetbridge", targets: ["FleetBridgeCLI"]),
        .executable(name: "fleetbridge-sources", targets: ["FleetBridgeMacSources"]),
        .library(name: "FleetBridgeHosting", targets: ["FleetBridgeHosting"]),
        .library(name: "FleetBridgeCore", targets: ["FleetBridgeCore"]),
        .library(name: "FleetBridgeRuntime", targets: ["FleetBridgeRuntime"]),
        .library(name: "FleetBridgeMacTransport", targets: ["FleetBridgeMacTransport"]),
        .library(name: "CollectorResources", targets: ["CollectorResources"])
    ],
    targets: [
        .executableTarget(name: "FleetBridgeCLI", dependencies: ["FleetBridgeCore", "FleetBridgeMacTransport", "FleetBridgeRuntime"]),
        .executableTarget(name: "FleetBridgeMacSources", dependencies: ["FleetBridgeCore", "FleetBridgeMacTransport"]),
        .target(name: "FleetBridgeCore"),
        .target(name: "FleetBridgeHosting", dependencies: ["FleetBridgeCore", "FleetBridgeMacTransport"]),
        .target(name: "FleetBridgeRuntime", dependencies: ["FleetBridgeCore", "FleetBridgeMacTransport"]),
        .target(name: "FleetBridgeMacTransport", dependencies: ["FleetBridgeCore"]),
        .target(name: "CollectorResources", path: "collector", exclude: ["tests"],
                sources: ["CollectorResources.swift"], resources: [.copy("wokintosh_agent.py")]),
        .testTarget(name: "FleetBridgeHostingTests", dependencies: ["FleetBridgeCore", "FleetBridgeMacTransport", "FleetBridgeHosting", "FleetBridgeRuntime"]),
        .testTarget(name: "FleetBridgeMacSourcesTests", dependencies: ["FleetBridgeMacSources", "FleetBridgeCore"]),
        .testTarget(name: "FleetBridgeCoreTests", dependencies: ["FleetBridgeCore"]),
        .testTarget(name: "FleetBridgeMacTransportTests", dependencies: ["FleetBridgeCore", "FleetBridgeMacTransport"]),
        .testTarget(name: "FleetBridgeRuntimeTests", dependencies: ["FleetBridgeCore", "FleetBridgeRuntime"]),
        .testTarget(name: "CollectorResourceTests", dependencies: ["FleetBridgeCore", "CollectorResources"])
    ], swiftLanguageModes: [.v5]
)
