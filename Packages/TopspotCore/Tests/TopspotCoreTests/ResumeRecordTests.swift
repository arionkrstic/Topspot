import Foundation
import XCTest
import TopspotCore

final class ResumeRecordTests: XCTestCase {
    func testRoundTripSortsByStream() throws {
        let positions = [StreamPosition(i: 5, r: 70_000, f: false), StreamPosition(i: 1, r: 12, f: true),
                         StreamPosition(i: 3, r: 1 << 40, f: false)]
        let record = try ResumeRecord.encode(positions)
        XCTAssertTrue(ResumeRecord.isResumeRecord(record))
        XCTAssertEqual(try ResumeRecord.decode(record), positions.sorted { $0.i < $1.i })
        XCTAssertEqual(try ResumeRecord.decode(try ResumeRecord.encode([])), [])
    }

    func testRejectsForeignDuplicateAndOversizeRecords() {
        XCTAssertThrowsError(try ResumeRecord.decode(Data("GET / HTTP/1.1".utf8))) {
            XCTAssertEqual($0 as? ResumeRecordError, .notAResumeRecord)
        }
        XCTAssertThrowsError(try ResumeRecord.decode(ResumeRecord.marker + Data("{".utf8))) {
            XCTAssertEqual($0 as? ResumeRecordError, .malformed)
        }
        let duplicate = ResumeRecord.marker + Data(#"[{"f":false,"i":7,"r":1},{"f":true,"i":7,"r":2}]"#.utf8)
        XCTAssertThrowsError(try ResumeRecord.decode(duplicate)) {
            XCTAssertEqual($0 as? ResumeRecordError, .duplicateStream(7))
        }
        let many = (0..<UInt32(ResumeRecord.maximumStreams + 1)).map { StreamPosition(i: $0, r: 0, f: false) }
        XCTAssertThrowsError(try ResumeRecord.encode(many)) {
            XCTAssertEqual($0 as? ResumeRecordError, .tooManyStreams(ResumeRecord.maximumStreams + 1))
        }
    }

    func testFieldNamesMatchTheInheritedMuxState() throws {
        // MuxStreamState encodes as {"f","i","r"}; the bridge converts field by field.
        let record = try ResumeRecord.encode([StreamPosition(i: 2, r: 9, f: true)])
        XCTAssertEqual(String(decoding: record.dropFirst(ResumeRecord.marker.count), as: UTF8.self), #"[{"f":true,"i":2,"r":9}]"#)
    }
}
