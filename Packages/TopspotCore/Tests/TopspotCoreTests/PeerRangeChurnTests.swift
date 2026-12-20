import XCTest
import TopspotCore

/// Portable peer setup replay. These opaque IDs model legitimate discovery targets,
/// not sockets. A ready event is injected only after a peer-class route observation.
final class PeerRangeChurnTests: XCTestCase {
    private func target(_ id: Int, _ interface: String? = "awdl0") -> PeerAdvertisement<Int> {
        PeerAdvertisement(id: id, interfaceName: interface)
    }

    func testRangeReturnRequiresAFreshCandidateAttemptWithPositiveRouteEvidence() {
        var search = PeerCandidates<Int>(startedAt: 0)
        search.update([target(1), target(2, "en0")], now: 0)
        XCTAssertEqual(search.next(now: 0), .dial(1))

        let before = PathClassifier.classify(interfaceNames: ["awdl0", "en0"], scopedInterfaceNames: ["awdl0"])
        let lost = PathClassifier.classify(interfaceNames: ["awdl0", "en0"])
        let wrong = PathClassifier.classify(interfaceNames: ["en0"])
        XCTAssertTrue(PathClassifier.accepts(before, for: .peerWiFi))
        XCTAssertFalse(PathClassifier.accepts(lost, for: .peerWiFi))
        XCTAssertFalse(PathClassifier.accepts(wrong, for: .peerWiFi))

        search.failed(1, .init(rejectedPath: lost), now: 0.25)
        XCTAssertFalse(search.succeeded(1, now: 0.25), "retired attempt may not bind")
        XCTAssertEqual(search.next(now: 0.99), .wait(until: 1.25))
        search.update([], now: 1)
        XCTAssertEqual(search.next(now: 1.25), .wait(until: 30), "withdrawn target may not redial")
        search.update([target(1), target(2, "en0")], now: 3)
        XCTAssertEqual(search.next(now: 3), .dial(1))
        XCTAssertTrue(search.succeeded(1, now: 3.25), "new peer-class/authenticated attempt")
        XCTAssertEqual(search.next(now: 6), .bound(1))
        XCTAssertEqual(search.attemptsMade, 2)
    }

    func testReadvertisementCannotResetRetryDelayOrCandidateAttemptLimit() {
        var search = PeerCandidates<Int>(configuration: .init(maximumConcurrent: 1, maximumTracked: 1), startedAt: 0)
        search.update([target(1)], now: 0)
        XCTAssertEqual(search.next(now: 0), .dial(1))
        search.failed(1, .unverifiedPath, now: 0.25)
        search.update([], now: 0.5)
        XCTAssertEqual(search.tracked, [], "remembered retry does not consume a live candidate slot")
        search.update([target(1)], now: 0.75)
        XCTAssertEqual(search.next(now: 0.75), .wait(until: 1.25), "a reappearing target must finish its backoff")
        XCTAssertEqual(search.next(now: 1.25), .dial(1))
        search.failed(1, .unverifiedPath, now: 1.5)
        search.update([], now: 1.75)
        search.update([target(1), target(2)], now: 3)
        XCTAssertTrue(search.isRejected(1), "both attempts used, including the one before withdrawal")
        XCTAssertEqual(search.next(now: 3), .dial(2), "the change must not displace another target")
    }

    func testDisappearanceBeforeAttemptFailureRetainsBackoffAndLeavesSlotFree() {
        var search = PeerCandidates<Int>(configuration: .init(maximumTracked: 1), startedAt: 0)
        search.update([target(1)], now: 0)
        XCTAssertEqual(search.next(now: 0), .dial(1))
        search.update([], now: 0.25)
        XCTAssertEqual(search.inFlight, [1])
        search.failed(1, .connectionFailed, now: 0.5)
        XCTAssertTrue(search.tracked.isEmpty)
        search.update([target(1)], now: 1.25)
        XCTAssertEqual(search.next(now: 1.25), .wait(until: 1.5))
        XCTAssertEqual(search.next(now: 1.5), .dial(1))
    }

    func testSeededChurnPreservesRoutingAndTimingBudgets() {
        let config = PeerCandidateConfiguration(maximumAttempts: 8, attemptsPerCandidate: 2,
                                                maximumConcurrent: 2, attemptTimeout: 2, deadline: 16,
                                                retryDelay: 1, maximumTracked: 5, maximumRemembered: 16)
        var coverage = Coverage()
        for seed in 1...192 {
            replay(seed: UInt64(seed), config: config, coverage: &coverage)
        }
        // Fail if changing the event generator accidentally loses a whole class of observations.
        XCTAssertGreaterThan(coverage.unknown, 0)
        XCTAssertGreaterThan(coverage.wrong, 0)
        XCTAssertGreaterThan(coverage.expiredReady, 0)
        XCTAssertGreaterThan(coverage.abandoned, 0)
        XCTAssertGreaterThan(coverage.bound, 0)
        XCTAssertGreaterThan(coverage.deadBrowser, 0)
        XCTAssertGreaterThan(coverage.discoveryExhaustion, 0)
        XCTAssertGreaterThan(coverage.deadlineExhaustion, 0)
        print("Peer churn coverage: \(coverage)")
    }

    private func replay(seed: UInt64, config: PeerCandidateConfiguration, coverage: inout Coverage) {
        let start: TimeInterval = 20
        var noise = ReplayRandom(state: seed)
        var search = PeerCandidates<Int>(configuration: config, startedAt: start)
        var oldDials: [Int: TimeInterval] = [:]
        var rejectedRoutes: Set<Int> = []
        var attempted: [Int: Int] = [:]
        var sawBrowserFailure = false
        var terminal: PeerCandidateDecision<Int>?
        for tick in 0...68 {
            let now = start + 0.25 * Double(tick)
            let ads = (1...9).compactMap { id -> PeerAdvertisement<Int>? in
                guard noise.next(4) == 0 else { return nil }
                switch id {
                case 1...4: return target(id)
                case 5...6: return target(id, "llw0")
                case 7: return target(id, nil)
                default: return target(id, "en0")
                }
            }
            // One synthetic range interruption: the browser may deliver empty, duplicate,
            // delayed or fresh advertisements around it. Some arms lose discovery entirely.
            let rangeLost = (9...24).contains(tick)
            let snapshot = rangeLost || (seed.isMultiple(of: 13) && tick > 6) ? [] : Array(ads.prefix(4))
            search.update(snapshot + snapshot.prefix(1), now: now)

            if let terminal {
                XCTAssertEqual(search.next(now: now), terminal, "seed \(seed): terminal result changed")
                XCTAssertFalse(search.succeeded(1, now: now), "seed \(seed): stale ready after terminal result")
                continue
            }
            if (seed.isMultiple(of: 5) && tick == 12) || (seed.isMultiple(of: 7) && tick == 4) {
                let pending = search.inFlight
                search.discoveryFailed()
                sawBrowserFailure = true
                coverage.deadBrowser += 1
                XCTAssertEqual(search.inFlight, pending, "seed \(seed): browser killed in-flight attempt")
            }

            if let id = search.inFlight.first, let dialedAt = oldDials[id] {
                switch noise.next(12) {
                case 0:
                    let observed = PathClassifier.classify(interfaceNames: rangeLost ? [] : ["en0", "awdl0"])
                    XCTAssertEqual(observed, .unknown)
                    XCTAssertFalse(PathClassifier.accepts(observed, for: .peerWiFi))
                    search.failed(id, .init(rejectedPath: observed), now: now)
                    coverage.unknown += 1
                case 1:
                    let observed = PathClassifier.classify(interfaceNames: ["en0"])
                    XCTAssertFalse(PathClassifier.accepts(observed, for: .peerWiFi))
                    search.failed(id, .init(rejectedPath: observed), now: now)
                    rejectedRoutes.insert(id)
                    coverage.wrong += 1
                case 2 where !rangeLost:
                    let observed = PathClassifier.classify(interfaceNames: ["awdl0", "en0"], scopedInterfaceNames: ["awdl0"])
                    XCTAssertTrue(PathClassifier.accepts(observed, for: .peerWiFi))
                    // Ready before the already-due timer event is a permitted event ordering.
                    let timely = now < start + config.deadline && now < dialedAt + config.attemptTimeout
                    XCTAssertEqual(search.succeeded(id, now: now), timely, "seed \(seed): ready cutoff disagreed")
                    if !timely { coverage.expiredReady += 1 }
                default: break
                }
            }

            for _ in 0...(config.maximumAttempts + config.maximumConcurrent) {
                let decision = search.next(now: now)
                switch decision {
                case .dial(let id):
                    XCTAssertFalse(sawBrowserFailure, "seed \(seed): dial after terminal browser loss")
                    XCTAssertLessThan(id, 8, "seed \(seed): infrastructure ad dialed")
                    XCTAssertFalse(rejectedRoutes.contains(id), "seed \(seed): known wrong route reused")
                    XCTAssertLessThan(now, start + config.deadline)
                    oldDials[id] = now
                    attempted[id, default: 0] += 1
                    XCTAssertLessThanOrEqual(attempted[id, default: 0], config.attemptsPerCandidate,
                                             "seed \(seed): churn reset the candidate attempt budget")
                case .abandon(let id):
                    if let began = oldDials[id] { XCTAssertGreaterThanOrEqual(now, began + config.attemptTimeout) }
                    coverage.abandoned += 1
                case .wait(let until):
                    XCTAssertGreaterThan(until, now, "seed \(seed): busy wake")
                    XCTAssertLessThanOrEqual(until, start + config.deadline)
                case .bound:
                    XCTAssertLessThan(now, start + config.deadline)
                    coverage.bound += 1
                    terminal = decision
                case .exhausted(let reason):
                    if reason == .discoveryUnavailable { coverage.discoveryExhaustion += 1 }
                    if reason == .deadline { coverage.deadlineExhaustion += 1 }
                    terminal = decision
                }
                if case .dial = decision { continue }
                if case .abandon = decision { continue }
                break
            }
            XCTAssertLessThanOrEqual(search.inFlight.count, config.maximumConcurrent)
            XCTAssertLessThanOrEqual(search.tracked.count, config.maximumTracked)
            XCTAssertLessThanOrEqual(search.attemptsMade, config.maximumAttempts)
        }
        XCTAssertNotNil(terminal, "seed \(seed): search did not terminate within its deadline")
    }

    private struct Coverage {
        var unknown = 0
        var wrong = 0
        var expiredReady = 0
        var abandoned = 0
        var bound = 0
        var deadBrowser = 0
        var discoveryExhaustion = 0
        var deadlineExhaustion = 0
    }

    private struct ReplayRandom {
        var state: UInt64
        mutating func next(_ bound: UInt64) -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1
            return (state >> 32) % bound
        }
    }
}
