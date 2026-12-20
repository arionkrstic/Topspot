#if canImport(ActivityKit) && os(iOS)
import ActivityKit
import Foundation

/// The gateway's Live Activity. Coarse, non-sensitive fields only (see `GatewaySummary`).
struct GatewayActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var clients: Int
        var transport: String      // "Peer-to-peer Wi-Fi", "Bluetooth", "USB" or "None": the data link, never control
        var health: String         // "Serving" (data link and cellular up), "Waiting", "Reconnecting", "Offline"
        var throughput: String     // "Idle", "Light", "Moderate", "Heavy"
        var sessionBytes: Int64
        var rateBytesPerSecond: Int64?
        var refreshTicket: UUID?
        var controlGeneration: UUID?
        var downBytesPerSecond: Int64?
        var upBytesPerSecond: Int64?
    }

    var startedAt: Date
    var session: UUID?
}
#endif
