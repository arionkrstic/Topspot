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
    /// Scratch storage in which every record is opened: a record split over reads collects here, and
    /// a record that arrives whole is copied here first (P2.1 fifth pass). A record sits behind
    /// `headroom` bytes; the partial record's bytes so far start there, `held` of them. The rest is
    /// a nonce, zeros or stale ciphertext from earlier records and is never read. Its `count` is
    /// its usable size, not the bytes held (see `decodeRecords`).
    private var buffer = Data()
    /// Bytes in front of a record in `buffer`: its two-byte length then sits at 10..<12 and its
    /// sealed bytes start at 12, where ChaChaPoly's combined form (nonce, ciphertext, tag) has them,
    /// so once the record is complete its nonce is written over the front and it is opened in place
    /// (`NoiseTransport.open(sealedAfterNonceIn:count:)`).
    private static let headroom = NoiseKK.nonceLength - 2
    /// Bytes of the partial record in `buffer`, after `headroom` (`bufferedBytes`).
    private var held = 0
    /// The partial record's size on the wire, prefix included, once both length bytes are held
    /// (and checked); 0 while only one is.
    private var heldSize = 0
    private var failed = false
    public let maximumBuffered: Int

    public init(link: NoiseTransport, maximumBuffered: Int = 4 * 65_537) {
        self.link = link
        self.maximumBuffered = maximumBuffered
    }

    public var bufferedBytes: Int { held }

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
                // in one append (two single-byte appends each went through `replaceSubrange`). The
                // pointer form goes straight to `Data`'s block copy; `append(contentsOf:)` with the
                // raw buffer reached the same copy through an `as? ContiguousBytes` cast and an
                // existential call (EFFICIENCY.md, Data copy forms, #30).
                let length = UInt16(end - offset + NoiseKK.tagLength)
                let prefix = (UInt8(truncatingIfNeeded: length >> 8), UInt8(truncatingIfNeeded: length))
                withUnsafeBytes(of: prefix) { output.append($0.baseAddress!.assumingMemoryBound(to: UInt8.self), count: 2) }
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
            held = 0
            heldSize = 0
            throw error
        }
    }

    /// Records are parsed in place behind a read index; each is opened from `buffer`, where its
    /// sealed bytes sit after room for the nonce, as swift-crypto's combined form.
    ///
    /// - A record that arrives whole within one read has its sealed bytes copied once from `bytes`
    ///   into `buffer` (not its length, which the nonce replaces) and is opened there, as a split
    ///   record is, so both paths allocate the same per record. Opened from a view of `bytes`,
    ///   swift-crypto copied it into a `Data` grown from the 12-byte nonce (a small allocation, then
    ///   one of about 1.25 times the record); see P2.1 fifth pass for why that was traded for this
    ///   in-cache copy.
    /// - A record split over reads is copied once into `buffer`, sized for the whole record when
    ///   its two-byte length is known (capped at `maximumBuffered`). The read that completes it
    ///   contributes only the bytes the record still lacks.
    /// - `buffer` is scratch storage that keeps its size for the life of the codec (at most about
    ///   one record plus `headroom`), with `held` counting the bytes of the partial record in it.
    ///   Emptying a `Data` does not keep its storage: `removeAll(keepingCapacity: true)`, `count = 0`
    ///   and `removeSubrange` on a `Data` that starts at index 0 all become the empty representation
    ///   and free it (swift-foundation `_Representation.replaceSubrange`), so the earlier "emptied
    ///   but keeps its storage" buffer allocated and freed up to 69632 bytes per split record. Now
    ///   nothing is allocated per record once the codec has held or opened one of that size.
    ///   `decode` drops the storage when the codec fails.
    /// - Only one record is ever in `buffer`: the loop below runs once no record is held (any held
    ///   record was completed and opened first), and the tail is copied in after it.
    /// - A copy of the codec shares `buffer` until one of them writes; every write goes through
    ///   `withUnsafeMutableBytes`, which copies shared storage first, so copies stay independent.
    ///
    /// Same checks in the same order as before: the bound on held plus new bytes, then each
    /// length as soon as its two bytes are present, then each record's tag, in stream order. A
    /// one-read record is no larger than the read, so `buffer` never grows past `headroom` plus
    /// `min(65537, maximumBuffered)` bytes.
    private mutating func decodeRecords(_ bytes: Data) throws -> [Data] {
        guard held + bytes.count <= maximumBuffered else { throw NoiseError.messageTooLarge }
        var records: [Data] = [] // The empty array is a shared constant: no allocation on a read that completes nothing.
        var cursor = bytes.startIndex
        if held > 0 {
            // Finish the held record from the front of `bytes`, taking no more than it lacks.
            if heldSize == 0 {
                // Only the first length byte is held. The length is complete with the first byte
                // of this read: check it, then size the storage for the whole record. That byte is
                // copied below with the rest (`take` counts from it).
                guard cursor < bytes.endIndex else { return records }
                heldSize = try Self.recordSize(buffer[buffer.startIndex + Self.headroom], bytes[cursor])
            }
            let size = heldSize
            let take = min(size - held, bytes.endIndex - cursor)
            hold(bytes, cursor..<(cursor + take), reserving: min(size, maximumBuffered))
            cursor += take
            guard held == size else { return records } // Still partial: all of `bytes` is held.
            records.append(try link.open(sealedAfterNonceIn: &buffer, count: size - 2))
            held = 0
            heldSize = 0
        }
        var needed = 0
        while bytes.endIndex - cursor >= 2 {
            needed = try Self.recordSize(bytes[cursor], bytes[cursor + 1])
            guard bytes.endIndex - cursor >= needed else { break }
            copy(bytes, (cursor + 2)..<(cursor + needed), to: Self.headroom + 2, reserving: needed)
            records.append(try link.open(sealedAfterNonceIn: &buffer, count: needed - 2))
            cursor += needed
            needed = 0
        }
        if cursor < bytes.endIndex {
            // Less than one record is left (nothing is held here): copy it, so the caller's bytes
            // are never retained, into storage sized for its whole record when the length is
            // known (`needed`, checked in the loop; 0 for a single byte).
            hold(bytes, cursor..<bytes.endIndex, reserving: min(needed, maximumBuffered))
            heldSize = needed
        }
        return records
    }

    /// Appends `bytes[range]` to the held bytes (`copy`, after `headroom` and the `held` bytes
    /// already there).
    private mutating func hold(_ bytes: Data, _ range: Range<Int>, reserving size: Int) {
        guard !range.isEmpty else { return }
        copy(bytes, range, to: Self.headroom + held, reserving: size)
        held += range.count
    }

    /// Copies `bytes[range]` into `buffer` at `offset`, first growing `buffer` to `headroom + size`
    /// bytes (or to what the copy needs, if more) when it is smaller. It never shrinks, so a link
    /// that has held or opened a record of some size copies the next one in without allocating.
    private mutating func copy(_ bytes: Data, _ range: Range<Int>, to offset: Int, reserving size: Int) {
        let end = offset + range.count
        let target = max(Self.headroom + size, end)
        if buffer.count < target {
            // Exact on first use (page-rounded above 16 KiB); `count` zero-fills the new bytes.
            buffer.reserveCapacity(target)
            buffer.count = target
        }
        let from = range.lowerBound - bytes.startIndex, count = range.count
        buffer.withUnsafeMutableBytes { (scratch: UnsafeMutableRawBufferPointer) in
            bytes.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
                UnsafeMutableRawBufferPointer(rebasing: scratch[offset..<end])
                    .copyMemory(from: UnsafeRawBufferPointer(rebasing: source[from..<(from + count)]))
            }
        }
    }

    /// The size on the wire (prefix included) of a record whose two-byte length is `high`, `low`.
    /// A length below the 16-byte tag can never open.
    private static func recordSize(_ high: UInt8, _ low: UInt8) throws -> Int {
        let length = Int(high) << 8 | Int(low)
        guard length >= 16 else { throw NoiseError.invalidMessage }
        return 2 + length
    }
}
