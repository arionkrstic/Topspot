#if canImport(ActivityKit) && os(iOS)
import ActivityKit
import Foundation

/// The gateway's Live Activity. Coarse, non-sensitive fields only (see `GatewaySummary`).
/// Status: not yet compiled on an Apple SDK.
struct GatewayActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var clients: Int
        var transport: String      // "Peer Wi-Fi", "Bluetooth", "USB" or "None"
        var health: String         // "Serving", "Waiting", "Reconnecting", "Offline"
        var throughput: String     // "Idle", "Light", "Moderate", "Heavy"
        var sessionBytes: Int64
    }

    var startedAt: Date
}
#endif
