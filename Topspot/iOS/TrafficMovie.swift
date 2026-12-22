/// Bounded live movie, never a history of peers or destinations.
struct TrafficMovie {
    private(set) var samples: [(down: Double, up: Double)] = []
    private(set) var playing = false
    private var open = false
    private var pocket = false
    mutating func begin(serving: Bool, foreground: Bool, mix: Bool) -> Bool {
        guard serving, foreground, mix, !open else { return false }
        pocket = false; open = true; playing = true
        return true
    }
    mutating func append(down: Double, up: Double) {
        guard playing else { return }
        if samples.count == 36 { samples.removeFirst() }
        samples.append((down.isFinite ? max(0, down) : 0, up.isFinite ? max(0, up) : 0))
    }
    mutating func pause(_ paused: Bool) {
        if open && !playing && !paused { samples.removeAll(keepingCapacity: true) }
        playing = open && !paused
    }
    mutating func end() { open = false; playing = false; samples.removeAll() }
    mutating func requestPocket(running: Bool) -> Bool {
        pocket = open && running
        return pocket
    }
    mutating func consumePocket(active: Bool, running: Bool) -> Bool {
        guard running else { pocket = false; return false }
        guard active, !open, pocket else { return false }
        pocket = false; return true
    }
}
