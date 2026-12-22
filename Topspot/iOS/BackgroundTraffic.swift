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
        guard gap <= .seconds(5), rx >= previousRX, tx >= previousTX,
              rx > previousRX || tx > previousTX else { return }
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
