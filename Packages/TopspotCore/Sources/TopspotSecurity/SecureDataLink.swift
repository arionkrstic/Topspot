import Crypto
import Foundation
import TopspotCore

/// Authenticates a data path (peer Wi-Fi, USB or a BLE data channel) and binds it to
/// the live BLE control session. The data link runs its own Noise KK handshake with the
/// paired keys, and its prologue commits to the control session's handshake hash and the
/// transport the gateway armed. A link from another session, another device or for a
/// transport that was not agreed fails the handshake, so a cable or a Wi-Fi peer alone
/// can never reach the proxy.
///
/// Wire version 2 (since S1.4): the label is `topspot-data-v2`, and a stream link
/// (`SecureStreamSession`) carries one key-confirmation record from the client before any
/// application record (`DataLinkConfirmation`). Version 1 had no confirmation; the label
/// change makes a v1 peer fail the handshake instead of misreading the first record.
public enum DataLinkBinding {
    public static let label = Data("topspot-data-v2".utf8)

    public static func prologue(sessionHash: Data, transport: TransportKind) -> Data {
        label + Data([UInt8(sessionHash.count)]) + sessionHash + Data(transport.rawValue.utf8)
    }
}

/// Key confirmation for a stream data link (S1.4, SECURITY gap 11). KK message 1 carries no
/// freshness from the responder, so a recorded one is accepted again and answered. The
/// gateway therefore counts a link ready only when this record, sealed by the client with
/// the new session's keys straight after it reads message 2, opens as the first record.
/// Sealing it needs this handshake's session keys, which someone who only recorded
/// message 1 cannot derive (they lack the client's ephemeral and static private keys),
/// and the prologue already binds those keys to the control session and transport, so
/// its content is a fixed, versioned constant. It travels only client to gateway: the
/// client already knows the gateway is live, because message 2 answers its fresh ephemeral.
public enum DataLinkConfirmation {
    public static let record = Data("topspot-data-v2 key confirmation".utf8)
}

public enum DataLinkError: Error, Equatable, Sendable {
    case notBound
    case wrongState
    /// The responder's first record was not the client's key confirmation.
    case confirmationFailed
    /// The link was not ready by the deadline its owner set.
    case readyTimedOut
}

/// Client side: writes the first message, reads the reply, then seals records.
public struct SecureDataInitiator {
    public let transport: TransportKind
    private var handshake: NoiseKKHandshake
    public private(set) var link: NoiseTransport?

    public init(identity: DeviceIdentity, peerPublicKey: Data, sessionHash: Data, transport: TransportKind,
                ephemeral: Curve25519.KeyAgreement.PrivateKey = Curve25519.KeyAgreement.PrivateKey()) throws {
        self.transport = transport
        handshake = try NoiseKKHandshake(role: .initiator, localStatic: identity.privateKey, remoteStatic: peerPublicKey,
                                         prologue: DataLinkBinding.prologue(sessionHash: sessionHash, transport: transport),
                                         ephemeral: ephemeral)
    }

    public mutating func start() throws -> Data { try handshake.writeFirst() }

    public mutating func finish(_ reply: Data) throws -> NoiseTransport {
        guard link == nil else { throw DataLinkError.wrongState }
        let (_, established) = try handshake.readSecond(reply)
        link = established
        return established
    }
}

/// Gateway side: accepts a data link only for the client, session and transport it armed.
public struct SecureDataResponder {
    public let transport: TransportKind
    private var handshake: NoiseKKHandshake
    private var replied = false

    /// - Parameter ephemeral: fresh per handshake. Only tests pass a fixed key.
    public init(identity: DeviceIdentity, clientPublicKey: Data, sessionHash: Data, armed transport: TransportKind,
                ephemeral: Curve25519.KeyAgreement.PrivateKey = Curve25519.KeyAgreement.PrivateKey()) throws {
        self.transport = transport
        handshake = try NoiseKKHandshake(role: .responder, localStatic: identity.privateKey, remoteStatic: clientPublicKey,
                                         prologue: DataLinkBinding.prologue(sessionHash: sessionHash, transport: transport),
                                         ephemeral: ephemeral)
    }

    /// Reads the client's first message and returns the reply plus the bound link.
    /// Throws if the link belongs to another session, device or transport. A replayed
    /// message 1 is accepted here too; stream links confirm the key before use
    /// (`DataLinkConfirmation`).
    public mutating func accept(_ first: Data) throws -> (Data, NoiseTransport) {
        guard !replied else { throw DataLinkError.wrongState }
        _ = try handshake.readFirst(first)
        replied = true
        return try handshake.writeSecond()
    }
}

/// Length-prefixed sealed records for stream transports: `[length:2][sealed record]`.
/// The decoder is incremental and bounded, and fails closed on any bad record.
public struct SealedRecordCodec {
    public static let maximumPlaintext = NoiseKK.maximumMessageLength - 16
    private var link: NoiseTransport
    private var buffer = Data()
    private var failed = false
    public let maximumBuffered: Int

    public init(link: NoiseTransport, maximumBuffered: Int = 4 * 65_537) {
        self.link = link
        self.maximumBuffered = maximumBuffered
    }

    public var bufferedBytes: Int { buffer.count }

    /// Splits plaintext into records no larger than the Noise limit.
    public mutating func encode(_ plaintext: Data) throws -> Data {
        var output = Data()
        try encode(plaintext, appendingTo: &output)
        return output
    }

    /// `encode(_:)` appended to `output`, for a caller that keeps one outgoing buffer
    /// (`SecureStreamSession`). Records are sealed in place: the buffer is sized once, each
    /// plaintext chunk is a view of `plaintext`, and the length prefix (chunk plus tag, known
    /// before sealing) goes in first, so a record costs no intermediate `Data`. If it throws,
    /// `output` is left exactly as it was.
    mutating func encode(_ plaintext: Data, appendingTo output: inout Data) throws {
        let mark = output.endIndex
        let records = max(1, (plaintext.count + Self.maximumPlaintext - 1) / Self.maximumPlaintext)
        output.reserveCapacity(output.count + plaintext.count + records * (2 + NoiseKK.tagLength))
        do {
            var offset = plaintext.startIndex
            repeat {
                let end = plaintext.index(offset, offsetBy: min(Self.maximumPlaintext, plaintext.endIndex - offset))
                // Chunk plus tag is at most 65535, so it fits the two-byte prefix; written big-endian
                // in one append (two single-byte appends each went through `replaceSubrange`).
                let prefix = UInt16(end - offset + NoiseKK.tagLength).bigEndian
                withUnsafeBytes(of: prefix) { output.append(contentsOf: $0) }
                try link.seal(plaintext[offset..<end], appendingTo: &output)
                offset = end
            } while offset < plaintext.endIndex
        } catch {
            output.removeSubrange(mark..<output.endIndex)
            throw error
        }
    }

    /// Feeds received stream bytes; returns the plaintext of every complete record. The
    /// first bad record fails the decoder for good: a failed open does not advance the
    /// nonce, so without this a record after a rejected one could still be delivered.
    public mutating func decode(_ bytes: Data) throws -> [Data] {
        guard !failed else { throw NoiseError.wrongState }
        do {
            return try decodeRecords(bytes)
        } catch {
            failed = true
            buffer = Data()
            throw error
        }
    }

    /// Records are parsed in place behind a read index and opened from views of the input.
    /// `buffer` only ever holds one partial record: the unparsed tail of a read (less than one
    /// record), and then only the bytes of later reads that belong to that record.
    ///
    /// - A record that arrives whole within one read is opened straight from `bytes`, never
    ///   copied, including the records that follow a held one in the same read.
    /// - A record split over reads is copied once into `buffer`, which is reserved for the whole
    ///   record when its two-byte length is known (capped at `maximumBuffered`), so the reads that
    ///   complete it append in place. The read that completes it contributes only the bytes the
    ///   record still lacks; the old code appended that whole read, which overran the reservation
    ///   and moved the record (about 64 KiB) to a larger allocation whenever the next record began
    ///   in the same read.
    /// - Once that record is opened, `buffer` is emptied but keeps its storage (at most about one
    ///   record), so the next split record reuses it instead of allocating and freeing up to
    ///   65537 bytes each time. `decode` drops it when the codec fails.
    ///
    /// Same checks in the same order as before: the bound on held plus new bytes, then each
    /// length as soon as its two bytes are present, then each record's tag, in stream order.
    private mutating func decodeRecords(_ bytes: Data) throws -> [Data] {
        guard buffer.count + bytes.count <= maximumBuffered else { throw NoiseError.messageTooLarge }
        var records: [Data] = []
        var cursor = bytes.startIndex
        if !buffer.isEmpty {
            // Finish the held record from the front of `bytes`, taking no more than it lacks.
            if buffer.count == 1 {
                guard cursor < bytes.endIndex else { return records }
                buffer.append(bytes[cursor])
                cursor += 1
                // The length is complete only now: check it, then reserve for the whole record.
                let declared = try Self.recordSize(buffer, at: buffer.startIndex)
                buffer.reserveCapacity(min(declared, maximumBuffered))
            }
            // Checked when its second byte arrived (above, or before the tail was kept).
            let size = try Self.recordSize(buffer, at: buffer.startIndex)
            let take = min(size - buffer.count, bytes.endIndex - cursor)
            buffer.append(bytes[cursor..<(cursor + take)])
            cursor += take
            guard buffer.count == size else { return records } // Still partial: all of `bytes` is held.
            records.append(try link.open(buffer[(buffer.startIndex + 2)..<buffer.endIndex]))
            buffer.removeAll(keepingCapacity: true)
        }
        var needed = 0
        while bytes.endIndex - cursor >= 2 {
            needed = try Self.recordSize(bytes, at: cursor)
            guard bytes.endIndex - cursor >= needed else { break }
            records.append(try link.open(bytes[(cursor + 2)..<(cursor + needed)]))
            cursor += needed
            needed = 0
        }
        if cursor < bytes.endIndex {
            // Less than one record is left (`buffer` is empty here): copy it, so the caller's
            // bytes are never retained, into storage reserved for its whole record when the
            // length is known.
            buffer.reserveCapacity(max(bytes.endIndex - cursor, min(needed, maximumBuffered)))
            buffer.append(bytes[cursor...])
        }
        return records
    }

    /// The size on the wire (prefix included) of the record whose two-byte length starts at
    /// `index`. A length below the 16-byte tag can never open.
    private static func recordSize(_ data: Data, at index: Int) throws -> Int {
        let length = Int(data[index]) << 8 | Int(data[index + 1])
        guard length >= 16 else { throw NoiseError.invalidMessage }
        return 2 + length
    }
}
