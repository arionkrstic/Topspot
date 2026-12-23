import Foundation

// Only OS scheduling, transports and protocol dependencies are doubles. USBLink.swift
// is compiled whole, so accepting a stale callback exercises the actual attachment logic.
final class DispatchQueue {
    static let main = DispatchQueue()
    var next: [() -> Void] = [], timers: [DispatchWorkItem] = []
    func async(execute f: @escaping () -> Void) { next.append(f) }
    func asyncAfter(deadline: DispatchTime, execute work: DispatchWorkItem) { timers.append(work) }
    func asyncAfter(deadline: DispatchTime, execute f: @escaping () -> Void) { timers.append(.init(block: f)) }
    func drain() {
        while !next.isEmpty { let f = next.removeFirst(); f() }
    }
    func fireTimers() {
        let due = timers; timers.removeAll()
        for task in due { task.perform() }
        drain()
    }
}
enum FixturePrecondition { case onQueue(DispatchQueue) }
func dispatchPrecondition(condition: FixturePrecondition) {}

struct DeviceIdentity {}
struct Device { let id: Int; let isUSB: Bool; let productID: Int }
enum NWError: Error { case posix(POSIXErrorCode) }
final class NWConnection { func cancel() {} }
enum PeerWiFiLinkEvent { case closed }
enum USBDataListener { static let defaultPort: UInt16 = 7893 }
struct SecureStreamSession {
    enum Kind { case usb }
    init(initiator: DeviceIdentity, gatewayKey: Data, sessionHash: Data, transport: Kind) throws {}
}
final class SecureConnection {
    var onEvent: ((PeerWiFiLinkEvent) -> Void)?
    var closed = false
    init(connection: NWConnection, session: SecureStreamSession, queue: DispatchQueue) {}
    func close(_ error: Error? = nil) {
        guard !closed else { return }
        closed = true; onEvent?(.closed)
    }
    func adoptOpenConnection() {}
}
enum FixtureLog { case info }
func ptLog(_ level: FixtureLog, _ message: String) {}
enum USBMux {
    enum MuxError: Error { case result(Int), socketUnavailable, timeout }
    enum Event { case listening, attached(Device), detached(Int), failed(Error) }
    static var subscriptions: [(Event) -> Void] = []
    static func listen(queue: DispatchQueue, handler: @escaping (Event) -> Void) -> NWConnection {
        subscriptions.append(handler); return .init()
    }
    static func connect(deviceID: Int, port: UInt16, queue: DispatchQueue,
                        completion: @escaping (Result<NWConnection, Error>) -> Void) {
        queue.async { completion(.success(.init())) }
    }
}
