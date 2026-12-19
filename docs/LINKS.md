# Data and control links · W1.2 hardening

Status: the logic that picks peer Wi-Fi candidates (`PeerCandidates`) and judges paths (`PathClassifier`) is Foundation only and runs in Linux CI. The Network.framework and CoreBluetooth adapters (`PeerWiFiLink.swift`, `ControlCentral.swift`) are written against public iOS 17 / macOS 14 API and have **not been compiled or run on a device**. Nothing on this page has passed a device trial. Statements marked *assumption* are what the code relies on and what the trials below must confirm.

Policy this page implements: BLE control is mandatory in every mode; peer-to-peer Wi-Fi (AWDL) is the default data link; BLE data is the fallback; USB only by explicit choice; Personal Hotspot is never used; shared infrastructure Wi-Fi never carries the Topspot data link.

Every data link, whatever carries it, runs its own Noise KK handshake bound to the BLE control session hash and to the transport the gateway armed (D08). The settings below limit *where* a link can form; the bound handshake decides *whether* it is the paired device. Nothing here replaces it.

Since S1.4 (wire version `topspot-data-v2`) the handshake ends with key confirmation: straight after it reads message 2, the Mac sends one fixed sealed record (`DataLinkConfirmation`) before anything else, and the iPhone counts a stream link ready only when that record opens as the first record. Anything else first, or nothing before the owner's deadline, fails the link. The Mac is ready after message 2, as before. "Bound" and `.ready` below mean ready in this sense. *Not yet compiled or tested on devices.*

## Summary

| Link | Set before connecting | Checked after connecting | What an attacker on that network can still do |
|---|---|---|---|
| BLE control and BLE data | Topspot GATT service, two characteristics, notifications, writes without response, `maximumWriteValueLength` | Noise KK control handshake; channel byte per characteristic; bounded framing and credit; on BLE data, the bound handshake and key confirmation | See the service UUID, jam, inject fragments that tear the link down (SECURITY gap 2), replay control message 1 to hold the gateway's slot (gap 1). Cannot read, send or authorise data. |
| Peer Wi-Fi (AWDL) | Peer-to-peer allowed; cellular, loopback, wired and `.other` (tunnels) types prohibited; expensive paths prohibited; every present non-peer interface prohibited by instance; each dial pinned to the peer interface it was seen on | `PathClassifier`: interface in use, hotspot address range, endpoint scope agreement; then the bound handshake and key confirmation | See that a session started (gap 3); copy the advertisement (costs the iPhone one failed attempt); answer a dial with a recorded message 1 (costs one attempt; never binds); connect and stall (holds one of four pending slots for 6 s); jam. Cannot bind, read or send. |
| USB (explicit choice) | iPhone: loopback-only listener on port 7893, local only, only while USB is armed. Mac: usbmuxd stream to that port | iPhone: path must be loopback; both: the bound handshake; iPhone: key confirmation | Another iPhone app can connect to the loopback port while USB is armed. With `USBDataListener.start(port:makeSession:)` it holds one of four pending slots for at most 5 s; with the older `onConnection` path, which the iPhone app still uses until it moves over, it holds the gateway's single USB slot (gap 8). Cannot bind. See [USB.md](USB.md). |

## Peer Wi-Fi

### Parameters on both ends (`TopspotBonjour.parameters`)

Public `NWParameters` properties used, on the Mac's `NWListener`, the iPhone's `NWBrowser` and each iPhone `NWConnection`:

- `includePeerToPeer = true`. Allows AWDL; it does not require it.
- `prohibitedInterfaceTypes = [.cellular, .loopback, .wiredEthernet, .other]`. Cellular never carries the link itself (the iPhone's outbound traffic uses cellular through the SOCKS server, not the link). Wired covers Ethernet and the cable's network. `.other` is how `utun*`/`ipsec*` tunnels appear, including other VPNs and Topspot's own system-routing utun ([ROUTING.md](ROUTING.md), peer Wi-Fi bullet). *Assumption:* `awdl0` and `llw0` report `.wifi`, not `.other`; if they report `.other`, no peer link can form and `.other` must come out of the list (trial LT1).
- `prohibitExpensivePaths = true`. The Mac marks a network reached through Personal Hotspot as expensive. *Assumption:* AWDL is never marked expensive (LT1).
- `prohibitedInterfaces`: every interface `NWPathMonitor` lists when the link starts whose name `PathClassifier.excludedFromPeerLink` rejects, which is everything except `awdl*` and `llw*`: `en*` (infrastructure Wi-Fi and Ethernet), `utun*`, `ipsec*`, `pdp_ip*`, `bridge*`/`ap*`, `anpi*`, `lo*` and unknown names. Public API has no interface type that tells infrastructure Wi-Fi from AWDL, so infrastructure Wi-Fi is kept out by instance. If the monitor does not answer within 1 s the link starts with the type prohibitions alone.
- `requiredInterface` (iPhone dials only): the peer interface the advertisement was seen on, from `NWBrowser.Result.interfaces`. A dial to a target seen on `awdl0` cannot leave `awdl0`.
- TCP: no delay, keepalive after 10 s idle. No TLS: the bound Noise handshake and sealed records protect the stream.

Runtime checks only, not settable through public API:

- An interface that appears after the link starts (a VPN connecting) is not in `prohibitedInterfaces`. `.other` and the path check cover it.
- Whether `NWListener` limits its Bonjour registration and accepted connections to the interfaces its parameters allow is not documented for `prohibitedInterfaces`. *Assumption:* it does; trial LT3 decides. If it does not, see "What an infrastructure peer can still do".
- Which interface a connection really uses. Checked after connect, below.

### Mac: `PeerWiFiListener`

Publishes `_topspot._tcp` with a random instance name and the TXT tag `t` (eight bytes of SHA-256 over a label and the control session hash, `PeerDiscoveryTag`), using the parameters above. For each incoming connection it creates a fresh initiator `SecureStreamSession` and holds at most 4 handshakes at once, each for at most 6 s. More connections than that are refused while full. The Mac sends handshake message 1 only after the path check accepts the connection, so a connection that arrives over a refused path receives nothing. The first connection that completes the handshake is handed to the app through `onBound`; every other pending handshake is cancelled and new connections are refused until `stop`. Before this change the Mac kept the first connection it accepted, so a stranger who connected first held the only slot until it closed.

### iPhone: `PeerWiFiDialer` and `PeerCandidates`

The dialer keeps browsing while it dials. Each Bonjour result carrying the session tag becomes one candidate per interface it was seen on (or one unscoped candidate when the result lists none). `PeerCandidates` (TopspotCore, tested on Linux) decides:

- **Never dialed:** candidates seen on any interface that is not peer-to-peer.
- **Order:** candidates on a peer interface before unscoped ones, then first seen first. The tag cannot be computed before the real Mac publishes it, because it is derived from the control session hash, so a copy is seen no earlier than the original except within one batch of results.
- **Outcome memory:** a failed bound handshake or a wrong path rejects the candidate for the rest of this arm, also if it is advertised again (64 rejections remembered). A connection failure, a plain close or a timeout is retried once after 1 s, because the real Mac refuses while busy. A withdrawn advertisement is dropped unless an attempt to it is in flight.
- **Bounds:** 2 attempts in flight, 6 s per attempt, 2 attempts per candidate, 8 attempts in total, 16 live candidates, 30 s from arming. Past any bound the dialer stops and reports `onExhausted`, and the gateway reports the peer Wi-Fi link failed so the session falls back to BLE.

On success the bound link goes to the app through `onBound`, every other attempt is cancelled and browsing stops. Success means the Mac's key confirmation opened; a host that answers with a recorded message 1 gets message 2 but cannot confirm, so its attempt fails (a wrong record) or times out (silence), like any other bad candidate. The defaults let the real Mac bind even when three silent copies sort ahead of it (test `testCopyBeatsTheRealPeerToEveryInterfaceAndTheRealPeerStillBindsInTime`).

### Checked after connect (`SecureConnection`)

1. **Path.** On `.ready`, `PathClassifier.classify(interfaceNames:addresses:scopedInterfaceNames:)` uses the connection's `currentPath`: the first of `availableInterfaces` is taken as the interface in use; local or remote IPv4 in 172.20.10.0/28 means Personal Hotspot; the interface each endpoint is scoped to (for example `fe80::1%awdl0`) must classify the same as the interface in use, or the path is `unknown`. Only `peerToPeer` is accepted for peer Wi-Fi. A refused path is reported as `pathRejected` and the connection closes. This is the final gate whatever the parameters did.
2. **Identity.** The bound Noise KK handshake: right pair of devices, this control session, transport `peerWiFi`. A failure closes the link for good.
3. **Key confirmation (S1.4).** `SecureConnection` reports `.ready` when its `SecureStreamSession` is ready: on the Mac after message 2, with the confirmation already written; on the iPhone only after the confirmation opens as the first record. Records that arrived in the same read follow `.ready` as `.data`. The iPhone sends nothing before then (`send` throws `notBound`), so its resume record (D11) always follows the confirmation.
4. **Deadline.** A link not ready in time closes with `DataLinkError.readyTimedOut`: the session's `readyDeadline` if the owner set one, else `SecureConnection.defaultReadyTimeout` (10 s) from `start()` or `adoptOpenConnection()`. The Mac's listener (6 s), the iPhone's dialer (6 s per attempt) and `USBDataListener` (5 s) end attempts sooner. A timeout counts as `timedOut` for `PeerCandidates`.

### What an attacker can still do

- **On the same infrastructure Wi-Fi as the Mac.** If the listener restriction holds (LT3), nothing reaches the listener. If it does not: see the advertisement and its tag (SECURITY gap 3), connect over `en0` (the path check refuses it before message 1 is sent), and while connected occupy one of the four pending slots for up to 6 s. Repeated, that can delay or deny peer Wi-Fi; the session then stays on or falls back to BLE.
- **Within AWDL range.** See the advertisement, copy it under another name or the same name, and answer dials. A copy costs the iPhone one attempt (handshake failure is permanent for that candidate; a silent copy costs up to 6 s of one of two attempt slots). Enough copies in the first batch can use up the 8 attempts or the 30 s; the result is a fallback to BLE, not a bound link. Jamming has the same effect.
- **Replay of data-link message 1.** Noise KK message 1 carries nothing fresh from the iPhone, so someone who recorded this session's message 1 from the Mac and gets the iPhone to dial them still receives message 2. Before S1.4 the iPhone then reported peer Wi-Fi bound to a link that could neither read nor send. Since S1.4 the iPhone waits for the Mac's key confirmation, which the attacker cannot seal, so the attempt fails or times out and the dialer moves on (SECURITY gap 11, closed in source; not yet compiled or tested on devices).
- **A VPN or other tunnel on either device.** Prohibited by type and by instance; if one still carries a connection, the path is `unknown` and refused.
- **Local processes on the Mac.** Loopback is prohibited on the listener; whether that stops a local process reaching the listener through the Mac's own addresses is part of LT3. They cannot bind.

## BLE control and BLE data

Set: the Mac scans only for the Topspot service UUID, connects with default options, discovers the two characteristics, enables notifications on both, writes without response and sizes fragments to `maximumWriteValueLength(for: .withoutResponse)`. Nothing is written until both notifications are on.

Checked: every control message after the two handshake messages is sealed by Noise KK; each fragment's channel byte must match the characteristic it arrived on; framing, reassembly age and credit are bounded (`BLEFlow`). BLE data runs the same `SecureStreamSession` as the other data links, so since S1.4 the gateway counts it bound only after the Mac's key confirmation (both apps read `isEstablished`, which now means that). The BLE data path has no ready deadline of its own; the session machines' grace and the control link bound it.

Control loss on the Mac (`ControlCentral`) is reported once per link through `onLinkLost`, for:

- a disconnect or a failed connection;
- the gateway invalidating or removing the Topspot service (`peripheral(_:didModifyServices:)`), which is how the gateway drops a client because iOS has no public call to disconnect one central. The Mac reports the loss with `ControlServiceInvalidated`, resets its flow and disconnects; the app rescans and runs a fresh connection, discovery and handshake;
- Bluetooth turning off, resetting or losing authorisation.

Each loss clears the characteristics, the ready flag and the `BLEFlowEndpoint`, so no fragment, credit or queued message crosses into the next link. Callbacks from the old service's characteristics, or from another peripheral, are ignored. A disconnect the Mac requested after it already reported the loss is not reported again.

What an attacker can still do: recognise a Topspot gateway by its fixed service UUID (gap 3), jam, inject fragments below encryption (gap 2, ends in a detected error and a torn-down link) and replay control message 1 (gap 1).

## USB

See [USB.md](USB.md). Since S1.4, `USBDataListener.start(port:makeSession:)` mirrors `PeerWiFiListener`: up to 4 loopback connections run the bound handshake at once, each for at most 5 s; the first whose key confirmation opens goes to the app through `onBound`, every other attempt is cancelled and new connections are refused until `stop`. Another iPhone app that connects first, or a replayed message 1, costs a slot for seconds instead of holding the USB link (gap 8). The older `start(port:)` with `onConnection` still works and still hands over every raw connection; the iPhone app keeps the first one, so until the app moves to the new call that part of gap 8 stays open (owner: the iPhone app). Either way the iPhone counts a USB link ready only after the key confirmation. Not yet compiled or tested on devices.

## Device trials

Run with Personal Hotspot off throughout ([evidence/README.md](../evidence/README.md)); the hotspot refusals are covered by unit tests only. Record results as sanitized `evidence/` summaries with no network names, addresses or device identifiers.

| ID | Setup | Pass |
|---|---|---|
| LT1 | Log `NWInterface.type` and `NWPath.isExpensive` for every interface the path monitor, the browser results and a ready peer connection report, on both devices. | `awdl0`/`llw0` are not `.other` and not expensive; `utun*` is `.other`. Otherwise change `TopspotBonjour.prohibitedInterfaceTypes` and record why. |
| LT2 | Mac and iPhone both joined to the same infrastructure Wi-Fi; start a peer Wi-Fi session. | Link binds; trace shows `peerToPeer`; no `pathRejected` for `infrastructureWiFi`; traffic counters on `en0` do not grow with the transfer. |
| LT3 | Third machine on the Mac's Wi-Fi browses `_topspot._tcp` and opens TCP connections to the advertised port over the LAN; also from a local process on the Mac. | Record whether the service is visible and connections are accepted. Required: no handshake byte is sent to them, the real iPhone still binds. If visible, update SECURITY gap 3. |
| LT4 | Second device copies the session's TXT tag: (a) new name, silent; (b) new name, closes at once; (c) same instance name; (d) eight copies. | iPhone binds to the real Mac within 30 s in (a)–(c), with the failures counted; in (d) either binds or falls back to BLE cleanly. |
| LT5 | VPN connected on the Mac, then on the iPhone, before and after the session starts; then with Topspot system routing on (R1). | Link stays on AWDL or is refused; never carried by a utun; no peer traffic enters Topspot's utun. |
| LT6 | Open more than four silent connections to the Mac's listener from the LAN or AWDL while the iPhone dials. | Each is dropped within 6 s; the iPhone binds after retrying or the session falls back to BLE. |
| LT7 | During a session: Remove Mac and Stop on the gateway; toggle Bluetooth on the Mac; walk out of range. | One control loss per event in the Mac trace, a fresh handshake on reconnect, no framing or credit error after reconnecting. |

## Tests in CI

`Packages/TopspotCore/Tests/TopspotSecurityTests/KeyConfirmationTests.swift` (S1.4): the Mac is ready on message 2 and the iPhone only on the confirmation; a replayed message 1 is answered but never ready, whatever follows; a confirmation from another session, transport, connection or paired Mac fails; data, a resume record or any other record before the confirmation fails; records in the same read as the confirmation are delivered at every chunk size; the iPhone-first resume record (D11) flows between two ends that behave like the apps; ready deadlines on both ends; a version 1 client is refused. `AdversarialTests` fuzzes both handshake stages of the gateway with fixed keys.

`Packages/TopspotCore/Tests/TopspotCoreTests/PeerCandidatesTests.swift`: ordering and interface exclusion, best scope for a multi-interface result, copied advertisement with a failed handshake, no redial after rejection, retry of busy failures, attempt timeout and concurrency, attempt and deadline bounds, withdrawn advertisements and stale reports, flood bounds, the worst case against the defaults, and the new `PathClassifier` scope and exclusion rules.
