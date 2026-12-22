// Per-live-connection evidence of byte progress. A reset in either direction,
// a long callback gap or a retired connection invalidates the comparison. Never
// infer current work from a cached display rate.
struct RelayProgressWindow {
    static let maximumGap: Duration = .seconds(5)
    static func advanced(rx: Int64, tx: Int64, fromRX: Int64, fromTX: Int64) -> Bool {
        rx >= fromRX && tx >= fromTX && (rx > fromRX || tx > fromTX)
    }

    private var last: (at: ContinuousClock.Instant, rx: Int64, tx: Int64)?
    private var changeSince: ContinuousClock.Instant?

    mutating func record(at: ContinuousClock.Instant, rx: Int64, tx: Int64) -> Bool {
        if let last, at < last.at { return false }
        defer { last = (at, rx, tx) }
        let moved = last.map {
            $0.at.duration(to: at) <= Self.maximumGap &&
                Self.advanced(rx: rx, tx: tx, fromRX: $0.rx, fromTX: $0.tx)
        } ?? false
        changeSince = moved ? last?.at : nil
        return moved
    }

    func moving(at: ContinuousClock.Instant, rx: Int64, tx: Int64) -> Bool {
        guard let last, at >= last.at, last.at.duration(to: at) <= Self.maximumGap,
              rx >= last.rx, tx >= last.tx else { return false }
        return rx > last.rx || tx > last.tx ||
            (changeSince.map { $0.duration(to: at) <= Self.maximumGap } ?? false)
    }
}

// In-memory observations only. A callback gap isn't proof of suspension, nor is
// a protected-data transition an exact timestamp for the screen locking.
struct BackgroundTraffic {
    struct Summary {
        var duration: Int64 = 0, longestGap: Int64 = 0
        var readings = 0, progress = 0, videoProgress = 0, protectedProgress = 0
    }
    private let start: ContinuousClock.Instant
    private var last: ContinuousClock.Instant
    private var previousRX: Int64, previousTX: Int64
    private var previousVideo = false, previousUnavailable = false
    private var summary = Summary()

    init(at: ContinuousClock.Instant, rx: Int64, tx: Int64) {
        start = at; last = at; previousRX = rx; previousTX = tx
    }

    mutating func observe(at: ContinuousClock.Instant, rx: Int64, tx: Int64,
                          video: Bool, protectedData: Bool, finishing: Bool) {
        guard at > last else { return }
        let gap = last.duration(to: at)
        let videoOnly = video && !finishing
        defer {
            last = at; previousRX = rx; previousTX = tx
            previousVideo = videoOnly; previousUnavailable = !protectedData && !finishing
        }
        summary.readings += 1
        summary.longestGap = max(summary.longestGap, gap.components.seconds)
        // The attended sampler runs every 1–4 seconds. Never attribute a burst
        // after a long gap, a counter reset or a foreground catch-up to PiP.
        guard gap <= RelayProgressWindow.maximumGap,
              RelayProgressWindow.advanced(rx: rx, tx: tx, fromRX: previousRX, fromTX: previousTX) else { return }
        summary.progress += 1
        if previousVideo && videoOnly { summary.videoProgress += 1 }
        if previousUnavailable && !protectedData && !finishing { summary.protectedProgress += 1 }
    }

    func finish(at: ContinuousClock.Instant) -> Summary {
        var result = summary
        result.duration = start.duration(to: max(at, last)).components.seconds
        result.longestGap = max(result.longestGap, last.duration(to: at).components.seconds)
        return result
    }
}
