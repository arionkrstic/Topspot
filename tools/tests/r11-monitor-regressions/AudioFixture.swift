// Compile the production acquisition, restoration and interruption registration
// against inert boundaries. Nothing in this file can play audio or talk to AVKit.
import Foundation

let AVAudioSessionInterruptionTypeKey = "type"
final class AVAudioSession {
    enum Category { case playback, playAndRecord, ambient }
    enum Mode { case `default`, voiceChat }
    enum RouteSharingPolicy { case `default`, longFormAudio }
    struct CategoryOptions: OptionSet {
        let rawValue: UInt
        static let mixWithOthers = Self(rawValue: 1)
        static let allowBluetooth = Self(rawValue: 2)
    }
    enum InterruptionType: UInt { case ended = 0, began = 1 }
    static let interruptionNotification = Notification.Name("interruption")
    static let mediaServicesWereResetNotification = Notification.Name("reset")
    enum Failure: Error { case denied }

    var category = Category.playAndRecord, mode = Mode.voiceChat
    var routeSharingPolicy = RouteSharingPolicy.default
    var categoryOptions: CategoryOptions = [.allowBluetooth]
    var denyActivation = false, denyRestore = false, denyRelease = false, removeMix = false
    var onActivation: (() -> Void)?
    var attempts: [Bool] = [], configurationWrites = 0
    var original: Bool {
        category == .playAndRecord && mode == .voiceChat &&
            routeSharingPolicy == .default && categoryOptions == [.allowBluetooth]
    }
    func setCategory(_ category: Category, mode: Mode, options: CategoryOptions) throws {
        try setCategory(category, mode: mode, policy: .default, options: options)
    }
    func setCategory(_ category: Category, mode: Mode, policy: RouteSharingPolicy,
                     options: CategoryOptions) throws {
        if denyRestore && category == .playAndRecord { throw Failure.denied }
        configurationWrites += 1
        self.category = category; self.mode = mode; routeSharingPolicy = policy
        categoryOptions = removeMix ? options.subtracting(.mixWithOthers) : options
    }
    func setActive(_ active: Bool) throws {
        attempts.append(active)
        if active {
            precondition(category == .playback && categoryOptions.contains(.mixWithOthers),
                         "Never activate a non-mixing session")
            if denyActivation { throw Failure.denied }
            onActivation?()
        } else if denyRelease { throw Failure.denied }
    }
}

// Keep a copy of each queued delivery so an earlier run can fire after a new
// player has opened. Real NotificationCenter timing isn't assumed here.
final class NotificationCenter {
    static let `default` = NotificationCenter()
    struct Observer {
        let name: Notification.Name
        let body: (Notification) -> Void
        func deliver(_ info: [AnyHashable: Any]? = nil) {
            body(Notification(name: name, object: nil, userInfo: info))
        }
    }
    var queued: [Observer] = []
    func addObserver(forName name: Notification.Name?, object: Any?, queue: OperationQueue?,
                     using body: @escaping (Notification) -> Void) -> NSObjectProtocol {
        precondition(queue === OperationQueue.main)
        queued.append(Observer(name: name!, body: body)); return NSObject()
    }
}
final class AVPictureInPictureController {
    static func isPictureInPictureSupported() -> Bool { true }
}
final class GatewayController {
    var running = true, activeTransport: Int? = 1, liveConnectionID: UUID? = UUID()
}
final class UIApplication {
    enum State { case active, background }
    static let shared = UIApplication()
    var applicationState = State.active
}

@MainActor final class Harness {
    let audio = AVAudioSession()
    var message: String?, pip: AVPictureInPictureController?, stops = 0
    var observers: [NSObjectProtocol] = []
    private var movie = TrafficMovie()
    private var open: Bool { movie.playing }
    private var ownsSession = false
    private var audioChange: (before: AudioConfiguration, applied: AudioConfiguration)?
    private enum MonitorError: Error { case mix }
    // PRODUCTION_AUDIO
    // PRODUCTION_OBSERVERS
    // PRODUCTION_START_PREFIX
    func start(gateway: GatewayController = GatewayController()) throws {
        start(gateway)
        guard movie.playing else { throw MonitorError.mix }
    }
    func stop() { stops += 1; releaseAudio(); movie.end() }
    func observe(_ player: AVPictureInPictureController) { pip = player; observeAudio(for: player) }
}

@main struct AudioChecks {
    @MainActor static func main() throws {
        let normal = Harness()
        try normal.start()
        precondition(normal.audio.attempts == [true] && normal.audio.category == .playback)
        precondition(normal.audio.categoryOptions == [.mixWithOthers], "Request mixing only, not ducking")
        normal.stop(); normal.stop()
        precondition(normal.audio.original && normal.audio.attempts == [true, false])
        precondition(normal.audio.configurationWrites == 2, "Duplicate teardown cannot rewrite session")

        for refuseMix in [true, false] {
            let h = Harness(), audio = h.audio
            audio.removeMix = refuseMix; audio.denyActivation = !refuseMix
            do { try h.start(); fatalError("start must fail") } catch {}
            precondition(audio.original, "Restore the prior category even when activation never succeeds")
            precondition(audio.attempts == (refuseMix ? [] : [true]))
        }

        // The session changes in the gap between requesting and getting audio.
        let replaced = Harness(), g = GatewayController()
        replaced.audio.onActivation = { g.liveConnectionID = UUID() }
        do { try replaced.start(gateway: g); fatalError("retired relay admitted") } catch {}
        precondition(replaced.audio.original && replaced.audio.attempts == [true, false])
        let backgrounded = Harness()
        backgrounded.audio.onActivation = { UIApplication.shared.applicationState = .background }
        do { try backgrounded.start(); fatalError("inactive foreground admitted") } catch {}
        precondition(backgrounded.audio.original && backgrounded.audio.attempts == [true, false])
        let cold = Harness()
        do { try cold.start(); fatalError("background auto-start admitted") } catch {}
        precondition(cold.audio.configurationWrites == 0 && cold.audio.attempts.isEmpty)
        UIApplication.shared.applicationState = .active

        let changed = Harness()
        try changed.start()
        // A subsequent owner keeps its session; same category and mode are not enough.
        changed.audio.routeSharingPolicy = .longFormAudio
        changed.stop()
        precondition(changed.audio.routeSharingPolicy == .longFormAudio)
        precondition(changed.audio.attempts == [true] && changed.audio.configurationWrites == 1)

        for failRelease in [false, true] {
            let h = Harness()
            try h.start()
            h.audio.denyRelease = failRelease; h.audio.denyRestore = !failRelease
            h.stop()
            precondition(h.message != nil && !h.audio.original)
            do { try h.start(); fatalError("new start must not replace a pending cleanup") } catch {}
            precondition(h.audio.attempts.filter { $0 }.count == 1)
            h.audio.denyRelease = false; h.audio.denyRestore = false
            h.stop()
            precondition(h.audio.original)
        }

        let h = Harness(), a = AVPictureInPictureController(), b = AVPictureInPictureController()
        let center = NotificationCenter.default
        h.observe(a)
        let old = center.queued
        center.queued.removeAll()
        h.observe(b)
        let active = center.queued
        for group in [old, active] {
            precondition(group.count == 2 && Set(group.map(\.name)) ==
                [AVAudioSession.interruptionNotification, AVAudioSession.mediaServicesWereResetNotification])
        }
        let ended = [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue]
        let began = [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        for callback in old { callback.deliver(began) }
        let interruption = active.first { $0.name == AVAudioSession.interruptionNotification }!
        let reset = active.first { $0.name == AVAudioSession.mediaServicesWereResetNotification }!
        interruption.deliver(ended)
        precondition(h.stops == 0, "Old delivery or end-of-interruption cannot stop a newer run")
        interruption.deliver(began); precondition(h.stops == 1)
        reset.deliver(); precondition(h.stops == 2)
        print("PASS audio activation/cleanup refusals, replacement owner and queued interruption/reset")
    }
}
