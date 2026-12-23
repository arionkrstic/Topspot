import Foundation
import TopspotCore

// These boundaries do not model the trust protocol. The screen consumes the existing
// exchange's outcome; this replay exercises the production controller and tap handler.
struct Window {
    var openUntil: TimeInterval?, locked = false
    mutating func open(now: TimeInterval) -> Bool {
        guard !locked else { return false }
        openUntil = now + 120; return true
    }
    func isOpen(now: TimeInterval) -> Bool { openUntil.map { now < $0 } == true }
    mutating func close() { openUntil = nil }
    func recordFailure(now: TimeInterval) {}
}
struct PairingConfirmation {
    enum State { case awaitingUser, awaitingPeer, failed }
    enum Action { case answer }
    var state = State.awaitingUser
    mutating func userAnswered(codesMatch: Bool, now: TimeInterval) -> [Action] {
        guard state == .awaitingUser else { return [] }
        state = codesMatch ? .awaitingPeer : .failed
        return [.answer]
    }
}
struct Consent { func openNewWindow() {}; func finishAttempt() {} }
struct Driver { enum Event { case pairingInProgress(Bool) }; func post(_ event: Event) {} }
final class Radio { var stopped = 0; func stopAdvertising() { stopped += 1 } }
enum DispatchQueue {
    final class Queue {
        var pending: (() -> Void)?
        func asyncAfter(deadline: DispatchTime, execute: @escaping () -> Void) { pending = execute }
    }
    static let main = Queue()
}
final class Controller {
    var identity: Bool? = true, running = false, wallClock = 1_700_000_000.0, now = 0.0
    var window = Window(), pairingConsent = Consent(), driver = Driver(), bluetooth = BluetoothAvailability.poweredOn
    var pairing: (responder: Bool, confirmation: PairingConfirmation?)?
    var pairingPhase = GatewayPairingPhase.idle, pairingMessage: String?
    var cellularAvailable = true, awaitingTrafficAfterReturn = false
    var pairedClients: [PeerID] = []
    var relayPresentationStatus: GatewaySessionStatus { running ? .waitingForClient : .stopped }
    let peripheral = Radio()
    var stored = true, answers = 0
    @discardableResult func saveLedger() -> Bool { stored }
    func advertiseWithIdentity() {}
    func refreshPairingLock() {}
    func perform(_ actions: [PairingConfirmation.Action]) { answers += actions.count }
    func assignIfChanged<T: Equatable>(_ path: ReferenceWritableKeyPath<Controller,T>, _ value: T) {
        if self[keyPath: path] != value { self[keyPath: path] = value }
    }
    func showCode(_ code: String) { pairing = (true, PairingConfirmation()); pairingPhase = .compare(code) }
    func finish(_ message: String) { endPairing(message, failed: false) }
    // SHIPPING CONTROLLER
}
struct Screen {
    let gateway: Controller
    func tap(_ displayed: String) { answerDisplayedCode(displayed, matches: true) }
    func hint(at date: Date) -> String? { nextStep(at: date) }
    // SHIPPING VIEW ACTION
}

let phone = Controller(), screen = Screen(gateway: phone)
func date() -> Date { Date(timeIntervalSince1970: phone.wallClock) }
func presented() -> GatewayPairingPhase.Prompt {
    phone.pairingPhase.prompt(bluetooth: phone.bluetooth, at: date())
}
for running in [false, true] {
    for alreadyPaired in [false, true] {
        phone.running = running
        phone.pairedClients = alreadyPaired ? [PeerID("fixture")] : []
        phone.openPairingWindow()
        guard case .progress = presented() else { fatalError("An open invitation must guide the Mac.") }
        precondition(screen.hint(at: date()) == nil, "An open invitation supplies its own next action.")
        phone.wallClock += 120
        let regularAdvice = alreadyPaired ? (running ? "choose Connect" : "Start Relay") : "Pair a Mac"
        precondition(screen.hint(at: date())?.contains(regularAdvice) == true,
                     "Restore regular relay guidance at the deadline, even before any controller update.")
        phone.wallClock += 1
        DispatchQueue.main.pending?()
        precondition(presented() == .invite(expired: true), "An unused, expired invitation must offer recovery.")
    }
}
phone.openPairingWindow()
phone.pairingPhase = .exchanging
precondition(screen.hint(at: date()) == nil)
phone.showCode("001234")
precondition(screen.hint(at: date()) == nil)
screen.tap("123456")
precondition(phone.answers == 0)
phone.bluetooth = .unauthorized
precondition(screen.hint(at: date())?.contains("Settings") == true, "Preserve Bluetooth denial guidance.")
screen.tap("001234")
precondition(phone.answers == 0)
phone.bluetooth = .poweredOn
screen.tap("001234")
precondition(presented() == .digits("001234", alreadyConfirmed: true) && phone.answers == 1)
precondition(screen.hint(at: date()) == nil)
screen.tap("001234")
precondition(phone.answers == 1)
phone.finish("Paired.")
precondition(presented() == .invite(expired: false) && phone.pairingMessage == "Paired.")
phone.window.locked = true
phone.openPairingWindow()
precondition(phone.pairingPhase == .idle)
phone.window.locked = false
phone.stored = false
phone.openPairingWindow()
precondition(phone.pairingPhase == .idle && phone.pairingMessage?.contains("could not save") == true)
print("Pairing adapter replay passed: invite progression and expiry guidance, Bluetooth denial, guarded answers, peer wait, completion, lockout and storage refusal.")
