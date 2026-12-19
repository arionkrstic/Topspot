// swift-tools-version: 5.9
// Topspot's platform-independent control and transport logic. TopspotCore is Foundation only, so
// the same production code runs in the Mac and iPhone apps and in `swift test` on
// any host. Apple adapters (CoreBluetooth, Network.framework, CryptoKit) live in
// the app targets and drive `SessionMachine` with events.
import PackageDescription

let package = Package(
    name: "TopspotCore",
    platforms: [.iOS("17.0"), .macOS("14.0")],
    products: [
        .library(name: "TopspotCore", targets: ["TopspotCore"]),
        // Portable BLE write pump, plus native adapters when CoreBluetooth is available.
        .library(name: "TopspotBluetooth", targets: ["TopspotBluetooth"]),
        // Pairing and link encryption. Uses swift-crypto, which is CryptoKit on Apple platforms.
        .library(name: "TopspotSecurity", targets: ["TopspotSecurity"]),
        // Network.framework peer Wi-Fi links. Empty on platforms without Network.
        .library(name: "TopspotNetwork", targets: ["TopspotNetwork"]),
        // Offline W2 trace analysis on the Mac or Linux; see evidence/tools.md.
        .executable(name: "topspot-trace", targets: ["topspot-trace"]),
        // Data-path throughput, run by hand in release; see docs/PERFORMANCE.md. Never part of `swift test`.
        .executable(name: "topspot-bench", targets: ["topspot-bench"]),
    ],
    dependencies: [
        // Apple's swift-crypto, Apache-2.0. Approved 2026-12-19; see docs/UPSTREAM.md.
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "3.15.1"),
    ],
    targets: [
        .target(name: "TopspotCore"),
        .target(name: "TopspotBluetooth", dependencies: ["TopspotCore"]),
        .target(name: "TopspotSecurity", dependencies: ["TopspotCore", .product(name: "Crypto", package: "swift-crypto")]),
        .target(name: "TopspotNetwork", dependencies: ["TopspotCore", "TopspotSecurity"]),
        .executableTarget(name: "topspot-trace", dependencies: ["TopspotCore"]),
        .executableTarget(name: "topspot-bench", dependencies: ["TopspotCore", "TopspotSecurity"]),
        .testTarget(name: "TopspotCoreTests", dependencies: ["TopspotCore"]),
        .testTarget(name: "TopspotBluetoothTests", dependencies: ["TopspotCore", "TopspotBluetooth"]),
        .testTarget(name: "TopspotSecurityTests", dependencies: [
            "TopspotCore",
            "TopspotSecurity", .product(name: "Crypto", package: "swift-crypto"),
        ]),
    ]
)
