import Foundation
import XCTest
import TopspotCore

// MARK: - Control connection deadline (D1.6)
//
// docs/RADIO.md left one wait unbounded: a control connection attempt (`.connectControl` until
// `.controlConnected`) stayed open until a gateway was found, so a Mac whose iPhone had gone
// scanned until the user disconnected. Now the attempt ends at `ControlDeadlines.connect`: the
// adapter is told to stop (`.disconnectControl`, which also ends a scan), the miss counts against
// the bounded recovery budget, and once that is spent the session is offline with `.controlLost`.
// Logic only; no radio.

private func wakeTimes(_ effects: [SessionEffect]) -> [TimeInterval] {
    effects.compactMap { effect in
        if case .wake(let at) = effect { return at }
        return nil
    }
}

final class ConnectDeadlineTests: XCTestCase {

    func testDefaultIsThirtySecondsAndBounded() {
        XCTAssertEqual(ControlDeadlines().connectSeconds, 30)
        XCTAssertEqual(SessionConfiguration().controlDeadlines.connectSeconds, 30)
        XCTAssertEqual(ControlDeadlines(connect: .infinity).connectSeconds, ControlDeadlines.maximum)
        XCTAssertEqual(ControlDeadlines(connect: .nan).connectSeconds, ControlDeadlines.maximum)
        XCTAssertEqual(ControlDeadlines(connect: 10_000).connectSeconds, ControlDeadlines.maximum)
        XCTAssertEqual(ControlDeadlines(connect: -1).connectSeconds, ControlDeadlines.minimum)
        // The rediscovery variant's direct reconnection ends before the attempt does, so it still scans.
        XCTAssertGreaterThan(ControlDeadlines().connectSeconds, RecoverySettings.knownGatewayFallback)

        var configuration = SessionConfiguration()
        configuration.controlDeadlines.connect = 5
        var machine = makeMachine(configuration: configuration)
        _ = machine.handle(.bluetoothChanged(.poweredOn), now: 1)
        XCTAssertEqual(machine.handle(.userConnect(phone), now: 1), [.connectControl(phone), .wake(at: 6)])
    }

    /// The defect: no gateway is ever found. At the deadline the Mac stops the attempt and
    /// recovers within its bounded budget; an attempt that connects in time ends its deadline.
    func testAnAttemptThatNeverConnectsIsStoppedAtItsDeadline() {
        var machine = makeMachine()
        _ = machine.handle(.bluetoothChanged(.poweredOn), now: 0)
        XCTAssertEqual(machine.handle(.userConnect(phone), now: 0), [.connectControl(phone), .wake(at: 30)])
        XCTAssertEqual(machine.connectDeadline, 30)
        XCTAssertEqual(machine.scheduledWake, machine.nextDeadline)
        XCTAssertEqual(machine.handle(.tick, now: 29.9), [])
        XCTAssertEqual(machine.status, .connectingControl)

        XCTAssertEqual(machine.handle(.tick, now: 30), [.disconnectControl, .wake(at: 31)], "stopped, recovery at once")
        XCTAssertFalse(machine.controlConnecting)
        XCTAssertNil(machine.connectDeadline)
        XCTAssertEqual(machine.connectTimeouts, 1)
        XCTAssertEqual(machine.lastControlTimeout, .connect)
        XCTAssertEqual(machine.authenticationTimeouts, 0)
        XCTAssertEqual(machine.status, .connectingControl, "still looking: a recovery attempt is pending")

        XCTAssertEqual(machine.handle(.tick, now: 31), [.connectControl(phone), .wake(at: 61)])
        XCTAssertEqual(machine.handle(.controlConnected(phone), now: 40), [.authenticate(phone), .wake(at: 50)])
        XCTAssertNil(machine.connectDeadline)
        _ = machine.handle(.peerAuthenticated(phone), now: 41)
        XCTAssertEqual(machine.handle(.tick, now: 61), [], "the met deadline's wake finds nothing")
        XCTAssertEqual(machine.connectTimeouts, 1)
        XCTAssertEqual(machine.status, .controlConnected)
    }

    /// Each missed deadline is one recovery attempt (D19): a Mac whose iPhone is gone stops
    /// scanning on its own and says so.
    func testConnectionTimeoutsCountAgainstTheRecoveryBudget() {
        var configuration = SessionConfiguration()
        configuration.controlRecoveryAttempts = 3
        var machine = makeMachine(configuration: configuration)
        _ = machine.handle(.bluetoothChanged(.poweredOn), now: 0)
        var effects = machine.handle(.userConnect(phone), now: 0)
        var now: TimeInterval = 0
        var connects: [TimeInterval] = []
        var stops: [TimeInterval] = []
        for _ in 0..<20 {
            if effects.contains(.connectControl(phone)) { connects.append(now) }
            if effects.contains(.disconnectControl) { stops.append(now) }
            guard let wake = wakeTimes(effects).min() else { break }
            now = wake
            effects = machine.handle(.tick, now: now)
        }
        XCTAssertEqual(connects, [0, 31, 62.5, 95.5], "the first attempt and three recovery attempts")
        XCTAssertEqual(stops, [30, 61, 92.5, 125.5], "each stopped at its deadline")
        XCTAssertEqual(machine.connectTimeouts, 4)
        XCTAssertEqual(machine.status, .offline(.controlLost))
        XCTAssertFalse(machine.controlConnecting)
        XCTAssertNil(machine.nextDeadline, "given up: no wake and no scan")
        XCTAssertEqual(machine.handle(.tick, now: now + 1_000), [])
    }

    /// Live data keeps the grace window from the first loss (D19), and the attempt's deadline and
    /// the window's end share one wake at a time (P2.2).
    func testGraceRunsFromTheFirstLossThroughConnectionTimeouts() {
        var machine = makeMachine()
        machine.establishControl()
        machine.acceptPendingAndReady()
        XCTAssertEqual(machine.handle(.controlLost, now: 10), [.wake(at: 11)])
        // The attempt's deadline at 41 is later than the grace window's end at 40.
        XCTAssertEqual(machine.handle(.tick, now: 11), [.connectControl(phone), .wake(at: 40)])
        XCTAssertEqual(machine.handle(.tick, now: 40), [.closeData(.peerWiFi), .wake(at: 41)], "grace from the first loss")
        XCTAssertEqual(machine.handle(.tick, now: 41), [.disconnectControl, .wake(at: 42.5)])
        XCTAssertEqual(machine.connectTimeouts, 1)
        XCTAssertEqual(machine.status, .controlRecovering(dataStillFlowing: nil, attempt: 2))
        XCTAssertFalse(machine.status.hasInternet)
    }

    func testLossBluetoothOffAndDisconnectEndTheAttemptAndItsDeadline() {
        func connecting() -> Machine {
            var machine = makeMachine()
            _ = machine.handle(.bluetoothChanged(.poweredOn), now: 0)
            _ = machine.handle(.userConnect(phone), now: 0)
            return machine
        }
        var failed = connecting()
        XCTAssertEqual(failed.handle(.controlLost, now: 5), [.wake(at: 6)], "the adapter's own failure: recovery")
        XCTAssertNil(failed.connectDeadline)

        var off = connecting()
        XCTAssertEqual(off.handle(.bluetoothChanged(.poweredOff), now: 5), [.wake(at: 6)])
        XCTAssertNil(off.connectDeadline)
        XCTAssertFalse(off.handle(.tick, now: 30).contains(.disconnectControl))
        XCTAssertEqual(off.connectTimeouts, 0)

        var stopped = connecting()
        XCTAssertEqual(stopped.handle(.userDisconnect, now: 5), [.disconnectControl])
        XCTAssertNil(stopped.connectDeadline)
        XCTAssertEqual(stopped.handle(.tick, now: 30), [])
        XCTAssertEqual(stopped.connectTimeouts, 0)
    }

    /// The Mac menu offers Connect for a problem status. For a session that gave up (budget spent,
    /// or the gateway stopped) it starts over with a fresh budget; for a running one it does nothing.
    func testConnectStartsOverASessionThatGaveUp() {
        var configuration = SessionConfiguration()
        configuration.controlRecoveryAttempts = 1
        var machine = makeMachine(configuration: configuration)
        _ = machine.handle(.bluetoothChanged(.poweredOn), now: 0)
        _ = machine.handle(.userConnect(phone), now: 0)
        XCTAssertEqual(machine.handle(.userConnect(phone), now: 1), [], "already looking: nothing changes")
        _ = machine.handle(.tick, now: 30)
        _ = machine.handle(.tick, now: 31)
        XCTAssertEqual(machine.handle(.tick, now: 61), [.disconnectControl])
        XCTAssertEqual(machine.status, .offline(.controlLost))
        XCTAssertTrue(machine.isStarted)

        XCTAssertEqual(machine.handle(.userConnect(phone), now: 70), [.connectControl(phone), .wake(at: 100)])
        XCTAssertEqual(machine.status, .connectingControl)
        XCTAssertEqual(machine.handle(.tick, now: 100), [.disconnectControl, .wake(at: 101)], "a fresh budget")

        var stopped = makeMachine()
        stopped.establishControl()
        _ = stopped.handle(.received(.goodbye), now: 5)
        XCTAssertEqual(stopped.status, .offline(.gatewayStopped))
        XCTAssertEqual(stopped.handle(.userConnect(phone), now: 6), [.connectControl(phone), .wake(at: 36)])
    }
}
