// The same timeline drives the production movie and background counter logic.
// AVKit visibility here is an input, not an assertion about an iPhone.
import Foundation

@main struct Interleavings {
    static func main() {
        let origin = ContinuousClock.now
        var movie = TrafficMovie()
        var run = BackgroundTraffic(at: origin, rx: 0, tx: 0)
        func observe(_ seconds: Int, _ rx: Int64, _ tx: Int64, finishing: Bool = false) {
            let when = origin.advanced(by: .seconds(seconds))
            movie.observe(at: when, down: rx, up: tx)
            run.observe(at: when, rx: rx, tx: tx, video: movie.playing,
                        protectedData: true, finishing: finishing)
        }
        precondition(movie.begin(serving: true, foreground: true, mix: true))
        observe(1, 500, 100, finishing: true)              // transfer-completion grant
        observe(2, 700, 100)
        observe(3, 710, 120)
        precondition(movie.samples.last?.down == 10 && movie.samples.last?.up == 20)
        precondition(movie.requestPocket(running: true))    // expand while UI still inactive
        movie.cancelPocket(); movie.end()                   // interruption wins over expand
        precondition(!movie.consumePocket(active: true, running: true))
        observe(4, 800, 180)
        observe(5, 900, 220)                                // relay survives the monitor
        precondition(movie.samples.isEmpty)
        precondition(movie.begin(serving: true, foreground: true, mix: true))
        observe(6, 1300, 230)
        precondition(movie.samples.isEmpty, "Never replay a bar from the retired monitor")
        observe(7, 1303, 230)
        precondition(movie.samples.last?.down == 3)
        observe(20, 9000, 9999)                             // missing callbacks, not a huge rate
        precondition(movie.samples.isEmpty)
        observe(21, 0, 0)                                   // both counters reset
        precondition(movie.samples.isEmpty)
        observe(22, 2, 0)
        precondition(movie.samples.last?.down == 2)
        let summary = run.finish(at: origin.advanced(by: .seconds(25)))
        precondition(summary.readings == 10 && summary.progress == 8)
        precondition(summary.videoProgress == 3 && summary.protectedProgress == 0)
        precondition(summary.longestGap == 13)
        print("PASS grant, interruption, relay-only progress, fresh monitor, gap and reset in one timeline")
    }
}
