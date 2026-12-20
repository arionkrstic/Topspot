import Foundation

/// Identity of a paired device. Opaque, random per pairing; never a hardware identifier.
public struct PeerID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let raw: String
    public init(_ raw: String) { self.raw = raw }
    public var description: String { raw }
}

/// Optional control-plane features one end supports, advertised in `CapabilityAdvert`.
///
/// This is how the control protocol grows without breaking older peers: a message that an
/// older build cannot decode would end its control link, so a sender uses a newer message
/// only once the peer has advertised the feature that names it. Unknown bits are carried and
/// ignored. A peer whose advert has no feature field supports none of these.
public struct ControlFeatures: OptionSet, Codable, Hashable, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    /// The gateway may send `ControlMessage.gatewayDemand` (version 1 layout).
    public static let gatewayDemand = ControlFeatures(rawValue: 1 << 0)
    /// The gateway answers `ControlMessage.ping` with `ControlMessage.pong`.
    public static let controlPing = ControlFeatures(rawValue: 1 << 1)
    /// BLE credit grants travel sealed in this control session, and plaintext grants on the
    /// radio are refused (`BLECreditMode.sealed`, docs/SECURITY.md gap 2). Used only when both
    /// ends advertise it; a sealed grant is control plaintext starting 0xC7, which an older
    /// build would fail to decode.
    public static let sealedCredit = ControlFeatures(rawValue: 1 << 2)

    /// A gateway may report loss of a bound peer Wi-Fi path on this control link.
    public static let peerLossNotice = ControlFeatures(rawValue: 1 << 3)

    /// Everything this build supports.
    public static let supported: ControlFeatures = [.gatewayDemand, .controlPing, .sealedCredit, .peerLossNotice]
}

/// What one end can carry data on, sent over BLE control after authentication.
public struct CapabilityAdvert: Codable, Equatable, Sendable {
    public var protocolVersion: Int
    public var dataTransports: Set<TransportKind>
    /// Optional control features this end supports. Encoded only when non-empty, so an advert
    /// without features is byte-for-byte the version 1 advert older builds send; older builds
    /// ignore the extra key when it is present.
    public var features: ControlFeatures

    public init(protocolVersion: Int = ControlCodec.version, dataTransports: Set<TransportKind>,
                features: ControlFeatures = .supported) {
        self.protocolVersion = protocolVersion
        self.dataTransports = dataTransports
        self.features = features
    }

    private enum CodingKeys: String, CodingKey {
        case protocolVersion, dataTransports, features
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        protocolVersion = try container.decode(Int.self, forKey: .protocolVersion)
        dataTransports = try container.decode(Set<TransportKind>.self, forKey: .dataTransports)
        features = try container.decodeIfPresent(ControlFeatures.self, forKey: .features) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(protocolVersion, forKey: .protocolVersion)
        try container.encode(dataTransports, forKey: .dataTransports)
        if !features.isEmpty { try container.encode(features, forKey: .features) }
    }
}

/// Settings the client synchronizes to the gateway. Small and explicit by design.
public struct SessionSettings: Codable, Equatable, Sendable {
    public var mode: DataMode
    /// Require cellular egress on the gateway. Topspot never falls back to other
    /// gateway networks silently; this stays true unless the user changes it.
    public var requireCellularEgress: Bool
    public init(mode: DataMode = .auto, requireCellularEgress: Bool = true) {
        self.mode = mode
        self.requireCellularEgress = requireCellularEgress
    }
}

/// A client's request to carry data on one transport under one mode.
public struct ModeProposal: Codable, Equatable, Sendable {
    public var id: UInt32
    public var mode: DataMode
    public var transport: TransportKind
    public init(id: UInt32, mode: DataMode, transport: TransportKind) {
        self.id = id
        self.mode = mode
        self.transport = transport
    }
}

/// The gateway's answer. Accepting means it is ready to receive that data path.
public struct ModeDecision: Codable, Equatable, Sendable {
    public var proposalID: UInt32
    public var accepted: Bool
    public var reason: String?
    public init(proposalID: UInt32, accepted: Bool, reason: String? = nil) {
        self.proposalID = proposalID
        self.accepted = accepted
        self.reason = reason
    }
}

/// Coarse gateway state reported over control. No destinations or payload data.
public struct GatewayStatus: Codable, Equatable, Sendable {
    public var cellularAvailable: Bool
    /// Correlates a phone-side peer loss with the exact accepted proposal. Absent on
    /// ordinary status, older peers, and links inherited across control reauthentication.
    public var lostPeerProposalID: UInt32?
    public init(cellularAvailable: Bool, lostPeerProposalID: UInt32? = nil) {
        self.cellularAvailable = cellularAvailable
        self.lostPeerProposalID = lostPeerProposalID
    }
}

/// Gateway-side demand for one client, sent by the gateway over BLE control (D16).
///
/// The Mac's own counters cannot show more download than the current link delivers, and
/// cannot see what waits on the iPhone. This report adds what only the gateway knows: bytes
/// queued toward the Mac on the active link, how long the oldest of them has waited, and the
/// cumulative bytes received from the Internet for this client. Bytes and times only: no
/// destinations, addresses or payload.
///
/// Wire layout version 1, sent only to a client that advertised `ControlFeatures.gatewayDemand`.
/// Every field is bounded; a decoder rejects any other version and any value out of range, so
/// a hostile or broken peer cannot inject absurd demand. A different layout gets a new feature
/// bit rather than a silent change of meaning. The memberwise initializer clamps, so anything
/// this build encodes also decodes.
public struct GatewayDemandReport: Codable, Equatable, Sendable {
    public static let version: UInt8 = 1
    public static let maximumQueuedBytes: UInt32 = 1 << 30
    public static let maximumAgeMilliseconds: UInt32 = 3_600_000
    public static let maximumSpanMilliseconds: UInt32 = 60_000
    /// Largest counter value; integers up to here are exact in every JSON implementation.
    public static let maximumCounter: UInt64 = (1 << 53) - 1

    /// Bytes queued on the gateway toward the client on the active data link, now.
    public let queuedBytes: UInt32
    /// Age of the oldest queued byte, now, in milliseconds; 0 when the queue is empty.
    public let oldestQueuedAgeMilliseconds: UInt32
    /// Cumulative bytes received from the Internet for this client. Only differences between
    /// consecutive reports mean anything; a value below the previous one starts a new series.
    public let bytesFromInternet: UInt64
    /// Gateway-clock milliseconds over which `bytesFromInternet` grew since the previous
    /// report: the rate is the counter difference divided by this. 0 when the gateway cannot
    /// say (the first report of a series, or after a gap), in which case no rate is derived.
    public let spanMilliseconds: UInt32

    public init(queuedBytes: UInt32, oldestQueuedAgeMilliseconds: UInt32, bytesFromInternet: UInt64,
                spanMilliseconds: UInt32) {
        let queued = min(queuedBytes, Self.maximumQueuedBytes)
        self.queuedBytes = queued
        self.oldestQueuedAgeMilliseconds = queued == 0 ? 0 : min(oldestQueuedAgeMilliseconds, Self.maximumAgeMilliseconds)
        self.bytesFromInternet = min(bytesFromInternet, Self.maximumCounter)
        self.spanMilliseconds = spanMilliseconds > Self.maximumSpanMilliseconds ? 0 : spanMilliseconds
    }

    public var oldestQueuedAge: TimeInterval { Double(oldestQueuedAgeMilliseconds) / 1000 }
    public var span: TimeInterval { Double(spanMilliseconds) / 1000 }

    // Short keys: this goes over BLE once a second while demand changes.
    private enum CodingKeys: String, CodingKey {
        case version = "v"
        case queuedBytes = "q"
        case oldestQueuedAgeMilliseconds = "age"
        case bytesFromInternet = "down"
        case spanMilliseconds = "span"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(UInt8.self, forKey: .version)
        let queued = try container.decode(UInt32.self, forKey: .queuedBytes)
        let age = try container.decode(UInt32.self, forKey: .oldestQueuedAgeMilliseconds)
        let counter = try container.decode(UInt64.self, forKey: .bytesFromInternet)
        let span = try container.decode(UInt32.self, forKey: .spanMilliseconds)
        guard version == Self.version,
              queued <= Self.maximumQueuedBytes,
              age <= Self.maximumAgeMilliseconds,
              queued > 0 || age == 0,
              counter <= Self.maximumCounter,
              span <= Self.maximumSpanMilliseconds else {
            throw DecodingError.dataCorrupted(DecodingError.Context(
                codingPath: decoder.codingPath, debugDescription: "gateway demand report out of range"))
        }
        self.queuedBytes = queued
        self.oldestQueuedAgeMilliseconds = age
        self.bytesFromInternet = counter
        self.spanMilliseconds = span
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.version, forKey: .version)
        try container.encode(queuedBytes, forKey: .queuedBytes)
        try container.encode(oldestQueuedAgeMilliseconds, forKey: .oldestQueuedAgeMilliseconds)
        try container.encode(bytesFromInternet, forKey: .bytesFromInternet)
        try container.encode(spanMilliseconds, forKey: .spanMilliseconds)
    }
}

/// A BLE control round-trip probe. The client sends `ping`; the gateway echoes the identifier
/// in `pong`. It carries no user data and is sent only to a gateway that advertised
/// `ControlFeatures.controlPing`.
public struct ControlPing: Codable, Equatable, Sendable {
    public var id: UInt32
    public init(id: UInt32) { self.id = id }
}

/// Messages carried on the BLE control channel. Data-plane framing is separate.
///
/// `gatewayDemand`, `ping` and `pong` are additions to version 1: each is sent only to a peer
/// that advertised the matching `ControlFeatures`, because an older peer cannot decode them
/// and would end the control link.
public enum ControlMessage: Codable, Equatable, Sendable {
    case capabilities(CapabilityAdvert)
    case settings(SessionSettings)
    case proposeMode(ModeProposal)
    case modeDecision(ModeDecision)
    case gatewayStatus(GatewayStatus)
    case goodbye
    /// Gateway → client: demand only the gateway can see.
    case gatewayDemand(GatewayDemandReport)
    /// Client → gateway: measure BLE control round-trip time.
    case ping(ControlPing)
    /// Gateway → client: the answer to `ping`, with the same identifier.
    case pong(ControlPing)
}

/// The module's one JSON encoder (sorted keys, so equal values give equal bytes) and decoder,
/// made once instead of per control message (P2.2). Neither is configured after creation, and
/// neither keeps state between calls.
enum TopspotJSON {
    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
    static let decoder = JSONDecoder()
}

public enum ControlCodecError: Error, Equatable {
    case empty, tooLarge(Int), unsupportedVersion(UInt8), malformed
}

/// Versioned control encoding: `[version:1][JSON]`. Size-bounded before parsing so a
/// hostile peer cannot make the decoder allocate without limit. Fragmentation to the
/// BLE write length is the BLE adapter's job.
public enum ControlCodec {
    public static let version: Int = 1
    public static let maximumEncodedLength = 4096

    public static func encode(_ message: ControlMessage) throws -> Data {
        // One storage of the final size: the version byte, then the JSON (no array literal, and
        // no growth from a one-byte inline value; EFFICIENCY.md, Data copy forms, follow-ups).
        var versionByte = UInt8(version)
        let json = try TopspotJSON.encoder.encode(message)
        var data = Data(capacity: 1 + json.count)
        data.append(&versionByte, count: 1)
        data.append(json)
        guard data.count <= maximumEncodedLength else { throw ControlCodecError.tooLarge(data.count) }
        return data
    }

    public static func decode(_ data: Data) throws -> ControlMessage {
        guard let first = data.first else { throw ControlCodecError.empty }
        guard data.count <= maximumEncodedLength else { throw ControlCodecError.tooLarge(data.count) }
        guard Int(first) == version else { throw ControlCodecError.unsupportedVersion(first) }
        do {
            return try TopspotJSON.decoder.decode(ControlMessage.self, from: data.dropFirst())
        } catch {
            throw ControlCodecError.malformed
        }
    }
}
