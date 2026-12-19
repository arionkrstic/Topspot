// swift-tools-version: 5.9
// Topspot's platform-independent control and transport logic. Foundation only, so
// the same production code runs in the Mac and iPhone apps and in `swift test` on
// any host. Apple adapters (CoreBluetooth, Network.framework, CryptoKit) live in
// the app targets and drive `SessionMachine` with events.
import PackageDescription

let package = Package(
    name: "TopspotCore",
    platforms: [.iOS("17.0"), .macOS("14.0")],
    products: [
        .library(name: "TopspotCore", targets: ["TopspotCore"]),
        // CoreBluetooth adapters. Empty on platforms without CoreBluetooth.
        .library(name: "TopspotBluetooth", targets: ["TopspotBluetooth"]),
    ],
    targets: [
        .target(name: "TopspotCore"),
        .target(name: "TopspotBluetooth", dependencies: ["TopspotCore"]),
        .testTarget(name: "TopspotCoreTests", dependencies: ["TopspotCore"]),
    ]
)
