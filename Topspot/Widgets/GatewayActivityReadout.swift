// The widget's visible state. Expired content cannot present live traffic, a running
// duration or a serving badge; expiry is not proof of a disconnect, either.
struct GatewayActivityReadout {
    struct Metrics {
        let clients: String
        let transport: String
        let throughput: String
    }

    let status: String
    let compact: String
    let symbol: String
    let metrics: Metrics?

    init(stale: Bool, health: String, clients: Int, transport: String, throughput: String) {
        if stale {
            status = "Status out of date"
            compact = "Stale"
            symbol = "clock"
            metrics = nil
        } else {
            status = health
            compact = health == "Serving" ? throughput : health
            symbol = health == "Serving" ? "antenna.radiowaves.left.and.right" : "exclamationmark.triangle"
            metrics = .init(clients: "\(clients) Mac\(clients == 1 ? "" : "s")",
                            transport: transport, throughput: throughput)
        }
    }
}
