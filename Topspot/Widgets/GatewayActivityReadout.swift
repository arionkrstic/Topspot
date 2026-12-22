import Foundation

/// The widget presents the gateway's last observation, not Internet, routing, or Mac reachability.
struct GatewayActivityReadout {
    enum Phase: Hashable {
        case relay, waiting, recovering, unavailable, paused, stale, unknown

        var acceptsSnapshot: Bool {
            switch self {
            case .relay, .waiting, .recovering, .unavailable: true
            case .paused, .stale, .unknown: false
            }
        }
    }
    let phase: Phase
    let status: String
    let compact: String
    let symbol: String
    let clients: String?
    let path: String?
    let rate: String?
    let down: String?
    let up: String?
    let total: String?
    let energy: Double
    var canRefresh: Bool { phase.acceptsSnapshot }
    /// The minimal mark has no room for text; assistive users still get meaningful
    /// status, path and measured rate. A stale/malformed payload never speaks old metrics.
    var spokenStatus: String {
        ["Topspot: " + status, path, clients, rate.map { "Sampled transfer rate: " + $0 }]
            .compactMap { $0 }.joined(separator: ". ")
    }
    var hasMetrics: Bool { phase == .relay }

    init(stale: Bool, health: String, clients: Int, transport: String,
         rateBytesPerSecond: Int64?, sessionBytes: Int64, down: Int64? = nil, up: Int64? = nil) {
        let name: String?
        switch transport {
        case "Peer-to-peer Wi-Fi": name = "Peer Wi-Fi"
        case "Bluetooth": name = "Bluetooth"
        case "USB": name = "USB"
        default: name = nil
        }
        let phase: Phase
        if stale { phase = .stale }
        else if clients < 0 { phase = .unknown }
        else {
            switch health {
            case "Serving" where clients > 0 && name != nil: phase = .relay
            case "Waiting": phase = .waiting
            case "Reconnecting": phase = .recovering
            case "Offline": phase = .unavailable
            // Defensive display only. The current publisher never emits a pause.
            case "Paused": phase = .paused
            default: phase = .unknown
            }
        }
        self.phase = phase
        let fresh = phase.acceptsSnapshot
        self.clients = fresh ? "\(clients) Mac\(clients == 1 ? "" : "s")" : nil
        // Do not present the previous transport or an old transfer rate in a recovery state.
        self.path = phase == .relay ? name : nil
        self.rate = phase == .relay ? rateBytesPerSecond.flatMap(Self.rateText) : nil
        // A logarithmic visual accent, not a percentage of link capacity.
        if self.rate != nil, let sum = rateBytesPerSecond, sum > 0 {
            energy = min(1, log10(1 + Double(sum)) / 8)
        } else {
            energy = 0
        }
        // The sampler truncates each direction separately from their sum.
        if self.rate != nil, let sum = rateBytesPerSecond, let down, let up,
           let validDown = Self.rateText(down), let validUp = Self.rateText(up),
           (0...1).contains(sum - down - up) {
            self.down = validDown; self.up = validUp
        } else {
            self.down = nil; self.up = nil
        }
        self.total = fresh && sessionBytes >= 0 ? Self.amount(sessionBytes) : nil
        switch phase {
        case .relay: (status, compact, symbol) = ("Relay ready", rate ?? "Ready", "arrow.left.arrow.right")
        case .waiting: (status, compact, symbol) = ("Waiting for a link", "Wait", "hourglass")
        case .recovering: (status, compact, symbol) = ("Reconnecting", "Retry", "arrow.triangle.2.circlepath")
        case .unavailable: (status, compact, symbol) = ("Relay offline", "Offline", "antenna.radiowaves.left.and.right.slash")
        case .paused: (status, compact, symbol) = ("Paused", "Paused", "pause.fill")
        case .stale: (status, compact, symbol) = ("Status out of date", "Stale", "clock")
        case .unknown: (status, compact, symbol) = ("Status unavailable", "—", "questionmark")
        }
    }

    /// Decimal units, stable length; never substitute zero for an absent or invalid sample.
    static func amount(_ n: Int64) -> String {
        guard n >= 1_000 else { return "\(n) B" }
        let scales: [(Int64, String)] = [(1_000_000_000_000_000_000,"EB"),(1_000_000_000_000_000,"PB"),
            (1_000_000_000_000,"TB"),(1_000_000_000,"GB"),(1_000_000,"MB"),(1_000,"kB")]
        let scale = scales.first { n >= $0.0 }!
        let whole = n / scale.0
        let tenth = n % scale.0 / (scale.0 / 10)
        return whole < 10 && tenth > 0 ? "\(whole).\(tenth) \(scale.1)" : "\(whole) \(scale.1)"
    }

    private static func rateText(_ n: Int64) -> String? {
        guard n >= 0 && n < 1_000_000_000_000_000_000 else { return nil }
        return amount(n) + "/s"
    }
}
