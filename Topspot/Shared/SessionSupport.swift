import Combine
import Foundation
import TopspotCore

/// Main-queue helpers shared by the Mac client and the iPhone gateway.
/// Status: not yet compiled on an Apple SDK.
extension RecoverySettings {
    /// W2.3 recovery switches, from a debug-only setting (docs/RECOVERY.md). Release builds
    /// always run the control, which is today's behaviour.
    static let forThisBuild: RecoverySettings = {
        #if DEBUG
        return RecoverySettings.fromDebugSetting(UserDefaults.standard.string(forKey: RecoverySettings.debugSettingKey))
        #else
        return .control
        #endif
    }()
}

extension BLEFlowTraceGate {
    /// T1.4: BLE flow counters are traced at most every 2 s while they change
    /// (evidence/B2.2-ble-procedure.md recommends 2 s).
    static let recommended = BLEFlowTraceGate(interval: 2)
}

/// The single pending machine wake (P2.2, D26): the latest request is always the earliest
/// deadline, so it replaces the pending one. The 1 ms margin keeps the tick from running
/// before the deadline on the machine's clock.
final class WakeTimer {
    private var pending: DispatchWorkItem?

    func schedule(at time: TimeInterval, now: TimeInterval, _ fire: @escaping () -> Void) {
        pending?.cancel()
        let item = DispatchWorkItem(block: fire)
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, time - now) + 0.001, execute: item)
    }
}

/// P2.5: a `@Published` setter announces a change even when the value is the same, and
/// every announcement re-evaluates the views that observe the object. Assign only on change.
extension ObservableObject {
    func assignIfChanged<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<Self, Value>, _ value: Value) {
        if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
    }
}

/// P2.5: a value that changes on every demand sample (traffic), observed on its own, so only
/// the view that shows it re-renders, not the whole screen or the menu bar label, and only
/// when the value really changed.
final class LiveValue<Value: Equatable>: ObservableObject {
    @Published private(set) var value: Value

    init(_ value: Value) { self.value = value }

    func set(_ newValue: Value) {
        if newValue != value { value = newValue }
    }

    /// Changes a copy and publishes it once, if it differs.
    func update(_ change: (inout Value) -> Void) {
        var copy = value
        change(&copy)
        set(copy)
    }
}

/// Sealed BLE data waiting for room in the BLE flow controller. Dropping it would corrupt the
/// encrypted stream, so it waits, bounded, and the path fails if the bound is reached. The byte
/// count is kept as chunks come and go, so a demand sample needs no pass over the queue.
final class SealedBacklog {
    static let limit = 1 << 20
    private var chunks: [Data] = []
    private(set) var byteCount = 0
    /// Bumped by `removeAll`, so a drain notices that `write` emptied the backlog under it.
    private var epoch = 0

    /// Queues `bytes`; false if that passed the bound, which empties the backlog.
    func append(_ bytes: Data) -> Bool {
        chunks.append(bytes)
        byteCount += bytes.count
        guard byteCount > Self.limit else { return true }
        removeAll()
        return false
    }

    /// Hands chunks to `write`, oldest first, until it refuses one. `write` can end the path
    /// before it returns (the flow's pump reports a failure synchronously, and the owner's close
    /// calls `removeAll`); the drain then stops instead of removing from an emptied queue.
    func drain(_ write: (Data) -> Bool) {
        let current = epoch
        while let next = chunks.first, write(next), epoch == current { byteCount -= chunks.removeFirst().count }
    }

    func removeAll() {
        epoch &+= 1
        chunks.removeAll()
        byteCount = 0
    }
}
