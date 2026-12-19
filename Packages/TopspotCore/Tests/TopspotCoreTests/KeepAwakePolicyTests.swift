import XCTest
import TopspotCore

final class KeepAwakePolicyTests: XCTestCase {
    func testOffByDefaultAndOnlyWhileOnline() {
        var policy = KeepAwakePolicy()
        XCTAssertEqual(policy.decide(status: .online(.peerWiFi), onBattery: false, batteryPercent: 90, thermal: .nominal), .release)
        policy.optedIn = true
        XCTAssertEqual(policy.decide(status: .online(.peerWiFi), onBattery: false, batteryPercent: 90, thermal: .nominal), .hold)
        XCTAssertEqual(policy.decide(status: .controlConnected, onBattery: false, batteryPercent: 90, thermal: .nominal), .release,
                       "a Bluetooth control link alone is not traffic")
        XCTAssertEqual(policy.decide(status: .stopped, onBattery: false, batteryPercent: 90, thermal: .nominal), .release)
    }

    func testBatteryAndThermalSafeguards() {
        var policy = KeepAwakePolicy()
        policy.optedIn = true
        XCTAssertEqual(policy.decide(status: .online(.bluetooth), onBattery: true, batteryPercent: 20, thermal: .fair), .hold)
        if case .blocked = policy.decide(status: .online(.bluetooth), onBattery: true, batteryPercent: 19, thermal: .nominal) {} else {
            XCTFail("low battery on battery power must release")
        }
        XCTAssertEqual(policy.decide(status: .online(.bluetooth), onBattery: false, batteryPercent: 5, thermal: .nominal), .hold,
                       "on power the battery level does not matter")
        if case .blocked = policy.decide(status: .online(.peerWiFi), onBattery: false, batteryPercent: 90, thermal: .serious) {} else {
            XCTFail("heat must release")
        }
    }
}
