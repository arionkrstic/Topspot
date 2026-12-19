import Foundation

/// What a cumulative counter gained between two readings, shared by `DemandMeter` (live byte
/// counters) and `TraceAnalysis` (BLE flow and grant counters in a trace).
///
/// A counter below its previous value restarted from zero since then (a recreated proxy, a
/// new BLE flow), so everything it shows now counts and `restarted` is true; whatever it gained
/// between the previous reading and the restart is lost, which can only under-state the
/// increase. A counter that wrapped past `UInt64.max` reads the same way. With no previous
/// reading (`previous` nil) the counter counts from zero and is not a restart.
func counterIncrease(from previous: UInt64?, to current: UInt64) -> (increase: UInt64, restarted: Bool) {
    guard let previous = previous else { return (current, false) }
    return current >= previous ? (current - previous, false) : (current, true)
}
