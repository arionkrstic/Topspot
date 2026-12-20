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
}
