# Topspot · BLE radio use (P2.4)

Status 2026-12-19: the changes below are written in `ControlCentral.swift`, `ControlPeripheral.swift` and `GATT.swift` against the public CoreBluetooth API (iOS 17.5, macOS 14.5). **Nothing here has been compiled, run on a device or measured.** Every power statement is a reasoned expectation from Apple's documented behaviour, not a reading. The app edits in section 3 are not applied.

Policy unchanged: BLE control is mandatory and stays up for the whole session in every mode; peer Wi-Fi (AWDL) is the default data link; BLE data is the fallback and low-demand path; USB only when selected; never Personal Hotspot. No private API, background-mode trick or keep-alive is added. Every security and flow check stays: the channel byte per characteristic, bounded framing and credit, sealed credit (D21), quiet disconnect and link generations (B2.4).

## 1 · Decisions

| # | Decision | Where | Why | Power trade-off |
|---|---|---|---|---|
| R1 | The Mac scans only for the Topspot service UUID, without `AllowDuplicates`, and only between `startScanning()` and the next `stopScanning()`, `connect(_:)` or `disconnect()`. A scan asked for while Bluetooth is off starts when it comes on. | `ControlCentral` | Apple's guidance: filter by service, no duplicates, stop once a connection is pending. Before P2.4 the scan stopped only when the app called `stopScanning()` just before `connect(_:)`, so a Disconnect or an ended pairing while the Mac was still looking left the scan running until quit. | Less Mac radio time after a session ends. A scan request made before power-on is no longer dropped silently. |
| R2 | The iPhone advertises only while the app wants it (Start or an open pairing window, as before) **and** no client holds the link. Advertising stops when one client has subscribed to both characteristics and resumes as soon as that client is dropped. | `ControlPeripheral.publishIfReady`, `dropClient` | One client per gateway in this phase (X1 adds isolated multi-client): a second central that connects during a session is never accepted, so advertising during a session only costs airtime and draws connections that are refused. | See "Advertising while connected" below. |
| R3 | State restoration restores the published service but never re-arms advertising. A restored advertisement stops once Bluetooth is on. | `ControlPeripheral.peripheralManager(_:willRestoreState:)` | A relaunched process is never serving (`GatewayController` starts stopped and only the user starts it), so a restored advertisement drew a Mac that could not get a session, woke the iPhone for each of the Mac's recovery attempts and timed out on the 10 s authentication deadline (D25). | No iPhone wakeups and no Mac connection attempts against a gateway that cannot serve. The Mac goes offline after its bounded recovery either way. |
| R4 | Both characteristics keep writes without response (Mac to iPhone) and notifications (iPhone to Mac). No acknowledged writes, no indications. | `GATT.swift` doc corrected; properties unchanged | An acknowledged write or an indication costs an ATT round trip per fragment, at least one connection interval each. The link layer already acknowledges and retransmits every packet; the Mac writes only while `canSendWriteWithoutResponse` is true and resumes in `peripheralIsReady`, and the iPhone resumes in `peripheralManagerIsReady` when `updateValue` refuses, so the OS never drops a fragment silently. Control's ordering and integrity come from the Noise session: a lost or reordered sealed message fails the session, which is control loss, handled as any other. The handshake itself is bounded by the authentication deadline (D25). The previous comment in `GATT.swift` ("acknowledged writes" for control) was wrong; the code already used writes without response. | Fewer radio events per message on both ends, and no extra wait under power-saving latency (R6). |
| R5 | Fragments are sized to the negotiated MTU: the Mac reads `maximumWriteValueLength(for: .withoutResponse)` once both notifications are on (moved from characteristic discovery); the iPhone reads `central.maximumUpdateValueLength` at each subscription, as before. | `ControlCentral` (`didUpdateNotificationStateFor`) | The MTU exchange runs at connection time and may not be finished when characteristics are discovered; by the time both subscriptions are confirmed it is. Nothing is written before that point, so no fragment is cut at the old length. | A 4096-byte data message takes about 230 fragments at the 20-byte minimum and about 23 at a typical negotiated 182 bytes (`BLEFraming`: 4 header bytes on the first fragment, 2 on each later one). Fewer, fuller packets per message. |
| R6 | New knob `ControlPeripheral.prefersLowLatency: Bool?`: true asks iOS for `.low` connection latency, false for `.high`, nil (the default) leaves the latency the Mac chose. Applied when the client has subscribed to both characteristics and whenever it changes. | `ControlPeripheral` (`setDesiredConnectionLatency(_:for:)`) | Only the peripheral can ask on Apple platforms (`CBCentral` has no such call). Use `.low` while the link is being set up (handshake, pairing) and while BLE is armed or active for data, `.high` once control is proven and data rides peer Wi-Fi, USB or nothing. | `.high` lets both radios skip connection events while only control flows, which is most of a session (peer Wi-Fi carries bursts). Cost: each control round trip (proposal, decision, ping, goodbye) takes longer. Apple documents no intervals, so the size of both effects is measured, not assumed (section 4). |
| R7 | Stop leaves no BLE radio work behind: the iPhone never scans; Stop stops advertising and removes the service one turn later (unchanged, `GatewayMachine` `.stopAdvertising`); after Stop a pairing window advertises only while it is open. On the Mac, Disconnect now also stops a scan (R1). | both | Advertising or scanning with no session to serve is pure cost. | none |

Not changed, with the reason:

- **Advertisement content.** The service UUID alone, no local name: the smallest packet, and nothing that names the device (PRIVACY-TOPSPOT.md). The advertising interval is chosen by iOS (fast in the foreground, slow in the background, overflow area while backgrounded) and has no public setter.
- **Connection options.** The Mac connects with default options; none of the public options affects power.
- **Background modes.** The iPhone keeps exactly `bluetooth-peripheral`; the Mac needs none. State restoration (`restoreIdentifier`) stays declared so CoreBluetooth keeps the published service across a relaunch (APPSTORE.md).
- **L2CAP channels.** D04 asks to compare credit-based L2CAP; not attempted here, because it would replace the GATT data path and its tested flow control. It stays a measured comparison for B2.2.
- **Scan length during recovery.** `SessionMachine` keeps a control connection attempt (`controlConnecting`) open until a gateway is found, so a Mac whose iPhone has gone away scans until Disconnect. Bounding a scan attempt (and counting it against the recovery budget) is a `TopspotCore` change, left as the next step (section 5).

### Advertising while connected (R2)

Does the gateway need to keep advertising during a session for reconnection? No, as long as it starts again when the client goes:

- **When the link drops** (range, Bluetooth on the Mac turned off, the Mac quitting), iOS ends the client's subscriptions and calls `didUnsubscribeFrom`; that is already the only signal the gateway uses for client loss (`onClientGone`). `dropClient` now advertises again in the same step, so the Mac's scan (or, in the `rediscovery` variant, its direct `connect` to the known identifier, which needs a connectable advertisement too) finds the iPhone as soon as the iPhone itself knows the link is gone.
- **When the gateway drops the client** (protocol failure, goodbye, revocation, missed authentication deadline), the app removes and re-adds the service and calls `startAdvertising()` again (`resetBluetoothLink`), which is unchanged and advertises once the service is added.
- **When the Mac drops the link quietly** (`ControlCentral.disconnect()` after a declared loss), the Mac's Bluetooth stack disables the notifications it no longer needs, so the iPhone gets `didUnsubscribeFrom` and advertises again.

The options were (a) keep advertising during a session, as before, or (b) stop while a client holds the link and restart on its loss. (b) was chosen: it removes all advertising airtime for the length of every session and refuses no connection the gateway would have accepted. What (b) gives up:

- A second Mac cannot see the gateway during a session. It could not use it either: `didSubscribeTo` ignores any central but the current client. Pairing a second Mac while one is connected now finds no iPhone instead of connecting to one that never answers; the pairing screen's guidance may need a line (section 3, edit 4).
- If the iPhone is slower than the Mac to notice a dropped link (its supervision timeout runs out later), the Mac's scan waits for it. The scan is not bounded today, so this delays reconnection by that difference but does not prevent it.
- The one case that would break reconnection is an iPhone that never gets `didUnsubscribeFrom` for a client the Mac has given up, for example if macOS kept the physical link and the notification registration for another reason. The gateway would then neither report the loss nor advertise. Before P2.4 the same case already left the stale client in place (no `onClientGone`, the session held), but the gateway still advertised. Device check RT2 below decides it. If it fails, the remedy is Apple's documented reconnection order on the Mac: `retrievePeripherals(withIdentifiers:)`, then `retrieveConnectedPeripherals(withServices: [TopspotGATT.service])`, then scanning, which finds a system-connected gateway without any advertisement.
- X1 (several clients) must advertise while it can still accept another client; `publishIfReady`'s `isLinkOpen` test becomes "has room for another client".

## 2 · API changes

- `ControlCentral`: no signature change. `startScanning()` remembers the request until `stopScanning()`, `connect(_:)` or `disconnect()`; `connect(_:)` and `disconnect()` stop a scan.
- `ControlPeripheral`: new `public var prefersLowLatency: Bool?` (default nil, no effect until the app sets it). `startAdvertising()`, `stopAdvertising()` and `stop()` keep their signatures; advertising pauses by itself while a client holds the link.

## 3 · App edits for the integrator (not applied, not compiled)

1. **iPhone, `Topspot/iOS/GatewayController.swift`, `refreshPublished()`** (it runs at the end of every `apply(_:)`), add as the last line:

   ```swift
           // P2.4 (docs/RADIO.md): fast connection events while the link is set up or BLE is the
           // data path, power-saving ones once control is proven and data rides another path or none.
           peripheral.prefersLowLatency = !controlProven || gateway.armed == .bluetooth || gateway.active == .bluetooth
   ```

   `controlProven` is false before the Mac's first sealed message and during pairing, so a new client starts with `.low`. Setting the same value again does nothing.
2. **Mac, `Topspot/macOS/ClientController.swift`, `connectGateway(_:)`** (optional, smaller code): `central.stopScanning()` before `central.connect(device)` is now redundant, because `connect(_:)` stops the scan; it may be removed. Leaving it in changes nothing.
3. **`docs/PRIVACY-TOPSPOT.md`, Bluetooth bullet:** "While sharing is started, or while a pairing window is open, the iPhone advertises" becomes "While sharing is started and no Mac is connected, or while a pairing window is open and no Mac is connected, the iPhone advertises".
4. **iPhone pairing screen (`GatewayView`)**, optional: when a Mac is connected, say that another Mac can be paired after it disconnects (R2).
5. **`docs/DESIGN.md`**, new entry: "D27 · BLE radio use · 2026-12-19. The Mac scans only for the Topspot service without duplicates and only until a connection starts or the session ends. The iPhone advertises only while started or pairing and no client holds the link, and resumes on the client's loss; restoration never re-arms advertising. Both characteristics use writes without response and notifications; control's reliability comes from the link layer and the Noise session. Fragments use the negotiated MTU. The gateway asks for `.low` connection latency while the link is set up or BLE carries data and `.high` otherwise. Details in docs/RADIO.md." The board, README and WORKLOG lines are in the integrator's record.

## 4 · What to measure on devices

Run with the [B2.2 procedure](../evidence/B2.2-ble-procedure.md) setup and the [trial protocol](../evidence/README.md), Personal Hotspot off, and record energy the same way as [POWER.md section 5](POWER.md#5--what-stays-to-be-measured-b22-b12-p1-q11). Compare a build with app edit 1 against the same commit with `prefersLowLatency` left nil.

| ID | Check | Pass |
|---|---|---|
| RT1 | Mac: Connect with the iPhone out of range, then Disconnect; pair and cancel; fail a handshake. Watch scanning in the Bluetooth logging profile or PacketLogger. | No scan after Disconnect, an ended pairing or a refused handshake. |
| RT2 | iPhone: during a session, end the link each way (walk out of range, Bluetooth off on the Mac, quit the Mac app, gateway protocol reset, Mac Disconnect) with the Mac and iPhone signed in to the same Apple Account (so the system may hold its own BLE link). | The iPhone stops advertising once the client subscribes, advertises again within the supervision timeout of every loss, and the Mac reconnects without user action in each case (also with the `rediscovery` variant). Any case where it does not: record it and add the `retrieveConnectedPeripherals` step (section 1). |
| RT3 | iPhone killed by the system while serving (memory pressure in a debug build), then the Mac's recovery. | No relaunch loop: the iPhone is not woken repeatedly; the Mac goes offline after its recovery budget. |
| RT4 | Write length: log `maximumWriteValueLength(for: .withoutResponse)` at link ready and `maximumUpdateValueLength` at subscription on each device pair. | Both above 20 on current hardware; record the values. |
| RT5 | Latency: idle session on peer Wi-Fi for 10 minutes with BLE control only, `.high` against nil; then B2.2 workloads 0, 1, 4 and 5 with BLE data (`.low` against nil). | Energy per hour on both devices for each; control round trip (D18 ping, proposal to decision) median and range; time from link loss to `onLinkLost`/`onClientGone`. Keep `.high` if it saves energy and a proposal round trip stays well inside the 10 s answer deadline and interactive use; otherwise use `.medium` and record why. BLE data under `.low` must still meet H1-H5. |
| RT6 | Advertising airtime: iPhone serving one Mac for 10 minutes, foreground and locked, this build against the previous commit. | Energy per hour lower or equal; no change in reconnection time from RT2. |

## 5 · Next

- Device checks RT1-RT6 (B2.2, B1.2); decide `.high` or `.medium` for control-only links from RT5.
- `TopspotCore`: bound a control connection attempt's scan and count it against the recovery budget, so a Mac whose iPhone is gone stops scanning on its own.
- X1: advertise while there is room for another client.
