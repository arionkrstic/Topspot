# USB data path · U1.1

Status: the Mac adapter (`Topspot/macOS/USBLink.swift`) is written against the inherited `USBMux` API (`USBMuxClient.swift`) and public Network.framework and is wired into `ClientController`. It has not been compiled or run against an iPhone. Nothing here has passed a device trial.

## What USB is for

USB carries proxy data only, and only when the user picks **USB only**. BLE control stays mandatory: the session starts, authenticates and agrees every mode change over BLE, and the USB link is bound to that BLE session. Personal Hotspot is never used.

- `DataMode.auto` never includes USB (`Transport.swift`). Plugging in a cable to charge changes nothing.
- `SessionEvent.usbAttachment(true)` only lets an existing **USB only** choice go ahead (`SessionMachine`).

## End to end

1. **Attachment (Mac).** `USBLink.start()` calls the inherited `USBMux.listen` (usbmuxd attach and detach events over `/var/run/usbmuxd`). It keeps only iPhones (an iPad is never a gateway) and reports `Attachment`: `.none`, `.one`, `.several(n)` or `.unavailable` (usbmuxd unreachable). `ClientController` posts `.usbAttachment(attachment.isAttached)` and shows `Attachment.note` under the Data picker; after pairing creates a new machine it posts the attachment again. Watching opens no connection to the iPhone.
2. **Choice (user).** The user selects USB only. The Mac proposes it over BLE control. The iPhone's `GatewayMachine` arms USB, `GatewayController` starts `USBDataListener.start(port:makeSession:)` on loopback port 7893 (`requiredInterfaceType = .loopback`, `acceptLocalOnly`) and the gateway accepts. iOS has no public cable signal, so the iPhone relies on the Mac to report it.
3. **Open (Mac).** The machine emits `.openData(.usb)`. `USBLink.open` refuses unless exactly one iPhone is attached, creates a `SecureStreamSession` initiator for transport `.usb` with the control session hash and the paired iPhone's key, and calls `USBMux.connect(deviceID:port: 7893)`. If the listener is not up yet, usbmuxd answers "refused" (result 3); `USBLink` retries five times, 0.4 s apart, then fails and the menu shows the reason.
4. **Handshake.** `SecureConnection.adoptOpenConnection()` writes the first Noise KK message. The iPhone's listener runs a fresh responder (`armed: .usb`) for each pending connection, up to four at once for at most 5 s each, and hands over the first whose key confirmation opens (D20).
5. **Data.** `ClientController` posts `.dataReady(.usb)`. The inherited `Mux` runs over `RecordByteStream`; a mux running on another link resumes on USB (D11).
6. **Close.** `.closeData(.usb)`, a handshake failure, the iPhone stopping or the cable being pulled closes the link; `closeData` also abandons an open still waiting on usbmuxd.

## What trust the cable gets

None. usbmuxd and the cable are an untrusted byte pipe, like a Wi-Fi network.

- The data link runs its own Noise KK handshake bound to `topspot-data-v2`, the BLE control session hash and the transport `usb`, ending in the Mac's key confirmation (D08, D20). A different iPhone, a stale session or an unarmed transport fails it before any proxy data moves. `SecureStreamSession.send` refuses before the handshake completes.
- The usbmuxd stream has no IP path, so `adoptOpenConnection` skips `PathClassifier`.
- `USBLink` picks a device only when exactly one iPhone is attached, because usbmuxd's identifiers are not linked to the paired key. Logs name no device identifiers.

## What the user must do

- Connect the iPhone by cable, keep Topspot running on it, and choose **USB only** on the Mac. With several iPhones attached, leave only the one running Topspot.
- "Trust This Computer?" is usbmuxd's own pairing. Topspot does not rely on it, but usbmuxd may not forward connections until it is answered (U1.1 trust denial, to check on a device).

## Detach

- Under USB only, pulling the cable takes the session offline with `cableDetached` ("The USB cable was disconnected."). No fallback to peer Wi-Fi or BLE data; BLE control stays up. `USBLink` closes the link as soon as usbmuxd reports the iPhone gone.
- Plugging back in while USB only is selected proposes USB again; open streams resume within the inherited 120 s hold (D11). Returning to Auto is an explicit menu choice.
- Race to observe: if the socket closes before usbmuxd's detach event, the machine may retry USB once and report `dataPathFailed` before moving to no cable. Data never moves to another link.

## Build integration

`Topspot.yml` compiles the inherited `Packages/PassthroughCore/Sources/PhoneTransport/USBMuxClient.swift` into `TopspotMac` as a source file instead of linking the `PhoneTransport` product, which also holds code D10 keeps out (`HotspotClient`, `ADB`, `ControlClient`, `WirelessListener`, `EnrollmentListener`). `USBMux` is therefore part of the app module, and `USBLink` uses `USBMux.listen` rather than `USBMuxWatcher`. If the A1 manifest split adds a USB-only product, switch to it. Xcode still resolves iroh-ffi but links none of it.

**Sandbox (unverified, likely blocker).** `TopspotMac` is sandboxed; it may be denied `/var/run/usbmuxd`, which the unsandboxed Passthrough app never tested. If denied, `USBLink` reports `.unavailable` (attachment) or `sandboxDenied` (open). Options and the decision rule: [APPSTORE.md](APPSTORE.md#open-decision--sandbox-and-usbmuxd-u11).

## Trials still owed (README U1.1)

Run on a Mac and an iPhone, filed from [the U1 template](../evidence/templates/U1-usb-trials.md):

1. Charging only: cable attached in Auto for 10 minutes; trace shows no USB proposal.
2. USB only with one iPhone: handshake completes, `curl` through 127.0.0.1:17890 works, trace shows `usb` active.
3. Two iPhones attached: open refuses with the "more than one iPhone" reason; nothing connects.
4. Trust denied on the iPhone: record what usbmuxd reports and what the user sees.
5. Mid-transfer detach under USB only: offline `cableDetached`, no fallback; replug within 120 s resumes a byte-exact transfer.
6. Return to Auto by explicit choice after detach.
7. Reconnect storm: plug and unplug ten times in a minute; no crash, no leaked connections, no USB in Auto.
8. Sandbox: whether a sandboxed `TopspotMac` can reach `/var/run/usbmuxd`.
