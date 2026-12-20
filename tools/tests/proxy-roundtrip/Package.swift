// swift-tools-version: 5.10
import PackageDescription

// Ephemeral smoke project. Only checked-in sources, no remote package graph.
let package = Package(name: "ProxyRoundTrip", platforms: [.macOS("14.5")], targets: [
    .target(name: "CResolv", linkerSettings: [.linkedLibrary("resolv")]),
    .target(name: "PassthroughCore", dependencies: ["CResolv"]),
    .target(name: "TopspotCore"),
    .executableTarget(name: "Probe", dependencies: ["PassthroughCore", "TopspotCore"])
])
