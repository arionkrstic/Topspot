// Only AVKit, audio, rendering and the explicit initial binding are substituted.
// tryStart, stop, finish and AVKit delegate callbacks are inserted from the app.
import Foundation
@MainActor final class AVPictureInPictureController {
    weak var delegate: Adapter?
    var contentSource: Bool? = true
    var isPictureInPicturePossible = true, isPictureInPictureActive = false
    var starts = 0, stops = 0
    func startPictureInPicture() { starts += 1 }
    func stopPictureInPicture() { stops += 1 }
    func deliverStart() {
        isPictureInPictureActive = true
        delegate?.pictureInPictureControllerDidStartPictureInPicture(self)
    }
    func deliverStop() {
        isPictureInPictureActive = false
        delegate?.pictureInPictureControllerDidStopPictureInPicture(self)
    }
}
struct Surface {
    var window: Bool? = true
    struct Display {
        struct Renderer { func flush(removingDisplayedImage: Bool) {} }
        let sampleBufferRenderer = Renderer()
    }
    let display = Display()
}
struct UIApplication {
    enum State { case active }
    static let shared = UIApplication()
    let applicationState = State.active
}
final class Gateway {
    var running = true, activeTransport: Int? = 1, liveConnectionID: UUID? = UUID()
    weak var trafficMonitor: Adapter?
}
@MainActor final class Adapter {
    private var pip: AVPictureInPictureController?
    var message: String?, restore = false, open = false
    let surface = Surface()
    private var gateway: Gateway?
    private var connectionID: UUID?
    // CONNECTION
    private var timer: Timer?, possible: Bool?, pool: Bool?
    private var timeout: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private var movie = TrafficMovie()
    // STATE
    func bind() -> AVPictureInPictureController {
        precondition(!open)
        let p = AVPictureInPictureController()
        gateway = Gateway(); connectionID = gateway?.liveConnectionID; gateway?.trafficMonitor = self
        pip = p; p.delegate = self; open = true
        precondition(movie.begin(serving: true, foreground: true, mix: true))
        // BIND
        return p
    }
    func replaceConnection() { gateway?.liveConnectionID = UUID() }
    func tapStart() { tryStart() }
    private func releaseAudio() {}
    // METHODS
}

@main struct Checks {
    @MainActor static func main() async throws {
        let c = Adapter()
        let waiting = c.bind()
        c.stop()
        precondition(!c.open && waiting.starts == 0 && waiting.stops == 0)

        let a = c.bind(); c.tapStart(); c.tapStart()
        precondition(a.starts == 1 && !a.isPictureInPictureActive)
        c.stop(); c.stop()
        // Before the fix this immediately forgot the not-yet-active player.
        precondition(c.open && a.stops == 1, "cancel must reach the outstanding AVKit start")
        a.deliverStart(); precondition(a.stops == 2 && c.open)
        a.deliverStop(); precondition(!c.open && a.contentSource == nil)

        let replaced = c.bind(); c.tapStart(); c.replaceConnection(); replaced.deliverStart()
        precondition(replaced.stops == 1, "a new gateway generation cannot inherit the pending open")
        replaced.deliverStop(); precondition(!c.open)

        let old = c.bind(); c.tapStart(); c.stop()
        // No terminal event. The real 3-second stop deadline must detach.
        try await Task.sleep(nanoseconds: 3_500_000_000)
        precondition(!c.open && old.stops >= 2 && old.contentSource == nil)
        let current = c.bind(); c.tapStart(); current.deliverStart()
        let stopsBefore = old.stops
        old.deliverStart(); old.deliverStop()
        precondition(old.stops == stopsBefore + 1 && current.stops == 0 && c.open,
                     "late start stops only the retired player")
        c.stop(); current.deliverStop(); precondition(!c.open)
        print("PASS actual monitor methods with inert AVKit: before start, requested, late start, close, timeout, restart")
    }
}
