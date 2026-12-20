import Foundation

/// Serial, side-effect-free coordinator for an opt-in Ethernet candidate host. This module is
/// deliberately not linked into the shipping app: supported, signed Mac-local ingress is not established.
/// An adapter may act only on the returned command; never run a legacy route manager in parallel.
public struct EthernetSessionGate {
    /// The socket relay identity can be backed by an existing authorized data link. Do not
    /// infer a different underlay, renegotiate the phone protocol, or accept a local loopback
    /// listener alone in lieu of authenticated stock relay ownership.
    public enum Underlay: Equatable { case bluetoothLE, peerWiFi, usb }
    public struct RelayLease: Equatable {
        public let generation: UUID
        public let underlay: Underlay
        public init(generation: UUID, underlay: Underlay) {
            self.generation = generation
            self.underlay = underlay
        }
    }
    public struct Eligibility {
        public let supportedMacIngress: Bool
        public let signedEntitledHostAndProvider: Bool
        public let macLocalTranslationReady: Bool
        public let authenticatedSocketRelay: RelayLease?
        public let localNetworkConsent: Bool
        public let compatibleRouteAndDNSPolicy: Bool
        public let legacyRoutingIdle: Bool
        public init(supportedMacIngress: Bool, signedEntitledHostAndProvider: Bool, macLocalTranslationReady: Bool,
                    authenticatedSocketRelay: RelayLease?, localNetworkConsent: Bool,
                    compatibleRouteAndDNSPolicy: Bool, legacyRoutingIdle: Bool) {
            self.supportedMacIngress = supportedMacIngress
            self.signedEntitledHostAndProvider = signedEntitledHostAndProvider
            self.macLocalTranslationReady = macLocalTranslationReady
            self.authenticatedSocketRelay = authenticatedSocketRelay
            self.localNetworkConsent = localNetworkConsent
            self.compatibleRouteAndDNSPolicy = compatibleRouteAndDNSPolicy
            self.legacyRoutingIdle = legacyRoutingIdle
        }
    }

    /// Both identifiers are captured from the host's saved app-owned provider configuration and
    /// this specific connection generation. An interface number, display name, or VPN status alone is never a receipt.
    public struct Session: Equatable {
        public let configurationID: UUID
        public let generation: UUID
        public let relay: RelayLease
    }
    public enum Phase: Equatable { case idle, activating, checkingSystemDNS, checkingInternet, verified, restoring }
    public enum Refusal: Equatable { case busy, unsupportedMacIngress, wrongDeployment, noMacTranslator, noOwnedRelay, consent, conflictingSettings, oldRouterActive }
    public enum Command: Equatable {
        case none, refused(Refusal), startProvider(Session), checkSystemDNS(Session), checkControlledObject(Session), stopOwnedProvider(Session)
    }
    public private(set) var phase: Phase = .idle
    public private(set) var session: Session?
    /// An enum comparison is never routing evidence: only the designated adapter can produce
    /// the nonce-bound witnesses below, and a hardware test must corroborate their provenance.
    public init() {}

    public mutating func connect(configurationID: UUID, eligibility e: Eligibility) -> Command {
        guard phase == .idle else { return .refused(.busy) }
        guard e.legacyRoutingIdle else { return .refused(.oldRouterActive) }
        guard e.supportedMacIngress else { return .refused(.unsupportedMacIngress) }
        guard e.signedEntitledHostAndProvider else { return .refused(.wrongDeployment) }
        guard e.macLocalTranslationReady else { return .refused(.noMacTranslator) }
        guard let relay = e.authenticatedSocketRelay else { return .refused(.noOwnedRelay) }
        guard e.localNetworkConsent else { return .refused(.consent) }
        guard e.compatibleRouteAndDNSPolicy else { return .refused(.conflictingSettings) }
        let receipt = Session(configurationID: configurationID, generation: UUID(), relay: relay)
        session = receipt
        phase = .activating
        return .startProvider(receipt)
    }

    /// Witness both the actual Mac-local frame return and the exact, attributed ordinary SOCKS
    /// stream. Status labels, earlier fixture bytes and any remote packet endpoint are insufficient.
    public mutating func serviceReady(_ s: Session, observedRelay: RelayLease,
                                     macLocalFrameReturned: Bool, ordinarySOCKSFlowObserved: Bool) -> Command {
        guard session == s, phase == .activating else { return .none }
        guard observedRelay == s.relay, macLocalFrameReturned, ordinarySOCKSFlowObserved else { return stop(s) }
        phase = .checkingSystemDNS
        return .checkSystemDNS(s)
    }

    /// Reassess the receipt after data-path loss, replacement or switch. No automatic migration
    /// of owned settings has been qualified; the stock relay's own transport choices still apply.
    public mutating func relayChanged(_ s: Session, observedRelay: RelayLease?) -> Command {
        guard session == s, observedRelay != s.relay else { return .none }
        return stop(s)
    }

    /// A unique query through the ordinary system resolver, observed on the intended path.
    public mutating func systemDNS(_ s: Session, observedOnIntendedPath: Bool) -> Command {
        guard session == s, phase == .checkingSystemDNS else { return .none }
        guard observedOnIntendedPath else { return stop(s) }
        phase = .checkingInternet
        return .checkControlledObject(s)
    }

    /// A fresh request from an unmodified application: matching expected content, attribution
    /// to the candidate path on Mac, and independent matching cellular observation on the phone.
    public mutating func internet(_ s: Session, bytesMatch: Bool, macPathMatches: Bool, phoneCellularMatches: Bool) -> Command {
        guard session == s, phase == .checkingInternet else { return .none }
        guard bytesMatch, macPathMatches, phoneCellularMatches else { return stop(s) }
        phase = .verified
        return .none
    }

    /// The host calls this on cancellation, deadline, transport loss, lost policy, wake without
    /// fresh path evidence or provider termination. Stop explicitly owns cleanup even after an early cancel.
    public mutating func stop(_ s: Session) -> Command {
        guard session == s, phase != .idle, phase != .restoring else { return .none }
        phase = .restoring
        return .stopOwnedProvider(s)
    }

    public mutating func restoration(_ s: Session, providerStopped: Bool, ownedSettingsGone: Bool, foreignSettingsIntact: Bool) {
        guard phase == .restoring, session == s, providerStopped, ownedSettingsGone, foreignSettingsIntact else { return }
        phase = .idle
        session = nil
    }
}
