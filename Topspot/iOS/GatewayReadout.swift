import Foundation
import TopspotCore

/// One interpretation shared by the iPhone's status row and its Live Activity.
/// A bound transport can outlive cellular availability; it is not Internet access.
struct GatewayReadout {
    let title: String
    let health: GatewaySummary.Health

    init(_ status: GatewaySessionStatus, cellularAvailable: Bool) {
        switch status {
        case .stopped:
            title = "Stopped"; health = .offline
        case .waitingForClient:
            title = "Waiting for your Mac"; health = .waiting
        case .authenticating:
            title = "Verifying a Mac"; health = .waiting
        case .clientConnected:
            title = "Bluetooth connected, no data link"; health = .waiting
        case .serving(_, let transport):
            title = cellularAvailable ? "Relay ready · " + StatusPresentation.name(transport) : "Offline: no cellular data"
            health = cellularAvailable ? .serving : .offline
        case .controlRecovering:
            title = cellularAvailable ? "Reconnecting Bluetooth" : "Offline: no cellular data"
            health = cellularAvailable ? .reconnecting : .offline
        }
    }

    /// The phone can guide the next action but cannot certify the Mac's Internet route.
    static func nextStep(for status: GatewaySessionStatus, bluetooth: BluetoothAvailability,
                         cellular: Bool, hasPairedMac: Bool, awaitingTraffic: Bool,
                         pairing: GatewayPairingPhase, at date: Date) -> String? {
        switch bluetooth {
        case .unauthorized: return "Allow Topspot to use Bluetooth in Settings."
        case .poweredOff: return "Turn on Bluetooth to reach your Mac."
        case .unsupported: return "Bluetooth isn’t available on this iPhone."
        case .unknown: return "Checking Bluetooth availability…"
        case .poweredOn: break
        }
        // An active, usable pairing flow provides its own next step on this screen.
        switch pairing.prompt(bluetooth: bluetooth, at: date) {
        case .progress, .digits: return nil
        case .invite, .unavailable: break
        }
        // Pairing is local. On first use, missing cellular data is not a reason to postpone it.
        if !hasPairedMac && (status == .stopped || status == .waitingForClient) {
            return "Choose Pair a Mac on this iPhone."
        }
        if status != .stopped && !cellular { return "Check cellular data on this iPhone before trying again." }
        switch status {
        case .stopped:
            return "Choose Start Relay, then Connect on your Mac."
        case .waitingForClient:
            return "Open Topspot on your paired Mac and choose Connect."
        case .authenticating:
            return "Keep Topspot open while your Mac is verified."
        case .clientConnected:
            return "The Mac is paired. If the data link doesn’t open, check the transport on your Mac."
        case .controlRecovering:
            return "Keep both devices nearby. If Bluetooth doesn’t return, reconnect on your Mac."
        case .serving:
            return awaitingTraffic ? "No traffic seen since returning. If sharing has stalled, reconnect on your Mac."
                                   : "Check Internet access on your Mac; this iPhone only verifies the relay."
        }
    }
}

/// A read-only projection of the phone's pairing exchange. The display never
/// opens a window or answers a code as a side effect of a refresh.
enum GatewayPairingPhase: Equatable {
    case idle, discoverable(until: Date), exchanging, compare(String), waitingForMac(code: String)

    enum Prompt: Equatable {
        case invite(expired: Bool)
        case unavailable(String, offerSettings: Bool)
        case progress(String)
        case digits(String, alreadyConfirmed: Bool)
    }

    func prompt(bluetooth: BluetoothAvailability, at date: Date) -> Prompt {
        switch bluetooth {
        case .unauthorized: return .unavailable("Allow Bluetooth for Topspot to pair or reconnect.", offerSettings: true)
        case .poweredOff: return .unavailable("Turn on Bluetooth on this iPhone.", offerSettings: false)
        case .unsupported: return .unavailable("Bluetooth pairing isn’t available on this iPhone.", offerSettings: false)
        case .unknown: return .unavailable("Checking Bluetooth availability…", offerSettings: false)
        case .poweredOn: break
        }
        switch self {
        case .idle: return .invite(expired: false)
        case .discoverable(let until):
            guard date < until else { return .invite(expired: true) }
            return .progress("Open Topspot on your Mac. If no iPhone is paired, choose “Pair an iPhone…”. " +
                             "Otherwise, open Advanced and choose “Pair another iPhone…”.")
        case .exchanging:
            return .progress("Keep Topspot open on both devices. A code will appear on each screen.")
        case .compare(let code): return .digits(code, alreadyConfirmed: false)
        case .waitingForMac(let code): return .digits(code, alreadyConfirmed: true)
        }
    }
}
