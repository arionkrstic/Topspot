import Foundation
import XCTest
import TopspotCore

// EFFICIENCY.md, "Data copy forms, follow-ups": `BLECreditGrant.decode` reads its bytes in place
// (no `[UInt8]` per grant) and `ControlCodec.encode` builds one storage of the final size. These
// tests pin the bytes, the check order and the errors, so the rewrite is byte-for-byte the old
// behaviour, including for a `Data` slice that does not start at index 0.

/// `bytes` placed at index `offset` of a larger buffer, as a slice whose `startIndex` is `offset`.
private func copyFixSlice(_ bytes: [UInt8], offset: Int) -> Data {
    let backing = Data(repeating: 0xEE, count: offset) + Data(bytes) + Data(repeating: 0xEE, count: 3)
    let slice = backing[(backing.startIndex + offset)..<(backing.startIndex + offset + bytes.count)]
    return slice
}

private func copyFixDecodeError(_ data: Data, file: StaticString = #filePath, line: UInt = #line) -> BLEFlowError? {
    do {
        _ = try BLECreditGrant.decode(data)
        XCTFail("decoded although it should not", file: file, line: line)
        return nil
    } catch {
        return error as? BLEFlowError
    }
}

final class CopyFixTests: XCTestCase {
    // MARK: BLECreditGrant.decode

    func testGrantEncodedBytesArePinned() {
        let grant = BLECreditGrant(limit: 0x0102_0304_0506_0708)
        XCTAssertEqual([UInt8](grant.encoded()), [0xC7, 0x01, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
    }

    func testGrantDecodesFromIndexZeroAndFromSlices() throws {
        let limits: [UInt64] = [0, 1, 0xff, 0x100, 0xffff_ffff, 0x1_0000_0000, 0x0102_0304_0506_0708, UInt64.max - 1, UInt64.max]
        for limit in limits {
            let encoded = BLECreditGrant(limit: limit).encoded()
            XCTAssertEqual(encoded.startIndex, 0)
            XCTAssertEqual(try BLECreditGrant.decode(encoded).limit, limit)
            for offset in [1, 3, 17, 100] {
                let slice = copyFixSlice([UInt8](encoded), offset: offset)
                XCTAssertEqual(slice.startIndex, offset, "the slice does not start at 0")
                XCTAssertEqual(try BLECreditGrant.decode(slice).limit, limit, "limit \(limit) at offset \(offset)")
            }
        }
    }

    func testGrantDecodeErrorsAndTheirOrder() {
        let good = [UInt8](BLECreditGrant(limit: 42).encoded())
        for offset in [0, 5] {
            func data(_ bytes: [UInt8]) -> Data { offset == 0 ? Data(bytes) : copyFixSlice(bytes, offset: offset) }
            // Size first: longer than 10 is too large whatever the bytes say.
            XCTAssertEqual(copyFixDecodeError(data(good + [0])), .creditMessageTooLarge(11))
            XCTAssertEqual(copyFixDecodeError(data([0x00, 0x09] + good)), .creditMessageTooLarge(12))
            // Then length and kind together.
            XCTAssertEqual(copyFixDecodeError(data([])), .malformedCreditMessage)
            XCTAssertEqual(copyFixDecodeError(data([0xC7])), .malformedCreditMessage)
            XCTAssertEqual(copyFixDecodeError(data(Array(good.prefix(9)))), .malformedCreditMessage)
            var wrongKind = good
            wrongKind[0] = BLEControlKind.application
            XCTAssertEqual(copyFixDecodeError(data(wrongKind)), .malformedCreditMessage)
            // A wrong kind is reported before a wrong version.
            wrongKind[1] = 9
            XCTAssertEqual(copyFixDecodeError(data(wrongKind)), .malformedCreditMessage)
            // Then the version, with the byte that was read.
            var wrongVersion = good
            wrongVersion[1] = 2
            XCTAssertEqual(copyFixDecodeError(data(wrongVersion)), .unsupportedCreditVersion(2))
            wrongVersion[1] = 0
            XCTAssertEqual(copyFixDecodeError(data(wrongVersion)), .unsupportedCreditVersion(0))
        }
    }

    // MARK: ControlCodec.encode

    /// `[version 1][sorted-keys JSON]`; enum cases use Swift's synthesized form,
    /// `{"case":{"_0":{...}}}`, and a case with no value `{"case":{}}`.
    private func copyFixExpected(_ json: String) -> Data { Data([1]) + Data(json.utf8) }

    func testControlEncodingBytesArePinned() throws {
        let cases: [(ControlMessage, String)] = [
            (.goodbye, #"{"goodbye":{}}"#),
            (.ping(ControlPing(id: 7)), #"{"ping":{"_0":{"id":7}}}"#),
            (.pong(ControlPing(id: 4_000_000_000)), #"{"pong":{"_0":{"id":4000000000}}}"#),
            (.settings(SessionSettings()), #"{"settings":{"_0":{"mode":"auto","requireCellularEgress":true}}}"#),
            (.proposeMode(ModeProposal(id: 9, mode: .peerWiFiOnly, transport: .peerWiFi)),
             #"{"proposeMode":{"_0":{"id":9,"mode":"peerWiFiOnly","transport":"peerWiFi"}}}"#),
            (.modeDecision(ModeDecision(proposalID: 3, accepted: false)),
             #"{"modeDecision":{"_0":{"accepted":false,"proposalID":3}}}"#),
            (.modeDecision(ModeDecision(proposalID: 3, accepted: true, reason: "busy")),
             #"{"modeDecision":{"_0":{"accepted":true,"proposalID":3,"reason":"busy"}}}"#),
            (.gatewayStatus(GatewayStatus(cellularAvailable: false)), #"{"gatewayStatus":{"_0":{"cellularAvailable":false}}}"#),
            (.capabilities(CapabilityAdvert(dataTransports: [.bluetooth])),
             #"{"capabilities":{"_0":{"dataTransports":["bluetooth"],"features":7,"protocolVersion":1}}}"#),
            (.capabilities(CapabilityAdvert(dataTransports: [.usb], features: [])),
             #"{"capabilities":{"_0":{"dataTransports":["usb"],"protocolVersion":1}}}"#),
            (.gatewayDemand(GatewayDemandReport(queuedBytes: 4_096, oldestQueuedAgeMilliseconds: 250,
                                                bytesFromInternet: 123_456, spanMilliseconds: 1_000)),
             #"{"gatewayDemand":{"_0":{"age":250,"down":123456,"q":4096,"span":1000,"v":1}}}"#),
        ]
        for (message, json) in cases {
            let encoded = try ControlCodec.encode(message)
            XCTAssertEqual(encoded, copyFixExpected(json), json)
            XCTAssertEqual(encoded.startIndex, 0)
            XCTAssertEqual(encoded.first, 1, "the version byte comes first")
            XCTAssertEqual(try ControlCodec.decode(encoded), message)
            // Equal values give equal bytes.
            XCTAssertEqual(try ControlCodec.encode(message), encoded)
        }
    }

    func testControlEncodingMatchesVersionThenJSON() throws {
        // The old form, built independently: a one-byte array, then the JSON appended.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let messages: [ControlMessage] = [
            .goodbye,
            .capabilities(CapabilityAdvert(dataTransports: Set(TransportKind.allCases))),
            .modeDecision(ModeDecision(proposalID: 1, accepted: false, reason: String(repeating: "r", count: 200))),
        ]
        for message in messages {
            var old = Data([UInt8(ControlCodec.version)])
            old.append(try encoder.encode(message))
            XCTAssertEqual(try ControlCodec.encode(message), old)
        }
    }

    func testControlEncodingStillRefusesOversizeMessages() {
        // 4096 bytes encoded is the bound; one byte more is refused with the full length.
        let prefix = #"{"modeDecision":{"_0":{"accepted":false,"proposalID":1,"reason":""#
        let suffix = #""}}}"#
        let fill = ControlCodec.maximumEncodedLength - 1 - prefix.utf8.count - suffix.utf8.count
        let atBound = ControlMessage.modeDecision(ModeDecision(proposalID: 1, accepted: false,
                                                               reason: String(repeating: "x", count: fill)))
        XCTAssertEqual(try ControlCodec.encode(atBound).count, ControlCodec.maximumEncodedLength)
        let over = ControlMessage.modeDecision(ModeDecision(proposalID: 1, accepted: false,
                                                            reason: String(repeating: "x", count: fill + 1)))
        XCTAssertThrowsError(try ControlCodec.encode(over)) {
            XCTAssertEqual($0 as? ControlCodecError, .tooLarge(ControlCodec.maximumEncodedLength + 1))
        }
    }
}
