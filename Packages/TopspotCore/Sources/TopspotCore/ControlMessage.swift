import Foundation

/// Identity of a paired device. Opaque, random per pairing; never a hardware identifier.
public struct PeerID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let raw: String
    public init(_ raw: String) { self.raw = raw }
    public var description: String { raw }
}

/// What one end can carry data on, sent over BLE control after authentication.
public struct CapabilityAdvert: Codable, Equatable, Sendable {
    public var protocolVersion: Int
    public var dataTransports: Set<TransportKind>
    public init(protocolVersion: Int = ControlCodec.version, dataTransports: Set<TransportKind>) {
        self.protocolVersion = protocolVersion
        self.dataTransports = dataTransports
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
    public init(cellularAvailable: Bool) { self.cellularAvailable = cellularAvailable }
}

/// Messages carried on the BLE control channel. Data-plane framing is separate.
public enum ControlMessage: Codable, Equatable, Sendable {
    case capabilities(CapabilityAdvert)
    case settings(SessionSettings)
    case proposeMode(ModeProposal)
    case modeDecision(ModeDecision)
    case gatewayStatus(GatewayStatus)
    case goodbye
}

public enum ControlCodecError: Error, Equatable {
    case empty
    case tooLarge(Int)
    case unsupportedVersion(UInt8)
    case malformed
}

/// Versioned control encoding: `[version:1][JSON]`. Size-bounded before parsing so a
/// hostile peer cannot make the decoder allocate without limit. Fragmentation to the
/// BLE write length is the BLE adapter's job.
public enum ControlCodec {
    public static let version: Int = 1
    public static let maximumEncodedLength = 4096

    public static func encode(_ message: ControlMessage) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = Data([UInt8(version)])
        data.append(try encoder.encode(message))
        guard data.count <= maximumEncodedLength else { throw ControlCodecError.tooLarge(data.count) }
        return data
    }

    public static func decode(_ data: Data) throws -> ControlMessage {
        guard let first = data.first else { throw ControlCodecError.empty }
        guard data.count <= maximumEncodedLength else { throw ControlCodecError.tooLarge(data.count) }
        guard Int(first) == version else { throw ControlCodecError.unsupportedVersion(first) }
        do {
            return try JSONDecoder().decode(ControlMessage.self, from: data.dropFirst())
        } catch {
            throw ControlCodecError.malformed
        }
    }
}
