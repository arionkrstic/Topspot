/// How proxy data moves. Control always uses Bluetooth LE; these name data paths only.
public enum TransportKind: String, Codable, CaseIterable, Hashable, Sendable {
    case bluetooth
    case peerWiFi
    case usb
}

/// The user's data-plane selection. None of these disables BLE control.
public enum DataMode: String, Codable, CaseIterable, Hashable, Sendable {
    case auto
    case bluetoothOnly
    case peerWiFiOnly
    case usbOnly

    /// Transports a mode may carry data on. Auto never includes USB: a cable is used
    /// only when the user selects it, never because it is attached for charging.
    public var allowedTransports: Set<TransportKind> {
        switch self {
        case .auto: return [.peerWiFi, .bluetooth]
        case .bluetoothOnly: return [.bluetooth]
        case .peerWiFiOnly: return [.peerWiFi]
        case .usbOnly: return [.usb]
        }
    }

    /// Order of preference inside the allowed set. Auto starts on peer Wi-Fi (AWDL target).
    public var preference: [TransportKind] {
        switch self {
        case .auto: return [.peerWiFi, .bluetooth]
        case .bluetoothOnly: return [.bluetooth]
        case .peerWiFiOnly: return [.peerWiFi]
        case .usbOnly: return [.usb]
        }
    }
}

/// Why a mode cannot carry data right now. Reported, never silently replaced.
public enum TransportUnavailable: Equatable, Sendable {
    /// The local device cannot use any transport the mode allows.
    case notSupportedLocally(DataMode)
    /// The peer did not advertise any transport the mode allows.
    case notSupportedByPeer(DataMode)
    /// USB was selected but no authenticated cable is attached.
    case cableNotAttached
    /// Every transport the mode allows was excluded after failing.
    case allCandidatesFailed(DataMode)
}

public enum TransportResolver {
    /// Picks the first transport in the mode's preference that both ends can use now.
    /// - Parameters:
    ///   - local: transports this device can open data on now.
    ///   - peer: transports the authenticated peer advertised over BLE control.
    ///   - usbAttached: whether a cable is present. Only consulted for `.usbOnly`.
    ///   - excluding: transports to skip, for example one that just failed.
    public static func choose(mode: DataMode,
                              local: Set<TransportKind>,
                              peer: Set<TransportKind>,
                              usbAttached: Bool,
                              excluding: Set<TransportKind> = []) -> Result<TransportKind, TransportResolverError> {
        let localAllowed = mode.allowedTransports.intersection(local)
        if localAllowed.isEmpty {
            return .failure(TransportResolverError(.notSupportedLocally(mode)))
        }
        let both = localAllowed.intersection(peer)
        if both.isEmpty {
            return .failure(TransportResolverError(.notSupportedByPeer(mode)))
        }
        if mode == .usbOnly && !usbAttached {
            return .failure(TransportResolverError(.cableNotAttached))
        }
        for kind in mode.preference where both.contains(kind) && !excluding.contains(kind) {
            return .success(kind)
        }
        return .failure(TransportResolverError(.allCandidatesFailed(mode)))
    }
}

public struct TransportResolverError: Error, Equatable, Sendable {
    public let reason: TransportUnavailable
    public init(_ reason: TransportUnavailable) { self.reason = reason }
}
