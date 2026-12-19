import Foundation
import XCTest
import TopspotCore

private typealias Candidates = PeerCandidates<String>

private func ad(_ id: String, _ interface: String? = "awdl0") -> PeerAdvertisement<String> {
    PeerAdvertisement(id: id, interfaceName: interface)
}

/// Dials until the candidates ask to wait, returning the dialed IDs.
private func dialAll(_ candidates: inout Candidates, now: TimeInterval) -> [String] {
    var dialed: [String] = []
    while case .dial(let id) = candidates.next(now: now) { dialed.append(id) }
    return dialed
}

final class PeerCandidatesTests: XCTestCase {
    func testPeerInterfacesFirstThenFirstSeenAndNonPeerInterfacesNeverDialed() {
        var candidates = Candidates(configuration: PeerCandidateConfiguration(maximumConcurrent: 8), startedAt: 0)
        candidates.update([ad("unscoped", nil), ad("first"), ad("lan", "en0"), ad("vpn", "utun3"),
                           ad("cell", "pdp_ip0"), ad("hotspot", "bridge100"), ad("loop", "lo0"), ad("usb", "anpi0")], now: 0)
        candidates.update([ad("unscoped", nil), ad("first"), ad("second", "llw0"), ad("lan", "en0")], now: 1)
        XCTAssertEqual(candidates.tracked, ["first", "second", "unscoped"])
        let dialed = dialAll(&candidates, now: 1)
        XCTAssertEqual(dialed, ["first", "second", "unscoped"])
        XCTAssertEqual(candidates.next(now: 1), .wait(until: 1 + 6), "next wake is the first attempt timeout")
    }

    func testOneResultOnSeveralInterfacesKeepsTheBestScope() {
        var candidates = Candidates(startedAt: 0)
        candidates.update([ad("mac", nil), ad("other"), ad("mac", "awdl0")], now: 0)
        XCTAssertEqual(candidates.tracked, ["mac", "other"], "seen on awdl0 counts as peer scope, first seen first")
    }

    func testCopiedAdvertisementThatFailsTheHandshakeDoesNotBlockTheRealPeer() {
        var candidates = Candidates(configuration: PeerCandidateConfiguration(maximumConcurrent: 1), startedAt: 0)
        // The copy arrives in the same batch and happens to sort first.
        candidates.update([ad("copy"), ad("mac")], now: 0)
        XCTAssertEqual(candidates.next(now: 0), .dial("copy"))
        candidates.failed("copy", .handshakeFailed, now: 0.5)
        XCTAssertTrue(candidates.isRejected("copy"))
        XCTAssertEqual(candidates.next(now: 0.5), .dial("mac"))
        XCTAssertEqual(candidates.succeeded("mac"), [])
        XCTAssertEqual(candidates.next(now: 0.6), .bound("mac"))
        XCTAssertTrue(candidates.isFinished)
        XCTAssertEqual(candidates.failureCounts[.handshakeFailed], 1)
    }

    func testRejectedCandidatesAreNotDialedAgainWhenReadvertised() {
        var candidates = Candidates(configuration: PeerCandidateConfiguration(maximumConcurrent: 1), startedAt: 0)
        candidates.update([ad("copy")], now: 0)
        XCTAssertEqual(candidates.next(now: 0), .dial("copy"))
        candidates.failed("copy", .wrongPath, now: 1)
        candidates.update([], now: 2)
        candidates.update([ad("copy")], now: 3)
        XCTAssertEqual(candidates.tracked, [])
        XCTAssertEqual(candidates.next(now: 3), .wait(until: 30), "waits for new advertisements until the deadline")
        candidates.update([ad("copy"), ad("mac")], now: 4)
        XCTAssertEqual(candidates.next(now: 4), .dial("mac"))
    }

    func testRetryableFailuresAreRetriedAfterTheDelayUpToThePerCandidateLimit() {
        let configuration = PeerCandidateConfiguration(attemptsPerCandidate: 2, maximumConcurrent: 1, retryDelay: 1)
        var candidates = Candidates(configuration: configuration, startedAt: 0)
        candidates.update([ad("mac")], now: 0)
        XCTAssertEqual(candidates.next(now: 0), .dial("mac"))
        candidates.failed("mac", .connectionFailed, now: 0.2)
        XCTAssertFalse(candidates.isRejected("mac"), "the real Mac may refuse while busy")
        XCTAssertEqual(candidates.next(now: 0.2), .wait(until: 1.2))
        XCTAssertEqual(candidates.next(now: 1.2), .dial("mac"))
        candidates.failed("mac", .connectionFailed, now: 1.5)
        XCTAssertTrue(candidates.isRejected("mac"), "per-candidate attempts used up")
        XCTAssertEqual(candidates.attemptsMade, 2)
    }

    func testSilentPeerIsAbandonedAtTheAttemptTimeoutAndDoesNotHoldUpTheOthers() {
        let configuration = PeerCandidateConfiguration(maximumConcurrent: 2, attemptTimeout: 5)
        var candidates = Candidates(configuration: configuration, startedAt: 0)
        candidates.update([ad("silent"), ad("mac")], now: 0)
        let dialed = dialAll(&candidates, now: 0)
        XCTAssertEqual(dialed, ["silent", "mac"], "two in flight at once")
        XCTAssertEqual(candidates.inFlight, ["silent", "mac"])
        XCTAssertEqual(candidates.succeeded("mac"), ["silent"], "the adapter cancels the silent attempt")
        XCTAssertEqual(candidates.next(now: 1), .bound("mac"))

        var sequential = Candidates(configuration: PeerCandidateConfiguration(maximumConcurrent: 1, attemptTimeout: 5), startedAt: 0)
        sequential.update([ad("silent"), ad("mac")], now: 0)
        XCTAssertEqual(sequential.next(now: 0), .dial("silent"))
        XCTAssertEqual(sequential.next(now: 1), .wait(until: 5))
        XCTAssertEqual(sequential.next(now: 5), .abandon("silent"))
        XCTAssertEqual(sequential.next(now: 5), .dial("mac"))
        XCTAssertEqual(sequential.failureCounts[.timedOut], 1)
    }

    func testTotalAttemptsAreBounded() {
        let configuration = PeerCandidateConfiguration(maximumAttempts: 3, attemptsPerCandidate: 1, maximumConcurrent: 1)
        var candidates = Candidates(configuration: configuration, startedAt: 0)
        candidates.update((0..<10).map { ad("copy\($0)") }, now: 0)
        for index in 0..<3 {
            XCTAssertEqual(candidates.next(now: Double(index)), .dial("copy\(index)"))
            candidates.failed("copy\(index)", .handshakeFailed, now: Double(index))
        }
        XCTAssertEqual(candidates.next(now: 3), .exhausted(.attempts))
        XCTAssertEqual(candidates.next(now: 4), .exhausted(.attempts), "exhaustion is final")
        candidates.update([ad("mac")], now: 5)
        XCTAssertEqual(candidates.next(now: 5), .exhausted(.attempts))
    }

    func testDeadlineEndsTheSearchWithOrWithoutAttemptsInFlight() {
        var empty = Candidates(configuration: PeerCandidateConfiguration(deadline: 30), startedAt: 100)
        XCTAssertEqual(empty.next(now: 100), .wait(until: 130))
        XCTAssertEqual(empty.next(now: 130), .exhausted(.deadline))

        let configuration = PeerCandidateConfiguration(attemptTimeout: 10, deadline: 8)
        var flying = Candidates(configuration: configuration, startedAt: 0)
        flying.update([ad("mac")], now: 0)
        XCTAssertEqual(flying.next(now: 0), .dial("mac"))
        XCTAssertEqual(flying.next(now: 1), .wait(until: 8), "the deadline comes before the attempt timeout")
        XCTAssertEqual(flying.next(now: 8), .exhausted(.deadline))
        XCTAssertEqual(flying.succeeded("mac"), [], "a late success after exhaustion is ignored")
        XCTAssertEqual(flying.next(now: 9), .exhausted(.deadline))
    }

    func testWithdrawnAdvertisementsAreNotDialedAndStaleReportsAreIgnored() {
        var candidates = Candidates(configuration: PeerCandidateConfiguration(maximumConcurrent: 1), startedAt: 0)
        candidates.update([ad("a"), ad("b")], now: 0)
        XCTAssertEqual(candidates.next(now: 0), .dial("a"))
        candidates.update([ad("a")], now: 1)
        XCTAssertEqual(candidates.tracked, ["a"], "b withdrawn before it was dialed")
        candidates.update([], now: 2)
        XCTAssertEqual(candidates.tracked, ["a"], "kept while its attempt is in flight")
        candidates.failed("a", .connectionFailed, now: 3)
        XCTAssertEqual(candidates.tracked, [], "forgotten once its attempt ends")
        XCTAssertFalse(candidates.isRejected("a"))
        candidates.failed("a", .handshakeFailed, now: 3)
        XCTAssertFalse(candidates.isRejected("a"), "no attempt in flight, so the report is stale")
        XCTAssertEqual(candidates.succeeded("b"), [])
        XCTAssertFalse(candidates.isFinished)
    }

    func testFloodIsBoundedAndRejectedCandidatesFreeTheirSlots() {
        let configuration = PeerCandidateConfiguration(maximumAttempts: 50, attemptsPerCandidate: 1, maximumConcurrent: 1,
                                                       maximumTracked: 4, maximumRemembered: 2)
        var candidates = Candidates(configuration: configuration, startedAt: 0)
        candidates.update([ad("mac")] + (0..<100).map { ad("junk\($0)") }, now: 0)
        XCTAssertEqual(candidates.tracked, ["mac", "junk0", "junk1", "junk2"])
        XCTAssertEqual(candidates.next(now: 0), .dial("mac"))
        candidates.failed("mac", .connectionFailed, now: 0)
        // Rejected (per-candidate limit 1); its slot goes to the next arrival.
        candidates.update([ad("mac")] + (0..<100).map { ad("junk\($0)") }, now: 1)
        XCTAssertEqual(candidates.tracked, ["junk0", "junk1", "junk2", "junk3"])
        for index in 0..<3 {
            guard case .dial(let id) = candidates.next(now: 2) else { return XCTFail("expected a dial") }
            candidates.failed(id, .handshakeFailed, now: 2)
            XCTAssertEqual(id, "junk\(index)")
        }
        // Only two rejections are remembered, so the oldest may be dialed again later;
        // total attempts still bound the cost.
        XCTAssertFalse(candidates.isRejected("mac"))
        XCTAssertFalse(candidates.isRejected("junk0"))
        XCTAssertTrue(candidates.isRejected("junk2"))
    }

    func testCopyBeatsTheRealPeerToEveryInterfaceAndTheRealPeerStillBindsInTime() {
        // Worst case for the defaults: several silent copies sort ahead of the real Mac.
        var candidates = Candidates(startedAt: 0)
        candidates.update([ad("copy1"), ad("copy2"), ad("copy3"), ad("mac")], now: 0)
        var now: TimeInterval = 0
        var bound: String?
        while bound == nil, now <= 30 {
            switch candidates.next(now: now) {
            case .dial(let id) where id == "mac": _ = candidates.succeeded(id)
            case .dial, .abandon: continue
            case .wait(let until): now = until
            case .bound(let id): bound = id
            case .exhausted: now = 31
            }
        }
        XCTAssertEqual(bound, "mac")
        XCTAssertLessThan(now, 30)
    }

    func testConfigurationClampsNonsense() {
        let configuration = PeerCandidateConfiguration(maximumAttempts: 0, attemptsPerCandidate: -1, maximumConcurrent: 0,
                                                       attemptTimeout: -1, deadline: -5, retryDelay: -1,
                                                       maximumTracked: 0, maximumRemembered: -3)
        XCTAssertEqual(configuration.maximumAttempts, 1)
        XCTAssertEqual(configuration.attemptsPerCandidate, 1)
        XCTAssertEqual(configuration.maximumConcurrent, 1)
        XCTAssertEqual(configuration.maximumTracked, 1)
        XCTAssertEqual(configuration.maximumRemembered, 0)
        var candidates = Candidates(configuration: configuration, startedAt: 0)
        XCTAssertEqual(candidates.next(now: 0), .exhausted(.deadline))
    }
}

/// Additions to `PathClassifier` for the peer Wi-Fi hardening; the original cases stay
/// in `TransportPolicyTests.swift`.
final class PathClassifierPeerLinkTests: XCTestCase {
    func testOnlyPeerInterfacesMayCarryThePeerLink() {
        for name in ["awdl0", "llw0"] { XCTAssertFalse(PathClassifier.excludedFromPeerLink(interfaceName: name), name) }
        for name in ["en0", "en5", "utun3", "ipsec0", "pdp_ip0", "bridge100", "ap1", "lo0", "anpi1", "", "gif0"] {
            XCTAssertTrue(PathClassifier.excludedFromPeerLink(interfaceName: name), name)
        }
        XCTAssertEqual(PeerCandidateScope.of(interfaceName: nil), .unscoped)
        XCTAssertEqual(PeerCandidateScope.of(interfaceName: "awdl0"), .peerInterface)
        XCTAssertNil(PeerCandidateScope.of(interfaceName: "en0"))
    }

    func testAvailableInterfacesAreNotProofOfAnUnscopedPeerRoute() {
        for names in [["awdl0", "en0"], ["en0", "awdl0"]] {
            let ambiguous = PathClassifier.classify(interfaceNames: names, scopedInterfaceNames: [])
            XCTAssertEqual(ambiguous, .unknown)
            XCTAssertFalse(PathClassifier.accepts(ambiguous, for: .peerWiFi))
            XCTAssertEqual(PathClassifier.classify(interfaceNames: names, scopedInterfaceNames: ["awdl0"]), .peerToPeer)
            XCTAssertEqual(PathClassifier.classify(interfaceNames: names, scopedInterfaceNames: ["en0"]), .infrastructureWiFi)
            XCTAssertEqual(PathClassifier.classify(interfaceNames: names, scopedInterfaceNames: ["awdl0", "en0"]), .unknown)
            XCTAssertEqual(PathClassifier.classify(interfaceNames: names, scopedInterfaceNames: ["utun0"]), .unknown)
            XCTAssertEqual(PathClassifier.classify(interfaceNames: names, addresses: ["172.20.10.2"],
                                                   scopedInterfaceNames: ["awdl0"]), .personalHotspot)
        }
        XCTAssertEqual(PathClassifier.classify(interfaceNames: ["awdl0", "llw0"]), .peerToPeer)
        XCTAssertEqual(PathClassifier.classify(interfaceNames: [], scopedInterfaceNames: ["awdl0"]), .unknown)
    }

    func testScopedEndpointsMustAgreeWithThePath() {
        XCTAssertEqual(PathClassifier.classify(interfaceNames: ["awdl0"], scopedInterfaceNames: ["awdl0"]), .peerToPeer)
        XCTAssertEqual(PathClassifier.classify(interfaceNames: ["awdl0"], scopedInterfaceNames: []), .peerToPeer)
        XCTAssertEqual(PathClassifier.classify(interfaceNames: ["awdl0"], scopedInterfaceNames: ["", "llw0"]), .peerToPeer,
                       "both are peer interfaces; empty scopes are ignored")
        XCTAssertEqual(PathClassifier.classify(interfaceNames: ["awdl0"], scopedInterfaceNames: ["en0"]), .unknown)
        XCTAssertEqual(PathClassifier.classify(interfaceNames: ["awdl0"], scopedInterfaceNames: ["utun2"]), .unknown)
        XCTAssertEqual(PathClassifier.classify(interfaceNames: ["en0"], addresses: ["172.20.10.3"], scopedInterfaceNames: ["awdl0"]),
                       .personalHotspot, "the hotspot reason is kept")
        XCTAssertFalse(PathClassifier.accepts(PathClassifier.classify(interfaceNames: ["awdl0"], scopedInterfaceNames: ["en0"]),
                                              for: .peerWiFi))
    }
}
