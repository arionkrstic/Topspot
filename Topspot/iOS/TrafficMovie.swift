/// AVKit start/stop are asynchronous. In particular, "requested" is not idle
/// just because isPictureInPictureActive is still false.
struct TrafficPiPLifetime {
    private enum State { case idle, ready, requested, active, stopping }
    enum StopAction { case none, finish, stopPlayer }
    private var state = State.idle
    var stopping: Bool { state == .stopping }

    mutating func open() { state = .ready }
    mutating func requestStart() -> Bool {
        guard state == .ready else { return false }
        state = .requested; return true
    }
    /// A start completed after cancellation: tell the same controller to stop.
    mutating func didStart() -> Bool {
        switch state {
        case .requested: state = .active; return false
        case .active: return false
        case .idle, .ready, .stopping: return true
        }
    }
    mutating func requestStop() -> StopAction {
        switch state {
        case .ready: state = .stopping; return .finish
        case .requested, .active: state = .stopping; return .stopPlayer
        case .idle, .stopping: return .none
        }
    }
    mutating func finish() { state = .idle }
}

/// Bounded live movie, never a history of peers or destinations.
struct TrafficMovie {
    private(set) var samples: [(down: Double, up: Double)] = []
    private(set) var playing = false
    private var open = false
    private var pocket = false
    private var previous: (at: ContinuousClock.Instant, down: Int64, up: Int64)?

    mutating func begin(serving: Bool, foreground: Bool, mix: Bool) -> Bool {
        guard serving, foreground, mix, !open else { return false }
        resetTimeline(); pocket = false; open = true; playing = true
        return true
    }
    mutating func resetTimeline() {
        previous = nil
        samples.removeAll(keepingCapacity: true)
    }
    /// A valid zero needs two actual snapshots too. Never splice a counter
    /// reset, scheduler gap or time spent paused into the next displayed bar.
    mutating func observe(at: ContinuousClock.Instant, down: Int64, up: Int64) {
        guard playing else { return }
        guard down >= 0, up >= 0 else { resetTimeline(); return }
        guard previous.map({ at > $0.at }) ?? true else { return }
        let last = previous
        previous = (at, down, up)
        guard let last else { return }
        let elapsed = last.at.duration(to: at)
        guard elapsed <= .seconds(5), down >= last.down, up >= last.up else {
            samples.removeAll(keepingCapacity: true); return
        }
        let c = elapsed.components
        let seconds = Double(c.seconds) + Double(c.attoseconds) / 1e18
        append(down: Double(down - last.down) / seconds, up: Double(up - last.up) / seconds)
    }
    mutating func append(down: Double, up: Double) {
        guard playing else { return }
        if samples.count == 36 { samples.removeFirst() }
        samples.append((down.isFinite ? max(0, down) : 0, up.isFinite ? max(0, up) : 0))
    }
    mutating func pause(_ paused: Bool) {
        if open && !playing && !paused { resetTimeline() }
        if paused { previous = nil }
        playing = open && !paused
    }
    mutating func end() { open = false; playing = false; resetTimeline() }
    mutating func requestPocket(running: Bool) -> Bool {
        pocket = open && running
        return pocket
    }
    mutating func cancelPocket() { pocket = false }
    mutating func consumePocket(active: Bool, running: Bool) -> Bool {
        guard running else { pocket = false; return false }
        guard active, !open, pocket else { return false }
        pocket = false; return true
    }
}
