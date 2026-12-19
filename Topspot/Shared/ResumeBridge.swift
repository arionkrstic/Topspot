import Foundation
import PassthroughCore
import TopspotCore

/// Converts between Topspot's tested resume record and the inherited mux state.
/// Status: not yet compiled on an Apple SDK.
extension StreamPosition {
    init(_ state: MuxStreamState) { self.init(i: state.i, r: state.r, f: state.f) }
    var muxState: MuxStreamState { MuxStreamState(i: i, r: r, f: f) }
}

enum MuxSession {
    /// Both ends name the mux after the control session, so a resume can only
    /// continue the session it belongs to.
    static func id(for sessionHash: Data) -> String {
        sessionHash.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// The only mux port the gateway serves: its SOCKS5 server. The Mac opens every stream
    /// to it.
    static let socksPort: UInt16 = 7890
}
