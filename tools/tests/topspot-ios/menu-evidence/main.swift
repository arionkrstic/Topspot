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
