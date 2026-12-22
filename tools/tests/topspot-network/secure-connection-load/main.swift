import Foundation

// Stand-ins for only the Network.framework and session shapes `SecureConnection` uses. Writes
// complete and reads arrive when the test says so. No sockets, radio or cryptography: records
// are recorded as plaintext so that order and write boundaries are visible.
public struct NWError: Error {}
enum DataLinkError: Error { case readyTimedOut }
struct NWInterface: Hashable { let name: String }
final class NWBrowser {
    enum State { case waiting }
    var browseResultsChangedHandler: (() -> Void)?
    var stateUpdateHandler: ((State) -> Void)?
    func cancel() {}
}
struct IPAddress { let rawValue: Data; let interface: NWInterface? }
enum NWEndpoint {
    enum Host { case ipv4(IPAddress), ipv6(IPAddress), name(String) }
    case hostPort(host: Host, port: UInt16)
}
struct NWPath {
    enum Status { case satisfied, unsatisfied }
    var status = Status.satisfied
    var availableInterfaces = [NWInterface(name: "awdl0")]
    var localEndpoint: NWEndpoint?
    var remoteEndpoint: NWEndpoint?
}
public final class NWConnection {
    enum State { case ready, failed(NWError), cancelled }
    enum SendCompletion { case contentProcessed((NWError?) -> Void) }
    var stateUpdateHandler: ((State) -> Void)?
    var pathUpdateHandler: ((NWPath) -> Void)?
    var currentPath: NWPath? = NWPath()
    private(set) var writes: [Data] = []
    private(set) var cancelled = false
    private var completions: [(NWError?) -> Void] = []
    private var reader: ((Data?, Int?, Bool, NWError?) -> Void)?

    func start(queue: DispatchQueue) {}
    func cancel() { cancelled = true }
    func forceCancel() { cancelled = true }
    func send(content: Data, completion: SendCompletion) {
        writes.append(content)
        if case .contentProcessed(let done) = completion { completions.append(done) }
    }
    func receive(minimumIncompleteLength: Int, maximumLength: Int,
                 completion: @escaping (Data?, Int?, Bool, NWError?) -> Void) { reader = completion }

    /// The stack accepts every write submitted so far.
    func processWrites() {
        let done = completions
        completions = []
        done.forEach { $0(nil) }
    }
    func deliver(_ bytes: Data) {
        let read = reader
        reader = nil
        read?(bytes, nil, false, nil)
    }
}
public struct SecureStreamSession {
    let transport = TransportKind.peerWiFi
    var readyDeadline: TimeInterval?
    let hasFailed = false
    private var output: Data
    /// What each handshake read makes this end write; ready after the last.
    private var replies: [Data]
    var isEstablished: Bool { replies.isEmpty }
    init(first: String, replies: [String]) {
        output = Data(first.utf8)
        self.replies = replies.map { Data($0.utf8) }
    }
    mutating func send(_ bytes: Data) throws { output.append(bytes) }
    mutating func takeOutput() -> Data { defer { output = Data() }; return output }
    mutating func enforceDeadline(now: TimeInterval) throws {}
    mutating func receive(_ bytes: Data, now: TimeInterval) throws -> [Data] {
        if isEstablished { return [bytes] }
        output.append(replies.removeFirst())
        return []
    }
}

private var failures = 0
private func expect(_ condition: Bool, _ message: String) {
    if !condition {
        failures += 1
        print("FAIL: " + message)
    }
}
private let frame = Data([0, 1, 0x78]) // One whole frame, so each read ends on a boundary.
private func text(_ writes: [Data]) -> [String] { writes.map { String(decoding: $0, as: UTF8.self) } }

private func makeLink(first: String, replies: [String]) -> (SecureConnection, NWConnection) {
    let connection = NWConnection()
    let link = SecureConnection(connection: connection, session: SecureStreamSession(first: first, replies: replies),
                                queue: DispatchQueue(label: "fixture"), readyTimeout: nil)
    link.start()
    connection.stateUpdateHandler?(.ready)
    return (link, connection)
}

/// Handshake output must never wait for an earlier write, on either end.
private func testHandshakeIsNotHeld() {
    let (mac, macSocket) = makeLink(first: "m1", replies: ["confirm"])
    macSocket.deliver(frame)
    expect(text(macSocket.writes) == ["m1", "confirm"] && mac.isReady,
           "initiator confirms at once while message 1 is still in flight")

    let (phone, phoneSocket) = makeLink(first: "", replies: ["m2", ""])
    phoneSocket.deliver(frame)
    expect(text(phoneSocket.writes) == ["m2"] && !phone.isReady, "responder replies before it is ready")
    phoneSocket.deliver(frame)
    expect(phoneSocket.writes.count == 1 && phone.isReady, "responder is ready on the confirmation")
}

/// Load in both directions: small records sealed behind a write share the next write, however
/// many reads arrive meanwhile.
private func testReadsDoNotSplitHeldRecords() {
    let (link, socket) = makeLink(first: "m1", replies: ["confirm"])
    socket.deliver(frame)
    socket.processWrites()
    let before = socket.writes.count
    var delivered = 0
    link.onEvent = { if case .data = $0 { delivered += 1 } }

    link.send(Data("first".utf8))
    expect(socket.writes.count == before + 1, "a record with nothing in flight goes at once")
    let records = (0..<100).map { String(format: "%03d;", $0) }
    for record in records {
        link.send(Data(record.utf8))
        socket.deliver(frame)
    }
    let early = socket.writes.count - before - 1
    print("Writes caused by 100 reads while one write was in flight: \(early)")
    expect(early == 0, "a read must not submit records held behind a write")
    socket.processWrites()
    expect(socket.writes.count == before + 2, "held records go out in one write when it completes")
    expect(text(Array(socket.writes.dropFirst(before))).joined() == "first" + records.joined(),
           "every record is written once, in order")
    expect(delivered == 100, "inbound records are delivered throughout")
}

/// Rules that must survive: bulk data is not held past the batch limit, and close drains.
private func testBulkAndCloseStillFlush() {
    let (link, socket) = makeLink(first: "m1", replies: ["confirm"])
    socket.deliver(frame)
    socket.processWrites()
    let before = socket.writes.count
    link.send(Data("x".utf8))
    let chunk = Data(repeating: 0x79, count: 16 * 1024)
    for _ in 0..<4 { link.send(chunk) }
    expect(socket.writes.dropFirst(before).map(\.count) == [1, 64 * 1024], "64 KiB goes out behind an unfinished write")
    link.send(Data("last".utf8))
    link.close()
    expect(text(Array(socket.writes.suffix(1))) == ["last"] && socket.cancelled, "close hands over held records first")
}

testHandshakeIsNotHeld()
testReadsDoNotSplitHeldRecords()
testBulkAndCloseStillFlush()
print("3 secure-connection load scenarios; \(failures) failed assertions")
exit(failures == 0 ? 0 : 1)
