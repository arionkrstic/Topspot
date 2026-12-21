# Topspot · design decisions

## D01 · One local relationship

```mermaid
flowchart LR
  App[Mac apps] --> Front[Loopback SOCKS / reviewed route helper]
  Front --> Session[Session and policy]
  Session <-->|mandatory control + light data| BLE[BLE]
  Session <-->|bursts| Peer[Peer Wi-Fi]
  Session <-->|selected cable| Cable[USB]
  BLE <--> Gateway[iPhone session host]
  Peer <--> Gateway
  Cable <--> Gateway
  Gateway --> Bound[Cellular-bound sockets] --> Net[Internet]
  Session -. status .-> Menu[Mac menu]
  Gateway -. status .-> Status[Phone UI / Live Activity]
  Tablet[Later iPad] -. separate identity .-> Gateway
```

Swift and reviewed native APIs first. Prefer the inherited `PhoneLink`, `ByteStream`, `Mux` and SOCKS boundaries where compatible. No mandatory cloud, account, analytics, shell, remote desktop or general remote control. Never enable, join, discover through or silently fall back to Personal Hotspot. Do not infer a safe path solely from an SSID or absence of a hotspot prompt. If the selected link cannot be established, show unavailable. No claim about how carriers bill traffic.

## D02 · Sessions outlive individual links, not dead sockets

Proposed adapter operations: connect, authenticate, send/receive frames, publish state and metrics, cancel, close. Report usable MTU, reliability, bandwidth, latency and observed lifecycle support. Keep an authenticated peer identity, stable logical session ID, fresh link identity, per-stream sequence and acknowledgement state in both directions, bounded queues and a finite retention deadline. Prioritize small control messages. Apply per-peer and per-stream backpressure; cap frames, assembly memory and retries. Version incompatible wire changes; reject unsupported negotiated features.

1. Authenticate the candidate against the same paired peer and live session. Keep the old route if it is healthy.
2. Exchange validated resume positions, reject stale or impossible offsets and acknowledge readiness on both ends.
3. Drain or replay only missing bytes; deduplicate and deliver in order per stream, not globally. Preserve half-closes and resets. Expire late UDP datagrams rather than replay them.
4. Switch the active generation atomically, reject late old-generation writes and retire the old path. If readiness fails, stay on the old path or suspend within a bounded window. A lost phone socket, restart or timeout ends that stream explicitly. Never automatically resubmit an application request.

## D03 · Auto policy, initial hypotheses only

**BLE is the mandatory control channel.** Every Mac and iPad session begins over BLE, including USB use. Discovery, confirmed pairing, peer authentication, configuration and settings synchronization, proxy mode proposals and acknowledgements always use BLE. Bind each new data path to the authenticated session. Data-plane framing, transport security, stream ACKs and offsets are distinct from mode decisions. Never use Wi-Fi, cable or a QR code as a substitute control path. Without control, block new sessions and changes, report control loss, attempt bounded BLE recovery and preserve local Stop. Document and test an explicit bounded policy for already-live traffic; do not silently renegotiate elsewhere.

**Auto starts with peer Wi-Fi (intended AWDL), especially with the display on.** A dark display alone does not prove link loss. No ordinary LAN substitution. Build BLE forwarding for light traffic and failure recovery; validate it separately from mandatory control. A control link alone is not Internet access. Manual BLE only, peer Wi-Fi only and USB only constrain data, never control. Never silently override a manual selection.

| Trigger | Action |
|---|---|
| Offered load above 30 KB/s for 3 s, backlog above 64 KiB, or unacceptable interactive delay | Attempt peer Wi-Fi while continuing BLE. Calibrate latency against interactive controls. |
| Under 10 KB/s continuously for 60 s, queues drained, BLE healthy and at least 30 s on high speed | Agree via BLE, migrate, then close Topspot’s Wi-Fi stream, not the system radio. |
| Promotion fails | Keep working path. Retry with exponential backoff and jitter bounded to 1–60 s, with a finite attempt budget. |
| Peer Wi-Fi fails | Immediately try viable BLE data, independent of Wi-Fi retry. Safety and link loss override dwell. |
| USB arrives or leaves | Charging alone does nothing. Choose USB explicitly via BLE and authenticate the cable. On detach USB-only reports offline; resume wireless on an agreed return to Auto. |
| No usable link or cellular egress | Show offline or reconnecting, expire retained work, offer explicit retry. Never report connected from discovery alone. |

Measure arrivals before throttling: bytes offered, oldest queue age, flow starts, RTT, loss, credits and delivered rate. Measure mandatory BLE control overhead while Wi-Fi or USB carries data. Test exact boundaries, noisy inputs and repeated failure. Energy superiority is not assumed.

## D04 · Radio and execution boundaries

Declare Bonjour service types and local network usage; request peer-to-peer on relevant listeners, browsers and connections. Observe the actual interface before classifying AWDL. Require cellular where supported for outbound connections and validate DNS and UDP too. Avoid a route back into the relay. Use the [platform decision](UPSTREAM.md) before trying background work. No private APIs, dummy tunnel, fake audio, jailbreak or misleading background declarations. No recovery guarantee after force-quit.

For BLE begin with a custom control characteristic and bidirectional data characteristics. Respect `maximumWriteValueLength`, readiness callbacks and notification limits. Sequence fragments and bound assembly age. Compare credit-based L2CAP if supported. Use only relevant central/peripheral background modes and state restoration. Shared storage is not a scheduler. Neither Bluetooth pairing nor cable trust replaces app authentication.

## D05 · Security and network ownership

Use reviewed authenticated encryption on every transport; no custom cryptography or HTTPS interception. Bind user confirmation to verified identities on both devices. Store long-term material in Keychain, revoke live and retained access together. Reject unknown peers, malformed input and replay. No open LAN proxy. Do not collect browsing histories, identifiers, payloads or secrets. Use short-lived correlation IDs in opt-in diagnostics.

Track original routes, DNS, proxies and exclusions before mutation. Exclude the peer, discovery and control plane. Default disconnect restores ordinary networking. An explicit fail-closed option must distinguish unexpected failure from intentional disconnect and offer a clear recovery path. Journal owned changes, restore after crash without overwriting later user edits, and surface unresolved cleanup.

## D06 · Small native UI

- **Mac:** one-click Connect/Disconnect, paired phone, mode and actual path, rates both ways, byte totals, health, reconnect reason and awake state. Separate opt-in for keep-awake; explain lid limits, heat and bag risk. Release assertions on safety stops. No unattended closed-bag tests.
- **iPhone:** Start/Stop, paired clients and revoke, cellular availability, active links, traffic, battery, thermal warnings and Pocket Mode. Stop closes sessions and ends status activity.
- **Pocket Mode:** explicit unlocked warning and consent, pure black OLED view without animation, lowest brightness, foreground-only idle override, intentional exit gesture and accessible escape. Save settings before changing them. Restore on interruption, exit or safety stop; document abnormal termination limits. The display still draws power.
- **Live Activity / Dynamic Island:** ActivityKit and WidgetKit, client count, transport or mixed, coarse throughput, bytes, duration, stale/reconnecting/offline. Throttle to platform budgets; no client secrets or destinations. Do not rely on this for ongoing execution.

## D07 · Platform-independent control core · 2026-12-19

**What changed.** New package `Packages/TopspotCore` (Foundation only) holds the client session state machine (`SessionMachine`), the BLE control message set and codec (`ControlMessage`, `ControlCodec`), mode-to-transport resolution (`TransportResolver`) and the Auto demand policy (`TransportPolicy`, `RetryBackoff`). It performs no I/O: CoreBluetooth, Network.framework and CryptoKit adapters in the apps translate radio and link callbacks into `SessionEvent`s and carry out the returned `SessionEffect`s.

**Why.** The invariants in D03 (no data path without BLE control, authentication and gateway acceptance; USB only by selection; manual modes never overridden; make-before-break; bounded recovery) must hold regardless of radio behavior, and must be testable with a fake clock before hardware exists. Keeping the logic out of `PassthroughCore` avoids inheriting its iroh, shell and hotspot coupling (see A1.1) and lets the same production code run under `swift test` on Linux.

**Alternatives considered.** Extending `SessionCoordinator` directly: rejected for now because it imports `ShellHost` and owns VPN, ADB and hotspot state. Putting control on the inherited TCP control port: rejected because D03 requires BLE control for every mode.

**Decisions inside the core.**
- Control loss: new streams, proposals and mode changes stop at once; a path still being negotiated is closed; an already-active path may keep flowing for `controlLossGrace` (30 s default) and is then closed. Recovery is bounded exponential backoff (1–30 s, 6 attempts) and then reports offline.
- Status is derived, never stored. `controlConnected` and `establishingData` are not Internet; `online` requires an accepted, ready path and a positive authenticated gateway report of cellular availability.
- The gateway answers proposals; it does not steer the client's mode. Peer messages before authentication are ignored.
- Control encoding is `[version:1][JSON]`, capped at 4096 bytes before parsing. BLE fragmentation and authenticated encryption are adapter responsibilities still to be built (B1.1, S1.1).

**Validation.** `swift test --package-path Packages/TopspotCore` (workflow `TopspotCore tests` on Linux). These are logic tests only; they say nothing about CoreBluetooth, AWDL or device lifecycle behavior.

## D08 · Pairing and link encryption · 2026-12-19

**What changed.** New target `TopspotSecurity` (swift-crypto, which is CryptoKit on Apple platforms). Each device has a long-term Curve25519 identity key. First-time pairing runs over BLE control as a three-message exchange: the Mac commits to its ephemeral and static keys (SHA-256 over a label, the keys and a 16-byte nonce), the iPhone replies with its keys and nonce, the Mac reveals, and both derive a six-digit code with HKDF-SHA256 over the ephemeral X25519 secret, salted with the transcript hash. The user confirms the code on both devices; each side then sends an HMAC confirmation bound to its role and the transcript, and only then stores the peer's static key. Every later session (BLE control, peer Wi-Fi and USB data) runs `Noise_KK_25519_ChaChaPoly_SHA256` with both stored static keys and a `topspot-v1` prologue; the handshake hash identifies the session for binding additional data paths: each data link runs its own Noise KK handshake whose prologue is `topspot-data-v1`, the control session hash and the agreed transport name, so it fails unless it belongs to this session, this pair of devices and the transport the gateway armed. Stream links carry `[length:2][sealed record]` records.

**Why.** D05 requires verified identities on both devices without trusting Bluetooth pairing or a cable, using reviewed constructions rather than new cryptography. The commit-before-reveal order is the ZRTP (RFC 6189) and Bluetooth numeric-comparison defence: an attacker cannot search for keys that make the two codes match, so each attempt succeeds with probability about one in a million. Noise KK authenticates both ends and gives forward secrecy with two messages and no certificates.

**Alternatives considered.** Reusing the inherited 6-digit code plus random token (`Pairing.swift`, `ControlAuth.swift`): it authenticates with an HMAC over a shared secret but carries no encryption over BLE and relies on the USB session for the link key. Using the code as a Noise PSK: rejected, because a six-digit secret is open to offline guessing. A PAKE (SPAKE2 or CPace): sound, but not in swift-crypto, which would mean a further dependency.

**Validation.** `NoiseTests` match vectors from an independent implementation ([evidence](../evidence/S1-noise-vectors.md)) and cover wrong peers, prologue mismatch, tampering, replay, reordering, malformed input and size limits. `PairingTests` cover equal codes, role-bound confirmations, commitment mismatch and a simulated relay attack that yields different codes. Keychain storage, rate limiting of pairing attempts and the UI confirmation flow are not built yet. A security review is still required before release (Q1.2).

## D09 · Session continuity reuses the inherited mux · 2026-12-19

**Decision.** M1 extends `Mux` (`Packages/PassthroughCore/Sources/PassthroughCore/Mux.swift`) rather than replacing it. `Mux.resume(on:peerStreams:)` already moves every stream to a new `ByteStream`, exchanges per-stream received-byte counts and FIN state, resends only unconfirmed bytes (bounded to one 128 KiB window per stream) and resets streams the peer lost. That is the make-before-break primitive D02 needs, independent of the physical link.

**What Topspot adds around it.** A `ByteStream` adapter over `SealedRecordCodec` so the mux runs inside the data-link Noise transport (D08); resume allowed only on a link bound to the same control session; the resume exchange triggered by an accepted proposal over BLE control; and a version bump for any wire change. UDP datagrams are not retained across a switch.

**Open questions for M1.** The mux uses no per-frame sequence numbers, so duplicate suppression relies on the byte counts; resend memory larger than one window ends the mux; and `Mux` depends on `os` logging and Network types, so its tests need an Apple toolchain. Validate with the byte-exact transfer tests in ROADMAP section 4 before claiming continuity.

## D10 · Separate Topspot Xcode project · 2026-12-19

**Decision.** Topspot apps are defined in `Topspot.yml` (XcodeGen) and generate `Topspot.xcodeproj`, leaving the inherited `project.yml` and its Passthrough targets untouched for comparison. `TopspotMac` (menu bar app, sandboxed with Bluetooth and network client/server entitlements) and `TopspotPhone` (iPhone gateway) link only the Topspot package products, so no iroh, OpenVPN, WireGuard, shell, screen, clipboard or hotspot code enters either app. `Config/Topspot.xcconfig` sets a placeholder `TOPSPOT_ID`; signing goes in the gitignored `Config/TopspotSigning.xcconfig`.

**Consequences.** The inherited SOCKS5 server, mux and usbmuxd client live in `PassthroughCore`/`PhoneTransport`, whose package declares iroh-ffi for every product. Both apps now link only the `PassthroughCore` product: Xcode resolves the iroh-ffi package but links no iroh code. Splitting that manifest remains an A1 follow-up. The Mac still cannot open the USB path because `PhoneTransport` (usbmuxd) is not linked yet.

**Data plane (W1).** Mac applications speak SOCKS5 to `LocalProxy` on 127.0.0.1:17890. Each connection becomes one stream of the inherited `Mux`, which runs over `RecordByteStream`, a `ByteStream` over the sealed records of the active authenticated link. On the iPhone the mux hands only port 7890 streams to the inherited `SOCKS5Server`, configured with `listens = false` (no loopback listener another app could reach) and `strictCellular = true` (every outbound socket requires cellular, no Wi-Fi fallback). Both options were added to `SOCKS5.swift` with defaults that keep upstream behavior. A transport change starts a new mux after the new link is ready, so open streams reset until M1 resumes them. The iPhone declares only the `bluetooth-peripheral` background mode, for the BLE control link CoreBluetooth documents; it claims nothing about locked Wi-Fi data (W2).

**Pocket Mode** (`Topspot/iOS/PocketModeView.swift`) follows D06: warning every time, black and minimum brightness, idle timer disabled only while shown, exit by a 1.5 s hold or accessibility action, restore on exit, backgrounding, serious thermal state or battery under 10 % unplugged.

## D11 · Resume protocol across links · 2026-12-19

Both ends create the inherited `Mux` with `resumable: true` and a session ID derived from the control session hash. When a different link becomes active (planned migration or fallback after a failure), the iPhone detaches the old link first (its mux suspends, so its positions stop changing), sends its stream positions as the first sealed record of the new link (`ResumeRecord`, `TSR1` + JSON matching `MuxStreamState`), and waits. The Mac, which already detached its old link when the session machine closed it, calls `Mux.resume(on:peerStreams:announce:)`, whose `announce` sends the Mac's positions as the first record back; then the iPhone resumes with them. Each side resends only bytes the other has not received, so delivery stays exactly once per stream. A suspended mux still ends after the inherited 120 s hold; UDP is not retained. `ResumeRecord` is tested on Linux (bounds, duplicates, field names); the app wiring and the byte-exact continuity tests in ROADMAP section 4 need an Apple toolchain and devices.

## D12 · BLE flow control · 2026-12-19

BLE forwarding uses `BLEFlowEndpoint`, a Foundation-only flow controller shared by the Mac central and the iPhone peripheral. It hands out one fragment each time CoreBluetooth reports the link can take a write, control first, so mode changes and goodbyes never wait behind traffic. Each end grants the other a cumulative byte limit in a fixed 10-byte versioned `BLECreditGrant` on the control channel; data goes out only within that limit and grants follow application reads, so a slow reader stops the sender instead of growing memory. Every buffer is bounded and any violation, including data beyond the grant, fails the endpoint until both ends reset. Grants currently sit below the Noise session; a forged grant can at most cause a detected overrun, and moving them inside the session is open.

## D13 · Transport coordinator · 2026-12-19

`TransportCoordinator` is the only place demand moves data. It feeds `TransportPolicy` from the session machine's active transport and turns a promotion or demotion into a proposal over BLE control, in Auto only, while control is up, the peer is authenticated and nothing is pending. Make-before-break, gateway acceptance and closing the old path stay with `SessionMachine`; the policy hears each activation when the new path is ready, so dwell runs from readiness. A rejected peer Wi-Fi attempt, or one whose link fails before it is ready, backs off 1-60 s with a finite budget; a working link failing, control loss or a mode change is not a failed promotion, so hard failures fall back at once. While control is down demand is measured but nothing is recommended. USB is never recommended.

## D14 · Locked-screen evidence · 2026-12-19

Locked-screen behavior is decided by measurement. `TraceAnalysis` places the iPhone's redacted trace on the Mac's timeline with a recorded clock offset and reports each outage with duration, how it ended and the first layer seen failing (BLE control, data link or cellular), so a frozen process can be told apart from a broken radio path. Reconnect times use nearest-rank percentiles, and below 20 samples only ranges are reported. `RecoveryExperiment` fixes the trial matrix in advance, one recovery variable per variant against a control, and cannot express misused background modes. `LifecycleTracer` only observes app and protected-data notifications, so a gap in its trace is itself evidence of suspension.

## D15 · System routing ownership · 2026-12-19

System-wide routing would reuse the inherited utun and hev-socks5-tunnel engine with split /1 routes for IPv4 and IPv6 and a temporary first-ranked DNS service, never editing the default route or the user's Wi-Fi service; the hotspot guard and hotspot detection are not reused. Every change is recorded in `RouteJournal` before it is made, with the value observed just before. Restore runs newest first and changes a target only if it still holds what Topspot set; anything changed since is preserved and reported. Intentional disconnect always restores; an opt-in fail-closed setting, stored in the journal, holds only after an unexpected failure or crash. No privileged helper runs until the owner authorizes it, the user consents and macOS approves it. Details in docs/ROUTING.md.

## D16 · Demand measurement · 2026-12-19

`DemandMeter` is the only place counters become demand. It takes cumulative bytes that applications offered in each direction, as the Mac proxy counts them when it reads from or delivers to an app socket, and never link throughput, so a saturated BLE link cannot hide the need to promote. Samples fall on a fixed one-second grid and rates use the real window. A counter that goes backwards is counted from its restart, and a gap longer than 5 s starts a new baseline instead of spreading bytes of unknown timing across it. The oldest queue age counts as interactive delay until a real round-trip measurement exists; like the D03 thresholds it is a hypothesis to calibrate. `SessionDriver` sends every event and sample through `TransportCoordinator`, so demand can only produce a proposal over BLE control, which the gateway must accept before anything opens. Known limits: on the Mac the download counter cannot exceed what the current link delivers, so heavy downloads over BLE promote through queue delay rather than rate, and peer Wi-Fi socket buffers are not visible.

## D17 · Gateway client ownership · 2026-12-19

The gateway passes control, arming, mux streams and SOCKS access only to the Mac it accepted as its client, and only after that Mac's first sealed control message opens; answering a replayable KK message 1 proves nothing. Each mux belongs to one Mac and ends as soon as the client changes, so a later Mac can never resume another Mac's streams. A Bluetooth flow violation or bad control ends the whole session, data links first, and resets the Bluetooth service, because iOS cannot disconnect a single central. A radio loss keeps the bounded grace period, and a failed data link closes only that link, leaving the mux to resume on the next agreed link (D11). The gateway writes its status in the client's `SessionStatus` vocabulary so `TraceAnalysis` reads both traces alike, and its trace leaves the iPhone only through the user's Share diagnostics.

## D18 · Gateway demand and control round trips · 2026-12-19

The gateway reports what only it can see: bytes queued toward the Mac on the active link, the oldest of their ages, and cumulative bytes received from the Internet for this client, each with a gateway-clock span. It sends at most once a second, only when something changed, and only to the authenticated client that advertised the feature in `CapabilityAdvert.features`, so older peers never receive a message they cannot decode. On the Mac, `DemandMeter` uses a report received in the last 3 s: downlink becomes the gateway's Internet-side rate over the report's own span, so the two clocks are never compared, and the gateway's queue joins the Mac's. In Auto, while BLE carries flowing data, the coordinator pings over BLE control every 5 s and uses the round trip as interactive latency on the BLE path only; an unanswered ping counts as 5 s of delay. This closes the two D16 limits in logic; the 3 s and 5 s figures are hypotheses to calibrate.

## D19 · Grace and recovery run until re-authentication · 2026-12-19

The 30 s control-loss grace on both ends runs from the first loss until the peer authenticates again, and the Mac's recovery budget resets only on authentication, so a link that connects and drops without authenticating can neither stretch the grace nor retry forever. While a reconnected link authenticates the Mac shows authenticating. When the mode changes and the replacement path fails or is rejected, the Mac tries the next transport the mode allows and otherwise closes the old path and goes offline with a reason; it never keeps a path the mode no longer allows. No new proposal is made while a proposal or candidate is in flight, and the gateway disarms a path as soon as the Mac's settings leave the mode that allowed it. These rules came from a seeded two-ended soak test (`SoakTests`) that checks the D03 invariants after every event.

## D20 · Data-link key confirmation · 2026-12-19

Noise KK message 1 carries nothing fresh from the responder, so the iPhone could be made to bind a replayed handshake to a dead link. From wire version 2 the data-link prologue label is `topspot-data-v2` (replacing `topspot-data-v1` in D08), and the Mac sends one fixed, sealed key-confirmation record straight after message 2. The iPhone counts a data link ready only when that record opens as the first record and sends nothing before then, so its resume record (D11) always follows the confirmation. A deadline set by the link's owner (10 s by default) bounds the wait, and the USB listener, like the peer Wi-Fi listener, keeps the first of up to four pending handshakes that confirms.

## D21 · Sealed BLE credit · 2026-12-19

BLE credit grants now travel inside the authenticated Noise control session, replacing the plaintext grants of D12. A link grants nothing until the peer's sealed capability advert has been read; if both ends advertise `ControlFeatures.sealedCredit`, each grant is the existing 10-byte `BLECreditGrant` sealed as ordinary control plaintext (told apart from codec messages by its 0xC7 first byte), and any plaintext grant on the radio fails the link. The choice is made once and is sticky. Grants stay on control rather than inside the BLE data session because control is not credit-limited and exists before the data handshake, which itself needs credit. Older peers still get plaintext grants. Fragment framing stays unauthenticated: a forged fragment can fail or stall the link but cannot grow memory, raise sealed credit or deliver bytes the session accepts.

## D22 · Recovery variant switches · 2026-12-19

Each W2 recovery variable has a switch in `RecoverySettings`. Both apps read it from one debug-only setting (`TopspotRecoveryVariant`) and record its label in their traces; release builds and the default run the control, which reproduces today's effects exactly. The heartbeat is a sealed BLE control ping (D18 ping and pong, its own id range) sent only to a gateway that advertised `controlPing`; silence is declared control loss after three missed intervals and then follows the ordinary loss path, so it can never extend grace or reset recovery (D19). BLE-triggered reconnection only changes when the Mac proposes after re-authentication, and selective rediscovery reconnects to the last authenticated peripheral before falling back to a scan after 10 s. No switch adds an iPhone background mode or keep-alive. Warm session stays unimplemented until session resumption has had a security review. Details in docs/RECOVERY.md.

## D23 · Corrections to earlier entries · 2026-12-19

- D07: BLE fragmentation and authenticated control are no longer still to be built: `BLEFraming` and `BLEFlow` (D12, D21) and Noise KK control (D08) exist; the CoreBluetooth adapters are written but uncompiled.
- D08: the data-link prologue label is `topspot-data-v2` since D20. Keychain storage (`KeychainDeviceStore`, uncompiled), pairing attempt limits (`PairingWindow`, `PairingLedger`, tested on Linux) and the two-screen confirmation in both apps (uncompiled) now exist.
- D10: the Mac can open the USB path: `TopspotMac` compiles the inherited `USBMuxClient.swift` as a source file and opens USB through `USBLink`, without linking `PhoneTransport` (uncompiled). A transport change no longer resets open streams by design: D11 resumes them (wired in source, unproven).
- D12: grants are sealed inside the control session since D21.
- D16: its two known limits are addressed in logic by D18.

## D24 · Data-path setup deadlines · 2026-12-19

Every data path the gateway accepts must become ready within a bounded setup deadline: 20 s for peer Wi-Fi and USB and 15 s for BLE by default, clamped to 1-300 s (`DataSetupDeadlines`). If it misses, the Mac closes the candidate and handles it like any setup failure (Auto falls back to BLE at once, a manual mode retries with the bounded backoff and shows `dataPathFailed`), and a missed peer Wi-Fi promotion backs off in the policy. The iPhone mirrors this by disarming an arm that has not bound by its deadline and refusing later links, so neither end waits forever when the peer Wi-Fi dialer gives up silently. Both ends trace a missed deadline as `dataLinkFailed`. BLE credit endpoints now default to awaiting authentication, so plaintext credit exists only where a caller asks for it by name. The 20 s peer Wi-Fi bound is shorter than the dialer's 30 s search; both are hypotheses to calibrate in W2.

## D25 · Control-plane deadlines · 2026-12-19

Neither end waits on the other over BLE control without a bound. A connected control link must authenticate within 10 s: the Mac treats a miss as control loss, recovering within its budget (which the miss uses up) while grace keeps running from the first loss (D19); the iPhone disconnects the link, except while a pairing exchange holds it. A proposal must be answered within 10 s or it is dropped as unanswered and handled like a rejection: Auto keeps the working path and backs off the promotion or demotion (rejected or unanswered demotions now have their own 1-60 s backoff), a manual mode retries within the bounded data backoff, and a decision that arrives later matches nothing and is ignored. Both 10 s values are hypotheses clamped to 1-120 s, to calibrate in W2. Missed deadlines are traced as `controlTimeout`.

## D26 · One wake per event and idle sampling · 2026-12-19

Each session machine now asks for at most one wake per handled event: the earliest deadline a tick would act on (grace, recovery, setup, authentication and proposal deadlines, heartbeat, retries), and only when it differs from the wake already requested; ticks do nothing when nothing is due. Apps keep a single cancellable timer for it. Demand readings stay at 1 s while traffic flows, a ping or a path is in flight or a demotion is close, and move to 4 s after three quiet samples (under 1,000 B/s, nothing queued, no delay), bounded below the meter's 5 s gap rule; a burst after idle therefore promotes within the D03 3 s window plus one 4 s interval. The heartbeat skips an interval in which the latency probe was answered. Computed effect: idle samplers from 60 to 15 wakes a minute on each device and BLE pings from 24 to 12 a minute while BLE data flows; device energy measurements (B1.2, B2.2) decide whether these figures hold. Details and the app changes in docs/POWER.md.

## D27 · BLE radio use · 2026-12-19

The Mac scans only for the Topspot service without duplicates and only until a connection starts or the session ends. The iPhone advertises only while started or pairing and no client holds the link, and resumes on the client's loss; restoration never re-arms advertising, because a relaunched gateway is not serving. Both characteristics use writes without response and notifications; control's reliability comes from the link layer and the Noise session, which fails on a lost or reordered message. Fragments use the write length read after the MTU exchange. The gateway asks for `.low` connection latency while the link is being set up or BLE carries data and `.high` otherwise. Whether the iPhone always learns of a Mac's loss while macOS keeps a system BLE link, and the energy effect of `.high`, are device checks RT2 and RT5. Details in docs/RADIO.md.

## D28 · App refresh and sampling discipline · 2026-12-19

App state that drives SwiftUI is published only when it changes, and fast-changing traffic figures live in their own observable value seen only by the rows that show them, so a sample no longer re-renders whole screens. The iPhone samples every 30 s while no client is authenticated (enough to keep the Live Activity fresh), and the 1 s / 4 s rules of D26 apply only with a client. View-only timers follow what is visible (the pairing lockout redraws once a minute), and device-condition observers stop in the background. Mac keep-awake releases its assertion as soon as heat or a low battery is reported. Counts in docs/APP-POWER.md are computed, not measured.

## D29 · Control connection deadline · 2026-12-19

A control connection attempt is bounded like every other wait on the peer. If no link is ready by `ControlDeadlines.connect` (30 s by default, clamped to 1–120 s; 30 s leaves 20 s of scanning after the 10 s direct retry of selective rediscovery), the Mac disconnects, which also stops the scan, and treats the miss as a lost link: it spends one attempt of the bounded recovery budget and the grace window keeps running from the first loss (D19). Once the budget is spent the session is `offline(.controlLost)`, so a Mac whose iPhone is gone stops scanning on its own. The deadline is one more input to `nextDeadline`, so the machine still asks for one wake per event (D26). Connect for the same iPhone starts a fresh attempt with a fresh budget for a session that gave up (`offline(.controlLost)` or `offline(.gatewayStopped)`); in any other state it still does nothing. The driver traces a miss as `controlTimeout connect`.

## D30 · Idle control traffic · 2026-12-19

With the defaults an idle session sends nothing over BLE control after setup in either direction: no demand reports (GatewayDemand is silent while idle), no credit grants (grants follow reads), no pings (the D18 probe needs flowing BLE data), and neither machine wakes; IdleTrafficTests pins this per simulated hour, so a later change that adds idle traffic fails a test. The W2.3 heartbeat (off by default) now treats any pong, its own or a probe's, as a round trip that covers the next interval, so on an idle link it pings every other interval and the Mac does not wake for the skipped due time (hb5: 720 to 360 pings and wakes an hour). Misses are still counted at every due time, so loss is still declared within (3 + 1) × interval of the last message and nothing extends grace (D19); a live gateway must now answer within two intervals instead of three. Other messages reset the misses but do not replace the ping, since they prove one direction only. This corrects D26's wording "skips an interval in which the latency probe was answered" to "in which a pong arrived".

## D31 · A new control link while one is up ends the old one · 2026-12-19

If the iPhone reports a new BLE control connection while the machine still counts the old one as up (the central it holds subscribing again before its loss is reported), `GatewayMachine` now handles it as the old link's loss first, exactly like `controlLost`: a pairing hold ends, an armed path that is not the active one closes, live data keeps only the D19 grace window from that moment, and a later report of the old loss neither restarts nor extends it. Before, the reconnect cleared authentication but started no grace window, so data could run without authenticated control for the 10 s authentication deadline plus the 30 s grace, or without bound under a pairing hold (SECURITY.md gap 12). Whether iOS ever delivers this order is a device check.
## D32 · Bounded routing experiment · 2026-12-19

Owner authorized development only. Separate relay readiness from OS routing. Never write service proxy preferences. The opt-in test uses exclusively temporary resources and a single process lease instead of rolling back persistent settings. No fail-closed or reject routes. No helper activation, live network mutation or longer rollout without review and consent. See ROUTING.md.

## D34 · Restore the original Passthrough Mac routing backend · 2026-12-20

For native Mac Connect, select the original engine, child and Hev archive rather than a local in-process reinterpretation. No Ethernet is exchanged. Keep the reduced same-team XPC surface, selected-resolver test, owned temporary service and original authenticated phone transport. Use a separate direct-distribution Mac project and leave the standard release sandboxed and relay-only. A passing build, direct SOCKS or one root-SOA response cannot substitute for independent normal DNS/HTTPS, actual phone egress and restoration. See [Passthrough restore: build, evidence and next device test](../evidence/PASSTHROUGH-RESTORE-HANDOFF.md).

## D35 · Explicit IPv6 resolver selection · 2026-12-20

The isolated peer test reached one IPv6 resolver reliably during sustained traffic. It did not establish that all IPv4 failed or that the VPN could be bypassed. Pass an opt-in Boolean, not an arbitrary address, to the signed helper for each session. The helper retains resolver ownership checks and uses the same selected servers for publication and startup verification. See [DNS selection and privacy](ROUTING.md#d35--choosing-dns-in-the-direct-mac-build--2026-12-20).
