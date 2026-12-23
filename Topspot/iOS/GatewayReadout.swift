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
                         cellular: Bool, hasPairedMac: Bool, awaitingTraffic: Bool) -> String {
        switch bluetooth {
        case .unauthorized: return "Allow Topspot to use Bluetooth in Settings."
        case .poweredOff: return "Turn on Bluetooth to reach your Mac."
        case .unsupported: return "Bluetooth isn’t available on this iPhone."
        case .unknown where status != .stopped: return "Checking Bluetooth availability…"
        case .unknown, .poweredOn: break
        }
        if status != .stopped && !cellular { return "Check cellular data on this iPhone before trying again." }
        switch status {
        case .stopped:
            return hasPairedMac ? "Choose Start Relay, then Connect on your Mac." : "Use the Macs section to pair your first Mac."
        case .waitingForClient:
            return hasPairedMac ? "Open Topspot on your paired Mac and choose Connect." : "Use the Macs section to pair your first Mac."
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
