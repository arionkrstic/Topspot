import XCTest
import TopspotCore

final class StatusPresentationTests: XCTestCase {
    func testOnlyDataReadyStatesClaimInternet() {
        let all: [SessionStatus] = [
            .stopped, .bluetoothUnavailable(.poweredOff), .permissionDenied, .authenticationRequired,
            .connectingControl, .authenticating, .controlConnected, .establishingData(.peerWiFi),
            .online(.peerWiFi), .controlRecovering(dataStillFlowing: .bluetooth, attempt: 1),
            .controlRecovering(dataStillFlowing: nil, attempt: 2), .offline(.noCellular),
        ]
        let claiming = all.filter { StatusPresentation($0).hasInternet }
        XCTAssertEqual(claiming, [.online(.peerWiFi), .controlRecovering(dataStillFlowing: .bluetooth, attempt: 1)])
        XCTAssertEqual(StatusPresentation(.controlConnected).detail, "No Internet yet")
        XCTAssertEqual(StatusPresentation(.online(.peerWiFi)).tone, .good)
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
