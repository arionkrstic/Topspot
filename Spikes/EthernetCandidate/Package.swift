// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "EthernetCandidate",
    platforms: [.macOS(.v14)],
    products: [.library(name: "EthernetCandidate", targets: ["EthernetCandidate"])],
    targets: [.target(name: "EthernetCandidate"), .testTarget(name: "EthernetCandidateTests", dependencies: ["EthernetCandidate"])]
)
