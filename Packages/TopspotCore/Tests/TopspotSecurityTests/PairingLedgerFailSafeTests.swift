import Foundation
import XCTest
import TopspotSecurity

/// docs/SECURITY.md gap 4, docs/SIMPLIFY.md (AT): a saved pairing ledger that is incomplete,
/// mistyped, out of range or cut short never loads as unlocked when the record says locked.
/// "Fails safe" means `PairingLedger.failSafe`: a 2-minute lockout counted towards escalation.
/// Every time is a fixed wall-clock value; nothing reads a real clock.
final class PairingLedgerFailSafeTests: XCTestCase {
    private let t0: TimeInterval = 1_800_000_000

    private func assertFailsSafe(_ json: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let data = Data(json.utf8)
        let decoded = PairingLedger.decode(data, now: t0)
        XCTAssertEqual(decoded, PairingLedger.failSafe(now: t0), json, file: file, line: line)
        XCTAssertEqual(decoded.remainingLockout(now: t0), 120, json, file: file, line: line)
        XCTAssertEqual(decoded.lockoutCount, 1, json, file: file, line: line)

        // The same through the store, as the app loads it at launch.
        let store = InMemoryDeviceStore()
        _ = try store.identity()
        try store.savePairingLedger(data)
        XCTAssertTrue(store.pairingLedger(now: t0).isLocked(now: t0), json, file: file, line: line)
    }

    /// Five failures at `t0`: locked until `t0 + 600`.
    private func lockedLedger() -> PairingLedger {
        var window = PairingWindow()
        for _ in 0..<5 { window.recordFailure(now: t0) }
        return window.ledger
    }

    // MARK: Missing keys

    /// The synthesized decoder requires every non-optional key; the property defaults are
    /// only for `init()`.
    func testMissingRequiredKeysFailSafe() throws {
        try assertFailsSafe(#"{"format":1,"lockoutCount":0}"#)                                       // no failures
        try assertFailsSafe(#"{"format":1,"failures":[]}"#)                                          // no lockoutCount
        try assertFailsSafe(#"{"failures":[],"lockoutCount":0}"#)                                    // no format
        try assertFailsSafe(#"{"format":1,"lockoutCount":3,"lastSeen":1800000000,"lockedUntil":1800000600}"#)
        try assertFailsSafe(#"{"format":1,"failures":[],"lastSeen":1800000000,"lockedUntil":1800000600}"#)
        try assertFailsSafe(#"{}"#)
    }

    /// An unlocked ledger is saved without `lockedUntil` and `lastSeen` (nil optionals are
    /// left out), so their absence alone cannot mark a record as damaged.
    func testAnUnlockedLedgerIsSavedWithoutTheOptionalKeys() {
        let fresh = String(decoding: PairingLedger().encoded(), as: UTF8.self)
        XCTAssertEqual(fresh, #"{"failures":[],"format":1,"lockoutCount":0}"#)
        XCTAssertFalse(PairingLedger.decode(Data(fresh.utf8), now: t0).isLocked(now: t0))
        let locked = String(decoding: lockedLedger().encoded(), as: UTF8.self)
        XCTAssertTrue(locked.contains("\"lockedUntil\""))
        XCTAssertTrue(locked.contains("\"lastSeen\""))
    }

    // MARK: Wrong types and null

    func testWrongTypesAndNullsFailSafe() throws {
        try assertFailsSafe(#"{"format":1,"failures":null,"lockoutCount":0}"#)
        try assertFailsSafe(#"{"format":1,"failures":[],"lockoutCount":null}"#)
        try assertFailsSafe(#"{"format":"1","failures":[],"lockoutCount":0}"#)
        try assertFailsSafe(#"{"format":1,"failures":"[]","lockoutCount":0}"#)
        try assertFailsSafe(#"{"format":1,"failures":["5"],"lockoutCount":0,"lastSeen":10}"#)
        try assertFailsSafe(#"{"format":1,"failures":{},"lockoutCount":0}"#)
        try assertFailsSafe(#"{"format":1,"failures":[],"lockoutCount":"0"}"#)
        try assertFailsSafe(#"{"format":1,"failures":[],"lockoutCount":true}"#)
        try assertFailsSafe(#"{"format":1,"failures":[],"lockoutCount":1.5}"#)
        try assertFailsSafe(#"{"format":1,"failures":[],"lockoutCount":0,"lastSeen":"1800000000"}"#)
        try assertFailsSafe(#"{"format":1,"failures":[],"lockoutCount":0,"lastSeen":true}"#)
        try assertFailsSafe(#"{"format":1,"failures":[],"lockoutCount":0,"lastSeen":"NaN"}"#)
        try assertFailsSafe(#"{"format":1,"failures":[],"lockoutCount":1,"lastSeen":1800000000,"lockedUntil":"later"}"#)
        try assertFailsSafe(#"[]"#)
        try assertFailsSafe(#"null"#)
        try assertFailsSafe(#"1"#)
        try assertFailsSafe(#""ledger""#)
    }

    // MARK: Out-of-range values

    func testOutOfRangeLockoutCountsFailSafe() throws {
        try assertFailsSafe(#"{"format":1,"failures":[],"lockoutCount":-9223372036854775808}"#)
        try assertFailsSafe(#"{"format":1,"failures":[],"lockoutCount":9223372036854775807}"#)
        try assertFailsSafe(#"{"format":1,"failures":[],"lockoutCount":18446744073709551616}"#)
        try assertFailsSafe(#"{"format":1,"failures":[],"lockoutCount":1e30}"#)
    }

    /// The largest stored count is kept and escalates to the ceiling without overflowing.
    func testTheLargestStoredLockoutCountStaysAtTheCeiling() {
        let data = Data(#"{"format":1,"failures":[],"lockoutCount":64,"lastSeen":1800000000}"#.utf8)
        var ledger = PairingLedger.decode(data, now: t0)
        XCTAssertEqual(ledger.lockoutCount, 64)
        for _ in 0..<5 { ledger.recordFailure(now: t0 + 1) }
        XCTAssertEqual(ledger.lockoutCount, 64)
        XCTAssertEqual(ledger.remainingLockout(now: t0 + 1), 86_400)
    }

    /// Times too large or too small for a `Double` to keep a lockout's seconds: before this
    /// pass `lastSeen` 1e300 with `lockedUntil` 2e300 loaded as unlocked (shortening the
    /// lockout to `lastSeen + 86400` rounded back to `lastSeen`).
    func testImplausibleTimesFailSafe() throws {
        try assertFailsSafe(#"{"format":1,"failures":[],"lockoutCount":1,"lastSeen":1e300,"lockedUntil":2e300}"#)
        try assertFailsSafe(#"{"format":1,"failures":[],"lockoutCount":1,"lastSeen":1e19,"lockedUntil":1.0000000000000006e19}"#)
        try assertFailsSafe(#"{"format":1,"failures":[],"lockoutCount":1,"lastSeen":1800000000,"lockedUntil":1e13}"#)
        try assertFailsSafe(#"{"format":1,"failures":[],"lockoutCount":0,"lastSeen":-1e13}"#)
        try assertFailsSafe(#"{"format":1,"failures":[-1e300],"lockoutCount":0,"lastSeen":1800000000}"#)
        try assertFailsSafe(#"{"format":1,"failures":[],"lockoutCount":0,"lastSeen":1e400}"#)
    }

    // MARK: Future and past times

    /// A record written while the clock read later (it was moved back since) keeps the
    /// lockout it had then, however far ahead it was written.
    func testARecordFromTheFutureKeepsItsRemainingLockout() {
        let ahead = t0 + 1_000_000_000
        let json = #"{"format":1,"failures":[],"lockoutCount":1,"lastSeen":\#(Int(ahead)),"lockedUntil":\#(Int(ahead) + 450)}"#
        let ledger = PairingLedger.decode(Data(json.utf8), now: t0)
        XCTAssertEqual(ledger.remainingLockout(now: t0), 450)
        XCTAssertEqual(ledger.lastSeen, t0)
        XCTAssertTrue(ledger.isLocked(now: t0 + 449))
        XCTAssertFalse(ledger.isLocked(now: t0 + 450))
    }

    /// Failures recorded ahead of the clock move back with it and still count.
    func testFutureFailuresStillCount() {
        let ahead = t0 + 5_000
        let json = #"{"format":1,"failures":[\#(Int(ahead) - 10),\#(Int(ahead) - 10),\#(Int(ahead) - 10),\#(Int(ahead) - 10)],"lockoutCount":0,"lastSeen":\#(Int(ahead))}"#
        var ledger = PairingLedger.decode(Data(json.utf8), now: t0)
        XCTAssertEqual(ledger.failures, [t0 - 10, t0 - 10, t0 - 10, t0 - 10])
        XCTAssertFalse(ledger.isLocked(now: t0))
        ledger.recordFailure(now: t0 + 1)
        XCTAssertTrue(ledger.isLocked(now: t0 + 1))
    }

    /// A lockout that, read as stored, still runs at `now` is shortened to the maximum from
    /// `now`, never ended. Before this pass it was shortened from the stored `lastSeen`, so a
    /// record with an impossibly old `lastSeen` loaded as unlocked.
    func testAnOverlongLockoutStillRunningIsNeverEnded() {
        let json = #"{"format":1,"failures":[],"lockoutCount":1,"lastSeen":\#(Int(t0) - 100_000),"lockedUntil":\#(Int(t0) + 600)}"#
        let ledger = PairingLedger.decode(Data(json.utf8), now: t0)
        XCTAssertEqual(ledger.remainingLockout(now: t0), 600)

        let far = #"{"format":1,"failures":[],"lockoutCount":1,"lastSeen":1000,"lockedUntil":\#(Int(t0) + 1_000_000)}"#
        XCTAssertEqual(PairingLedger.decode(Data(far.utf8), now: t0).remainingLockout(now: t0), 86_400)
    }

    /// A lockout that ended before the clock now reads, within the maximum, stays ended:
    /// time has passed, and escalation is kept.
    func testAPastLockoutStaysEndedAndKeepsItsEscalation() {
        let json = #"{"format":1,"failures":[],"lockoutCount":2,"lastSeen":\#(Int(t0) - 2_000),"lockedUntil":\#(Int(t0) - 800)}"#
        let ledger = PairingLedger.decode(Data(json.utf8), now: t0)
        XCTAssertFalse(ledger.isLocked(now: t0))
        XCTAssertEqual(ledger.lockoutCount, 2)
    }

    // MARK: Cut short

    /// Every truncation of a locked record, from empty to one byte short, still loads locked.
    func testEveryTruncationOfALockedRecordFailsSafe() {
        let data = lockedLedger().encoded()
        XCTAssertEqual(PairingLedger.decode(data, now: t0 + 1).remainingLockout(now: t0 + 1), 599)
        for length in 0..<data.count {
            let ledger = PairingLedger.decode(Data(data.prefix(length)), now: t0 + 1)
            XCTAssertEqual(ledger.remainingLockout(now: t0 + 1), 120, "first \(length) bytes")
        }
    }
}
