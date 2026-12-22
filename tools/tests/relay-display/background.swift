import Foundation
@main struct BackgroundChecks {
    static func main() {
        let start = ContinuousClock.now
        var run = BackgroundTraffic(at: start, rx: 100, tx: 90)
        func take(_ seconds: Int, _ rx: Int64, _ tx: Int64, pip: Bool = true, protected: Bool = true,
                  finite: Bool = false) {
            run.observe(at: start.advanced(by: .seconds(seconds)), rx: rx, tx: tx,
                        video: pip, protectedData: protected, finishing: finite)
        }
        take(1, 120, 100, finite: true)
        take(3, 130, 100)
        take(4, 130, 100, protected: false)
        take(5, 130, 109, protected: false)
        take(6, 135, 110, pip: false, protected: false)
        // Both 4→5 and 5→6 moved with data unavailable, only 4→5 with PiP.
        take(66, 135, 140)
        let summary = run.finish(at: start.advanced(by: .seconds(70)))
        precondition(summary.duration == 70 && summary.longestGap == 60, "gap covers time without a callback")
        precondition(summary.readings == 6 && summary.progress == 4, "exclude idle and delayed observations")
        precondition(summary.videoProgress == 1, "do not credit transfer grace or long gaps to video")
        precondition(summary.protectedProgress == 2, "only between two protected-data-unavailable samples")
        run = BackgroundTraffic(at: start, rx: 0, tx: 0)
        let absent = run.finish(at: start.advanced(by: .seconds(73)))
        precondition(absent.longestGap == 73 && absent.progress == 0 && absent.readings == 0)
        take(4, 0, 0); take(8, 0, 0); take(12, 0, 0)
        let idle = run.finish(at: start.advanced(by: .seconds(30)))
        precondition(idle.longestGap == 18 && idle.progress == 0 && idle.readings == 3)
        take(13, 99, 10, finite: true); take(15, 109, 10); take(16, 0, 19)
        let reset = run.finish(at: start.advanced(by: .seconds(16)))
        precondition(reset.progress == 2 && reset.videoProgress == 0, "do not credit reset or end of finite grant to PiP")
        print("PASS background observations: no callbacks, idle, progress, grant, data protection, reset and resume gap")
    }
}
