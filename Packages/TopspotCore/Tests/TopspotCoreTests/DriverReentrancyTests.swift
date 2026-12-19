import Foundation
import XCTest
import TopspotCore

// MARK: - Run to completion (R7, docs/BUILD-RISKS.md)
//
// The Mac app posts events to the driver from inside the driver's own effect callbacks: a sealed
// credit grant that fails while `sendControl` runs posts `.controlLost`, and an `openData` that
// cannot start posts `.dataFailed`. Before R7 such an event was handled at once, inside the
// effect, and the rest of the older pass then ran against the newer state. Now it is queued and
// handled after the pass, in arrival order. Logic only; no radio.

/// A fake Mac app: control link, data paths and wake timer in one object, logging every call in
/// one list, with hooks that post back into the driver from inside an effect as the app does.
private final class ReentrantApp: ControlLinkAdapter, DataPathAdapter, WakeScheduler {
    weak var driver: SessionDriver<FixedRandom>?
    var log: [String] = []
    var sent: [ControlMessage] = []
    var wakes: [TimeInterval] = []
    /// Messages the link refuses (`sendControl` returns false).
    var refuse: (ControlMessage) -> Bool = { _ in false }
    /// Runs after a message is accepted, still inside `sendControl`.
    var onSend: (ControlMessage) -> Void = { _ in }
    /// Runs inside `openData`.
    var onOpen: (TransportKind) -> Void = { _ in }

    func connectControl(to peer: PeerID) { log.append("connect") }
    func authenticate(_ peer: PeerID) { log.append("authenticate") }
    func disconnectControl() { log.append("disconnect") }
    func sendControl(_ bytes: Data) -> Bool {
        let message = try! ControlCodec.decode(bytes)
        let name = String(String(describing: message).prefix { $0 != "(" })
        guard !refuse(message) else {
            log.append("refused \(name)")
            return false
        }
        log.append("send \(name)")
        sent.append(message)
        onSend(message)
        return true
    }
    func openData(_ kind: TransportKind) {
        log.append("open \(kind.rawValue)")
        onOpen(kind)
    }
    func closeData(_ kind: TransportKind) { log.append("close \(kind.rawValue)") }
    func schedule(at time: TimeInterval, _ fire: @escaping () -> Void) { wakes.append(time) }
}

final class DriverReentrancyTests: XCTestCase {
    private var now: TimeInterval = 0

    private func makeReentrantApp() -> (ReentrantApp, SessionDriver<FixedRandom>) {
        let app = ReentrantApp()
        let driver = SessionDriver(machine: makeMachine(), random: FixedRandom(value: 0.5), control: app, data: app,
                                   scheduler: app, clock: { [unowned self] in self.now })
        app.driver = driver
        return (app, driver)
    }

    /// BLE power, Connect and the control link, up to authentication.
    private func reentrantControlUp(_ driver: SessionDriver<FixedRandom>) {
        driver.post(.bluetoothChanged(.poweredOn))
        driver.post(.userConnect(phone))
        driver.post(.controlConnected(phone))
    }

    private func reentrantBytes(_ message: ControlMessage) -> Data { try! ControlCodec.encode(message) }

    /// R7's example: the app loses control inside a send. Authentication's pass sends capabilities
    /// then settings; the loss posted from the first send is handled after the second.
    func testALossPostedFromInsideASendWaitsForTheRestOfThePass() {
        let (app, driver) = makeReentrantApp()
        var statuses: [SessionStatus] = []
        driver.onStatus = { statuses.append($0) }
        reentrantControlUp(driver)
        var controlUpAtSettings: Bool?
        app.onSend = { [unowned app] message in
            switch message {
            case .capabilities: app.driver?.post(.controlLost)  // as the app's controlProtocolFailed does
            case .settings: controlUpAtSettings = app.driver?.machine.controlUp
            default: break
            }
        }
        driver.post(.peerAuthenticated(phone))
        XCTAssertEqual(app.log, ["connect", "authenticate", "send capabilities", "send settings"])
        XCTAssertEqual(controlUpAtSettings, true, "the pass's last effect ran against the state it was computed for")
        XCTAssertFalse(driver.machine.controlUp, "then the loss was handled")
        guard case .controlRecovering = driver.status else { return XCTFail("not recovering: \(driver.status)") }
        XCTAssertEqual(Array(statuses.suffix(2)), [.controlConnected, driver.status], "each event's status, in order")
        XCTAssertEqual(app.wakes.last, driver.machine.scheduledWake)
    }

    /// An open that fails at once posts `.dataFailed` from inside `openData`. The decision's pass
    /// still schedules its setup deadline (21) before the fallback proposal's answer deadline (11),
    /// so the latest wake requested is the machine's latest; a scheduler that keeps only the latest
    /// timer (P2.2) no longer sleeps through the answer deadline.
    func testAFailurePostedFromInsideAnOpenRunsAfterTheWakeItsPassRequested() {
        let (app, driver) = makeReentrantApp()
        var trace: [TraceEvent] = []
        driver.onTrace = { trace.append($0) }
        reentrantControlUp(driver)
        driver.post(.peerAuthenticated(phone))
        driver.receiveControl(reentrantBytes(.gatewayStatus(GatewayStatus(cellularAvailable: true))))
        driver.receiveControl(reentrantBytes(.capabilities(CapabilityAdvert(dataTransports: [.bluetooth, .peerWiFi]))))
        guard case .proposeMode(let proposal)? = app.sent.last else { return XCTFail("no first proposal") }
        XCTAssertEqual(proposal.transport, .peerWiFi)
        XCTAssertEqual(app.wakes.last, 10, "its answer deadline")

        app.onOpen = { [unowned app] kind in app.driver?.post(.dataFailed(kind)) }  // as openData does when it cannot start
        now = 1
        driver.receiveControl(reentrantBytes(.modeDecision(ModeDecision(proposalID: proposal.id, accepted: true))))
        XCTAssertEqual(Array(app.wakes.suffix(2)), [21, 11])
        XCTAssertEqual(app.wakes.last, driver.machine.scheduledWake)
        XCTAssertEqual(driver.machine.pendingProposal?.transport, .bluetooth, "fell back to BLE")
        XCTAssertNil(driver.machine.candidate)
        XCTAssertEqual(Array(app.log.suffix(2)), ["open peerWiFi", "send proposeMode"])
        XCTAssertEqual(Array(trace.suffix(3)), [.decision(accepted: true), .dataLinkFailed(.peerWiFi), .proposal(.auto, .bluetooth)])
    }

    /// Several events posted from one effect, control bytes received there, and an event posted
    /// from a trace callback of a queued event: all handled, first in first out.
    func testWorkPostedWhileBusyIsHandledInArrivalOrderAndNothingIsLost() {
        let (app, driver) = makeReentrantApp()
        var trace: [TraceEvent] = []
        var echoed = false
        driver.onTrace = { [unowned app] event in
            trace.append(event)
            // Posted while the first queued event is handled: behind the two still queued.
            if event == .cellular(false), !echoed {
                echoed = true
                app.driver?.post(.received(.gatewayStatus(GatewayStatus(cellularAvailable: false))))
            }
        }
        reentrantControlUp(driver)
        app.onSend = { [unowned app] message in
            guard case .settings = message, let driver = app.driver else { return }
            driver.post(.received(.gatewayStatus(GatewayStatus(cellularAvailable: false))))
            driver.post(.bluetoothChanged(.poweredOn))
            driver.receiveControl(try! ControlCodec.encode(.gatewayStatus(GatewayStatus(cellularAvailable: true))))
        }
        driver.post(.peerAuthenticated(phone))
        XCTAssertEqual(Array(trace.suffix(4)), [.cellular(false), .bluetooth(.poweredOn), .cellular(true), .cellular(false)])
        XCTAssertEqual(driver.machine.cellularAvailable, false, "the last handled is the last posted")
        XCTAssertEqual(app.log, ["connect", "authenticate", "send capabilities", "send settings"])
    }

    /// Malformed control bytes received inside an effect end control after the pass, not inside it.
    func testMalformedBytesReceivedWhileBusyEndControlAfterThePass() {
        let (app, driver) = makeReentrantApp()
        reentrantControlUp(driver)
        app.onSend = { [unowned app] message in
            if case .capabilities = message { app.driver?.receiveControl(Data([1, 0x7b])) }
        }
        driver.post(.peerAuthenticated(phone))
        XCTAssertEqual(Array(app.log.suffix(3)), ["send capabilities", "send settings", "disconnect"])
        XCTAssertFalse(driver.machine.controlUp)
        XCTAssertEqual(app.wakes.last, driver.machine.scheduledWake, "bounded recovery is scheduled")
    }

    /// A reading taken inside an effect is queued like an event: no measurement comes back, but
    /// the reading still counts, as the baseline of the next one.
    func testAReadingTakenWhileBusyIsQueuedAndStillCounts() {
        let (app, driver) = makeReentrantApp()
        reentrantControlUp(driver)
        var inner: DemandMeasurement?
        var readInside = false
        app.onSend = { [unowned app] message in
            guard case .settings = message, let driver = app.driver else { return }
            readInside = true
            inner = driver.record(DemandReading(time: 0, bytesFromApps: 0, bytesForApps: 0))
        }
        driver.post(.peerAuthenticated(phone))
        XCTAssertTrue(readInside)
        XCTAssertNil(inner)
        now = 1
        XCTAssertNotNil(driver.record(DemandReading(time: 1, bytesFromApps: 1_000, bytesForApps: 0)),
                        "the queued reading was taken as the baseline")
    }

    /// A message the link refuses is the driver's own loss, handled at once as before R7: the rest
    /// of the pass is dropped. An event the app posted earlier in the pass is still handled, after
    /// the loss, so the gateway status it carries is no longer believed.
    func testARefusedSendIsLossAtOnceAndQueuedEventsStillFollow() {
        let (app, driver) = makeReentrantApp()
        var trace: [TraceEvent] = []
        driver.onTrace = { trace.append($0) }
        reentrantControlUp(driver)
        app.onSend = { [unowned app] message in
            if case .capabilities = message {
                app.driver?.post(.received(.gatewayStatus(GatewayStatus(cellularAvailable: true))))
            }
        }
        app.refuse = { message in
            if case .settings = message { return true }
            return false
        }
        driver.post(.peerAuthenticated(phone))
        XCTAssertEqual(Array(app.log.suffix(3)), ["send capabilities", "refused settings", "disconnect"])
        XCTAssertFalse(driver.machine.controlUp)
        XCTAssertEqual(trace.last, .cellular(true), "handled, not lost")
        XCTAssertNil(driver.machine.cellularAvailable, "heard after the loss, so not taken")
        XCTAssertEqual(app.wakes.last, driver.machine.scheduledWake)
    }
}
