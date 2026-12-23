import Foundation

/// Only actual sampler callbacks count. The first sample on a new path/generation is a
/// baseline; the next one's counters span only that path. Clock is process uptime.
struct GatewayRateObservation<Path: Equatable> {
    struct Value {
        let down: Int64
        let up: Int64
        let sum: Int64
        let age: TimeInterval
        /// Numeric payloads receive an earlier ActivityKit stale date than the session.
        /// An unlock or UI refresh cannot extend a sample's original display lifetime.
        var displayRemaining: TimeInterval { 65 - age }
    }

    private var session: UUID?
    private var path: Path?
    private var lastTime: TimeInterval?
    private var rates: (down: Int64, up: Int64, sum: Int64)?
    mutating func setScope(_ id: UUID?, _ path: Path?) {
        guard id != session || path != self.path else { return }
        self.session = id; self.path = path; lastTime = nil; rates = nil
    }

    mutating func recordBaseline(now: TimeInterval) {
        lastTime = session != nil && path != nil && now.isFinite ? now : nil
        rates = nil
    }

    mutating func record(down: Double, up: Double, now: TimeInterval) {
        guard session != nil, path != nil, now.isFinite, down.isFinite, up.isFinite,
              down >= 0, up >= 0, down + up < 1e18 else {
            lastTime = nil; rates = nil; return
        }
        defer { lastTime = now }
        guard let lastTime, now > lastTime, now - lastTime <= 8 else { rates = nil; return }
        rates = (Int64(down), Int64(up), Int64(down + up))
    }

    func current(now: TimeInterval) -> Value? {
        guard let rates, let lastTime, now.isFinite, now >= lastTime, now - lastTime < 8 else { return nil }
        return Value(down: rates.down, up: rates.up, sum: rates.sum, age: now - lastTime)
    }
}
