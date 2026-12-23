import Foundation
import Network
import PassthroughCore
import TopspotCore
import TopspotNetwork
import TopspotSecurity

/// The Mac side of the USB data path (U1.1), used only when the user selects USB only.
///
/// Two jobs, kept apart on purpose:
/// - Report whether an iPhone is on the cable, through usbmuxd's attach events, so
///   `ClientController` can post `SessionEvent.usbAttachment`. Attachment never selects
///   USB: `DataMode.auto` excludes it, and the session machine only lets an explicit
///   `.usbOnly` choice proceed when a cable is present.
/// - When the session machine asks for the USB path, reach the iPhone's `USBDataListener`
///   (port 7893 on its loopback) through usbmuxd, and wrap that stream in a
///   `SecureConnection` whose `SecureStreamSession` runs the Noise KK handshake bound to
///   the BLE control session and to transport `.usb` (D08). The cable proves nothing:
///   no byte of proxy data moves until that handshake succeeds.
///
/// Everything runs on the main queue, like `ClientController`. The only inherited code it
/// needs is `USBMux` in `USBMuxClient.swift`, which Topspot.yml compiles into the Mac app
/// on its own; the PhoneTransport product is not linked.
///
/// Status: written against the inherited `USBMux` API and public Network.framework;
/// not yet compiled on an Apple SDK and not yet run against a device.
final class USBLink {
    /// What the cable looks like right now. Only `isAttached` feeds the session machine.
    enum Attachment: Equatable {
        /// usbmuxd is reachable and no iPhone is attached.
        case none
        /// Exactly one iPhone is attached: the only case `open` will use.
        case one
        /// More than one iPhone is attached. `open` refuses rather than guess.
        case several(Int)
        /// usbmuxd could not be reached (not running, or denied by the sandbox).
        case unavailable

        /// A cable is present. Several iPhones still count, so a USB-only choice reaches
        /// `open` and fails there with a clear reason instead of "no cable".
        var isAttached: Bool {
            switch self {
            case .one, .several: return true
            case .none, .unavailable: return false
            }
        }

        /// Plain text for the menu, or nil when there is nothing to say.
        var note: String? {
            switch self {
            case .none, .one: return nil
            case .several: return "More than one iPhone is connected by cable. Leave only the iPhone running Topspot connected to use USB only."
            case .unavailable: return "Topspot can't reach the Mac's USB device service, so USB only is unavailable."
            }
        }
    }

    enum Failure: LocalizedError {
        case notWatching, noiPhone, severaliPhones(Int), alreadyOpen, detached, refused, usbmuxUnavailable, sandboxDenied
        case usbmux(Error)

        var errorDescription: String? {
            switch self {
            case .notWatching: return "USB is not being watched yet."
            case .noiPhone: return "No iPhone is connected by cable."
            case .severaliPhones(let count): return "\(count) iPhones are connected by cable. Leave only the iPhone running Topspot connected."
            case .alreadyOpen: return "The USB data path is already open."
            case .detached: return "The iPhone was disconnected from the cable."
            case .refused: return "The iPhone did not accept the USB connection. Keep Topspot open on the iPhone and choose USB only again."
            case .usbmuxUnavailable: return "The Mac's USB device service is not reachable."
            case .sandboxDenied: return "macOS did not let Topspot reach the USB device service."
            case .usbmux(let error): return error.localizedDescription
            }
        }
    }

    /// The iPhone's `USBDataListener` port.
    static let port: UInt16 = USBDataListener.defaultPort
    /// The iPhone arms its listener when it accepts the proposal, just before the Mac
    /// learns of the acceptance, so the first connect can arrive before the listener is
    /// up. usbmuxd reports that as "refused"; retry briefly, then fail honestly.
    private static let refusedRetries = 5
    private static let refusedRetryDelay: TimeInterval = 0.4

    /// Fires on the main queue whenever the attachment changes.
    var onAttachmentChanged: ((Attachment) -> Void)?
    private(set) var attachment: Attachment = .none

    /// usbmuxd's `Listen` subscription; nil while stopped.
    private var listener: NWConnection?
    private var restart: DispatchWorkItem?
    private var watching = false
    // Subscription callbacks can already be queued when a read fails or a watch is
    // replaced. A matching device ID alone must not apply an old detach to a new link.
    private var watchGeneration: UInt64 = 0
    private var usbmuxReachable = true
    /// usbmuxd device IDs of attached iPhones, in attach order. iPads are left out: an
    /// iPad is never a Topspot gateway.
    private var iPhones: [Int] = []
    /// usbmuxd's ProductID for an iPad, as the inherited `PhoneDevice` uses it.
    private static let iPadProductID = 0x12AB

    private var link: SecureConnection?
    private var linkDeviceID: Int?
    private var opening = false
    /// Bumped by `open` and `close`; a connect that finishes under an older generation
    /// was abandoned and is cancelled without calling its completion.
    private var generation = 0

    // MARK: Watching

    /// Starts watching usbmuxd. Passive: it opens no connection to any iPhone.
    ///
    /// Uses `USBMux.listen` directly rather than the inherited `USBMuxWatcher`, so the Mac
    /// app compiles only `USBMuxClient.swift` from PhoneTransport and links none of its
    /// hotspot, Android or iroh code (D10).
    func start() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !watching else { return }
        watching = true
        listen()
    }

    /// Closes any open path and stops watching. Reports `.none`.
    func stop() {
        dispatchPrecondition(condition: .onQueue(.main))
        close()
        watching = false
        restart?.cancel()
        restart = nil
        listener?.cancel()
        listener = nil
        usbmuxReachable = true
        iPhones = []
        refreshAttachment()
    }

    private func listen() {
        watchGeneration &+= 1
        let watch = watchGeneration
        listener?.cancel()
        // usbmuxd answers a new Listen with one Attached message per device already on
        // the cable, so the list is rebuilt from scratch after every restart.
        iPhones = []
        listener = USBMux.listen(queue: .main) { [weak self] event in
            DispatchQueue.main.async {
                guard let self, self.watching, self.watchGeneration == watch else { return }
                self.handle(event)
            }
        }
    }

    private func handle(_ event: USBMux.Event) {
        switch event {
        case .listening:
            usbmuxReachable = true
        case .attached(let device):
            guard device.isUSB, device.productID != Self.iPadProductID, !iPhones.contains(device.id) else { return }
            iPhones.append(device.id)
        case .detached(let id):
            iPhones.removeAll { $0 == id }
            // The open link's iPhone left: end the link now rather than wait for the socket.
            if id == linkDeviceID {
                let current = link
                link = nil
                linkDeviceID = nil
                current?.close(Failure.detached)
            }
        case .failed:
            // Retire this watch before publishing failure; ignore subsequent reads or
            // errors from the same socket while waiting for a fresh enumeration.
            watchGeneration &+= 1
            let retired = watchGeneration
            listener?.cancel()
            listener = nil
            usbmuxReachable = false
            iPhones = []
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.watching, self.watchGeneration == retired else { return }
                self.restart = nil
                self.listen()
            }
            restart = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
        }
        refreshAttachment()
    }

    private func refreshAttachment() {
        let count = iPhones.count
        let next: Attachment = !usbmuxReachable ? .unavailable : count == 0 ? .none : count == 1 ? .one : .several(count)
        guard next != attachment else { return }
        attachment = next
        onAttachmentChanged?(next)
    }

    // MARK: Data path

    /// Opens the USB data path to the single attached iPhone.
    ///
    /// usbmuxd connects asynchronously, so the `SecureConnection` arrives through
    /// `completion` on the main queue, before the handshake bytes are written. The caller
    /// stores it there; `onEvent` then reports `.ready` once the bound Noise handshake
    /// completes, `.data` for each record and `.closed` when it ends (cable pulled,
    /// handshake rejected, iPhone stopped). Not called after `close()` or `stop()`.
    /// Failures before a connection exists are reported through `completion`, never
    /// synchronously, so the session driver is not re-entered from `openData`.
    func open(sessionHash: Data, identity: DeviceIdentity, gatewayKey: Data,
              onEvent: @escaping (PeerWiFiLinkEvent) -> Void,
              completion: @escaping (Result<SecureConnection, Error>) -> Void) {
        dispatchPrecondition(condition: .onQueue(.main))
        // R8: an early failure is delivered a turn later, like the others only while nothing
        // has closed or reopened the path since; otherwise nobody is waiting for it, and it
        // could fail a newer open or leave a stale reason in the menu.
        let attemptAtEntry = generation
        func fail(_ error: Error) {
            ptLog(.info, "USB data path not opened: \(error.localizedDescription)")
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == attemptAtEntry else { return }
                completion(.failure(error))
            }
        }
        guard watching else { return fail(Failure.notWatching) }
        guard link == nil, !opening else { return fail(Failure.alreadyOpen) }
        guard usbmuxReachable else { return fail(Failure.usbmuxUnavailable) }
        guard !iPhones.isEmpty else { return fail(Failure.noiPhone) }
        guard iPhones.count == 1 else { return fail(Failure.severaliPhones(iPhones.count)) }
        let session: SecureStreamSession
        do {
            session = try SecureStreamSession(initiator: identity, gatewayKey: gatewayKey,
                                              sessionHash: sessionHash, transport: .usb)
        } catch {
            return fail(error)
        }

        generation += 1
        let attempt = generation
        let deviceID = iPhones[0]
        opening = true
        connect(deviceID: deviceID, attempt: attempt, retriesLeft: Self.refusedRetries) { [weak self] result in
            guard let self, self.generation == attempt else {
                if case .success(let connection) = result { connection.cancel() }
                return
            }
            self.opening = false
            switch result {
            case .failure(let error):
                let failure = Self.describe(error)
                ptLog(.info, "USB data path not opened: \(failure.localizedDescription)")
                completion(.failure(failure))
            case .success(let connection):
                guard self.iPhones.contains(deviceID) else {
                    connection.cancel()
                    completion(.failure(Failure.detached))
                    return
                }
                let secure = SecureConnection(connection: connection, session: session, queue: .main)
                secure.onEvent = { [weak self, weak secure] event in
                    if case .closed = event, let self, let secure, self.link === secure {
                        self.link = nil
                        self.linkDeviceID = nil
                    }
                    onEvent(event)
                }
                self.link = secure
                self.linkDeviceID = deviceID
                completion(.success(secure))
                // Writes the first handshake message and starts reading. The usbmuxd
                // stream has no IP path to classify; trust comes only from the handshake.
                secure.adoptOpenConnection()
            }
        }
    }

    /// Closes the USB data path, or abandons an open still in progress.
    func close() {
        dispatchPrecondition(condition: .onQueue(.main))
        generation += 1
        opening = false
        let current = link
        link = nil
        linkDeviceID = nil
        current?.close()
    }

    private func connect(deviceID: Int, attempt: Int, retriesLeft: Int,
                         completion: @escaping (Result<NWConnection, Error>) -> Void) {
        // usbmuxd calls back on the queue passed here.
        USBMux.connect(deviceID: deviceID, port: Self.port, queue: .main) { [weak self] result in
            if case .failure(let error) = result, Self.isRefused(error), retriesLeft > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.refusedRetryDelay) {
                    // Abandoned while waiting: nobody is listening for the result.
                    guard let self, self.generation == attempt else { return }
                    self.connect(deviceID: deviceID, attempt: attempt, retriesLeft: retriesLeft - 1,
                                 completion: completion)
                }
                return
            }
            completion(result)
        }
    }

    private static func isRefused(_ error: Error) -> Bool {
        if let mux = error as? USBMux.MuxError, case .result(3) = mux { return true }
        return false
    }

    /// Topspot's wording for usbmuxd failures (the inherited text names Passthrough).
    private static func describe(_ error: Error) -> Failure {
        if let mux = error as? USBMux.MuxError {
            switch mux {
            case .result(2): return .detached
            case .result(3): return .refused
            case .socketUnavailable: return .usbmuxUnavailable
            default: return .usbmux(mux)
            }
        }
        if let nw = error as? NWError, case .posix(let code) = nw {
            switch code {
            case .EPERM, .EACCES: return .sandboxDenied
            case .ENOENT, .ECONNREFUSED: return .usbmuxUnavailable
            default: break
            }
        }
        return .usbmux(error)
    }
}
