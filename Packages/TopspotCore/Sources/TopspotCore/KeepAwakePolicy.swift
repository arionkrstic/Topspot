import Foundation

/// When the Mac may hold a no-idle-sleep power assertion for Topspot (D06, R1). Separate
/// explicit opt-in, off by default, held only while traffic is actually flowing, and
/// released on low battery or heat. Closed-lid operation is not covered: it needs the
/// inherited privileged helper and a separate decision.
public struct KeepAwakePolicy: Equatable, Sendable {
    public enum Thermal: Int, Comparable, Sendable {
        case nominal, fair, serious, critical
        public static func < (a: Thermal, b: Thermal) -> Bool { a.rawValue < b.rawValue }
    }

    public enum Decision: Equatable, Sendable {
        case release
        case hold
        /// Opted in, but held back for this reason; shown to the user.
        case blocked(String)
    }

    public var optedIn = false
    public var minimumBatteryPercent = 20

    public init() {}

    public func decide(status: SessionStatus, onBattery: Bool, batteryPercent: Int?, thermal: Thermal) -> Decision {
        guard optedIn else { return .release }
        guard status.hasInternet else { return .release }
        if thermal >= .serious { return .blocked("Paused because the Mac is hot.") }
        if onBattery, let percent = batteryPercent, percent < minimumBatteryPercent {
            return .blocked("Paused because the battery is below \(minimumBatteryPercent)%.")
        }
        return .hold
    }
}
