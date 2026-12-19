import Foundation
import XCTest
import TopspotSecurity

/// docs/SECURITY.md gap 4: pairing failures and lockouts persist across restarts and windows.
/// Every time is a fixed wall-clock value; nothing reads a real clock.
final class PairingLedgerTests: XCTestCase {
    private let t0: TimeInterval = 1_800_000_000

    private func fail(_ window: inout PairingWindow, times: Int, at now: TimeInterval) {
        for _ in 0..<times { window.recordFailure(now: now) }
    }

    /// A store as the app holds it after first launch: identity created, empty ledger saved.
    private func freshStore() throws -> InMemoryDeviceStore {
        let store = InMemoryDeviceStore()
        _ = try store.identity()
        return store
    }

    private func ledgerJSON(_ json: String) -> Data { Data(json.utf8) }

    // MARK: Persistence

    func testFailuresAndLockoutSurviveRestarts() throws {
        let store = try freshStore()
        var window = PairingWindow(ledger: store.pairingLedger(now: t0))
        XCTAssertTrue(window.open(now: t0))
        fail(&window, times: 4, at: t0 + 1)
        try store.save(window.ledger)

        // The app restarts: a new window from the stored ledger still holds four failures.
        window = PairingWindow(ledger: store.pairingLedger(now: t0 + 2))
        XCTAssertFalse(window.isLocked(now: t0 + 2))
        fail(&window, times: 1, at: t0 + 3)
        XCTAssertTrue(window.isLocked(now: t0 + 3))
        try store.save(window.ledger)

        // Another restart does not unlock it.
        window = PairingWindow(ledger: store.pairingLedger(now: t0 + 10))
        XCTAssertTrue(window.isLocked(now: t0 + 10))
        XCTAssertFalse(window.open(now: t0 + 10))
        XCTAssertEqual(window.remainingLockout(now: t0 + 10), 593)
        XCTAssertTrue(window.open(now: t0 + 603))
    }

    func testFailuresCountAcrossWindows() {
        var window = PairingWindow()
        for i in 0..<5 {
            let now = t0 + Double(i) * 10
            XCTAssertTrue(window.open(now: now))
            XCTAssertTrue(window.beginAttempt(now: now))
            window.recordFailure(now: now)
            window.close()
        }
        XCTAssertTrue(window.isLocked(now: t0 + 41))
        XCTAssertFalse(window.open(now: t0 + 41))
    }

    func testEncodeDecodeRoundTrip() {
        var window = PairingWindow()
        fail(&window, times: 3, at: t0)
        let decoded = PairingLedger.decode(window.ledger.encoded(), now: t0)
        XCTAssertEqual(decoded, window.ledger)
        XCTAssertEqual(decoded.failures, [t0, t0, t0])
    }

    // MARK: Failing safe

    func testMissingLedgerStartsAShortLockout() throws {
        let store = InMemoryDeviceStore()
        try store.saveIdentity(DeviceIdentity())   // identity exists, ledger lost
        let ledger = store.pairingLedger(now: t0)
        XCTAssertTrue(ledger.isLocked(now: t0))
        XCTAssertEqual(ledger.remainingLockout(now: t0), 120)
        XCTAssertFalse(ledger.isLocked(now: t0 + 120))
        var window = PairingWindow(ledger: ledger)
        XCTAssertFalse(window.open(now: t0 + 1))
    }

    func testCorruptLedgersStartAShortLockout() throws {
        let corrupt: [Data] = [
            Data("not json".utf8),
            Data(),
            ledgerJSON(#"{"format":2,"failures":[],"lockoutCount":0}"#),
            ledgerJSON(#"{"format":1,"failures":[],"lockoutCount":-1}"#),
            ledgerJSON(#"{"format":1,"failures":[],"lockoutCount":65}"#),
            ledgerJSON(#"{"format":1,"failures":[5],"lockoutCount":0}"#),                  // failure but no time seen
            ledgerJSON(#"{"format":1,"failures":[50],"lockoutCount":0,"lastSeen":10}"#),   // failure after last time seen
            ledgerJSON(#"{"format":1,"failures":[],"lockoutCount":0,"lockedUntil":10}"#),  // lockout but no time seen
            Data(repeating: 0x20, count: 5000) + ledgerJSON(#"{"format":1,"failures":[],"lockoutCount":0}"#),
        ]
        for data in corrupt {
            let store = try freshStore()
            try store.savePairingLedger(data)
            let ledger = store.pairingLedger(now: t0)
            XCTAssertTrue(ledger.isLocked(now: t0), String(decoding: data.prefix(80), as: UTF8.self))
            XCTAssertEqual(ledger.remainingLockout(now: t0), 120)
            XCTAssertEqual(ledger.lockoutCount, 1, "a fail-safe lockout counts towards escalation")
        }
    }

    func testCreatingAnIdentityNeverResetsAnExistingLedger() throws {
        let store = InMemoryDeviceStore()
        var window = PairingWindow()
        fail(&window, times: 5, at: t0)
        try store.save(window.ledger)
        _ = try store.identity()   // no identity yet, so one is created
        XCTAssertTrue(store.pairingLedger(now: t0 + 1).isLocked(now: t0 + 1))
    }

    // MARK: Clock going back

    func testClockGoingBackKeepsTheRemainingLockout() throws {
        var window = PairingWindow()
        fail(&window, times: 5, at: t0)                 // locked until t0 + 600
        XCTAssertFalse(window.open(now: t0 + 100))      // seen at t0 + 100: 500 s left
        let back = t0 - 86_400
        XCTAssertTrue(window.isLocked(now: back))
        XCTAssertEqual(window.remainingLockout(now: back), 500, "no time is credited for the jump")
        XCTAssertFalse(window.open(now: back))          // re-anchors to the new clock
        XCTAssertTrue(window.isLocked(now: back + 499))
        XCTAssertFalse(window.isLocked(now: back + 500))
        XCTAssertTrue(window.open(now: back + 500))
    }

    func testClockGoingBackAcrossARestartKeepsTheRemainingLockout() throws {
        let store = try freshStore()
        var window = PairingWindow(ledger: store.pairingLedger(now: t0))
        fail(&window, times: 5, at: t0)
        try store.save(window.ledger)
        let back = t0 - 1_000_000
        let reloaded = store.pairingLedger(now: back)
        XCTAssertEqual(reloaded.remainingLockout(now: back), 600)
        XCTAssertFalse(reloaded.isLocked(now: back + 600))
    }

    func testClockGoingBackDoesNotExtendAnOpenWindow() {
        var window = PairingWindow()
        XCTAssertTrue(window.open(now: t0))             // open until t0 + 120
        XCTAssertTrue(window.beginAttempt(now: t0 + 100))
        let back = t0 - 500
        XCTAssertTrue(window.isOpen(now: back))
        XCTAssertTrue(window.beginAttempt(now: back))   // 20 s were left; the window moves back too
        XCTAssertTrue(window.isOpen(now: back + 19))
        XCTAssertFalse(window.isOpen(now: back + 20))
    }

    func testFailuresBeforeAClockJumpStillCount() {
        var window = PairingWindow()
        fail(&window, times: 4, at: t0)
        fail(&window, times: 1, at: t0 - 3_600)
        XCTAssertTrue(window.isLocked(now: t0 - 3_600))
    }

    // MARK: Escalation

    func testRepeatedLockoutsDoubleUpTo24Hours() {
        var window = PairingWindow()
        var now = t0
        let expected: [TimeInterval] = [600, 1_200, 2_400, 4_800, 9_600, 19_200, 38_400, 76_800, 86_400, 86_400]
        for duration in expected {
            fail(&window, times: 5, at: now)
            XCTAssertEqual(window.remainingLockout(now: now), duration)
            now += duration
            XCTAssertFalse(window.isLocked(now: now))
        }
        XCTAssertEqual(window.ledger.lockoutCount, 10)
    }

    func testEscalationStepsDownAfterQuietDays() {
        var window = PairingWindow()
        var now = t0
        for duration: TimeInterval in [600, 1_200, 2_400] {
            fail(&window, times: 5, at: now)
            now += duration
        }
        XCTAssertEqual(window.ledger.lockoutCount, 3)
        now += 2 * 86_400 + 1                          // two full quiet days: count 3 -> 1
        fail(&window, times: 5, at: now)
        XCTAssertEqual(window.ledger.lockoutCount, 2)
        XCTAssertEqual(window.remainingLockout(now: now), 1_200)
    }

    func testCompletedPairingResetsEscalation() {
        var window = PairingWindow()
        fail(&window, times: 5, at: t0)
        fail(&window, times: 5, at: t0 + 600)
        XCTAssertEqual(window.ledger.lockoutCount, 2)
        XCTAssertTrue(window.open(now: t0 + 1_800))
        window.recordSuccess()
        XCTAssertEqual(window.ledger.lockoutCount, 0)
        fail(&window, times: 5, at: t0 + 2_000)
        XCTAssertEqual(window.remainingLockout(now: t0 + 2_000), 600)
    }

    // MARK: Bounds

    func testStoredFailuresAreCapped() {
        var policy = PairingLedger.Policy()
        policy.failureLimit = 1_000
        policy.failureSpan = 1_000_000
        var window = PairingWindow(policy: policy)
        for i in 0..<100 { window.recordFailure(now: t0 + Double(i)) }
        XCTAssertEqual(window.ledger.failures.count, PairingLedger.maximumStoredFailures)
        XCTAssertEqual(window.ledger.failures.last, t0 + 99)
        XCTAssertEqual(window.ledger.failures.first, t0 + 68)
    }

    func testDecodingKeepsOnlyTheNewestFailures() {
        let failures = (0..<100).map(String.init).joined(separator: ",")
        let data = ledgerJSON(#"{"format":1,"failures":["# + failures + #"],"lockoutCount":0,"lastSeen":100}"#)
        let ledger = PairingLedger.decode(data, now: 100)
        XCTAssertEqual(ledger.failures.count, PairingLedger.maximumStoredFailures)
        XCTAssertEqual(ledger.failures.first, 68)
        XCTAssertFalse(ledger.isLocked(now: 100))
    }

    func testAStoredLockoutLongerThanTheMaximumIsShortened() {
        let data = ledgerJSON(#"{"format":1,"failures":[],"lockoutCount":3,"lastSeen":1000,"lockedUntil":400000000}"#)
        let ledger = PairingLedger.decode(data, now: 1_000)
        XCTAssertEqual(ledger.remainingLockout(now: 1_000), 86_400)
    }
}
