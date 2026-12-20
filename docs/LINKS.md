# Data and control links · W1.2 hardening

Status: `PeerCandidates` and `PathClassifier` are Foundation only and tested in Linux CI. The Network.framework and CoreBluetooth adapters (`PeerWiFiLink.swift`, `ControlCentral.swift`) are written against public iOS 17 / macOS 14 API and have **not been compiled or run on a device**. Nothing here has passed a device trial; statements marked *assumption* are what the code relies on and the trials below must confirm. Link policy: [ARCHITECTURE.md](ARCHITECTURE.md#what-it-does).

The settings below limit *where* a link can form. *Whether* it is the paired device is decided by the bound data-link handshake and key confirmation ([D20](DESIGN.md#d20--data-link-key-confirmation--2026-12-19)): straight after message 2 the Mac sends one fixed sealed record (`DataLinkConfirmation`); the iPhone counts a link ready only when that record opens as the first record, and anything else first, or nothing before the owner's deadline, fails the link. The Mac is ready after message 2. "Bound" and `.ready` below mean ready in this sense.

## Summary

| Link | Set before connecting | Checked after connecting |
|---|---|---|
| BLE control and BLE data | Topspot GATT service, two characteristics, notifications, writes without response, `maximumWriteValueLength` | Noise KK control handshake; channel byte per characteristic; bounded framing and credit; on BLE data, the bound handshake and key confirmation |
| Peer Wi-Fi (AWDL) | Peer-to-peer allowed; cellular, loopback, wired and `.other` (tunnels) types prohibited; expensive paths prohibited; every present non-peer interface prohibited by instance; each dial pinned to the peer interface it was seen on | `PathClassifier`: interface in use, hotspot address range, endpoint scope agreement; then the bound handshake and key confirmation |
| USB (explicit choice) | iPhone: loopback-only listener on port 7893, only while USB is armed. Mac: usbmuxd stream to that port | iPhone: path must be loopback; the bound handshake and key confirmation ([USB.md](USB.md)) |

## Peer Wi-Fi

### Parameters on both ends (`TopspotBonjour.parameters`)

Public `NWParameters` properties, on the Mac's `NWListener`, the iPhone's `NWBrowser` and each iPhone `NWConnection`:

- `includePeerToPeer = true`. Allows AWDL; it does not require it.
- `prohibitedInterfaceTypes = [.cellular, .loopback, .wiredEthernet, .other]`. Cellular never carries the link itself (the iPhone's egress uses cellular through the SOCKS server, not the link). Wired covers Ethernet and the cable's network. `.other` is how `utun*`/`ipsec*` tunnels appear, including other VPNs and Topspot's own system-routing utun ([ROUTING.md](ROUTING.md#exclusions)). *Assumption:* `awdl0` and `llw0` report `.wifi`, not `.other`; otherwise no peer link can form and `.other` must leave the list (LT1).
- `prohibitExpensivePaths = true`. The Mac marks a network reached through Personal Hotspot as expensive. *Assumption:* AWDL is never expensive (LT1).
- `prohibitedInterfaces`: every interface `NWPathMonitor` lists at start that `PathClassifier.excludedFromPeerLink` rejects, which is everything except `awdl*` and `llw*`: `en*` (infrastructure Wi-Fi and Ethernet), `utun*`, `ipsec*`, `pdp_ip*`, `bridge*`/`ap*`, `anpi*`, `lo*` and unknown names. Public API has no type that tells infrastructure Wi-Fi from AWDL, so it is kept out by instance. If the monitor does not answer within 1 s the link starts with the type prohibitions alone.
- `requiredInterface` (iPhone dials only): the peer interface the advertisement was seen on (`NWBrowser.Result.interfaces`).
- TCP: no delay, keepalive after 10 s idle. No TLS: the bound Noise handshake and sealed records protect the stream.

Not settable through public API, so checked at runtime: an interface that appears after start (a VPN connecting) is not in `prohibitedInterfaces`, so `.other` and the path check cover it; whether `NWListener` limits its Bonjour registration and accepted connections to the allowed interfaces is undocumented (*assumption:* it does; LT3); which interface a connection really uses (checked after connect).

### Mac: `PeerWiFiListener`

Publishes `_topspot._tcp` with a random instance name and the TXT tag `t` (eight bytes of SHA-256 over a label and the control session hash, `PeerDiscoveryTag`). Each incoming connection gets a fresh initiator `SecureStreamSession`; at most 4 handshakes run at once, each for at most 6 s, and more connections are refused while full. Message 1 is sent only after the path check accepts the connection. The first connection that completes goes to the app through `onBound`; the other pending handshakes are cancelled and new connections refused until `stop` (or `acceptNext`, [RECOVERY.md](RECOVERY.md)).

### iPhone: `PeerWiFiDialer` and `PeerCandidates`

The dialer keeps browsing while it dials. Each Bonjour result carrying the session tag becomes one candidate per interface it was seen on (or one unscoped candidate when it lists none). `PeerCandidates` decides:

- **Never dialed:** candidates seen on any interface that is not peer-to-peer.
- **Order:** peer interface before unscoped, then first seen first. The tag comes from the control session hash, so a copy is seen no earlier than the original except within one batch of results.
- **Outcome memory:** a failed bound handshake or wrong path rejects the candidate for the rest of this arm, also if re-advertised (64 rejections remembered). A connection failure, plain close or timeout is retried once after 1 s, because the real Mac refuses while busy. A withdrawn advertisement is dropped unless an attempt to it is in flight.
- **Bounds:** 2 attempts in flight, 6 s per attempt, 2 attempts per candidate, 8 in total, 16 live candidates, 30 s from arming. Past any bound the dialer reports `onExhausted` and the session falls back to BLE.

On success the bound link goes to the app through `onBound`, every other attempt is cancelled and browsing stops. A host answering with a recorded message 1 gets message 2 but cannot confirm, so its attempt fails or times out. The defaults let the real Mac bind even when three silent copies sort ahead of it (`testCopyBeatsTheRealPeerToEveryInterfaceAndTheRealPeerStillBindsInTime`).

### Checked after connect (`SecureConnection`)

1. **Path.** On initial readiness and at I/O boundaries, peer Wi-Fi needs a satisfied path that `PathClassifier` identifies as peer. A known hotspot address overrides other evidence; otherwise scoped endpoints must agree and appear among the available interface classes. Without an endpoint scope, all available classes must agree. The first available interface is **not** evidence of which interface carried a packet. Bound-path update callbacks also recheck the reported snapshot. Ambiguity closes the link rather than forwarding on an unverified interface. See [peer-loss recovery and evidence limits](PEER-LOSS.md).
2. **Identity.** The bound Noise KK handshake: right pair of devices, this control session, transport `peerWiFi`. A failure closes the link for good.
3. **Key confirmation.** `.ready` on the Mac after message 2, with the confirmation written; on the iPhone only after it opens. Records in the same read follow `.ready` as `.data`. The iPhone sends nothing before (`send` throws `notBound`), so its resume record (D11) follows the confirmation.
4. **Deadline.** A link not ready in time closes with `DataLinkError.readyTimedOut`: the session's `readyDeadline` if set, else `SecureConnection.defaultReadyTimeout` (10 s) from `start()` or `adoptOpenConnection()`. The listener (6 s), the dialer (6 s per attempt) and `USBDataListener` (5 s) end attempts sooner. A timeout counts as `timedOut` for `PeerCandidates`.

## BLE control and BLE data

Set: the Mac scans only for the Topspot service UUID, connects with default options, discovers both characteristics, enables notifications on both, writes without response and sizes fragments to `maximumWriteValueLength(for: .withoutResponse)`. Nothing is written until both notifications are on.

Checked: every control message after the two handshake messages is sealed by Noise KK; each fragment's channel byte must match its characteristic; framing, reassembly age and credit are bounded (`BLEFlow`). BLE data runs the same `SecureStreamSession` as the other links, so the gateway counts it bound only after key confirmation (`isEstablished`). It has no ready deadline of its own; the setup deadline (D24), grace and the control link bound it.

`ControlCentral` reports control loss once per link through `onLinkLost`, for a disconnect or failed connection; the gateway invalidating or removing the Topspot service (`peripheral(_:didModifyServices:)`, how the gateway drops a client, since iOS cannot disconnect one central), reported as `ControlServiceInvalidated` before the Mac resets its flow, disconnects and runs a fresh connection and handshake; and Bluetooth turning off, resetting or losing authorisation. Each loss clears the characteristics, the ready flag and the `BLEFlowEndpoint`, so no fragment, credit or queued message crosses into the next link. Callbacks from an old service or another peripheral are ignored, and a disconnect the Mac requested after reporting the loss is not reported again.

## What an attacker can still do

None of these can bind a link, read or send data. Gap numbers are [SECURITY.md](SECURITY.md#known-gaps)'s.

- **Near the BLE link:** recognise a Topspot gateway by its fixed service UUID (gap 3), jam, inject fragments below encryption that tear the link down (gap 2), replay control message 1 to hold the gateway's slot (gap 1).
- **On the Mac's infrastructure Wi-Fi:** if the listener restriction holds (LT3), nothing reaches the listener. If not: see the advertisement and tag (gap 3), connect over `en0` (refused before message 1) and hold one of the four pending slots for up to 6 s. Repeated, that delays or denies peer Wi-Fi; the session stays on or falls back to BLE.
- **Within AWDL range:** copy the advertisement under any name and answer dials. A copy costs the iPhone one attempt (a failed handshake rejects that candidate; a silent copy costs up to 6 s of one of two slots). Enough copies in the first batch use up the 8 attempts or 30 s, giving a fallback to BLE, as jamming does.
- **Replay of data-link message 1:** the iPhone answers with message 2 but waits for a key confirmation the attacker cannot seal, so the attempt fails or times out (gap 11, closed in source).
- **A VPN or other tunnel on either device:** prohibited by type and instance; a connection it still carries classifies `unknown` and is refused.
- **Local processes on the Mac:** loopback is prohibited on the listener; whether that stops them reaching it through the Mac's own addresses is part of LT3.
- **Another iPhone app on the USB loopback port:** holds one of four pending slots for at most 5 s (gap 8; [USB.md](USB.md)).

## Device trials

Run with Personal Hotspot off throughout ([evidence/README.md](../evidence/README.md)); the hotspot refusals are covered by unit tests only. File sanitized results from [the LT template](../evidence/templates/LT-link-trials.md), with no network names, addresses or device identifiers.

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

`TopspotSecurityTests/KeyConfirmationTests.swift`: Mac ready on message 2, iPhone only on the confirmation; a replayed message 1 is answered but never ready; a confirmation from another session, transport, connection or paired Mac fails; anything before the confirmation fails; records in the same read are delivered at every chunk size; the iPhone-first resume record flows between two app-like ends; ready deadlines on both ends; a version 1 client is refused. `AdversarialTests` fuzzes both handshake stages of the gateway.

`TopspotCoreTests/PeerCandidatesTests.swift`: ordering and interface exclusion, best scope for a multi-interface result, copied advertisement with a failed handshake, no redial after rejection, retry of busy failures, attempt timeout and concurrency, attempt and deadline bounds, withdrawn advertisements and stale reports, flood bounds, the worst case against the defaults, and the `PathClassifier` scope and exclusion rules.
