import Foundation
import Dispatch

// Inert endpoints; callbacks on demand, with a controllable stale notification.
enum TransportKind: Hashable { case peerWiFi, usb, bluetooth }
enum Path { case peer }
enum Event { case ready, pathRejected(Path), closed, data(Data) }
final class SecureConnection {
    var onEvent: ((Event) -> Void)?
    var acceptedPath: Path? = .peer
    func cancel() {}
    var sent = 0
    func send(_ bytes: Data) { sent += 1 }
}
final class RecordByteStream { init(link: SecureConnection) {} }
struct StreamPosition { init(_ state: Int) {} }
enum ResumeRecord { static func encode(_ positions: [StreamPosition]) throws -> Data { Data() } }
enum MuxSession { static let socksPort = UInt16(1); static func id(for hash: Int) -> String { "fixture" } }
final class Channel { var cancelled = 0; func cancel() { cancelled += 1 } }
final class Mux {
    var isClosed = false
    var onOpen: ((UInt16, Channel) -> Void)?
    var onClose: ((Error?) -> Void)?
    init(transport: RecordByteStream, isOpener: Bool, queue: DispatchQueue, sessionID: String, resumable: Bool) {}
    var pendingPositions: (([Int]) -> Void)?
    func streamStates(_ complete: @escaping ([Int]) -> Void) { pendingPositions = complete }
    func start() {}
}
final class Socks { var accepts = 0; func accept(_ stream: Channel) { accepts += 1 } }
enum Trace { case pathObserved(Path, for: TransportKind) }

final class Gateway {
    var running = true
    var gateway = (client: Optional(1), active: Optional(TransportKind.peerWiFi),
                   armed: Optional<TransportKind>.none, status: 0, controlUp: true)
    var status = 0, activeClient: Int?, activeTransport: TransportKind?, controlConnected = false
    var controlProven = false
    final class Peripheral { var prefersLowLatency = false }
    let peripheral = Peripheral()
    final class Activity {
        var states: [Bool] = []
        func observeControl(peer: Int?, authenticated: Bool) { states.append(authenticated) }
    }
    let activity = Activity()
    func assignIfChanged<T: Equatable>(_ key: ReferenceWritableKeyPath<Gateway, T>, _ value: T) {
        if self[keyPath: key] != value { self[keyPath: key] = value }
    }
    func refresh() { refreshPublished() }
    // EXTRACT REFRESH
    var secure: Identity? = Identity()
    struct Identity { let sessionHash: Int? = 3; let isEstablished = true }
    let socks = Socks(), muxQueue = DispatchQueue(label: "fixture-mux")
    var mux: Mux?, muxTransport: TransportKind?, muxOwner: Int?, awaitingResume: TransportKind?
    var streams = [TransportKind: RecordByteStream](), dataLinks = [TransportKind: SecureConnection]()
    var records: [Data] = [], losses: [TransportKind] = []
    func deliver(_ bytes: Data, on kind: TransportKind) { records.append(bytes) }
    func detach(_ kind: TransportKind) {}
    func sendBluetoothData(_ data: Data) {}
    func record(_ trace: Trace) {}
    func linkFailed(_ kind: TransportKind) { losses.append(kind); streams[kind] = nil; dataLinks[kind] = nil }
    func waitForReply(_ kind: TransportKind) { startMux(on: kind) }
    func endMux() { mux = nil; muxOwner = nil; muxTransport = nil; awaitingResume = nil }
    func linkReady(_ kind: TransportKind, path: Path?) { startMux(on: kind) }
    func bind(_ link: SecureConnection) { adopt(link, kind: .peerWiFi) }
    // EXTRACT ADOPT
    // EXTRACT STARTMUX
}

var failures: [String] = []
func expect(_ condition: Bool, _ why: String) { if !condition { failures.append(why) } }
let c = Gateway(), old = SecureConnection(), fresh = SecureConnection()
// The transport handshake completed, but a returning control link during grace has
// not yet proved the current client. The screen must not call it connected yet.
c.refresh()
expect(!c.controlConnected, "unproven control claimed connected")
c.controlProven = true
c.refresh()
expect(c.controlConnected, "authenticated control not shown connected")
expect(c.activity.states == [false, true], "activity did not observe the exact visible proof transitions")
c.bind(old)
let oldEvent = c.dataLinks[.peerWiFi]!.onEvent!, oldMux = c.mux!
let valid = Channel(), wrong = Channel(), queued = Channel(), retired = Channel()
oldEvent(.data(Data([1])))
oldMux.onOpen?(MuxSession.socksPort, valid)
oldMux.onOpen?(17, wrong)
// Tick the real main queue so the currently valid OPEN has a chance to dispatch.
DispatchQueue.main.async {
    expect(c.socks.accepts == 1 && valid.cancelled == 0, "valid open")
    expect(wrong.cancelled == 1, "wrong port must be refused")
    // Simulate an OPEN queued on the old mux while main handles a session turnover.
    // No radio timing assumption: the old callback is deliberately retained.
    oldMux.onOpen?(MuxSession.socksPort, queued)
    c.endMux()
    c.running = false
    c.dataLinks.removeAll()
    c.streams.removeAll()
    c.gateway.client = 2
    c.running = true
    c.bind(fresh)
    oldMux.onOpen?(MuxSession.socksPort, retired)
    oldEvent(.data(Data([2])))
    oldEvent(.closed)
    fresh.onEvent?(.data(Data([3])))
    let current = Channel()
    c.mux?.onOpen?(MuxSession.socksPort, current)
    DispatchQueue.main.async {
        expect(queued.cancelled == 1 && retired.cancelled == 1, "retired OPEN reached running server")
        expect(c.socks.accepts == 2 && current.cancelled == 0, "only valid opens may start sessions")
        expect(c.records == [Data([1]), Data([3])], "retired data reached replacement stream")
        expect(c.losses.isEmpty, "retired close reached replacement link")
        // Terminal expiry happens on the mux queue. A new data link can already be
        // bound and awaiting resume when those terminal callbacks reach the main queue.
        let ending = c.mux!, duringClose = Channel()
        c.waitForReply(.peerWiFi)
        expect(c.awaitingResume == .peerWiFi, "fixture entered resume")
        ending.onOpen?(MuxSession.socksPort, duringClose)
        ending.isClosed = true
        ending.pendingPositions?([1])
        ending.onClose?(nil)
        ending.onClose?(nil)  // harmless even if teardown is delivered twice
        DispatchQueue.main.async {
            expect(duringClose.cancelled == 1, "terminal mux created a handler")
            expect(fresh.sent == 0, "terminal mux sent a stale resume record")
            expect(c.mux == nil && c.awaitingResume == nil, "terminal mux left a pending resume")
            expect(c.losses == [.peerWiFi] && c.streams.isEmpty, "terminal candidate retired exactly once")
            if !failures.isEmpty { for f in failures { print("FAIL: " + f) }; exit(1) }
            print("PASS: gateway OPEN/data/close + terminal mux during resume")
            exit(0)
        }
    }
}
dispatchMain()
