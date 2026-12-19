# Topspot threat model

Status: draft, 2026-12-19 (S1.2). Nobody outside the project has reviewed Topspot's security yet. Do not rely on it for anything sensitive until the release steps at the end of this page are done. The repository's root [SECURITY.md](../SECURITY.md) is the inherited Passthrough reporting policy and does not describe Topspot.

Design background: [D05](DESIGN.md#d05--security-and-network-ownership), [D08](DESIGN.md#d08--pairing-and-link-encryption--2026-12-19), [D11](DESIGN.md#d11--resume-protocol-across-links--2026-12-19) and [D12](DESIGN.md#d12--ble-flow-control--2026-12-19).

## What Topspot protects

| Asset | Where it lives | Why it matters |
| --- | --- | --- |
| Cellular egress | iPhone gateway | Whoever uses it spends the user's data plan, and their traffic leaves from the user's phone number and IP address. |
| Traffic content and destinations | Mac apps, the links between the devices, the iPhone SOCKS server | Browsing and app traffic. Public sites see it in the clear only if the app itself uses no TLS. |
| Long-term identity keys | Keychain on each device (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) | Whoever holds a device's private key plus a paired peer's public key can open sessions as that device. |
| The paired-device list | Keychain on each device | Adding a key grants access; removing one is how access is revoked. |
| Session keys and the control session hash | Memory only | They protect one session and bind its data links to it. |
| Privacy metadata | BLE adverts, Bonjour records, diagnostics | Can reveal that a Topspot device is nearby or that a session started. |

## Who might attack it

- **Nearby radio attacker.** Can listen to, record, replay, inject and jam BLE and Wi-Fi near either device, and can run its own BLE central or peripheral. Has no device keys.
- **Malicious app on the Mac.** Runs as the user or as another user on the same Mac. Can open loopback connections and browse Bonjour. Cannot read another app's Keychain items or memory without breaking the OS.
- **Malicious app on the iPhone.** Sandboxed. Can open loopback connections on the iPhone and browse Bonjour if the user grants local-network access.
- **Stolen unlocked phone.** Someone holds the gateway iPhone unlocked, so they can use its UI, including pairing and revoking.
- **Rogue Wi-Fi peer.** Another device on the same infrastructure Wi-Fi, or an AWDL peer, that can browse `_topspot._tcp` and connect to the Mac's peer Wi-Fi listener.
- **Cable attacker.** Controls the USB cable or the computer at the other end of it, or a usbmuxd client on the Mac.

Out of scope for now: a fully compromised OS on either device, the cellular carrier and everything beyond the iPhone's cellular interface, and physical attacks on the Secure Enclave.

## What each layer defends

| Layer | Code | Defends against | Does not defend against |
| --- | --- | --- | --- |
| Pairing: commit, offer, reveal, six-digit code, HMAC confirmations | `Pairing.swift`, `PairingFlow.swift`, `PairingMessage.swift` | A man in the middle during first pairing: the Mac commits before it sees the phone's keys, so a relay matches the codes with probability about 10⁻⁶ per attempt. Replayed or reflected confirmations, replayed commits and reveals, wrong lengths. The key is stored only after both users confirm and the peer's confirmation verifies. | A user who confirms codes that do not match. Abort injection (pairing messages travel unauthenticated, so an attacker can cancel a pairing). |
| Pairing window and ledger | `PairingWindow`, `PairingLedger` | Unbounded guessing: pairing needs a user action on the iPhone, each window allows 3 attempts, and 5 failures in 10 minutes lock pairing for 10 minutes, doubling on repeat up to 24 h. Failures and lockouts persist in the device store across restarts and windows; a missing or corrupt record starts a short lockout, and a clock moved back never ends a lockout early. | Not yet wired into the iPhone app or tested on devices; whether the record survives reinstall or backup restore is unchecked. |
| Noise KK on BLE control | `Noise.swift`, `SecureControl.swift` | Unpaired or revoked devices, impostor phones, tampering, replay and reordering of control messages, reflection. Nothing but the two handshake messages travels in the clear, and no identity is sent. | Replay of handshake message 1 (a property of KK, see the known gaps). Denial of service by jamming or by injecting BLE fragments. |
| Data-link binding | `SecureDataLink.swift`, `SecureStreamSession.swift` | A Wi-Fi peer, a cable or a stale link joining a session: each data link runs its own KK handshake whose prologue holds the control session hash and the armed transport, so a link from another session, another device or for an unagreed transport fails. Records are authenticated and ordered, and the first bad record fails the link for good. | Traffic analysis: record sizes and timing are visible. A peer that connects and then stalls, which only costs a connection slot. |
| Session state machines | `SessionMachine.swift`, `GatewayMachine.swift` | Acting on anything before authentication: no control message is accepted, and no data path is armed or activated, until control is up and the peer authenticated, also after control reconnects within the grace window. USB only under USB-only mode. Data without control is closed after a bounded grace period. | Messages the adapters wrongly mark as authenticated (see the known gaps). |
| BLE framing and flow control | `BLEFraming.swift`, `BLEFlow.swift` | Memory exhaustion: every buffer is bounded, data past the granted credit fails the endpoint, and partial messages expire. | Forged credit grants and forged framing (they sit below Noise; the worst effect found is a detected overrun that tears the link down). |
| Decoders | `ControlCodec`, `ResumeRecord`, `PairingMessage` | Hostile input: size is checked before parsing, nesting is refused, lengths are fixed where they can be. | Nothing further: they only run on bytes Noise already authenticated, except `PairingMessage`. |
| Network exposure | `LocalProxy` (loopback only, local endpoints only), the iPhone SOCKS server (no listener), the iPhone USB listener (loopback only), `strictCellular` | An open LAN proxy, Wi-Fi fallback on the gateway. | Other processes and other users on the same Mac using the loopback proxy, which is how the Mac's apps reach it. |

## Evidence

All of it runs under `swift test` on Linux and macOS without radios: `NoiseTests` (independent vectors), `PairingTests`, `PairingFlowTests`, `SecureControlTests`, `SecureDataLinkTests`, `SecureStreamSessionTests`, `ControlPlaneSimulationTests`, plus the S1.2 negative tests:

- `FuzzTests` (TopspotCore): seeded, deterministic fuzzing of `ControlCodec.decode`, `BLEReassembler.accept`, `BLEFlowEndpoint.receive` and `ResumeRecord.decode`, with memory bounds checked after every input; data beyond a grant; a forged grant.
- `PairingLedgerTests` (TopspotSecurity): persistence across restarts and windows, missing and corrupt records, clock going back, escalation and decay, caps.
- `LowOrderKeyTests` (TopspotSecurity): the small-order X25519 points are refused at every entry point, and what the crypto backend does with each is recorded.
- `AdversarialTests` (TopspotSecurity): fuzzing of `PairingMessage`, `SealedRecordCodec`, both ends of `SecureStreamSession` and `SecureControlResponder`; replayed control, data and pairing messages; reflected confirmations and transport messages; swapped roles; a revoked key; every combination of session and transport for a data link; bit flips at every position of a sealed record and of a sealed control message; truncated and extended records; no control before authentication in both machines.

None of this has run on a device, and none of it replaces review.

## Defects found by S1.2 and fixed

- `GatewayMachine` let a control link that reconnected during the grace window inherit the earlier authentication, so proposals, goodbyes and data links counted before the client authenticated again. The apps only deliver decrypted messages, so this was a missing defence rather than an open hole. It now tracks authentication per control link.
- `SealedRecordCodec` did not latch failure. A failed open leaves the Noise nonce unchanged, so a caller that kept reading after a rejected record could still receive later genuine records. `SecureStreamSession` already stopped at the first error; the codec now does too.
- `SecureStreamSession` refused any read longer than one handshake frame, so a reply that arrived in the same read as more than about 1 KB of records failed the link. The handshake buffer is still bounded by the frame length.

## Known gaps

1. **Closed in source, not yet tested on devices: the gateway trusted handshake message 1 alone.** `GatewayController` used to report the client authenticated as soon as `SecureControlResponder` answered message 1. KK message 1 is replayable, so someone who recorded a paired Mac's message 1 could, while that Mac's control was down, make the gateway show the Mac as connected, cancel the gateway's grace timer for an existing data link, and hold the gateway's single control slot, without being able to read or send anything. Since 2026-12-19 the gateway counts a client as authenticated only when its first sealed message opens (the Mac sends capabilities and settings sealed straight after the handshake). A replayed message 1 can still occupy the control slot until the Mac reconnects. Owner: the iPhone app.
2. **Credit grants and BLE framing sit below encryption** (D12). A radio attacker who can inject into the BLE connection can forge a grant or a fragment. Tests show this ends in a detected overrun or framing error and a torn-down link, not memory growth or data injection. Moving grants inside the session is open.
3. **Metadata.** The BLE service UUID is fixed, so an advertising gateway is recognisable as Topspot. Bonjour publishes `_topspot._tcp` with a random instance name on every non-cellular interface, so devices on the same Wi-Fi can see that a Topspot Mac is listening and when a new session starts. The TXT tag is derived from the session hash and does not link sessions. Record sizes and timing are visible on every link.
4. **Closed in source, not yet compiled, run or tested on devices: pairing limits were only per window and in memory.** Since S1.3 failures and lockouts live in a `PairingLedger` (`PairingLedger.swift`) that `PairingWindow` owns and the gateway saves through `DeviceStore` (Keychain item `pairing-ledger`), so restarting the app or opening a new window no longer resets them. Lockouts escalate: 5 failures in 10 minutes lock pairing for 10 minutes, and each further lockout doubles up to 24 hours; every full quiet day after a lockout steps the escalation down once, and a completed pairing resets it. There is still no lifetime cap; at the 24-hour ceiling an attacker gets about 5 guesses a day, each needing the user to open a window. Times are wall-clock. If the clock reads earlier than the latest time recorded, the ledger keeps the remaining lockout (and open window) as it stood then, never less. A missing, unreadable or corrupt ledger starts a 2-minute lockout that counts as a lockout for escalation; a new identity saves an empty ledger so that a later missing one is treated as lost. At most 32 failure times are kept. Still open: a clock set forward ends a lockout early, which needs the unlocked phone (gap 9) or a spoofed network time; whether the Keychain item survives reinstalling the app or is rolled back by restoring a backup to the same device is not checked; the iPhone app must load and save the ledger and pass wall-clock time (owner: the iPhone app).
5. **Nonce exhaustion is not tested.** `CipherState` refuses to use nonce 2⁶⁴−1, but the counter is private and reaching it takes 2⁶⁴ messages, so no test exercises it. There is no rekeying; sessions are expected to end long before.
6. **Closed in source, not yet compiled or run: low-order X25519 keys.** Since S1.3 `X25519KeyCheck` (`Noise.swift`) refuses the 7 small-order u-coordinates listed by libsodium and Bernstein, with and without the ignored top bit, wherever a peer key enters: the pairing offer and reveal (both keys), `DeviceStore.addPaired` and `KeychainDeviceStore.pairedKeys`, `SecureControlResponder`'s allowed keys, the Noise KK static key and both handshake ephemerals (refused before any handshake state changes). Every X25519 result in pairing and Noise is also checked for all zeros, so Topspot no longer depends on what the backend does. `LowOrderKeyTests` records what swift-crypto itself does with each point and prints it; the backend's behaviour on Linux and on Apple platforms is confirmed only once those tests have run on both toolchains.
7. **Closed in source, not yet compiled, run or tested on devices: revocation of a live session depended on the apps.** Since S1.3 `SecureControlResponder.replaceAllowedKeys(_:)` and `SecureControlInitiator.replaceAllowedKeys(_:)` let a live link learn the current paired keys. If its peer is gone the session ends at once: the session keys are dropped, `sessionHash` becomes nil, every later `receive`, `seal` or `start` throws `SecureControlError.revoked`, and the call returns `SessionRevocation.ended(peer)` so the app closes the data links bound to that session and the mux. Restoring the key does not revive the session. Data links (`SecureDataLink`, `SecureStreamSession`) have no such call; the apps must close them on `.ended`. Owner: both apps, which must call it on every revocation.
8. **Local denial of service.** Any process on the Mac can use the loopback SOCKS proxy, including other users' processes. Any process or rogue Wi-Fi peer can connect to the Mac's peer Wi-Fi listener, and any iPhone app to the iPhone's loopback USB listener while USB is armed. None of them can pass the bound handshake, but they can occupy connections.
9. **Stolen unlocked phone.** Whoever holds it can pair a new Mac, revoke the real one and spend cellular data. Topspot adds no protection beyond the device lock.
10. **No security review yet** (ROADMAP Q1.2), no fuzzing with coverage guidance, and none of the Apple adapters (CoreBluetooth, Network.framework, Keychain, usbmuxd) has been compiled or tested on a device.

## Before release

- An independent security review of the pairing protocol, the Noise implementation and its use, the data-link binding and both apps' adapters.
- Test the gap 1 fix on devices, and decide on gaps 2 and 3 (move grants inside the session or accept the denial-of-service risk; restrict the Bonjour listener to peer-to-peer interfaces).
- Wire and test the S1.3 fixes: the gateway loads and saves the pairing ledger with wall-clock time (gap 4), and both apps call `replaceAllowedKeys` on revocation and close the session's data links (gap 7). On devices, check that a lockout survives restarting the app, reinstalling it and changing the clock, and record the X25519 backend line `LowOrderKeyTests` prints on the Apple toolchain and on Linux (gap 6).
- Run these tests and the Noise vectors on the Apple toolchain, and fuzz the decoders with a coverage-guided fuzzer for a fixed time.
- Test on devices: pairing with a relay attempt, revocation during a live session, a rogue Wi-Fi peer and a stranger's cable, and the gateway's control slot under a replayed message 1.
- Check Keychain access classes and what is logged (D05: no destinations, payloads or identifiers).
- Publish a Topspot reporting address and replace the inherited root SECURITY.md for Topspot releases.
