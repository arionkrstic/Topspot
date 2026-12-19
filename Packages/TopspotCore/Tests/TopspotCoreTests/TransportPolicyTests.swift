import XCTest
import TopspotCore

final class TransportPolicyTests: XCTestCase {

    private func sample(_ t: TimeInterval, _ rate: Double, queued: Int = 0, latency: TimeInterval? = nil) -> DemandSample {
        DemandSample(time: t, offeredBytesPerSecond: rate, queuedBytes: queued, interactiveLatency: latency)
    }

    private func onBLE(_ config: PolicyConfiguration = PolicyConfiguration()) -> TransportPolicy {
        var policy = TransportPolicy(configuration: config)
        policy.activated(.bluetooth, at: 0)
        return policy
    }

    // MARK: Promotion

    func testPromotionNeedsDemandAboveThresholdForThreeSeconds() {
        var policy = onBLE()
        XCTAssertEqual(policy.observe(sample(0, 30_001), peerWiFiAvailable: true, bluetoothDataHealthy: true), .stay)
        XCTAssertEqual(policy.observe(sample(2.99, 30_001), peerWiFiAvailable: true, bluetoothDataHealthy: true), .stay)
        XCTAssertEqual(policy.observe(sample(3, 30_001), peerWiFiAvailable: true, bluetoothDataHealthy: true), .promote(.sustainedDemand))
    }

    func testDemandExactlyAtThresholdDoesNotPromote() {
        var policy = onBLE()
        for t in stride(from: 0.0, through: 20, by: 1) {
            XCTAssertEqual(policy.observe(sample(t, 30_000), peerWiFiAvailable: true, bluetoothDataHealthy: true), .stay)
        }
    }

    func testShortBurstDoesNotPromote() {
        var policy = onBLE()
        _ = policy.observe(sample(0, 80_000), peerWiFiAvailable: true, bluetoothDataHealthy: true)
        _ = policy.observe(sample(2, 80_000), peerWiFiAvailable: true, bluetoothDataHealthy: true)
        XCTAssertEqual(policy.observe(sample(2.5, 500), peerWiFiAvailable: true, bluetoothDataHealthy: true), .stay)
        XCTAssertEqual(policy.observe(sample(3, 80_000), peerWiFiAvailable: true, bluetoothDataHealthy: true), .stay)
        XCTAssertEqual(policy.observe(sample(5.9, 80_000), peerWiFiAvailable: true, bluetoothDataHealthy: true), .stay)
        XCTAssertEqual(policy.observe(sample(6, 80_000), peerWiFiAvailable: true, bluetoothDataHealthy: true), .promote(.sustainedDemand))
    }

    func testQueueBacklogPromotesImmediately() {
        var policy = onBLE()
        XCTAssertEqual(policy.observe(sample(0, 100, queued: 65_536), peerWiFiAvailable: true, bluetoothDataHealthy: true), .stay)
        XCTAssertEqual(policy.observe(sample(0.1, 100, queued: 65_537), peerWiFiAvailable: true, bluetoothDataHealthy: true), .promote(.queueBacklog))
    }

    func testInteractiveLatencyPromotes() {
        var policy = onBLE()
        XCTAssertEqual(policy.observe(sample(0, 100, latency: 0.5), peerWiFiAvailable: true, bluetoothDataHealthy: true), .stay)
        XCTAssertEqual(policy.observe(sample(1, 100, latency: 0.51), peerWiFiAvailable: true, bluetoothDataHealthy: true), .promote(.interactiveLatency))
    }

    func testSaturatedBLEStillPromotesOnOfferedDemand() {
        // Delivered throughput is capped by BLE; the policy reads what applications offered.
        var policy = onBLE()
        for t in 0...3 {
            let decision = policy.observe(sample(Double(t), 120_000, queued: 40_000), peerWiFiAvailable: true, bluetoothDataHealthy: true)
            XCTAssertEqual(decision, t < 3 ? .stay : .promote(.sustainedDemand))
        }
    }

    func testNoPromotionWithoutPeerWiFi() {
        var policy = onBLE()
        for t in 0...10 {
            XCTAssertEqual(policy.observe(sample(Double(t), 200_000, queued: 1_000_000), peerWiFiAvailable: false, bluetoothDataHealthy: true), .stay)
        }
    }

    func testFailedPromotionBacksOffWithBoundedJitter() {
        var policy = onBLE()
        var random = FixedRandom(value: 0.5)
        XCTAssertEqual(policy.promotionFailed(at: 10, random: &random), 11)
        XCTAssertEqual(policy.observe(sample(10.5, 100, queued: 100_000), peerWiFiAvailable: true, bluetoothDataHealthy: true), .stay)
        XCTAssertEqual(policy.observe(sample(11, 100, queued: 100_000), peerWiFiAvailable: true, bluetoothDataHealthy: true), .promote(.queueBacklog))
        // Second failure: ceiling 2 s, jittered to 1.5 s.
        XCTAssertEqual(policy.promotionFailed(at: 20, random: &random), 21.5)
    }

    func testPromotionBudgetIsFiniteUntilPeerWiFiSucceeds() {
        var config = PolicyConfiguration()
        config.promotionBackoffAttempts = 2
        var policy = onBLE(config)
        var random = FixedRandom(value: 1)
        XCTAssertNotNil(policy.promotionFailed(at: 0, random: &random))
        XCTAssertNotNil(policy.promotionFailed(at: 5, random: &random))
        XCTAssertNil(policy.promotionFailed(at: 10, random: &random))
        XCTAssertEqual(policy.observe(sample(1_000, 100, queued: 100_000), peerWiFiAvailable: true, bluetoothDataHealthy: true), .stay)
        policy.activated(.peerWiFi, at: 1_001)
        policy.activated(.bluetooth, at: 1_002)
        XCTAssertEqual(policy.observe(sample(1_003, 100, queued: 100_000), peerWiFiAvailable: true, bluetoothDataHealthy: true), .promote(.queueBacklog))
    }

    // MARK: Demotion

    func testSustainedNegligibleDemandDemotesAfterSixtySeconds() {
        var policy = TransportPolicy()
        policy.activated(.peerWiFi, at: 0)
        for t in 0..<60 {
            XCTAssertEqual(policy.observe(sample(Double(t), 9_999), peerWiFiAvailable: true, bluetoothDataHealthy: true), .stay, "t=\(t)")
        }
        XCTAssertEqual(policy.observe(sample(60, 9_999), peerWiFiAvailable: true, bluetoothDataHealthy: true), .demote)
    }

    func testDemandAtDemoteThresholdOrQueuedDataBlocksDemotion() {
        var policy = TransportPolicy()
        policy.activated(.peerWiFi, at: 0)
        for t in 0...120 {
            XCTAssertEqual(policy.observe(sample(Double(t), 10_000), peerWiFiAvailable: true, bluetoothDataHealthy: true), .stay)
        }
        for t in 121...300 {
            XCTAssertEqual(policy.observe(sample(Double(t), 10, queued: 1), peerWiFiAvailable: true, bluetoothDataHealthy: true), .stay)
        }
    }

    func testMinimumDwellOnHighSpeed() {
        var config = PolicyConfiguration()
        config.demoteSustain = 10
        var policy = TransportPolicy(configuration: config)
        policy.activated(.peerWiFi, at: 0)
        XCTAssertEqual(policy.observe(sample(0, 0), peerWiFiAvailable: true, bluetoothDataHealthy: true), .stay)
        XCTAssertEqual(policy.observe(sample(10, 0), peerWiFiAvailable: true, bluetoothDataHealthy: true), .stay)
        XCTAssertEqual(policy.observe(sample(29.9, 0), peerWiFiAvailable: true, bluetoothDataHealthy: true), .stay)
        XCTAssertEqual(policy.observe(sample(30, 0), peerWiFiAvailable: true, bluetoothDataHealthy: true), .demote)
    }

    func testNoDemotionWhenBLEDataUnhealthy() {
        var policy = TransportPolicy()
        policy.activated(.peerWiFi, at: 0)
        for t in 0...200 {
            XCTAssertEqual(policy.observe(sample(Double(t), 0), peerWiFiAvailable: true, bluetoothDataHealthy: false), .stay)
        }
    }

    func testUSBIsNeverMovedByDemand() {
        var policy = TransportPolicy()
        policy.activated(.usb, at: 0)
        for t in 0...200 {
            XCTAssertEqual(policy.observe(sample(Double(t), t % 2 == 0 ? 0 : 500_000, queued: t % 2 == 0 ? 0 : 200_000),
                                          peerWiFiAvailable: true, bluetoothDataHealthy: true), .stay)
        }
    }

    func testRapidlyFluctuatingDemandDoesNotOscillate() {
        var policy = onBLE()
        var promotions = 0
        for t in 0..<200 {
            let rate: Double = t % 2 == 0 ? 60_000 : 2_000
            if case .promote = policy.observe(sample(Double(t), rate), peerWiFiAvailable: true, bluetoothDataHealthy: true) {
                promotions += 1
            }
        }
        XCTAssertEqual(promotions, 0)
    }
}

final class RetryBackoffTests: XCTestCase {
    func testDelaysStayWithinBoundsAndBudget() {
        for unit in [0.0, 0.25, 0.5, 0.999, 1.0] {
            var backoff = RetryBackoff(minimum: 1, maximum: 60, maxAttempts: 12)
            var random = FixedRandom(value: unit)
            var count = 0
            while let delay = backoff.nextDelay(using: &random) {
                XCTAssertGreaterThanOrEqual(delay, 1)
                XCTAssertLessThanOrEqual(delay, 60)
                count += 1
            }
            XCTAssertEqual(count, 12)
            XCTAssertTrue(backoff.isExhausted)
            backoff.reset()
            XCTAssertNotNil(backoff.nextDelay(using: &random))
        }
    }

    func testCeilingDoublesThenCaps() {
        var backoff = RetryBackoff(minimum: 1, maximum: 60, maxAttempts: 10)
        var random = FixedRandom(value: 1)
        let delays = (0..<8).compactMap { _ in backoff.nextDelay(using: &random) }
        XCTAssertEqual(delays, [1, 2, 4, 8, 16, 32, 60, 60])
    }
}

final class ControlCodecTests: XCTestCase {
    func testRoundTripsEveryMessage() throws {
        let messages: [ControlMessage] = [
            .capabilities(CapabilityAdvert(dataTransports: [.bluetooth, .peerWiFi, .usb])),
            .settings(SessionSettings(mode: .peerWiFiOnly, requireCellularEgress: true)),
            .proposeMode(ModeProposal(id: 7, mode: .auto, transport: .peerWiFi)),
            .modeDecision(ModeDecision(proposalID: 7, accepted: false, reason: "busy")),
            .gatewayStatus(GatewayStatus(cellularAvailable: true)),
            .goodbye,
        ]
        for message in messages {
            let data = try ControlCodec.encode(message)
            XCTAssertEqual(data.first, UInt8(ControlCodec.version))
            XCTAssertEqual(try ControlCodec.decode(data), message)
        }
    }

    func testRejectsMalformedInput() {
        XCTAssertThrowsError(try ControlCodec.decode(Data())) { XCTAssertEqual($0 as? ControlCodecError, .empty) }
        XCTAssertThrowsError(try ControlCodec.decode(Data([9, 0x7b, 0x7d]))) {
            XCTAssertEqual($0 as? ControlCodecError, .unsupportedVersion(9))
        }
        XCTAssertThrowsError(try ControlCodec.decode(controlFrame("{\"nope\":{}}"))) {
            XCTAssertEqual($0 as? ControlCodecError, .malformed)
        }
        XCTAssertThrowsError(try ControlCodec.decode(Data(repeating: 1, count: ControlCodec.maximumEncodedLength + 1))) {
            XCTAssertEqual($0 as? ControlCodecError, .tooLarge(ControlCodec.maximumEncodedLength + 1))
        }
    }
}

final class TransportResolverTests: XCTestCase {
    func testAutoNeverChoosesUSBEvenWhenOnlyCableIsShared() {
        let result = TransportResolver.choose(mode: .auto, local: [.usb, .peerWiFi], peer: [.usb], usbAttached: true)
        XCTAssertEqual(result, .failure(TransportResolverError(.notSupportedByPeer(.auto))))
    }

    func testAutoFallsBackToBluetoothWhenPeerWiFiExcluded() {
        let result = TransportResolver.choose(mode: .auto, local: [.bluetooth, .peerWiFi], peer: [.bluetooth, .peerWiFi],
                                              usbAttached: false, excluding: [.peerWiFi])
        XCTAssertEqual(result, .success(.bluetooth))
    }
}

final class PathClassifierTests: XCTestCase {
    func testClassifiesInterfaces() {
        XCTAssertEqual(PathClassifier.classify(interfaceNames: ["awdl0"]), .peerToPeer)
        XCTAssertEqual(PathClassifier.classify(interfaceNames: ["llw0"]), .peerToPeer)
        XCTAssertEqual(PathClassifier.classify(interfaceNames: ["anpi1"]), .usb)
        XCTAssertEqual(PathClassifier.classify(interfaceNames: ["en0", "awdl0"]), .unknown, "preference does not prove which interface carries data")
        XCTAssertEqual(PathClassifier.classify(interfaceNames: ["bridge100"]), .personalHotspot)
        XCTAssertEqual(PathClassifier.classify(interfaceNames: ["ap1"]), .personalHotspot)
        XCTAssertEqual(PathClassifier.classify(interfaceNames: ["pdp_ip0"]), .cellular)
        XCTAssertEqual(PathClassifier.classify(interfaceNames: ["lo0"]), .loopback)
        XCTAssertEqual(PathClassifier.classify(interfaceNames: []), .unknown)
        XCTAssertEqual(PathClassifier.classify(interfaceNames: ["utun3"]), .unknown)
    }

    func testHotspotAddressesOverrideInterfaceNames() {
        XCTAssertEqual(PathClassifier.classify(interfaceNames: ["en0"], addresses: ["172.20.10.2"]), .personalHotspot)
        XCTAssertEqual(PathClassifier.classify(interfaceNames: ["awdl0"], addresses: ["172.20.10.15"]), .personalHotspot)
        XCTAssertEqual(PathClassifier.classify(interfaceNames: ["en0"], addresses: ["172.20.10.16"]), .infrastructureWiFi)
        XCTAssertFalse(PathClassifier.isHotspotAddress("172.20.10"))
        XCTAssertFalse(PathClassifier.isHotspotAddress("fe80::1"))
    }

    func testOnlyMatchingPathsAreAccepted() {
        XCTAssertTrue(PathClassifier.accepts(.peerToPeer, for: .peerWiFi))
        XCTAssertFalse(PathClassifier.accepts(.infrastructureWiFi, for: .peerWiFi), "shared Wi-Fi is not a peer link")
        XCTAssertFalse(PathClassifier.accepts(.personalHotspot, for: .peerWiFi))
        XCTAssertTrue(PathClassifier.accepts(.usb, for: .usb))
        XCTAssertFalse(PathClassifier.accepts(.peerToPeer, for: .usb))
        XCTAssertFalse(PathClassifier.accepts(.loopback, for: .peerWiFi))
        XCTAssertTrue(PathClassifier.accepts(.loopback, for: .usb), "usbmuxd arrives on the phone's loopback")
        XCTAssertFalse(PathClassifier.accepts(.infrastructureWiFi, for: .usb))
    }
}
