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

/// A phone display rate needs two monotonic readings in the same live scope.
/// A five-second window includes the idle four-second sampler and its tolerance.
struct RelayRateInterval {
    enum Reading {
        case unchanged, unavailable
        case measured(down: Double, up: Double)
    }
    private var last: (at: ContinuousClock.Instant, down: Int64, up: Int64)?

    mutating func read(at: ContinuousClock.Instant, down: Int64, up: Int64) -> Reading {
        guard down >= 0, up >= 0 else { last = nil; return .unavailable }
        if let last, at <= last.at { return .unchanged }
        let previous = last
        last = (at, down, up)
        guard let previous else { return .unavailable }
        let elapsed = previous.at.duration(to: at)
        guard elapsed <= .seconds(5), down >= previous.down, up >= previous.up else { return .unavailable }
        let c = elapsed.components
        let seconds = Double(c.seconds) + Double(c.attoseconds) / 1e18
        return .measured(down: Double(down - previous.down) / seconds, up: Double(up - previous.up) / seconds)
    }
}

/// Bounded live movie, never a history of peers or destinations.
struct TrafficMovie {
    private(set) var samples: [(down: Double, up: Double)] = []
    private(set) var playing = false
    private var open = false
    private var pocket = false
    private var interval = RelayRateInterval()

    mutating func begin(serving: Bool, foreground: Bool, mix: Bool) -> Bool {
        guard serving, foreground, mix, !open else { return false }
        resetTimeline(); pocket = false; open = true; playing = true
        return true
    }
    mutating func resetTimeline() {
        interval = RelayRateInterval()
        samples.removeAll(keepingCapacity: true)
    }
    /// A valid zero needs two actual snapshots too. Never splice a counter
    /// reset, scheduler gap or time spent paused into the next displayed bar.
    mutating func observe(at: ContinuousClock.Instant, down: Int64, up: Int64) {
        guard playing else { return }
        switch interval.read(at: at, down: down, up: up) {
        case .unchanged: return
        case .unavailable: samples.removeAll(keepingCapacity: true)
        case .measured(let down, let up): append(down: down, up: up)
        }
    }
    mutating func append(down: Double, up: Double) {
        guard playing else { return }
        if samples.count == 36 { samples.removeFirst() }
        samples.append((down.isFinite ? max(0, down) : 0, up.isFinite ? max(0, up) : 0))
    }
    mutating func pause(_ paused: Bool) {
        if open && !playing && !paused { resetTimeline() }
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
