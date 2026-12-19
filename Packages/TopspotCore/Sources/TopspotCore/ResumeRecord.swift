import Foundation

/// One stream's position for session continuity (M1), mirroring the inherited
/// `MuxStreamState`: stream ID, bytes received so far, and whether its end arrived.
public struct StreamPosition: Codable, Equatable, Hashable, Sendable {
    public var i: UInt32
    public var r: UInt64
    public var f: Bool
    public init(i: UInt32, r: UInt64, f: Bool) { self.i = i; self.r = r; self.f = f }
}

public enum ResumeRecordError: Error, Equatable, Sendable {
    case notAResumeRecord
    case tooManyStreams(Int)
    case duplicateStream(UInt32)
    case malformed
}

/// The first sealed record on a data link that continues an existing mux: the sender's
/// stream positions, taken after its previous link was detached so nothing more can
/// arrive on it. The iPhone sends first; the Mac resumes with them and answers with its
/// own; then the iPhone resumes. Because the link is bound to the same control session
/// (D08), a link from another session can never present positions for this one.
public enum ResumeRecord {
    public static let marker = Data("TSR1".utf8)
    public static let maximumStreams = 8192

    public static func encode(_ positions: [StreamPosition]) throws -> Data {
        guard positions.count <= maximumStreams else { throw ResumeRecordError.tooManyStreams(positions.count) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return marker + (try encoder.encode(positions.sorted { $0.i < $1.i }))
    }

    public static func isResumeRecord(_ record: Data) -> Bool { record.starts(with: marker) }

    public static func decode(_ record: Data) throws -> [StreamPosition] {
        guard isResumeRecord(record) else { throw ResumeRecordError.notAResumeRecord }
        let body = record.dropFirst(marker.count)
        guard let positions = try? JSONDecoder().decode([StreamPosition].self, from: Data(body)) else {
            throw ResumeRecordError.malformed
        }
        guard positions.count <= maximumStreams else { throw ResumeRecordError.tooManyStreams(positions.count) }
        var seen = Set<UInt32>()
        for position in positions where !seen.insert(position.i).inserted {
            throw ResumeRecordError.duplicateStream(position.i)
        }
        return positions
    }
}
