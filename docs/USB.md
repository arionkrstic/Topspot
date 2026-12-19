# USB data path · U1.1

Status: the Mac adapter (`Topspot/macOS/USBLink.swift`) is written against the inherited `USBMux` API (`USBMuxClient.swift`) and public Network.framework, and is wired into `ClientController`. It has not been compiled or run against an iPhone. Nothing on this page has passed a device trial yet.

## What USB is for

USB is one of three data links. It carries proxy data only, and only when the user picks **USB only**. BLE control stays mandatory in every mode: the session starts, authenticates and agrees every mode change over BLE, and the USB link is bound to that BLE session.

- `DataMode.auto` never includes USB (`Transport.swift`). Plugging in a cable to charge changes nothing.
- A cable on its own selects nothing. `SessionEvent.usbAttachment(true)` only lets an existing **USB only** choice go ahead (`SessionMachine`, `.usbAttachment`).
- Personal Hotspot is never used.

## End to end

1. **Attachment (Mac).** `USBLink.start()` calls the inherited `USBMux.listen`, which subscribes to usbmuxd attach and detach events over `/var/run/usbmuxd`. `USBLink` keeps only iPhones (iPads are left out: they are never a gateway) and reports `Attachment`: `.none`, `.one`, `.several(n)` or `.unavailable` (usbmuxd unreachable). `ClientController` posts `.usbAttachment(attachment.isAttached)`. Watching is passive: no connection to the iPhone is opened.
2. **Choice (user).** The user selects USB only in the menu. The Mac proposes it over BLE control. The iPhone's `GatewayMachine` arms USB, `GatewayController` starts `USBDataListener.start(port:makeSession:)` on loopback port 7893 (`requiredInterfaceType = .loopback`, `acceptLocalOnly`) and the gateway accepts. iOS has no public cable signal, so the iPhone treats a cable as possible and relies on the Mac to report it.
3. **Open (Mac).** The session machine emits `.openData(.usb)`. `USBLink.open` refuses unless exactly one iPhone is attached, creates a `SecureStreamSession` initiator for transport `.usb` with the control session hash and the paired iPhone's static key, and calls `USBMux.connect(deviceID:port: 7893)`. usbmuxd forwards the stream to the iPhone's loopback listener. If the listener is not up yet, usbmuxd answers "refused" (result 3); `USBLink` retries five times, 0.4 s apart, then fails.
4. **Handshake.** `USBLink` wraps the open usbmuxd stream in `SecureConnection.adoptOpenConnection()`, which writes the first Noise KK message. The iPhone's listener runs a fresh responder (`SecureStreamSession(responder:…, armed: .usb)`) for each pending connection, up to four at once for at most 5 s each, and hands over the first whose key confirmation opens (D20). The Mac's `SecureConnection` reports `.ready` after message 2, with its confirmation record already written; the iPhone's only after that record opens.
5. **Data.** `ClientController` posts `.dataReady(.usb)`. The inherited `Mux` runs over `RecordByteStream` on the sealed records. A mux that was running on another link resumes on USB with the D11 resume exchange.
6. **Close.** `.closeData(.usb)`, a handshake failure, the iPhone stopping, or the cable being pulled closes the `SecureConnection`.

## What trust the cable gets

None. usbmuxd and the cable are treated as an untrusted byte pipe, the same as a Wi-Fi network.

- The data link runs its own `Noise_KK_25519_ChaChaPoly_SHA256` handshake whose prologue holds `topspot-data-v2`, the BLE control session hash and the transport name `usb` (D08, D20). The Mac's first record is a fixed sealed key confirmation, and the iPhone counts the link ready only when it opens. It succeeds only for this pair of paired devices, this control session and the transport the iPhone armed. A different iPhone on the cable, a stale session or an unarmed transport fails the handshake and the link closes before any proxy data moves.
- No plaintext is sent: `SecureStreamSession.send` refuses before the handshake completes.
- The usbmuxd stream has no IP path to classify, so `adoptOpenConnection` skips `PathClassifier`. Authentication still comes only from the bound handshake.
- `USBLink` picks a device only when exactly one iPhone is attached. With several, it refuses with a clear reason instead of guessing, because usbmuxd's identifiers are not linked to the paired key.
- Logs name no device identifiers.

## What the user must do

- Connect the iPhone by cable, keep Topspot running on it, and choose **USB only** on the Mac. Nothing else selects USB.
- If more than one iPhone is connected by cable, leave only the one running Topspot connected. The menu can show `Attachment.note`.
- A trust prompt on the iPhone ("Trust This Computer?") is the iPhone's own usbmuxd pairing. Topspot does not rely on it for security, but usbmuxd may not forward connections until it is answered. This needs checking on a device (U1.1 trust denial).

## Detach

- With USB only selected, pulling the cable takes the session offline with `cableDetached` ("The USB cable was disconnected."). It does not fall back to peer Wi-Fi or BLE data: USB only means USB only. BLE control stays up.
- `USBLink` closes an open link as soon as usbmuxd reports that its iPhone left, and `ClientController` posts `.usbAttachment(false)`.
- Plugging back in while USB only is still selected proposes USB again over BLE, because that is still the user's choice. Open mux streams resume if the link returns within the inherited 120 s hold (D11).
- Going back to Auto is an explicit user choice in the menu. Detach never switches the mode.
- Known race to observe in trials: if the socket closes before usbmuxd's detach event arrives, the machine may retry USB once and report `dataPathFailed` before the detach event moves it to no cable. Data never moves to another link either way.

## Integration (done in source, not compiled)

`USBLink.swift` is in `Topspot/macOS` and is picked up by the `Topspot/macOS` source path. The integrator made the changes below; they are kept here as a record of what the USB path depends on.

### Topspot.yml (done)

The integrator chose not to link the `PhoneTransport` product. That product also contains inherited code Topspot never calls, including `HotspotClient` (an iPad's Personal Hotspot client), `ADB`, `ControlClient`, `WirelessListener` and `EnrollmentListener`, which D10 keeps out of Topspot. `USBMuxClient.swift` depends only on `PassthroughCore`, so `Topspot.yml` compiles that one file into `TopspotMac` as a source, and `USBLink` watches attachment with `USBMux.listen` instead of the inherited `USBMuxWatcher`:

```yaml
      - path: Packages/PassthroughCore/Sources/PhoneTransport/USBMuxClient.swift
```

Notes:

- `USBMux` becomes part of the app module, so `USBLink` does not `import PhoneTransport`. If the A1 manifest split later adds a USB-only product, switch to it and drop the source line.
- The `PassthroughCore` package manifest still declares iroh-ffi for other products, so Xcode resolves (downloads) iroh-ffi but links none of it. Splitting that manifest stays with A1.
- `Topspot.yml` now uses the `PassthroughCore` package's floors, macOS 14.5 and iOS 17.5, for every target (N1), so the earlier mismatch with 14.0 is gone.
- **Sandbox (unverified, likely blocker).** `TopspotMac` is sandboxed with network client and server entitlements. A sandboxed app may be denied a connection to the Unix socket `/var/run/usbmuxd`; the inherited Passthrough Mac app is not sandboxed, so it never tested this. If denied, `USBLink` reports `.unavailable` (attachment) or `sandboxDenied` (open). Options: a temporary-exception entitlement for that socket path (App Store review risk), or a non-sandboxed Developer ID build. Record the result as U1.1 evidence before choosing.

### ClientController (done)

`ClientController` holds a `USBLink` and wires it in `init`, after `driver` is created:

```swift
private let usb = USBLink()
@Published private(set) var usbNote: String?

// in init(), after `driver.onStatus = …` and `wireCentral()`:
usb.onAttachmentChanged = { [weak self] attachment in
    guard let self else { return }
    self.usbNote = attachment.note
    self.driver.post(.usbAttachment(attachment.isAttached))
}
usb.start()
```

After pairing replaces `driver` in `perform(_:)` (`case .store`), it tells the new machine about the cable, since that starts with `usbAttached = false`:

```swift
driver.post(.usbAttachment(usb.attachment.isAttached))
```

`case .usb` in `openData(_:)`:

```swift
case .usb:
    usb.open(sessionHash: sessionHash, identity: identity, gatewayKey: key,
             onEvent: { [weak self] event in self?.dataEvent(event, kind: .usb) }) { [weak self] result in
        guard let self else { return }
        switch result {
        case .failure(let error):
            self.usbNote = error.localizedDescription
            self.driver.post(.dataFailed(.usb))
        case .success(let link):
            self.dataLinks[.usb] = link
            self.streams[.usb] = RecordByteStream(sendRecord: { [weak link] bytes in
                DispatchQueue.main.async { link?.send(bytes) }
                return link != nil
            }, closeLink: { [weak link] in DispatchQueue.main.async { link?.close() } })
        }
    }
```

`case .usb` in `closeData(_:)`:

```swift
case .usb:
    // Removing the link first means its `.closed` event does not report a failure.
    dataLinks.removeValue(forKey: .usb)?.close()
    usb.close()  // also abandons an open still waiting on usbmuxd
```

`dataEvent(_:kind:)` handles `.ready`, `.data` (including the D11 resume record) and `.closed` for any kind. `MenuView` shows `usbNote` under the Data picker.

## Trials still owed (README U1.1)

Run on a Mac and an iPhone, recorded under `evidence/` per the trial protocol:

1. Charging only: cable attached in Auto for 10 minutes; trace shows no USB proposal.
2. USB only with one iPhone: handshake completes, `curl` through 127.0.0.1:17890 works, trace shows `usb` active.
3. Two iPhones attached: open refuses with the "more than one iPhone" reason; nothing connects.
4. Trust denied on the iPhone: record what usbmuxd reports and what the user sees.
5. Mid-transfer detach under USB only: offline `cableDetached`, no fallback; replug within 120 s resumes a byte-exact transfer.
6. Return to Auto by explicit choice after detach.
7. Reconnect storm: plug and unplug ten times in a minute; no crash, no leaked connections, no USB in Auto.
8. Sandbox: whether a sandboxed `TopspotMac` can reach `/var/run/usbmuxd`.
