import TopspotCore

for path in TransportKind.allCases {
    let connected = StatusPresentation(.online(path))
    precondition(connected.relayLinkReady && connected.title == "Relay ready")
    precondition(connected.detail == "Using " + StatusPresentation.name(path) + " · Internet not verified")
    let recovering = StatusPresentation(.controlRecovering(dataStillFlowing: path, attempt: 4))
    precondition(recovering.tone == .warning && recovering.relayLinkReady)
    precondition(recovering.detail == "Data link: " + StatusPresentation.name(path) + " · Internet not verified")
}
let ble = StatusPresentation(.controlConnected)
precondition(!ble.relayLinkReady && ble.title == "Bluetooth connected" && ble.detail == "No data link yet")
precondition(!StatusPresentation(.controlRecovering(dataStillFlowing: nil, attempt: 1)).relayLinkReady)
precondition(!StatusPresentation(.stopped).relayLinkReady && StatusPresentation(.offline(.noCellular)).tone == .problem)
print("Mac control-only, three relay transports, recovering and stopped reflect only local evidence.")
for q: Double in [.infinity, -.infinity, .nan, -1, 1e18] {
    precondition(StatusPresentation.measuredBytesPerSecond(q) == nil)
}
precondition(StatusPresentation.measuredBytesPerSecond(0) == 0 && StatusPresentation.measuredBytesPerSecond(123.8) == 123)
for q: Double in [.infinity, -.infinity, .nan, -1, 1e40, Double(Int.max)] {
    precondition(StatusPresentation.elapsed(q) == nil)
}
precondition(StatusPresentation.elapsed(0) == "0:00" && StatusPresentation.elapsed(61.5) == "1:01")
precondition(StatusPresentation.elapsed(3601) == "1:00:01")
print("Missing rate/time evidence stays unmeasured; genuine zero and valid elapsed intervals render.")

for wanted in DataMode.allCases {
    for actual in TransportKind.allCases {
        let expected: String? = wanted.allowedTransports.contains(actual) ? nil
            : "Requested: " + StatusPresentation.modeName(wanted) + "; currently using " + StatusPresentation.name(actual) + "."
        precondition(StatusPresentation.transportMismatch(requested: wanted, observed: .online(actual)) == expected)
        precondition(StatusPresentation.transportMismatch(requested: wanted, observed: .controlRecovering(dataStillFlowing: actual, attempt: 1)) == expected)
        precondition(StatusPresentation.transportMismatch(requested: wanted, observed: .establishingData(actual)) == nil)
    }
    for state: SessionStatus in [.controlConnected,.stopped,.authenticating,.offline(.noCellular),.controlRecovering(dataStillFlowing: nil, attempt: 2)] {
        precondition(StatusPresentation.transportMismatch(requested: wanted, observed: state) == nil)
    }
}
precondition(StatusPresentation.transportMismatch(requested: .usbOnly, observed: .online(.bluetooth)) == "Requested: USB only; currently using Bluetooth.")
print("Forced/Auto settings × actual relay and recovery paths; no proposed or unknown path shown as in use.")
