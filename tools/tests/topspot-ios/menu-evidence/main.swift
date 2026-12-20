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
