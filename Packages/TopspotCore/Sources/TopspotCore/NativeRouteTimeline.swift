import Foundation

// Route diagnostics are intentionally a fixed vocabulary. No strings supplied by the OS,
// URLs, addresses, interface or phone names, or pairing material can enter this recorder.
public enum NativeRouteEvent: String, CaseIterable, Sendable {
    case registrationRequested, approvalRequired, helperAvailable, helperConnected, interfaceCreated
    case engineStarted, routesInstalled, dnsInitialized, proxyHandshakeVerified, routedProbeVerified
    case restorationRequested, restorationConfirmed, restorationUnconfirmed
}

/// One bounded ring per controller. This complements the physical path in the session
/// trace; a missing milestone means "not observed", never that it succeeded.
public struct NativeRouteTimeline: Sendable {
    private static let capacity = 64
    private var entries: [TraceEntry] = []
    private var oldest = 0

    public init() {}

    public mutating func record(_ phase: NativeRoutePhase, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        append(kind: "macRoutePhase", value: phase.rawValue, now: now)
    }
    public mutating func record(_ event: NativeRouteEvent, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        append(kind: "macRouteEvent", value: event.rawValue, now: now)
    }

    private mutating func append(kind: String, value: String, now: TimeInterval) {
        guard now.isFinite, now >= 0 else { return }
        let previous = entries.isEmpty ? nil : entries[(oldest + entries.count - 1) % entries.count]
        guard previous?.kind != kind || previous?.value != value else { return }
        let row = TraceEntry(t: now, kind: kind, value: value)
        if entries.count < Self.capacity { entries.append(row) }
        else { entries[oldest] = row; oldest = (oldest + 1) % Self.capacity }
    }

    /// Same schema, single time origin, and stable ordering as the existing CLI expects.
    /// Only elapsed time goes to the clipboard; raw uptime stays inside the controller.
    public func merging(session: TraceRecorder) -> String {
        guard !entries.isEmpty else { return session.exportJSONLines() }
        let route = (entries[oldest...] + entries[..<oldest]).map {
            TraceEntry(t: session.elapsed(at: $0.t), kind: $0.kind, value: $0.value)
        }
        let ordered = (session.all + route).enumerated().sorted { ($0.element.t, $0.offset) < ($1.element.t, $1.offset) }
        return ordered.compactMap {
            (try? TopspotJSON.encoder.encode($0.element)).map { String(decoding: $0, as: UTF8.self) }
        }.joined(separator: "\n")
    }
}
