import Foundation
import TopspotSecurity

/// The app must persist a pairing window's updated ledger before preparing an offer.
enum GatewayPairingStart {
    case refused
    case storageUnavailable
    case invalidCommitment
    case ready(PairingResponder, offer: Data)

    static func prepare(commitment: Data, identity: DeviceIdentity, window: inout PairingWindow,
                        now: TimeInterval, store: DeviceStore) -> Self {
        guard window.beginAttempt(now: now) else { return .refused }
        do {
            try store.save(window.ledger)
        } catch {
            window.close()
            return .storageUnavailable
        }
        var responder = PairingResponder(localStatic: identity.privateKey)
        guard let offer = try? responder.respond(toCommitment: commitment) else { return .invalidCommitment }
        return .ready(responder, offer: offer)
    }
}
