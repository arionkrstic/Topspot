import Foundation
import XCTest
import TopspotCore

/// Pins each mode's transports. `allowedTransports` is derived from `preference` (Q1.5), so this
/// keeps both, and the rule that Auto never carries data over USB, from changing silently.
final class DataModeTransportsTests: XCTestCase {
    func testEachModeAllowsExactlyItsPreferredTransports() {
        let expected: [DataMode: [TransportKind]] = [
            .auto: [.peerWiFi, .bluetooth],
            .bluetoothOnly: [.bluetooth],
            .peerWiFiOnly: [.peerWiFi],
            .usbOnly: [.usb],
        ]
        XCTAssertEqual(Set(expected.keys), Set(DataMode.allCases))
        for mode in DataMode.allCases {
            XCTAssertEqual(mode.preference, expected[mode], "\(mode)")
            XCTAssertEqual(mode.allowedTransports, Set(expected[mode] ?? []), "\(mode)")
        }
        XCTAssertFalse(DataMode.auto.allowedTransports.contains(.usb))
    }
}
