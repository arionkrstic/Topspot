import XCTest
import TopspotCore

final class StatusPresentationTests: XCTestCase {
    func testUnsupportedRadioIsNotLabeledAsPoweredOff() {
        let unsupported = StatusPresentation(.bluetoothUnavailable(.unsupported))
        XCTAssertEqual(unsupported.title, "Bluetooth LE not supported")
        XCTAssertEqual(unsupported.detail, "This device has no Bluetooth LE.")
        let off = StatusPresentation(.bluetoothUnavailable(.poweredOff))
        XCTAssertEqual(off.title, "Bluetooth is off")
        XCTAssertEqual(off.detail, "Turn on Bluetooth to connect.")
    }

    func testOnlyDataReadyStatesReportRelayReadiness() {
        let all: [SessionStatus] = [
            .stopped, .bluetoothUnavailable(.poweredOff), .permissionDenied, .authenticationRequired,
            .connectingControl, .authenticating, .controlConnected, .establishingData(.peerWiFi),
            .online(.peerWiFi), .controlRecovering(dataStillFlowing: .bluetooth, attempt: 1),
            .controlRecovering(dataStillFlowing: nil, attempt: 2), .offline(.noCellular),
        ]
        let claiming = all.filter { StatusPresentation($0).relayLinkReady }
        XCTAssertEqual(claiming, [.online(.peerWiFi), .controlRecovering(dataStillFlowing: .bluetooth, attempt: 1)])
        XCTAssertEqual(StatusPresentation(.controlConnected).detail, "No data link yet")
        for kind in TransportKind.allCases {
            let ready = StatusPresentation(.online(kind))
            XCTAssertEqual(ready.tone, .good)
            XCTAssertEqual(ready.title, "Relay ready")
            XCTAssertEqual(ready.detail, "Using " + StatusPresentation.name(kind) + " · Internet not verified")
            let recovering = StatusPresentation(.controlRecovering(dataStillFlowing: kind, attempt: 1))
            XCTAssertEqual(recovering.tone, .warning)
            XCTAssertTrue(recovering.detail?.contains("Internet not verified") == true)
        }
    }

    func testEveryOfflineReasonIsExplained() {
        let reasons: [OfflineReason] = [
            .transportUnavailable(.notSupportedLocally(.usbOnly)), .transportUnavailable(.notSupportedByPeer(.bluetoothOnly)),
            .transportUnavailable(.cableNotAttached), .transportUnavailable(.allCandidatesFailed(.auto)),
            .peerRejectedMode(nil), .peerRejectedMode("no cable"), .dataPathFailed(.peerWiFi), .controlLost,
            .gatewayStopped, .noCellular, .cableDetached,
        ]
        for reason in reasons {
            XCTAssertFalse(StatusPresentation.explain(reason).isEmpty)
        }
        XCTAssertEqual(StatusPresentation.explain(.dataPathFailed(.peerWiFi)), "Peer-to-peer Wi-Fi stopped working. Retrying.")
        XCTAssertEqual(StatusPresentation.explain(.peerRejectedMode("no cable")), "Your iPhone declined: no cable.")
    }
}
