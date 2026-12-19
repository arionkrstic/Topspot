import Foundation
import IOKit
import IOKit.ps
import IOKit.pwr_mgt
import TopspotCore

/// Holds a no-idle-sleep assertion only when `KeepAwakePolicy` says so, and always
/// releases it on disconnect and quit. It does not keep the Mac running with the lid
/// closed; that needs the inherited root helper and a separate decision (R1).
///
/// P2.5: while the policy has something to decide (opted in and online), a change of heat
/// or power source calls `onConditionsChanged`, so a low battery or a hot Mac releases the
/// assertion when it happens, not at the next status change, and a cooled Mac holds it
/// again. Both are system notifications: nothing polls, and nothing is watched otherwise.
///
/// Status: not yet compiled on an Apple SDK.
final class KeepAwake {
    var policy = KeepAwakePolicy()
    private(set) var decision: KeepAwakePolicy.Decision = .release
    private var assertion: IOPMAssertionID = 0
    private var holding = false
    /// Called on the main queue when heat or the power source changes while watched.
    var onConditionsChanged: (() -> Void)?
    private var thermalObserver: NSObjectProtocol?
    private var powerSource: CFRunLoopSource?

    func update(status: SessionStatus) {
        let power = Self.powerState()
        decision = policy.decide(status: status, onBattery: power.onBattery, batteryPercent: power.percent,
                                 thermal: Self.thermal())
        decision == .hold ? hold() : release()
        watchConditions(decision != .release)
    }

    private func watchConditions(_ on: Bool) {
        guard on != (thermalObserver != nil) else { return }
        if on {
            thermalObserver = NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification,
                                                                     object: nil, queue: .main) { [weak self] _ in
                self?.onConditionsChanged?()
            }
            // The context is unretained: the source is removed below and in deinit.
            let context = Unmanaged.passUnretained(self).toOpaque()
            powerSource = IOPSNotificationCreateRunLoopSource({ context in
                guard let context else { return }
                Unmanaged<KeepAwake>.fromOpaque(context).takeUnretainedValue().onConditionsChanged?()
            }, context)?.takeRetainedValue()
            if let powerSource { CFRunLoopAddSource(CFRunLoopGetMain(), powerSource, .commonModes) }
        } else {
            if let thermalObserver { NotificationCenter.default.removeObserver(thermalObserver) }
            thermalObserver = nil
            if let powerSource { CFRunLoopSourceInvalidate(powerSource) }
            powerSource = nil
        }
    }

    func release() {
        guard holding else { return }
        IOPMAssertionRelease(assertion)
        holding = false
    }

    private func hold() {
        guard !holding else { return }
        let result = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                                 IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                 "Topspot is carrying network traffic" as CFString, &assertion)
        holding = result == kIOReturnSuccess
    }

    private static func thermal() -> KeepAwakePolicy.Thermal {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return .nominal
        case .fair: return .fair
        case .serious: return .serious
        case .critical: return .critical
        @unknown default: return .serious
        }
    }

    private static func powerState() -> (onBattery: Bool, percent: Int?) {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return (false, nil) }
        for source in list {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any] else { continue }
            let onBattery = (description[kIOPSPowerSourceStateKey] as? String) == kIOPSBatteryPowerValue
            let current = description[kIOPSCurrentCapacityKey] as? Int
            let maximum = description[kIOPSMaxCapacityKey] as? Int
            let percent = current.flatMap { c in maximum.map { $0 > 0 ? c * 100 / $0 : c } }
            return (onBattery, percent)
        }
        return (false, nil)
    }

    deinit {
        watchConditions(false)
        release()
    }
}
