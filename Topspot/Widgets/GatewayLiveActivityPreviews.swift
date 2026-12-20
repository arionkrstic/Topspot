#if DEBUG
import ActivityKit
import SwiftUI
import WidgetKit

/// The actual WidgetKit configuration rather than a phone- or Island-shaped in-app mock.
/// Measurements and times here are synthetic preview inputs. No control is registered.
private enum GatewaySamples {
    static let attributes = GatewayActivityAttributes(startedAt: Date().addingTimeInterval(-90),
                                                     session: UUID(uuidString: "12345678-1111-2222-3333-123456789abc"))
    static func state(_ path: String, _ health: String = "Serving", _ count: Int = 1,
                      _ rate: Int64? = 8200) -> GatewayActivityAttributes.ContentState {
        .init(clients: count, transport: path, health: health, throughput: "Light", sessionBytes: 902_001,
              rateBytesPerSecond: rate, refreshTicket: UUID(uuidString: "12345678-1111-2222-3333-123456789def"),
              downBytesPerSecond: rate.map { $0 * 3 / 4 }, upBytesPerSecond: rate.map { $0 - $0 * 3 / 4 })
    }
}

#Preview("Local relay across paths", as: .content, using: GatewaySamples.attributes) {
    GatewayLiveActivity()
} contentStates: {
    GatewaySamples.state("None", "Waiting", 0, nil)
    GatewaySamples.state("Bluetooth")
    GatewaySamples.state("None", "Waiting", 1, nil)
    GatewaySamples.state("Peer-to-peer Wi-Fi", "Serving", 1, 220_000)
    GatewaySamples.state("None", "Reconnecting", 1, nil)
    GatewaySamples.state("USB")
    GatewaySamples.state("None", "Offline", 1, nil)
}
#Preview("Expanded", as: .dynamicIsland(.expanded), using: GatewaySamples.attributes) {
    GatewayLiveActivity()
} contentStates: {
    GatewaySamples.state("Peer-to-peer Wi-Fi")
    GatewaySamples.state("None", "Reconnecting", 1, nil)
}
#Preview("Compact", as: .dynamicIsland(.compact), using: GatewaySamples.attributes) {
    GatewayLiveActivity()
} contentStates: {
    GatewaySamples.state("Bluetooth", "Serving", 1, 0)
    GatewaySamples.state("None", "Offline", 1, nil)
}
#Preview("Minimal", as: .dynamicIsland(.minimal), using: GatewaySamples.attributes) {
    GatewayLiveActivity()
} contentStates: {
    GatewaySamples.state("USB")
    GatewaySamples.state("None", "Reconnecting", 1, nil)
}
#endif
