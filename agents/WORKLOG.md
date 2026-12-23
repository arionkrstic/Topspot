# Topspot · engineering log

Append chronologically. Read [the recording rules](../AGENTS.md) and [current claims](BOARD.md). This log begins with the logging policy; earlier project setup is recorded in Git and README.

## 2026-12-18 · P0 · maintainer · main · done
- Work: Reviewed 2dafc8c, corrected README, roadmap, design and trial protocol to distinguish mandatory BLE control from AWDL-first traffic and optional USB. Added CLAUDE.md, recording rules, map, board and progress checker so one logged change cannot cover unlogged work commits.
- Evidence: python3 agents/test_progress.py reproduced acceptance of a missing record before the change. Afterward all seven isolated Git checks passed, including rejected rewrites, incomplete records, mismatched IDs and an unlogged second commit. No application or device tests.
- Blockers: Apple build graph, permitted runtime and physical transport behavior remain unverified.
- Next: Claim A1.1 and inspect project.yml against package products and copy phases. Keep mandatory BLE control in the first implementation slice. If a checker defect appears, add a failing fixture and repair it without bypassing the gate.

## 2026-12-19 · A1 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Claimed the scoped A1.1 dependency trace. Verified the repository state first: main and the session branch both at 013f191, baseline/passthrough at c5096ae, no open or closed pull requests, no commits from an earlier interrupted session.
- Evidence: git fetch and git ls-remote showed only main, baseline/passthrough and this branch. python3 agents/test_progress.py passed 7 of 7. Environment is Ubuntu 24.04 x86_64 Linux with Python 3, git and gh. No swift, xcodebuild or xcodegen; the swift.org toolchain download was refused by this session's network policy, and the Docker daemon is not running. No Apple build is possible here.
- Blockers: No Swift compiler, so new Swift sources cannot be compiled or tested in this session unless a toolchain host is allowed or a Linux CI job runs them.
- Next: Trace project.yml targets to package products, copy phases and Vendor binaries; record the minimal Topspot graph in docs/UPSTREAM.md.

## 2026-12-19 · L1 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Claimed the L1.1 platform review: map how inherited sources use Network.framework, CoreBluetooth and Network Extension, and which phone host each lifecycle may legitimately use.
- Evidence: Source inspection only. No Apple SDK, simulator, signing or device available.
- Blockers: Background and locked behavior need signed builds and physical devices.
- Next: Write the capability matrix in docs/UPSTREAM.md and name the supported foreground path in docs/DESIGN.md.

## 2026-12-19 · A1 · Claude · claude/topspot-foundation-yctv24 · paused
- Work: Traced project.yml, Package.swift, imports, scripts and Vendor/ and recorded the minimal graph in docs/UPSTREAM.md. Topspot needs PassthroughCore, PhoneTransport, PassthroughUI and HelperLogic only. Blocking couplings: iroh-ffi is a package-wide dependency, the Mac app copies the GPLv2 openvpn binary, and SessionCoordinator and AppModel own shell, VPN, ADB and hotspot features. HotspotGuard is marked for review as possibly protective rather than deleted.
- Evidence: Source and grep inspection of 013f191 with file:line references in docs/UPSTREAM.md. Nothing compiled or linked. Classifications other than the GPL finding are inferences from source.
- Blockers: A1.2 needs a Mac with Xcode. A1.1 isolation of unapproved components is N1 work and not done.
- Next: N1 adds Topspot targets that link the four packages without Vendor/VPNEngines copy phases.

## 2026-12-19 · L1 · Claude · claude/topspot-foundation-yctv24 · paused
- Work: Recorded inherited Network.framework, trust and hosting behavior and a capability table in docs/UPSTREAM.md. Decided the supported first phone host is InProcessHost in the foreground; ExtensionHost is a dummy tunnel excluded by TN3120. Peer-to-peer is off by default upstream and cellular-only egress is optional with a silent 10 s fallback, both of which Topspot must change.
- Evidence: Source inspection only. No Apple SDK, signing, simulator or device.
- Blockers: Background, locked and AWDL path behavior need signed builds on the test devices.
- Next: L1.2 foreground echo on a Personal Team build once a Mac is available.

## 2026-12-19 · B1 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Added Packages/TopspotCore (D07), a Foundation-only package with the client SessionMachine, BLE ControlMessage set and size-bounded versioned codec, and TransportResolver. The machine refuses any data path without BLE control, peer authentication and gateway acceptance; never selects USB on attachment; never overrides a manual mode; keeps the working path when a candidate fails; freezes changes on control loss with a 30 s live-traffic grace and bounded recovery; and stops reconnecting after a user disconnect or revocation. Added a Linux workflow, TopspotCore tests, so the package compiles and tests on GitHub because this session cannot install Swift.
- Evidence: Written and hand-checked against each test case; not yet compiled. The swift.org download is still refused in this session after the network change. Pushing the claim and A1/L1 commits now works (remote branch at 1455257 before this commit). CI result to follow in the next record. No CoreBluetooth adapter yet, so B1.1 hardware acceptance is untouched.
- Blockers: Local Swift toolchain unavailable in this session; CI is the compile and test signal.
- Next: Read the TopspotCore tests run; fix compile or test failures; then start the CoreBluetooth central and peripheral adapters that drive SessionMachine.

## 2026-12-19 · D1 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Added TransportPolicy and RetryBackoff in Packages/TopspotCore. Promotion on offered demand above 30 KB/s for 3 s, queue above 64 KiB or latency above 0.5 s; demotion below 10 KB/s for 60 s with drained queues, healthy BLE data and 30 s minimum Wi-Fi dwell; failed promotions back off 1-60 s with jitter and a finite budget; USB is never moved by demand. Thresholds are configurable hypotheses from D03.
- Evidence: Fake-clock tests for exact boundaries, short bursts, saturation, backlog, latency, failed promotion, budget exhaustion, dwell, unhealthy BLE, USB and rapid fluctuation are written; not yet compiled or run.
- Blockers: Same toolchain limit as B1. Real demand inputs need the data-plane counters from T1.
- Next: Confirm CI results, then wire policy recommendations into the session adapter.

## 2026-12-19 · B1 · Claude · claude/topspot-foundation-yctv24 · active
- Work: First CI run of TopspotCore tests: the library compiled, the test target did not because Support.swift used TimeInterval without importing Foundation; the remaining errors cascaded from that file. Added the import. Also closed an unterminated code span in the board claim.
- Evidence: Actions run 50429556076 on 1f44616, swift:6.2-noble container, Swift 6.2.4. Test step failed at compile with "cannot find type 'TimeInterval' in scope" in Support.swift lines 29 and 40. No tests executed in that run.
- Blockers: none new.
- Next: Read the next CI run and fix any test failures.

## 2026-12-19 · B1 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Verified the TopspotCore session, codec, resolver, backoff and policy suites on Linux CI after the import fix.
- Evidence: Actions run 50429707818 on bb76453, Swift 6.2.4 in swift:6.2-noble: Executed 53 tests, with 0 failures (SessionMachineTests 32, TransportPolicyTests 15, RetryBackoffTests 2, ControlCodecTests 2, TransportResolverTests 2). The tests were written alongside the code rather than run red first, because no compiler was available while writing; no mutation check has been done yet. Logic only; no Apple framework compiled.
- Blockers: Apple-only adapters need a macOS build host, which is not set up.
- Next: CoreBluetooth central and peripheral adapters behind canImport(CoreBluetooth).

## 2026-12-19 · B2 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Added BLEFraming.swift to TopspotCore: BLEFragmenter splits messages to the negotiated write length with a 4-byte first and 2-byte continuation header carrying channel, message ID and declared length; BLEReassembler bounds declared length, buffered bytes and partial-message age per channel and drops a channel's partial message on any violation; BLEOutbox sends control fragments before data and refuses data beyond a byte bound so callers see backpressure. Control and data use separate channels so a control message can pass a large data message.
- Evidence: Added BLEFramingTests (round trips over write lengths 20 to 512 and sizes 0 to 65535, header overhead, malformed and interleaved fragments, length bounds, expiry, priority and backpressure). CI result recorded in the next entry.
- Blockers: Credits and notification readiness depend on the CoreBluetooth adapter; L2CAP is not evaluated.
- Next: Read the CI run, then wire the outbox to peripheral notifications and central writes.

## 2026-12-19 · B1 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Added GatewayMachine, the iPhone side of a session: it answers proposals only for an authenticated paired client, arms exactly the accepted data path, refuses paths outside the mode, gateway capability or an attached cable, reports cellular changes over control, migrates make-before-break, bounds live data for 30 s after control loss, keeps another client from inheriting live data, and closes everything on Stop or revocation. Added the TopspotBluetooth target with the Topspot GATT service (separate control and data characteristics), ControlCentral for the Mac and ControlPeripheral for the iPhone; both carry BLEFragmenter fragments, size writes from CoreBluetooth's reported lengths, retry on transmit-queue readiness and support state restoration. BLEOutbox gained peek() so a refused notification is retried unchanged.
- Evidence: Previous framing commit ee6855b passed CI run 50430021463: 62 tests, 0 failures. GatewayMachineTests and a peek test were added in this commit; result in the next record. TopspotBluetooth is wrapped in canImport(CoreBluetooth) and is NOT compiled anywhere yet: Arion declined a macOS CI runner for now, and this session has no Apple SDK.
- Blockers: Apple compile and device checks for the CoreBluetooth adapters. Authenticated encryption on the BLE link (S1.1) is not implemented, so the adapters must not carry real traffic yet.
- Next: Confirm CI; then a platform-independent driver that runs SessionMachine with the control codec, a scheduler and adapter protocols, followed by S1 authenticated session keys.

## 2026-12-19 · B1 · Claude · claude/topspot-foundation-yctv24 · paused
- Work: Added SessionDriver with ControlLinkAdapter, DataPathAdapter and WakeScheduler protocols. It runs SessionMachine against adapters, encodes and decodes control through ControlCodec, schedules recovery and retry wakes, publishes status only on change, and treats malformed incoming control or an unsendable outgoing control message as control loss. Recorded CI evidence in evidence/B1-D1-logic-ci.md. Pausing this session here.
- Evidence: 36af2bb passed CI: 77 tests, 0 failures (adds GatewayMachineTests 14 and the outbox peek test). SessionDriverTests (4, with fake adapters and scheduler) are new in this commit; their CI result is the first thing to check on resume. TopspotBluetooth remains uncompiled.
- Blockers: No Apple SDK or macOS runner (declined for now), no devices. BLE link encryption and pairing (S1) not implemented; adapters must not carry real traffic until it is.
- Next: Check the TopspotCore tests run for this commit. Then S1.1: derive per-session keys from the existing pairing secret with HKDF and seal control and data with ChaCha20-Poly1305 from CryptoKit (swift-crypto would be needed for Linux tests and is an unapproved dependency, so decide that first). Then N1: Topspot app targets in project.yml that link TopspotCore, TopspotBluetooth, PassthroughCore and PhoneTransport without Vendor/VPNEngines. Rollback: the branch only adds files outside inherited targets; delete Packages/TopspotCore and the workflow to revert.

## 2026-12-19 · B1 · Claude · claude/topspot-foundation-yctv24 · paused
- Work: Confirmed the session driver commit on CI and updated the evidence table and board. No code change.
- Evidence: Actions run 50430452595 on 5e870fd: Executed 81 tests, with 0 failures. Local range check `sh .githooks/pre-commit origin/main HEAD` passed for every work commit on the branch.
- Blockers: Same as the previous record: no Apple SDK or devices; S1 encryption not implemented.
- Next: S1.1, after deciding whether swift-crypto may be added for Linux tests.

## 2026-12-19 · S1 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Arion approved adding swift-crypto and asked that every such decision be logged. Added it (Apache-2.0, 3.x) and a TopspotSecurity target: Noise_KK_25519_ChaChaPoly_SHA256 handshake and transport implemented from the Noise specification, and a commit-then-reveal SAS pairing exchange with role-bound HMAC confirmations (D08). Rejected reusing the inherited code-plus-token scheme as the link protection and rejected a code-as-PSK design because six digits can be guessed offline.
- Evidence: Generated Noise vectors with the independent Python noiseprotocol 0.3.1 in an isolated workspace directory (evidence/S1-noise-vectors.md) and embedded them in NoiseTests. NoiseTests and PairingTests are new; the CI result and the resolved swift-crypto version go in the next record.
- Blockers: Keychain storage, pairing attempt limits and the two-screen confirmation UI are not built. No security review yet.
- Next: Read CI, pin the resolved swift-crypto version, then wrap BLE control in the Noise transport and feed pairing results into SessionMachine's paired set.

## 2026-12-19 · S1 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Pinned swift-crypto to exactly 3.15.1 (the version CI resolved, with swift-asn1 1.8.1). Added SecureControl.swift: DeviceIdentity with key-derived local peer IDs, and SecureControlInitiator/Responder that run Noise KK over the BLE control channel and seal every later control message. The gateway tries each paired key instead of receiving a key identifier, so nothing on the air lets others track the Mac. Added ControlPlaneSimulationTests, which run the real SessionDriver and GatewayMachine against each other through the encrypted channel and real BLE framing at 20-byte writes.
- Evidence: CI run 50432738617 on b6bed3e: Executed 93 tests, with 0 failures, including the 7 Noise tests that match the independent vectors and 5 pairing tests. SecureControlTests (7) and ControlPlaneSimulationTests (2) are new in this commit; result in the next record. Simulated transport only.
- Blockers: Keychain storage for identities and paired keys, pairing rate limits and confirmation UI not built; CoreBluetooth adapters still uncompiled.
- Next: Confirm CI. Then bind data paths to the session (handshake hash) for W1, and add a Keychain adapter behind canImport(Security).

## 2026-12-19 · S1 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Added SecureDataLink.swift. Every data path runs its own Noise KK handshake whose prologue commits to the BLE control session's handshake hash and the agreed transport, so a link from another session, another device or an unagreed transport (for example a cable while peer Wi-Fi was armed) fails before any proxy byte. Added SealedRecordCodec, length-prefixed sealed records with an incremental, bounded, fail-closed decoder, for carrying the inherited mux over stream links.
- Evidence: CI run 50433110586 on ddb805d: Executed 102 tests, with 0 failures, including SecureControlTests 7 and ControlPlaneSimulationTests 2 (driver and gateway negotiating peer Wi-Fi through the encrypted channel at 20-byte BLE writes; an unpaired Mac gets no answer and no data path). SecureDataLinkTests (7) are new here; result in the next record.
- Blockers: Network.framework and USB adapters that use these bindings are Apple-only and not written; Keychain storage not built.
- Next: Confirm CI, then decide whether the inherited Mux (resume by received-byte counts, 128 KiB window) is sufficient for M1 over SealedRecordCodec before writing any replacement.

## 2026-12-19 · S1 · Claude · claude/topspot-foundation-yctv24 · paused
- Work: Confirmed the data-link binding on CI, recorded D09 (M1 extends the inherited Mux, whose resume already exchanges per-stream received counts and resends only unconfirmed bytes) and updated the evidence table. Pausing the session with work pushed.
- Evidence: CI run 50433358910 on 0d946e4: Executed 109 tests, with 0 failures (SecureDataLinkTests 7 included). All results are Linux logic and simulation tests; no Apple SDK compile and no device run.
- Blockers: Apple-only work remains unverifiable here: CoreBluetooth adapters, Keychain identity storage, Network.framework peer Wi-Fi and USB data adapters, app targets. Arion declined a macOS runner for now.
- Next: On a Mac (or a session with an Apple toolchain): build TopspotBluetooth, add a Keychain store for DeviceIdentity and paired keys, then N1 app targets in project.yml linking TopspotCore, TopspotBluetooth, TopspotSecurity, PassthroughCore and PhoneTransport without Vendor/VPNEngines, and wire SessionDriver to ControlCentral with SecureControlInitiator. Without a Mac, the next Linux-testable step is pairing attempt limits and a pairing state machine for the two-screen confirmation.

## 2026-12-19 · S1 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Resumed with the Linux-testable pairing flow. Added PairingFlow.swift: PairingWindow (pairing only after the user opens a 120 s window on the iPhone, three attempts per window, five failures within 10 minutes lock pairing for 10 minutes, success closes the window) and PairingConfirmation (two-screen confirmation; the peer key is stored only after the local user confirms and the peer's role-bound confirmation verifies; an early peer confirmation is held; mismatch, forged confirmation or 120 s timeout aborts). Limits are initial values, logged here as decisions.
- Evidence: PairingFlowTests (7) added; CI result in the next record.
- Blockers: UI and Keychain persistence for the store action are Apple-only and not built.
- Next: Confirm CI, then hand off.

## 2026-12-19 · S1 · Claude · claude/topspot-foundation-yctv24 · paused
- Work: Confirmed the pairing flow on CI and updated the evidence table and board. Session paused; all work pushed.
- Evidence: TopspotCore tests on 25afd47: Executed 116 tests, with 0 failures. Local `sh .githooks/pre-commit origin/main HEAD` passes for every work commit on the branch. No Apple compile, simulator or device result exists for any Topspot code.
- Blockers: Apple toolchain and devices for TopspotBluetooth, Keychain, Network.framework and USB adapters and app targets; macOS runner declined for now.
- Next: See the board. First Apple step: open a Mac, run `swift build --package-path Packages/TopspotCore` to compile TopspotBluetooth, fix errors, then add the Keychain store and N1 targets. Rollback: everything Topspot-specific lives in Packages/TopspotCore, docs, evidence and .github/workflows/topspot-core.yml.

## 2026-12-19 · S1 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Resumed on Arion's instruction to keep working until the Duet credit is spent. Added DeviceStore (identity created once, paired keys, revocation, key-derived peer IDs) with InMemoryDeviceStore for tests and KeychainDeviceStore for devices: generic passwords in the data protection keychain, after-first-unlock-this-device-only, never synchronized. Added PathClassifier to TopspotCore: classifies the interface actually carrying a link (awdl/llw peer, anpi USB, en shared Wi-Fi, pdp_ip cellular, bridge/ap or 172.20.10.0/28 Personal Hotspot) and accepts a data link only when the path matches the agreed transport, so shared Wi-Fi or Hotspot never passes as peer-to-peer.
- Evidence: DeviceStoreTests (3) and PathClassifierTests (3) added; CI result in the next record. KeychainDeviceStore is compiled only on Apple platforms and has not been compiled yet.
- Blockers: Keychain behavior under Personal Team signing is unverified.
- Next: Peer Wi-Fi data adapter on Network.framework using SecureDataLink, SealedRecordCodec and PathClassifier.

## 2026-12-19 · W1 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Added SecureStreamSession to TopspotSecurity, the complete byte protocol of a stream data link (framed, session-bound Noise KK handshake, then sealed records) as pure state, plus PeerDiscoveryTag, a Bonjour TXT tag derived from the control session hash so the iPhone finds the right Mac without a stable identifier on the air. Added the TopspotNetwork target: SecureConnection wraps an NWConnection, classifies the actual path on ready and refuses anything that is not the agreed transport; PeerWiFiListener (Mac, `_topspot._tcp`, random instance name, peer-to-peer on, cellular prohibited on the link) and PeerWiFiDialer (iPhone, matches the tag); USBDataListener (iPhone loopback port 7893 for usbmuxd, only while USB is armed) and adoptOpenConnection for the Mac's usbmuxd socket from the inherited USBMux.connect. PathClassifier now accepts loopback for USB because usbmuxd delivers there; the handshake binding is what authenticates it.
- Evidence: SecureStreamSessionTests (5: exact 100 KB upload and download through 7-byte and 1000-byte splits, records in the handshake read, stale session and wrong transport rejected, oversize handshake, tag) and updated PathClassifierTests added; CI in the next record. TopspotNetwork is Apple-only and NOT compiled.
- Blockers: Physical check that the ready path is awdl when includePeerToPeer is on, and that usbmuxd loopback delivery works with current iOS, needs devices.
- Next: Confirm CI, then the Topspot app targets (N1) wiring SessionDriver, GatewayMachine, ControlCentral/ControlPeripheral and these links.

## 2026-12-19 · I1 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Added StatusPresentation to TopspotCore, the shared user-facing wording for every session state and offline reason, so the Mac menu and iPhone app distinguish paired, Bluetooth connected, connecting, connected, reconnecting, offline, pairing required and permission denied, and a Bluetooth link alone never reads as Internet. Added PairingMessage to TopspotSecurity, fixed-length pairing envelopes (kinds 4-8) on the control characteristic beside the session envelopes (1-3). Previous commit ee0851e passed CI: 127 tests, 0 failures.
- Evidence: StatusPresentationTests (2) and PairingMessageTests (3) added; CI in the next record.
- Blockers: none new.
- Next: Topspot Xcode spec and app sources wiring these pieces (Apple-only, uncompiled).

## 2026-12-19 · N1 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Added Topspot.yml, a separate XcodeGen project with TopspotMac and TopspotPhone targets that link only the Topspot package products (D10), Config/Topspot.xcconfig with a placeholder bundle ID and a gitignored signing override, and app sources: the Mac menu bar client (ClientController wires ControlCentral, SessionDriver, the encrypted control channel, SAS pairing with code confirmation, the peer Wi-Fi listener and BLE data; MenuView shows StatusPresentation, mode picker, pairing, connect and disconnect, quit) and the iPhone gateway (GatewayController wires ControlPeripheral, GatewayMachine, pairing window, cellular monitor, peer Wi-Fi dialer, USB loopback listener and BLE data; GatewayView with start, stop, pairing, revocation). Added GatewayMachine.clientPaired so a new pairing takes effect without a restart. The Mac's USB path reports failure until the usbmuxd client is available without iroh, and neither app forwards application traffic yet; both are logged as N1/W1.2 gaps.
- Evidence: Topspot.yml parses as YAML (python yaml.safe_load). App code is NOT compiled: no Xcode or xcodegen here. GatewayMachineTests gained a clientPaired test; Linux CI result in the next record.
- Blockers: Apple toolchain for every app file; splitting PassthroughCore's package so SOCKS5, Mux and USBMux can be linked without iroh.
- Next: Confirm CI. Then split out the inherited SOCKS5/Mux/USBMux dependency or move those files with attribution, and wire the data link records into the mux.

## 2026-12-19 · P1 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Added PocketModeView and its warning sheet to the iPhone app as an explicit foreground fallback: warning every time, pure black, minimum brightness, idle timer override only while shown, 1.5 s hold or accessibility action to exit, restoration on exit, backgrounding, serious thermal state or low battery. It is never entered automatically.
- Evidence: Not compiled; no brightness, crash-recovery or energy measurement.
- Blockers: Apple toolchain and a device for P1.2.
- Next: Device check of restoration paths and energy versus genuine lock.

## 2026-12-19 · W1 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Wired the data plane end to end in source. Added RecordByteStream (the inherited ByteStream over a sealed Topspot link) and the Mac LocalProxy (loopback 127.0.0.1:17890, one mux stream per application connection, byte counters). The Mac runs the inherited Mux over the active link after it is ready and retires the old one; the iPhone runs a Mux per bound link and passes only port 7890 streams to the inherited SOCKS5Server. Modified SOCKS5.swift with two opt-in options, listens (no loopback listener, so no other iPhone app can use the proxy) and strictCellular (cellular required on every outbound socket, no Wi-Fi fallback); defaults unchanged and the file is marked. Topspot.yml now links the PassthroughCore product only; iroh-ffi is resolved by its manifest but not linked.
- Evidence: Topspot.yml parses as YAML. None of the app files or the SOCKS5 change has been compiled: PassthroughCore and the apps need an Apple toolchain. Linux CI covers only the Topspot packages.
- Blockers: Apple compile; device run for the first HTTPS fetch over AWDL with Personal Hotspot off; mux resume across links (M1).
- Next: Commit, confirm Linux CI unaffected, then write the exact hardware procedure for the first W1 demonstration in evidence/.

## 2026-12-19 · W1 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Wrote evidence/W1-first-demo-procedure.md, the exact build, precondition and pass-criteria procedure for the first device demonstration (Hotspot off, no cable, no shared access point, pairing, Auto to peer-to-peer Wi-Fi, digest-checked HTTPS fetch through 127.0.0.1:17890, path and egress checks, cellular loss, clean disconnect, and negatives for unpaired and Bluetooth-off). Updated the CI evidence table.
- Evidence: CI run 50434939108 on 0a9d85d: Executed 133 tests, with 0 failures. The procedure has not been run.
- Blockers: Apple toolchain and the two devices.
- Next: M1: carry mux stream states over BLE control so a transport change resumes streams instead of resetting them.

## 2026-12-19 · M1 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Implemented session continuity in source on top of the inherited Mux (D09, D11). Added ResumeRecord and StreamPosition to TopspotCore (bounded, duplicate-free stream positions matching MuxStreamState's field names) and a bridge in Topspot/Shared. Both apps now create resumable muxes named from the control session hash; detaching a link suspends the mux instead of closing it; the iPhone sends its positions first on the new link, the Mac resumes and answers through Mux's announce callback, and the iPhone resumes. Link loss on the Mac no longer ends the mux, so a BLE fallback can resume open streams. Rejected carrying positions over BLE control because they can exceed a few kilobytes and the bound data link already proves the session.
- Evidence: ResumeRecordTests (3) added; Linux CI result in the next record. App wiring uncompiled. No byte-exact continuity test has run on a device.
- Blockers: Apple toolchain and devices for the M1.2 transfer tests.
- Next: Confirm CI. Then T1 instrumentation hooks (redacted, monotonic) in TopspotCore.

## 2026-12-19 · T1 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Added TraceRecorder to TopspotCore: a bounded timeline of typed events (lifecycle names from a fixed list, Bluetooth state, session status, proposals, decisions, data link ready or failed, observed path, resume stream count, queue depth and oldest age, cellular, heartbeat interval) with times relative to a monotonic origin, control-recovery durations derived from status changes, and JSON Lines export for a user-chosen share. Free text is impossible by construction: unknown lifecycle names record as "other" and the gateway's rejection reason is dropped. Not yet hooked into the apps.
- Evidence: CI run 50435481490 on 4642c14 passed (ResumeRecordTests included). TraceTests (3) added; result in the next record.
- Blockers: Device lifecycle events for W2 need the apps running on hardware.
- Next: Confirm CI; hook the recorder into SessionDriver status and both apps; then the W2 lock trial procedure.

## 2026-12-19 · R1 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Added KeepAwakePolicy to TopspotCore (separate opt-in, off by default, held only while the session reports Internet, released on serious heat or below 20% on battery) and a Mac KeepAwake adapter holding only a no-idle-sleep IOPM assertion, released on disconnect and quit. Closed-lid operation is deliberately not offered: the inherited path needs the privileged root helper, which needs separate authorization. The Mac menu gained the opt-in toggle with the closed-bag warning, and a user-initiated "Copy diagnostics" that exports the T1 trace; ClientController now records every status change in the trace. Inherited macOS/App/Power/KeepAwake.swift is untouched.
- Evidence: CI run on 83f0bdb result pending at commit time; KeepAwakePolicyTests (2) added. IOKit adapter and app changes uncompiled.
- Blockers: Closed-lid support needs a decision on the privileged helper; battery and thermal behavior needs a Mac.
- Next: Confirm CI; then the iPhone Live Activity (I1.2) or the W2 lock trial procedure.

## 2026-12-19 · T1 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Fixed a test-only compile failure: TraceTests built a TraceEntry, whose memberwise initializer is internal to TopspotCore. Added a public initializer.
- Evidence: CI runs 50435729476 (83f0bdb) and 50435801215 (1a85a91) failed at compile with "missing argument for parameter 'from'" at TraceTests.swift line 22; no tests ran in those two runs, so the KeepAwakePolicy tests are also unverified until the next run.
- Blockers: none.
- Next: Confirm the next CI run executes all suites.

## 2026-12-19 · I1 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Added the iPhone Live Activity (I1.2). GatewaySummary and ActivityThrottle in TopspotCore decide what is shown (client count, transport, health, coarse throughput bucket, session bytes; no destinations or names) and when: state changes at once, numbers at most every 30 s, stale after 120 s. Added GatewayActivityAttributes, a TopspotWidgets extension target with Lock Screen and Dynamic Island views that dim when stale, and GatewayActivity, which starts with the gateway, updates through the throttle and always ends on Stop. Topspot.yml gains the widget extension and NSSupportsLiveActivities, with a note that it is status only.
- Evidence: CI run 50435982099 on b32e9fa: Executed 141 tests, with 0 failures (TraceTests and KeepAwakePolicyTests now compiled and passing). ActivityThrottleTests (3) added here. ActivityKit and WidgetKit code uncompiled.
- Blockers: Apple toolchain; device check of update budget and stale display.
- Next: Arion asked for parallel workers. Split the next work across up to four isolated workers with non-overlapping files and integrate their patches here.

## 2026-12-19 · B2 · Claude worker A · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker A (Arion asked for parallel workers; the Agent tool's worktree isolation was refused, so four workers shared this checkout with non-overlapping files and the integrator committed). Added BLEFlow.swift: BLEFlowEndpoint used by both ends (no I/O, no clock), BLECreditGrant (10 bytes `[0xC7][version 1][limit:8]`, size checked before parsing), a one-byte control kind prefix (0x00 app, 0xC7 grant), control-first pacing through BLEOutbox, one data message released at a time only within the peer's granted limit, grants after application reads, bounded send buffer, control queue, reassembly and receive window, reset and cancelPendingData, and metrics (queued bytes, oldest age, bytes, control overhead, credit stalls). ControlCentral and ControlPeripheral now use the endpoint; the control wire format changed, so both apps must ship together; onProtocolError now carries BLEFlowError.
- Evidence: 13 BLEFlowTests (credit exhaustion, control overtaking data, credit return, stale grants, slow reader bounded at 5 of 50 enqueues, cancellation, reset, malformed grants, back-to-back endpoints at 20 and 185 byte writes moving 20,000 and 15,000 bytes exactly). Written without a compiler; adapters uncompiled.
- Blockers: The apps ignore a false return from BLE data sends, which would corrupt the sealed stream; credit grants travel below the Noise session (a forged grant can only cause a detected overrun).
- Next: Integrator runs CI; then hold BLE data in the apps when the send buffer is full.

## 2026-12-19 · D1 · Claude worker B · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker B added TransportCoordinator, generic over RandomSource, holding a real SessionMachine and TransportPolicy. It feeds demand samples by the active transport, turns promote/demote into policyRecommends in Auto only while control is up, the peer authenticated and nothing pending, calls policy.activated when a path becomes ready, and reports rejected or pre-ready peer Wi-Fi failures to promotionFailed. Demand is still measured while control is down but nothing is recommended until re-authentication. Added CoordinatorRig (coordinator plus a real GatewayMachine over ControlCodec with 0.5 s link setup), 17 WorkloadReplayTests and 11 TransportCoordinatorTests.
- Evidence: Expected values traced by hand, for example demotion at t=61 with Wi-Fi closed at 61.5, promotion at 65, 2 s bursts never promote, 65,537-byte backlog promotes at once, failed promotions retry at 2, 3.5, 5.5, 9, 15.5, 28, 52.5, 98, 143.5 then stop, 10 minutes of 1 s alternation gives 0 transitions and a 61 s low / 4 s high cycle gives 18. Not compiled when written. Found a SessionMachine bug: after a failed promotion, a later hard BLE failure skips peer Wi-Fi because failedInMode persists, delaying fallback by the 1 s retry; captured in testHardBLEFailureAfterAFailedPromotionIsDelayed.
- Blockers: Not compiled; SessionMachine fix pending.
- Next: Integrator runs CI, applies the failedInMode reset in the active-path branch of dataFailed and flips that test.

## 2026-12-19 · W2 · Claude worker C · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker C added TraceAnalysis (parses both ends' TraceRecorder JSON Lines, counts and skips malformed lines, sorts out-of-order ones, aligns with a supplied or estimated offset, reports outages with duration and end reason, first failing layer within a 10 s lookback, phone lifecycle at each outage, time to first data, median and nearest-rank p95 only at 20 or more samples, online and observed time), RecoveryExperiment (one variable changed against a control: heartbeat 5/15/30/60 s, listener recreation, selective rediscovery, BLE-triggered reconnection, warm session; five lifecycles; 45-trial matrix in protocol order; overnight runs; no field can express audio, location, VoIP or dummy VPN), Topspot/iOS/LifecycleTracer.swift (observation only, not wired in) and evidence/W2-lock-trial-procedure.md.
- Evidence: 17 TraceAnalysisTests and 7 RecoveryExperimentTests; expected outage, online-time and percentile values were cross-checked against a throwaway Python port of the same rules. Not compiled when written; no device data.
- Blockers: Gateway has no trace export yet; LifecycleTracer not wired; recovery variant switches not implemented.
- Next: Integrator runs CI; then add a gateway TraceRecorder with export and wire LifecycleTracer.

## 2026-12-19 · R1 · Claude worker D · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker D reviewed the inherited routing stack (TunnelEngine, HotspotGuard, PacketFilter, HelperService, RecoverySweep, VPN endpoint routes, SessionCoordinator, HelperLogic Routes, KillSwitch, LocalNetworks, XPCInput) and wrote docs/ROUTING.md with file:line references and nine marked inferences. Added RouteJournal: typed Codable entries for routes, DNS resolvers and proxies written before each change; restore plans run newest first and touch a target only if it still holds what Topspot set; opt-in fail-closed holds only after an unexpected failure or crash; malformed journals rejected. Found that the inherited RecoverySweep deletes /2 split routes without checking ownership and resets disablesleep unconditionally (macOS/Helper/Shell.swift:154-159, 187-190), and that the peer Wi-Fi link parameters do not yet exclude a future utun.
- Evidence: 10 RouteJournalTests; IPv6 text validation mirrored in a throwaway Python check of 14 samples. Nothing compiled and nothing run against a real system.
- Blockers: System routing needs the owner's authorization for the privileged helper, user consent and Login Items approval.
- Next: Integrator runs CI; exclude utun on the peer Wi-Fi link before any system routing.

## 2026-12-19 · D1 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Integrated the four parallel workers' output as four commits (1e1645b B2, dc64ec0 D1, eba5e47 W2, 1bc06d9 R1) after reading each change. Applied worker B's SessionMachine finding: when the active path fails hard, failedInMode now resets to just that path before proposing, so an earlier failed promotion no longer delays fallback; flipped the regression test to testHardBLEFailureAfterAFailedPromotionFallsBackAtOnce.
- Evidence: CI run 50437955385 on 1bc06d9: Executed 219 tests, with 0 failures, the first compile of all four workers' code. The SessionMachine change and the flipped test are in this commit; result in the next record.
- Blockers: none.
- Next: Confirm CI; wire TransportCoordinator into the Mac client.

## 2026-12-19 · B2 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Closed worker A's data-loss finding. ControlCentral and ControlPeripheral gained onDataSpace, called when CoreBluetooth reports write readiness or the peer grants credit. Both apps now queue sealed BLE data in a bounded backlog (1 MiB) and retry on onDataSpace instead of discarding a refused send, which would have corrupted the encrypted stream; exceeding the bound fails the BLE path cleanly.
- Evidence: Apple-only adapter and app changes; not compiled.
- Blockers: Apple toolchain.
- Next: Device measurement of window size and grant overhead (B2.2).

## 2026-12-19 · S1 · Claude worker G · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker G added S1.2 negative tests and a threat model. FuzzTests (fixed-seed SplitMix64) feeds random and mutated input to ControlCodec.decode, BLEReassembler.accept, BLEFlowEndpoint.receive and ResumeRecord.decode and checks for typed errors and bounded buffers, including data past a credit grant and forged grants. AdversarialTests fuzzes PairingMessage, SealedRecordCodec, both ends of SecureStreamSession and SecureControlResponder, and replays, reflects, swaps roles, uses revoked keys, tries every session and transport mismatch, flips every bit of a sealed record and a sealed control message, truncates and extends records, and checks that neither state machine acts before authentication. docs/SECURITY.md lists assets, five attackers, per-layer defences, fixed defects, ten known gaps and release steps. Fixed three defects found by the tests: GatewayMachine accepted control and data-link binding after a control reconnect before re-authentication (now a private authenticated flag); SealedRecordCodec kept decoding after a rejected record (now fails for good); SecureStreamSession refused a handshake reply that arrived in the same read as more than about 1 KB of records (removed the total-size check; each frame length stays capped).
- Evidence: Written without a compiler; integrator read the production diffs. CI result in the next record. Nonce exhaustion is unreachable from tests (2^64 messages) and listed as a gap.
- Blockers: Gap 1: the iPhone gateway marks a client authenticated when it answers handshake message 1, which KK allows to be replayed; fix belongs in Topspot/iOS/GatewayController.swift.
- Next: Integrator runs CI; count a gateway client as authenticated only after its first sealed message opens.

## 2026-12-19 · D1 · Claude worker E · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker E added DemandMeter (Foundation only): cumulative offered byte counters in both directions, the current queue and its oldest age, and optional latency samples become DemandSamples on a fixed 1 s grid, with counter restarts, gaps over 5 s and a clock going backwards handled. SessionDriver now runs events and the new observe(_:bluetoothDataHealthy:) through TransportCoordinator, adds lastRecommendation, coordinator and onTrace (proposals, decisions on the pending proposal, link ready and failed, Bluetooth, cellular). The old initializer still coordinates with SystemRandomSource and runs the machine alone with any other random source, kept for ControlPlaneSimulationTests. Mac client: LocalProxy counters are lock-protected cumulative UInt64 snapshots; ClientController builds the driver through the coordinator, samples every second on the main queue (proxy counters, plus BLE flow metrics and sealed backlog while BLE data is open; BLE unhealthy when credit-stalled with data 2 s old), traces queue episodes and shows a TrafficView in MenuView with rates, session bytes and time online.
- Evidence: 12 DemandMeterTests (meter values cross-checked against a throwaway Python port) and 4 new SessionDriverTests (identical effects with and without the coordinator over a 16-event script; demotion proposal at t=61 and promotion at t=65 through encoded control bytes; 70 KB backlog promotes at once; nothing moves in peer Wi-Fi only mode). Not compiled when written; CI result in the next record. Mac code not compiled.
- Blockers: No interactive round-trip measurement yet; Mac download counter is limited by the current link; peer Wi-Fi queue not visible.
- Next: Integrator runs CI; switch ControlPlaneSimulationTests to random: Jitterless() and remove the machine-only driver path; have the gateway report its downlink queue over control.

## 2026-12-19 · I1 · Claude worker F · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker F reworked the iPhone gateway (I1.1, T1 on the gateway, S1.2 failure handling). GatewayController keeps a TraceRecorder (gateway status mapped to SessionStatus, cellular, Bluetooth, proposals and decisions, link ready, failed and wrong path, resume, control loss) with LifecycleTracer wired in and a Diagnostics screen sharing JSON Lines through ShareLink. Fixed in source: the suspended mux could be resumed by a different authenticated Mac (now owned by one Mac and ended when the client changes); the handshake accepted keys removed during this run and decrypted messages from a non-client Mac during a held session (now only stored and still-paired keys, only the current client's messages, arm checks the client); disconnecting control only cleared encryption state (now resets the Bluetooth service); a Mac could get a control session while stopped (now pairing only). A BLE flow error or bad control ends the whole session, data links first; a data-link failure closes only that link. Stop ends every link, browser, listener, the mux, SOCKS, the traffic timer and the Live Activity; a stale Live Activity is ended at launch. UI shows client, data link, Bluetooth control, cellular, rates and bytes from the SOCKS ByteCounter, heat and low-battery warnings (DeviceConditions), Mac removal with confirmation and a first-run note that Personal Hotspot stays off. The integrator then closed docs/SECURITY.md gap 1 in the same file: the gateway posts clientAuthenticated only when the Mac's first sealed control message opens, not on answering handshake message 1.
- Evidence: Read-only review against GatewayMachine, SecureControlResponder, ControlPeripheral, SecureConnection, SOCKS5Server and ByteCounter. Nothing compiled; no device or simulator results.
- Blockers: Apple toolchain. iOS has no public call to disconnect one central. PeerWiFiDialer dials only the first advertisement with the session tag, so a copied tag can block peer Wi-Fi until the Mac proposes again. If arming fails after acceptance the Mac has already been told accepted.
- Next: Compile TopspotPhone; make PeerWiFiDialer try every matching advertisement; have ControlCentral treat a service reset as control loss; device checks of protocol-failure reset, Mac removal mid-session and Stop.

## 2026-12-19 · U1 · Claude worker H · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker H wrote Topspot/macOS/USBLink.swift and docs/USB.md. USBLink reports cable attachment (iPhones only; isAttached feeds SessionEvent.usbAttachment; attachment never selects USB), opens the USB path only when exactly one iPhone is attached through USBMux.connect to the iPhone's USBDataListener on port 7893 (retrying a refused answer 5 times, 0.4 s apart) and wraps it in SecureConnection.adoptOpenConnection with a SecureStreamSession initiator bound to transport .usb; it closes the link when its iPhone detaches and close() abandons an open in progress. The integrator then replaced the inherited USBMuxWatcher with a direct USBMux.listen subscription (restart after 3 s on failure, iPads excluded by product ID) so Topspot.yml compiles only PhoneTransport's USBMuxClient.swift into TopspotMac instead of linking the PhoneTransport product, which also carries HotspotClient, ADB and other code D10 keeps out. Wired USBLink into ClientController (attachment posting, openData and closeData for .usb, attachment re-posted to a new driver after pairing) and showed its note under the Data picker; docs/USB.md updated to match.
- Evidence: Not compiled; Apple-only code. Topspot.yml parses with yaml.safe_load. CI run 50440172082 on cf34447 (security tests, demand meter and driver wiring): Executed 261 tests, with 0 failures, including AdversarialTests 18, DemandMeterTests 12, FuzzTests 8, SessionDriverTests 8.
- Blockers: Unverified whether the sandboxed TopspotMac may connect to /var/run/usbmuxd; PassthroughCore's macOS 14.5 floor against Topspot.yml's 14.0; no device trial.
- Next: Build TopspotMac on macOS; run the U1.1 device trials in docs/USB.md, sandbox check first.

## 2026-12-19 · S1 · Claude worker L · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker L closed docs/SECURITY.md gaps 4, 6 and 7 in source. Gap 4: a Codable PairingLedger (failure times, lockout end, lockout count, latest time seen) owned by PairingWindow and loaded and saved through DeviceStore (new loadPairingLedger and savePairingLedger requirements, in-memory and Keychain account pairing-ledger). Lockouts escalate from 600 s, doubling up to 24 h, step down once per quiet day and reset on a completed pairing; a clock moved back shifts stored times back so a lockout never ends early; a missing, unreadable or corrupt ledger starts a 120 s lockout; at most 32 failure times, 4 KB and a 24 h cap. Gap 6: X25519KeyCheck refuses the seven small-order u-coordinates (with and without the top bit) and any all-zero DH result at the pairing offer and reveal, addPaired, Keychain pairedKeys, the responder's allowed keys, the Noise static key and both ephemerals. Gap 7: replaceAllowedKeys on SecureControlResponder and SecureControlInitiator ends a live session whose peer was removed (returns ended(peer); later calls throw revoked). The integrator updated the SECURITY.md pairing-window row and evidence list.
- Evidence: PairingLedgerTests 15, LowOrderKeyTests 6, 6 revocation tests in SecureControlTests, 3 in DeviceStoreTests. Not compiled when written; CI result in the next record. KeychainDeviceStore not compiled.
- Blockers: App wiring pending; ledger behaviour across reinstall and backup restore unchecked.
- Next: Integrator runs CI and wires the ledger (wall-clock times) and replaceAllowedKeys into GatewayController and ClientController.

## 2026-12-19 · D1 · Claude worker J · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker J added D1.3. CapabilityAdvert gains ControlFeatures (gatewayDemand, controlPing), decoded as empty when absent and omitted when empty, so an advert without features stays byte-identical. New version-1 gatewayDemand message (queued bytes up to 1 GiB, oldest age up to 1 h, cumulative Internet bytes up to 2^53-1, span up to 60 s; out-of-range values rejected) and ping and pong with 32-bit ids, sent only to peers that advertised the feature. GatewayDemand helper (at most one report a second, baseline first, then on change, once on stop and every 5 s while queued; span 0 after gaps, restarts or a clock going back) driven by GatewayMachine.demandSampled, sent only to the authenticated current client; the gateway answers pings at most once a second. TransportCoordinator owns DemandMeter and ControlLatencyProbe; reports and pongs count only while peer messages are accepted. DemandMeter merges reports fresher than 3 s. SessionDriver always coordinates: the machine-only path is gone, ControlPlaneSimulationTests uses random: Jitterless(), and record(_:bluetoothDataHealthy:) and resetDemand() are new.
- Evidence: New and changed tests in GatewayDemandTests, DemandMeterTests, GatewayMachineTests, SessionMachineTests, TransportCoordinatorTests, SessionDriverTests, ControlPlaneSimulationTests and WorkloadReplayTests, including a download seen only by the gateway that promotes BLE to peer Wi-Fi at t=7 for a download starting at t=2 while the Mac-only control never promotes. Two existing SessionDriver tests were renamed and lost only their machine-only comparisons. Not compiled when written; CI result in the next record.
- Blockers: App wiring pending.
- Next: Integrator runs CI, adds the gateway's 1 s demandSampled timer and moves the Mac sampler to driver.record.

## 2026-12-19 · T1 · Claude worker K · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker K added TraceReport (TopspotCore) and the topspot-trace executable target (analyze with --mac, --phone, --offset, --end, --variant, --lifecycle and --format markdown or csv; summarize over CSVs; help; exit codes 0, 64, 65, 66; reads only named files up to 64 MiB, writes only stdout and stderr; no new dependency). TraceReport screens each line before and after JSON unescaping and refuses ones that look like IP addresses, host names, UUIDs, MAC addresses, long hex identifiers or characters the recorder never writes, counting them by reason without showing them; writes a deterministic Markdown report and a fixed 30-column CSV; reads CSVs back strictly; pools trials by lifecycle and variant under the D14 rule. Added evidence/tools.md and rewrote the W2 Analyze section. The integrator updated the W2 tools table and prerequisites 1, 2 and 4.
- Evidence: 15 TraceReportTests with documentation-only addresses (RFC 5737, 3849, 7042, 6761); screening regexes checked in Python against every value the recorder writes. Not compiled when written; CI result in the next record.
- Blockers: No device traces yet; only synthetic fixtures.
- Next: Integrator runs CI; implement the recovery variant switches (W2 prerequisite 3).

## 2026-12-19 · W1 · Claude worker I · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker I added W1.2 link hardening. PeerCandidates (TopspotCore, Foundation only) tracks every advertisement carrying the session tag, one per interface, ranks awdl/llw before unscoped results, never dials other interfaces, rejects a candidate after a failed handshake or wrong path, retries connection failures once after 1 s, and bounds attempts (2 in flight, 6 s each, 2 per candidate, 8 total, 16 live, 30 s deadline). PeerWiFiDialer keeps browsing, pins each dial with requiredInterface and tries candidates until one completes the bound handshake (onBound, onAttemptFailed, onExhausted). PeerWiFiListener holds up to 4 pending handshakes for 6 s each and binds the first to complete. Both set includePeerToPeer, prohibit .cellular, .loopback, .wiredEthernet and .other, set prohibitExpensivePaths and prohibit non-peer interfaces present at start by instance; PathClassifier also checks endpoint scopes after connect. ControlCentral reports control loss once per link on service invalidation, disconnect, failed connection and Bluetooth power-off, resetting flow state. docs/LINKS.md documents each transport and trials LT1-LT7. The integrator wired the new listener and dialer API into ClientController and GatewayController (adopt and wire split of attach), and also wired round 3: the gateway pairing window now uses wall-clock times and saves the ledger after each change, revocation calls replaceAllowedKeys on both apps, the gateway sends demandSampled readings from its 1 s sampler (SOCKS Internet-side bytes and the BLE queue), and the Mac sampler moved to driver.record. Updated docs/SECURITY.md gaps 3 and 8 and added gap 11 (the gateway binds a peer link on data-link message 1), and docs/ROUTING.md's utun note. Fixed TraceReportTests.testMarkdownReportIsFixedAndDeterministic, which asserted that the report never contains the words in its own fixed header; it now checks for the refused-lines section.
- Evidence: CI run 50442417523 on c3e001c (security gaps, gateway demand, trace tool): Executed 338 tests, with 1 failure, the TraceReport assertion above; all round-3 code compiled on the first CI run. PeerCandidatesTests 12 and PathClassifierPeerLinkTests 2 are new in this commit; their expected values were checked against a Python copy. TopspotNetwork, TopspotBluetooth and app code not compiled.
- Blockers: Unverified that awdl0/llw0 report type .wifi and are never expensive, and that NWListener applies prohibitedInterfaces to its Bonjour registration (LT1, LT3). Gap 11 open.
- Next: Confirm CI; compile on a Mac and run LT1; count a peer link bound only after the Mac's first sealed record opens.

## 2026-12-19 · D1 · Claude worker R · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker R added SoakTests.swift: a two-ended world (TransportCoordinator and GatewayMachine, every control message through ControlCodec, data links with setup delays and injected failures, fake clock, SplitMix64) driven by seeded random modes, connects and disconnects, Bluetooth power and range, control loss, slow authentication, cables, cellular, setup and mid-transfer failures, light, heavy and bursty demand with gateway reports and pings, gateway stop and start and revocation; invariants are checked after every event and cross-checked between ends, with coverage minimums and a replay line on failure. Two soak tests (256 x 200 steps all faults, 48 x 200 Auto with flapping demand) and nine SoakRegressionTests. Six defects fixed: the Mac grace window reset by an unauthenticated reconnect; the Mac recovery budget reset on connection instead of authentication; the iPhone grace window restarted by every control loss; a mode-disallowed path left active when its replacement failed or was rejected; a duplicate proposal or open while a candidate was in flight; the gateway keeping a path armed after the Mac's settings left that mode. Integrator added D19 to docs/DESIGN.md.
- Evidence: Not compiled when written. The worker ported the machines and soak world to a throwaway Python model outside the repo: 0 invariant failures in 3,600 scenarios with the fixes; each reverted fix reproduced its defect (for example 74 of 300 scenarios for the recovery budget). CI run 50442716478 on 0e4da69 (round-3 link hardening and app wiring) passed. This commit's CI result in the next record.
- Blockers: Soak run time on Linux CI unmeasured.
- Next: Integrator runs CI; replay any failing seed with the printed SoakWorld line.

## 2026-12-19 · S1 · Claude worker M · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker M added S1.4 data-link key confirmation (SECURITY gap 11 and the USB part of gap 8). Wire version 2: the prologue label is now topspot-data-v2. The Mac seals a fixed DataLinkConfirmation record straight after message 2; the iPhone's SecureStreamSession is ready only when that record opens first, fails on anything else first, and refuses to send before ready, so its D11 resume record follows the confirmation. A ready deadline (readyDeadline, enforceDeadline, receive(_:now:)) is enforced by SecureConnection with a 10 s default timer and maps to timedOut for PeerCandidates. USBDataListener.start(port:makeSession:) holds 4 pending loopback handshakes for 5 s each and binds the first that confirms; the old onConnection path is kept. Two existing tests that had the iPhone send before confirmation now assert the send is refused; two others add the confirmation step. The integrator moved the iPhone's USB arm to the confirmed listener through adopt, removed the now-unused attach, added D20 to docs/DESIGN.md and updated docs/USB.md and the SECURITY.md evidence list.
- Evidence: KeyConfirmationTests (replay never ready; wrong session, transport, connection or Mac fails; data or resume before confirmation fails; records in the confirmation read delivered at chunk sizes 1, 7, 1000 and all; resume record flows between two app-like ends; deadlines; v1 client refused). Not compiled when written; CI result in the next record. PeerWiFiLink.swift and the app not compiled; no device tests.
- Blockers: Whether BLE data needs its own ready deadline is undecided.
- Next: Integrator runs CI; device-test a replayed message 1 on peer Wi-Fi and USB, a stalled loopback connection and resume after migration.

## 2026-12-19 · N1 · Claude workers P and Q · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker P completed Topspot.yml for TopspotMac, TopspotPhone and TopspotWidgets (deployment targets raised to PassthroughCore's floors, macOS 14.5 and iOS 17.5; widget embedded; archive configs; versions from MARKETING_VERSION and CURRENT_PROJECT_VERSION; USBMuxClient.swift source line kept), committed Info.plist and entitlements files mirroring the YAML (Mac: App Sandbox, Bluetooth, network client and server, its own Keychain access group because the data protection keychain needs one on macOS per TN3137; usbmuxd temporary exception and a Developer ID build only as commented options; iPhone: no entitlements, only the bluetooth-peripheral background mode, justified), plain-language Bluetooth and local-network usage strings, Bonjour _topspot._tcp on both, privacy manifests for all three targets (no tracking, no collected data; SystemBootTime 35F9.1, UserDefaults CA92.1, FileTimestamp C617.1 on the apps) and docs/APPSTORE.md. Parallel worker Q reviewed all Apple-only sources against the package APIs and fixed five likely compile errors: GatewayController init order (a @Published setter ran before all stored properties were set), private optional @State properties in GatewayView and PocketModeView given = nil so their memberwise inits stay accessible, an explicit SessionMachine type in ClientController, and import AppKit in MenuView. The integrator fixed four of Q's six suspected bugs: ClientController now keeps the session's phone (sessionPhone) instead of reading the picker for control events and the data key; a BLE backlog overflow can no longer write a closed session back; revoke posts peerRevoked; losing BLE control closes BLE data and reports it failed. LocalProxy's mux reference is now lock-protected (it was written on the main queue and read on the proxy queue). Q's USB arm finding was fixed in the S1.4 commit; the iPhone's onClientGone BLE data cleanup remains.
- Evidence: Linux only; nothing generated or built. yaml.safe_load passes on Topspot.yml; plistlib.load passes on 3 Info.plist, 1 entitlements and 3 xcprivacy files; a script check found every YAML info and entitlements property equal to the committed plist; no team-ID-like strings or personal paths. App code changes checked by reading only.
- Blockers: XcodeGen and Xcode unavailable. Unverified: generated plists matching, xcprivacy in Copy Bundle Resources, a Personal Team signing the Mac Keychain group, sandbox access to usbmuxd. Missing before submission: app icons, a Topspot privacy policy, the export-compliance answer.
- Next: On a Mac: xcodegen generate, build both schemes with CODE_SIGNING_ALLOWED=NO, then the docs/APPSTORE.md checklist; apply the same BLE data cleanup to the iPhone's onClientGone.

## 2026-12-19 · B2 · Claude worker S · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker S moved BLE credit grants inside the Noise control session (docs/SECURITY.md gap 2). BLEFlowEndpoint gains BLECreditMode (awaitingAuthentication, sealed, plaintext for older peers): grants before negotiation are held, never applied; negotiation runs once from the peer's sealed capability advert (new ControlFeatures.sealedCredit, bit 2); sealed grants are the existing BLECreditGrant bytes sealed as control plaintext, with control-queue room reserved before sealing so no Noise nonce is wasted; a plaintext grant after sealed negotiation fails the endpoint. Rejected carrying grants in the BLE data session (deadlock: grants would need credit, and the data handshake needs credit first). ControlCentral and ControlPeripheral start links awaiting authentication and gain sealCredit, negotiateCredit(sealed:), receiveSealedCredit and creditMode. Both apps seal grants with their control session and route opened grants and capability adverts (ClientController wireCentral, sealCreditGrant, received; GatewayController wirePeripheral, sealCreditGrant, received). The endpoint initializer still defaults to plaintext because DemandMeterTests relies on it. Integrator added D21 to docs/DESIGN.md.
- Evidence: New BLEFlowAuthTests (no credit before authentication; held grants applied or dropped by negotiation; forged, pre-authentication, replayed and downgrade attempts; older peers both ways; both streams end to end through simulated sealed sessions at write lengths 20 and 185; 64 seeded fragment-tampering trials with prefix and memory checks); FuzzTests covers all three modes; BLEFramingTests adds an injected continuation; BLEFlowTests run explicitly in plaintext mode. The end-to-end tests use a simulated sealed session, not Noise, because TopspotCoreTests cannot import Crypto. Not compiled when written; CI result in the next record. Adapters and apps not compiled.
- Blockers: If the control queue is full, both apps drop a message they already sealed, so the next sealed message fails to open (detected, may end a session).
- Next: Integrator runs CI; flip the endpoint default to awaiting authentication once DemandMeterTests passes plaintext explicitly; device check that creditMode is sealed on both ends.

## 2026-12-19 · W2 · Claude worker T · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker T added W2.3 recovery variant switches (W2 prerequisite 3). RecoverySettings: versioned and Codable, built from a RecoveryExperiment strategy, defaults to the control, validates (mixes refused, warmSession refused as not implemented), stable label, debug-only TopspotRecoveryVariant key that falls back to the control. ControlHeartbeat reuses D18 ping and pong with ids in the upper half so they never match the latency probe; any peer message resets misses; loss is declared at most (3+1) x interval after the last message; peers without controlPing get no heartbeat. SessionMachine gains SessionConfiguration.recovery: heartbeat from peerAuthenticated, stopped on every loss, run first in tick, a declared loss emits disconnectControl then the ordinary controlLost path; the BLE trigger clears the failed-transport exclusion and waiting data retry on the first advert after authentication (retry budget unchanged). SessionDriver traces recovery at session start and heartbeat on a declared loss; Trace gains a recovery case screened safe by TraceReport. SoakWorld takes settings and an opt-in silent-link fault. docs/RECOVERY.md and the W2 variant table added. The integrator applied app edits 1, 2, 3 and 5 (debug setting in both apps, configuration in makeDriver, selective rediscovery in connectControl with a 10 s scan fallback, recovery label in the gateway trace at launch and Start) and added D22; edit 4 (listener reuse) is not applied.
- Evidence: RecoverySettingsTests (golden replay of two scripts against effects hand-derived at 4109208; adapter-only switches leave the machine unchanged; BLE trigger once per authentication; heartbeat timing, loss bound, no-feature peer; driver trace entries; 9 settings x 24 seeds x 200 steps variant soak with silent links and a fingerprint comparison with the control). Not compiled when written; CI result in the next record. App edits not compiled.
- Blockers: Listener reuse needs PeerWiFiListener.acceptNext() and Mac open and close changes. Found while reading: when the iPhone dialer exhausts, the Mac's peer Wi-Fi candidate has no deadline.
- Next: Integrator runs CI; add acceptNext and edit 4; give the Mac's peer Wi-Fi candidate a deadline.

## 2026-12-19 · Q1 · Claude workers V and U · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker V audited docs against the source (Q1.2 review of documentation and notices) and fixed stale statements in LINKS, USB, ROUTING, SECURITY, UPSTREAM and the evidence procedures: the iPhone already uses the confirmed USB listener; the pairing ledger and replaceAllowedKeys are wired in both apps; USB floors and integration notes; drifted line references in ROUTING replaced by symbol names; UPSTREAM's minimal graph against what the apps link; missing CI rows; W1 known gaps and path check; W2 prerequisites and export names; topspot-trace status. Added docs/ARCHITECTURE.md. Parallel worker U drafted docs/PRIVACY-TOPSPOT.md (nothing collected or sent by the app; what each device keeps; what nearby devices can observe; diagnostics only by the user's choice; placeholders for the maintainer's name, address and contact; not legal advice) and docs/HELP.md. The integrator applied V's recommended corrections to README (status line, architecture link, W2 and U1 marked Active), ROADMAP (section 2 wording, architecture pointer), BOARD (header, claims, Next and Then), MAP (design range, doc row, file lists) and appended D23 corrections to docs/DESIGN.md; also updated the SECURITY.md flow-control row and release list for D21.
- Evidence: V's link and anchor checker (kept outside the repo) found 0 broken links across the edited docs plus README, ROADMAP, BOARD, MAP and CLAUDE.md. U checked each claim against the source. Documentation only; nothing built or run.
- Blockers: Maintainer decisions: inherited SOCKS5 ptLog lines that record destinations (private in release builds, clear in debug and in the in-memory ring) and the DNS fallback to a public resolver (DNSRedirect, SOCKS5); the Mac has no control to remove a paired iPhone; Mac diagnostics go to the clipboard with no explanation; the Mac connects to the first advertising Topspot iPhone.
- Next: Maintainer review of both drafts; add a Mac remove control and a diagnostics note; decide the logging and DNS items.

## 2026-12-19 · D1 · Claude worker X · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker X closed the gap that the Mac's peer Wi-Fi candidate had no deadline when the iPhone's dialer gave up. Added DataSetupDeadlines (peer Wi-Fi 20 s, USB 20 s, BLE 15 s, clamped to 1-300 s) to SessionConfiguration and GatewayMachine: the Mac schedules a wake at acceptance and turns a missed deadline into the existing dataFailed path; the coordinator counts a missed peer Wi-Fi promotion as failed; the gateway disarms an arm not bound by its deadline and refuses late links. No new control message or effect case. Added PeerWiFiListener.acceptNext() (RECOVERY.md edit 4). Flipped BLEFlowEndpoint's default to awaitingAuthentication after making DemandMeterTests pass plaintext; both adapters already pass the mode. Soak gains deadline-bound checks on both ends and an opt-in stalledSetups fault. The integrator updated two RecoverySettingsTests expectations and one WorkloadReplayTests assertion for the new deadline wake, added trace entries for missed deadlines in SessionDriver and the gateway's wake handler, updated docs/RECOVERY.md and the W2 variant table, and added D24.
- Evidence: CI run 50447754047 on 044939d (sealed credit and recovery switches): Executed 415 tests, with 0 failures. New CandidateDeadlineTests (15) and testStalledSetupsAreClearedWithinTheirDeadlines (128 seeds x 200 steps; thresholds are estimates) not compiled when written; CI result in the next record. acceptNext is Apple-only and uncompiled.
- Blockers: Default deadlines are hypotheses; a proposal the gateway never answers still has no deadline (needs a lost control message).
- Next: Integrator runs CI and fixes any soak seed it reports.

## 2026-12-19 · N1 · Claude workers W and Y · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker W (Topspot/macOS only): Remove... with confirmation per paired iPhone; revoke ends a live session like Disconnect and reports a store failure; Copy diagnostics note (no websites, addresses or identifiers; Universal Clipboard may pass it on); discovery keeps a session deny set (at most 8, cleared on Connect, Disconnect and pairing) for peripherals that fail authentication, prefers the peripheral that last authenticated (memory only, 2 s wait) and treats a handshake failure from an unproven peripheral as control loss so the session rediscovers within bounded recovery; a sealed message or grant that cannot be queued is control loss at once (ControlCentral has no room check), as is an unqueued handshake message; RECOVERY.md edit 4 listener reuse gated by Self.recovery. Parallel worker Y (Topspot/iOS, Activity, Widgets only): a Bluetooth disconnect closes BLE data and reports it before control loss; a sealed send that cannot be queued ends the client session; pairing lockout countdown in wall-clock time; Live Activity ends on revoke of the current client, orders updates before end and refreshes when idle so a running gateway does not go stale; Stop no longer resets the BLE service before its goodbye goes out; BLE data arm gets a session check, a 15 s ready deadline and stream ownership; USB listener failure wired; pairing steps time out after 120 s (PairingConfirmation.tick was never called). The integrator added trace entries for missed setup deadlines in the gateway's wake handler and updated docs/HELP.md for Remove... and the clipboard note.
- Evidence: Read-only review against the package APIs; bracket-balance checks only. Nothing compiled; no device runs.
- Blockers: ControlCentral and ControlPeripheral have no control-queue room check; ControlPeripheral has no pending-data cancel; ControlCentral.disconnect() lets a second link-loss report follow; SessionMachine has no authentication deadline for a silent stranger peripheral; a BLE-only session now ends at once on a radio loss.
- Next: Add room checks, a pending-data cancel and a quiet disconnect to the BLE adapters; add an authentication deadline; compile both apps on a Mac.

## 2026-12-19 · Q1 · Claude worker Z · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker Z added result-sheet templates under evidence/templates/ (N1 first build, W1 first demo, W2 one lock run, LT1-LT7, U1 USB trials, S1 security device checks for gaps 1, 2, 3, 4, 7, 8 and 11, B2.2 BLE throughput) and a How to file evidence section in evidence/README.md (evidence/runs/YYYY-MM-DD-<id>.md, redaction rules, a grep screen). Each sheet has run identity, wire versions, device models only, criteria copied from the procedure, observed fields, allowed attachments, a redaction checklist and the work-log lines; trace exports stay private. The integrator replaced the older run-file names in evidence/README.md, the W1 and W2 procedures and tools.md with the new rule.
- Evidence: Templates only; no run. Criteria checked against the procedures by script; links resolve; git diff --check clean.
- Blockers: No clear pass criteria for B2.2 and B1.2 (no procedure, flow metrics not exported), the security device checks (no replay tooling or loopback test app; creditMode not traced), U1 trials 4, 6 and 8 and all of U1.2, first-build steps 1, 3, 5, 8f, 9 and 10, LT3 visibility, LT5 routing and the W2 repeat count.
- Next: Write B2.2 and security device procedures with criteria; export BLEFlowMetrics and creditMode in the trace.

## 2026-12-19 · D1 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Fixed the one failure from the D24 setup-deadline commit: AdversarialTests.testGatewayMachineAcceptsNoControlBeforeAuthentication expected the gateway's acceptance effects without the new setup-deadline wake. The expectation now includes .wake(at: 7 + the BLE deadline). No production change.
- Evidence: CI run 50449377685 on 856b53b: Executed 432 tests, with 1 failure (this assertion). All new D1.5 tests, including CandidateDeadlineTests and the stalled-setup soak, passed in that run. Result of this fix in the next record.
- Blockers: none.
- Next: Confirm CI and start round 7.

## 2026-12-19 · D1 · Claude worker AB · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker AB added control-plane deadlines (D1.6). ControlDeadlines (authentication and proposal answer, 10 s each, clamped to 1-120 s) in SessionConfiguration and GatewayMachine. The Mac drops a control link that has not authenticated in time through the control-loss path (counted in authenticationTimeouts; uses the recovery budget; grace from the first loss). The iPhone disconnects such a link; the new GatewayEvent.pairingInProgress suspends its deadline during pairing. A proposal unanswered by its deadline is handled like a rejection; late decisions stay ignored. The coordinator counts an unanswered promotion as failed and gives rejected or unanswered demotions their own backoff. Soak gains opt-in silentHandshakes and lostDecisions faults and deadline invariants on both ends; 22 ControlDeadlineTests; effect expectations updated for the new wakes in SessionMachineTests, CandidateDeadlineTests, RecoverySettingsTests, WorkloadReplayTests and one SoakRegressionTests test. The integrator added the controlTimeout trace case and SessionDriver tracing (before effects run) and D25.
- Evidence: CI run 50449625644 on 7f17a12: passed (setup deadlines). This commit not compiled when written; CI result in the next record. The worker warned the default soak's slow-authentication fault (20-45 s) now always misses the 10 s deadline, which may lower coverage minimums.
- Blockers: App hooks (iPhone pairingInProgress, wake tracing, Mac deny on authentication timeout) follow in the app commit.
- Next: Integrator runs CI and adjusts any soak minimum it reports.

## 2026-12-19 · B2 · Claude workers AA and AC · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker AA (B2.4): BLESealedControl.sealedLength (plaintext + 17); BLEFlowEndpoint.freeControlQueueBytes, controlWireLength, canQueueControl and sendSealedControl(maximumLength:seal:) that checks, seals and queues atomically (new errors sealedControlTooLarge and sealedControlNotQueued mean a nonce was spent); cutPendingData() drops unwritten data including a part-written message and refunds its credit; discardInboundData() drops partial and unread inbound data; per-channel reassemblers; soft cancelPendingData() unchanged; all exposed on both adapters. ControlCentral.disconnect() is quiet and swallows late callbacks from cancelled links per gateway; loss paths forget the gateway before onLinkLost; ControlPeripheral gains markClientLossReported() and onClientGone fires at most once. 15 BLEFlowRoomTests. Parallel worker AC (T1.4, Q1.4): trace events pathAccepted, creditMode and bleFlow (two entries, capped values), BLEFlowSample and BLEFlowTraceGate; lifecycle names pairingRevoked and probe markers; strict parsers and reset-aware flow totals in TraceAnalysis; a BLE flow and paths section and --format flowcsv in topspot-trace (trial CSV and summarize unchanged); new TraceFlowTests and updated Trace, TraceAnalysis and TraceReport tests; evidence/B2.2-ble-procedure.md (hypotheses H1-H6) and evidence/S1-security-device-procedure.md (criteria for gaps 1, 2, 3, 4, 7, 8, 11; describes a debug-only replay probe, not implemented); both templates point to them.
- Evidence: Not compiled when written; CI result in the next record. Adapters Apple-only and uncompiled. Screening regexes checked in Python against the longest recorder values (93 characters, no match).
- Blockers: App wiring for room checks, data cut and new trace events follows; the callback-order assumption for CoreBluetooth is unverified; BLEFlowMetrics counts no fragments.
- Next: Integrator applies the app edits and runs CI.

## 2026-12-19 · S1 · Claude worker AD · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker AD added inherited SOCKS privacy options (S1.6): SOCKS5Server.Configuration.logsDestinations (default true) gates every log line in SOCKS5.swift that named a destination, port or DNS server (9 lines, plus the port-revealing UDP flowing line); Configuration.localDNSFallback (.inherited default, .deviceResolverOnly) stops the 1.1.1.1 fallback, answering a TCP query with SOCKS network unreachable and closing it, and a UDP query with a DNS REFUSED answer from the new DNSRedirect.refusal(for:); DNSRedirect.deviceServer(from:) added, server(from:) unchanged. The Topspot gateway sets logsDestinations = false and .deviceResolverOnly. docs/SOCKS-PRIVACY.md written. The integrator fixed the blocker AD found: neither Topspot app set the PassthroughID Info.plist key that PassthroughProtocol.identifier requires (it calls fatalError in an app without it); both apps now set it to $(TOPSPOT_ID) in Topspot.yml and the plists. The integrator also applied the UPSTREAM.md rows and the two PRIVACY-TOPSPOT.md sentences.
- Evidence: Nothing compiled (Network.framework, Apple-only). The REFUSED byte layout was checked with a Python port. yaml.safe_load and plistlib.load pass on the changed config.
- Blockers: No unit tests for refusal(for:) and deviceServer(from:) yet; Console check on a device pending.
- Next: Add DNSRedirect unit tests on an Apple toolchain; run the docs/SOCKS-PRIVACY.md device check.

## 2026-12-19 · Q1 · Claude worker AH · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker AH ran a simplification pass (P2.3, logged under Q1.5) on trace, recovery, transport and pairing code with identical behaviour: removed seven unused public initializers on TraceAnalysis and TraceReport result types (no callers outside TopspotCore) and an unused stored key in PairingInitiator; merged repeated helpers (one BLE flow delta type, one report constructor, shared TraceReport helpers, shared millisecond rounding, one pairing offer layout, one listener condition); derived DataMode.allowedTransports from preference. Added DataModeTransportsTests and replaced two copies of a test helper with one. docs/SIMPLIFY.md lists counts, removals and candidates left alone. The integrator added the P2 Efficiency milestone to README (P2.1 data path, P2.2 wakeups, P2.3 simplification), since none existed.
- Evidence: wc -l in-scope sources 5136 to 5006 (-130), tests 3178 to 3191. CI run 50451720772 on 81132a3 (round 7 core): Executed 487 tests, with 0 failures. This commit's CI result in the next record.
- Blockers: none beyond compile.
- Next: Integrator runs CI.

## 2026-12-19 · P2 · Claude worker AF · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker AF (P2.1 data-path speed), by reading: BLEReassembler.accept took the partial out of its dictionary slot before appending (it copied the whole partial per fragment: about 470 KB per 4 KiB message at 20-byte writes), sizes it to the declared length and keeps partials in a two-slot array; BLEOutbox and BLEFlowEndpoint queues use one shared moving-head FIFO (BLEQueue) instead of Array.removeFirst; SecureStreamSession.receive no longer keeps a second reference to the codec buffer while decoding (copy-on-write per read); SealedRecordCodec.decode opens records from slices behind a read index and copies only the unparsed tail once per call; CipherState.decrypt builds the SealedBox from slices; nonces use inline 12-byte Data; new internal seal-appending paths put ciphertext straight into the session output (public seal and encode kept as wrappers); BLE fragments allocated once at exact size; one control-envelope helper. Wire formats, bounds, nonce and failure checks unchanged. Added the topspot-bench executable (codec, stream session, fragmentation and flow endpoint cases; deterministic; verifies every byte) and docs/PERFORMANCE.md with an empty results table.
- Evidence: Not compiled or measured when written; allocation and complexity counts are from reading; swift-crypto 3.15.1 ChaChaPoly and swift-foundation Data APIs checked against upstream source. CI result in the next record.
- Blockers: Release benchmark runs before and after on a Mac and in swift:6.2-noble are needed to claim any gain.
- Next: Integrator runs CI; run swift run -c release --package-path Packages/TopspotCore topspot-bench 1 on the parent and this commit and fill docs/PERFORMANCE.md.

## 2026-12-19 · P2 · Claude worker AG · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker AG (P2.2 fewer wakeups and less radio use). Backoff.swift gains a shared Deadline helper and WakePlan; SessionMachine and GatewayMachine emit at most one wake per event for the earliest deadline a tick acts on (nextDeadline, scheduledWake), only when it changes, with idempotent ticks; per-deadline wake code removed (retryIfNeeded became scheduleDataRetry). Heartbeat.noteProbeAnswer lets a probe answer stand in for a heartbeat ping (loss bound unchanged). DemandMeter and GatewayDemand recommend 1 s readings, 4 s after 3 quiet samples; TransportCoordinator.recommendedSampleInterval(now:) keeps 1 s while a ping or path is in flight and samples when a demotion falls due (TransportPolicy.demotionDueAt); GatewayMachine.recommendedSampleInterval; SessionDriver.recommendedSampleInterval, and it now still schedules the trailing wake when a control send fails. New PowerTests (Auto script 6 to 2 wakeups, three silent reconnections 10 to 8, gateway 7 to 3; deadlines on time; burst after idle promotes within 3 s + 4 s; demotion at 62 with 19 readings instead of 62; 12 pings a minute instead of 24); SoakTests gains a per-step invariant that the requested wake equals the earliest deadline on both ends; expectations updated in ControlDeadlineTests, SessionMachineTests and RecoverySettingsTests. The integrator added D26 and the RECOVERY.md heartbeat note.
- Evidence: Not compiled or measured when written; per-minute figures in docs/POWER.md are computed from the logic. CI result in the next record.
- Blockers: The power gain needs the app edits in docs/POWER.md section 4 (single cancellable timer, recommended sample interval); soak minimum counts may shift because an overdue data retry now runs when it becomes possible.
- Next: Integrator runs CI and applies the app edits.

## 2026-12-19 · N1 · Claude worker AE and Claude · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker AE wired the round-7 package changes into both apps (N1.6): the Mac seals control through ControlCentral.sendSealedControl (room checked; a throw drops the session), closes BLE data and cuts unsent data when proposing BLE, discards inbound BLE data on an accepted BLE decision, cancels pending data on close, clears the backlog and guards stream closures on open, and posts controlLost itself after a protocol or established-session decrypt failure now that disconnect is quiet; the Mac denies a peripheral on an authentication timeout. The iPhone checks canQueueControl then sendSealedControl (a full queue or a throw ends the session; a failed seal skips the message), discards inbound data on a BLE proposal, cuts pending data on a BLE arm, cancels it on close, marks client loss reported in endClientSession and dropControl (which now does the old onClientGone cleanup), reports pairingInProgress on commit and end, and traces authentication timeouts. SecureConnection.acceptedPath added; both apps trace bleFlow through a 2 s gate, creditMode after negotiation, pathAccepted before dataLinkReady and pairingRevoked. The integrator then applied docs/POWER.md section 4: one cancellable wake timer in each app with a 1 ms margin, the Mac's one-shot sampler rescheduled at driver.recommendedSampleInterval, and the iPhone sampler recreated when gateway.recommendedSampleInterval changes.
- Evidence: Nothing compiled (Apple-only); every call checked against the public declarations by reading. CI on the package changes: results in the next record.
- Blockers: Apple SDK build; device checks of callback order, quiet disconnect and idle sampling; the iPhone's TrafficMeter rates may read coarser at 4 s samples while idle.
- Next: Build both apps on a Mac; measure idle wakeups and energy (P2.2).

## 2026-12-19 · P2 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Recorded CI for round 8 and added a Benchmark step to .github/workflows/topspot-core.yml that runs topspot-bench in release mode for 0.5 s per case after the tests, so throughput is logged on each push (shared runner hardware: compare only runs on the same runner type).
- Evidence: CI runs 50454504723 (e66e75d, data path), 50454533485 (efdbfbd, wake logic) and 50454587297 (d0800b5, apps): all success; d0800b5 executed 503 tests with 0 failures, and topspot-bench compiled and linked in debug. The workflow parses with yaml.safe_load.
- Blockers: No before numbers for the P2.1 changes; the first benchmark output will be after them.
- Next: Read the benchmark output from the next run into docs/PERFORMANCE.md; start round 9 of simplification.

## 2026-12-19 · P2 · Claude worker AI · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker AI simplified the state machines (P2.3) with unchanged effects: SessionMachine's three copies of the fallback after a rejected, unanswered or failed proposal or candidate became replaceFailed and fallBack, plus dataIdle and endNegotiation helpers and one case for authentication failure and revocation; GatewayMachine's four copies of close-and-disconnect became dropClient, with acceptsClientMessages and reportsDemand naming repeated guards; smaller same-value rewrites in TransportCoordinator, TransportPolicy, DemandMeter, Heartbeat, SessionDriver, KeepAwakePolicy and RouteJournal. Removed three unused public memberwise initializers and one unused accessor. No test file changed. The integrator recorded the first benchmark figures in docs/PERFORMANCE.md.
- Evidence: wc -l in scope 3683 to 3585 (-98). CI run 50454821600 on dfc89ae: 503 tests, 0 failures, and topspot-bench in release on the Linux runner: codec 64 B 11.58 MB/s, 1 KiB 155.31, 16 KiB 748.01, 65519 B 416.89; stream 1024/all 150.80, 65536/all 388.68, 65536/1448 242.73, 262144/16384 279.68; BLE fragment+reassemble w=20 25.25, w=185 244.86, w=512 596.49; BLE flow w=20 18.32, w=185 171.77, w=512 403.85. This commit not compiled when written; CI result in the next record.
- Blockers: No before figures exist for the P2.1 changes.
- Next: Integrator runs CI; investigate why one 65519-byte record is slower than one 16 KiB record.

## 2026-12-19 · P2 · Claude workers AJ and AL · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker AJ moved the duplicated CoreBluetooth-independent flow logic of ControlCentral and ControlPeripheral (pump and sealed-grant step, delivery, receive, send, sealed control, credit negotiation and receipt, flow reset) into an internal protocol BLELinkCore; both adapters keep their public API as forwarders and supply only isLinkOpen, canWrite and write. BLEFlowEndpoint's mirrored grant handling, fail-and-throw pairs and resets were merged; two small BLEFraming simplifications; unused adapter queue properties removed. One deliberate difference: the central's second pump check after sealing a grant also requires the peripheral to be connected. Parallel worker AL added internal PendingLinks and HandshakeListener so both listeners and the dialer share one pending-handshake rule, merged SecureConnection's start and adoptOpenConnection failure handling, added one TCP parameter builder, removed the unused unauthenticated USBDataListener.start(port:) and onConnection path, simplified PeerCandidates and PathClassifier, and stopped the dialer's browser once its attempt budget is spent. The integrator updated docs/LINKS.md and docs/SECURITY.md where they described the removed path.
- Evidence: wc -l BLE 2014 to 1952 (adapters 837 to 632, plus 168 in BLELinkCore); network 1143 to 1097. No test file changed. TopspotBluetooth and TopspotNetwork are Apple-only and uncompiled; BLEFlow, BLEFraming, PeerCandidates and PathClassifier run in CI; result in the next record.
- Blockers: Apple build of BLELinkCore (double-optional patterns, implicit self) and the generic PendingLinks.
- Next: Integrator runs CI; first Xcode build checks these files first.

## 2026-12-19 · P2 · Claude worker AK · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker AK simplified the apps (P2.3). Shared helpers in Topspot/Shared: RecordByteStream(link:) and forBluetoothSession (keeps the only-the-current-stream check), SealedBacklog (same 1 MiB bound, running byte count instead of summing the queue per append and sample), WakeTimer (one pending wake, 1 ms margin), RecoverySettings.forThisBuild, BLEFlowTraceGate.recommended and MuxSession.socksPort (the 7890 port was defined twice). DeviceConditions uses ObserverTokens; the capitalised transport name lives in GatewayActivity.title; local helpers in each controller. Security checks, trace events, strings and timers are meant to be unchanged; docs/SIMPLIFY.md lists each change with call sites. The integrator noted in docs/POWER.md that WakeTimer now holds the single wake.
- Evidence: wc -l under Topspot/ 3533 to 3523; ClientController 962 to 921, GatewayController 1071 to 1020, with +64 and +30 in shared helpers. Nothing compiled (no Apple SDK); every public package API the apps call was checked by grep.
- Blockers: First Xcode build; likely compile questions are generic closure inference in forBluetoothSession, implicit self in non-escaping closures and static stored properties in extensions of package types.
- Next: xcodegen generate and build both apps on a Mac, fixing the shared helpers first.

## 2026-12-19 · P2 · Claude workers AM and AT · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker AM traced the seal and open path through swift-crypto 3.15.1 (BoringSSL) and swift-foundation 6.2 Data: each ChaChaPoly call builds a new AEAD context and does about 15-20 heap operations, so the ~5.6 us per 64 B record is mostly inside the library; the slower per-byte rate at 65519 B is attributed (hypothesis) to glibc trimming the heap after freeing 64 KiB buffers; 1448-byte reads were slowed by the partial-record buffer regrowing about nine times. Changes: the codec reserves a partial record's declared length (capped); ciphertext and tag appended in one call; nonce built from three UInt32 words; length prefix written before sealing; control bodies viewed rather than copied and outgoing control sealed after the kind byte through NoiseTransport.sealedEnvelope. New benchmark rows: timer overhead, noise seal and noise seal+open at 64 B and 65519 B. Parallel worker AT ran a second compression pass on TraceReport, TraceAnalysis, Trace, RecoveryExperiment, RecoverySettings, Transport, topspot-trace main, PairingLedger and Pairing: table-driven Markdown and CSV building, one generic CSV field reader, data-driven option parsing, one pairing outcome derivation; identical output and checks.
- Evidence: wc -l in AT's scope 3949 to 3744 (-205; TraceReport 1232 to 1093). No test changed. Not compiled when written; CI and benchmark results in the next record. The allocator hypothesis can be checked by rerunning the benchmark with GLIBC_TUNABLES=glibc.malloc.trim_threshold=268435456:glibc.malloc.top_pad=1048576 (docs/PERFORMANCE.md).
- Blockers: Splitting large sends into 16 KiB records would avoid the large-buffer path but changes message boundaries (D11 resume record); left for the owner.
- Next: Integrator runs CI and records the benchmark.

## 2026-12-19 · P2 · Claude workers AR and AS · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker AR (P2.4 BLE radio power; its three TopspotBluetooth files landed in ceb1bd6 with the crypto commit): the Mac scan runs only from startScanning until stopScanning, connect or disconnect (fixes a scan left running after Disconnect or an ended pairing), a scan requested before power-on starts at power-on, and the write length is read after the MTU exchange; the iPhone advertises only while wanted and no client holds both subscriptions, restarts on client loss, and no longer re-arms advertising after restoration; new prefersLowLatency knob; GATT.swift's wrong comment about acknowledged writes corrected; docs/RADIO.md with device checks RT1-RT6. Parallel worker AS (P2.5 app power): assignIfChanged and LiveValue helpers; traffic figures observed only by their own rows on both apps; iPhone publishes only on change; cellular updates that change nothing return early; iPhone samples every 30 s with no authenticated client; one Live Activity update per sample and no duplicate on Start; lockout countdown redraws once a minute; DeviceConditions stops in the background; Mac keep-awake reacts to heat and power-source notifications; Mac 1 s sampler leeway 100 ms; docs/APP-POWER.md. The integrator applied RADIO.md app edit 1 (prefersLowLatency from refreshPublished), the privacy-policy advertising sentence, and D27 and D28.
- Evidence: Nothing compiled (Apple-only); computed effects: iPhone sampler with no client 15 to 2 wakeups a minute, lockout redraws 60 to 1 a minute, GatewayView re-renders per idle sample to 0. No device measurements.
- Blockers: Apple build; RT2 (does the iPhone always learn of a Mac's loss while macOS holds a system link) and RT5 (energy of .high latency) on devices; the Mac's scan per control attempt is still unbounded in SessionMachine.
- Next: Bound the scan per control connection attempt in TopspotCore; build and run RT1-RT6.

## 2026-12-19 · P2 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Recorded the benchmark after the crypto and trace pass next to the first run in docs/PERFORMANCE.md, with a variance note.
- Evidence: CI run 50457306023 on ceb1bd6: Executed 503 tests, with 0 failures. Benchmark MB/s (dfc89ae to ceb1bd6): codec 64 B 11.58 to 16.02, 1 KiB 155.31 to 204.59, 16 KiB 748.01 to 883.46, 65519 B 416.89 to 534.09; stream 65536/1448 242.73 to 365.27, 262144/16384 279.68 to 436.18; unchanged BLE rows rose 29-34%, so the runner was about 30% faster. Only the multi-read stream gains (+50%, +56%) exceed that drift. New: noise seal 64 B 36.95, seal+open 64 B 18.33.
- Blockers: Shared runners vary by about 30%; reliable before/after needs both commits benchmarked in the same job.
- Next: Benchmark the parent and the change in one CI job when comparing future optimisations.

## 2026-12-19 · D1 · Claude workers AU and AV · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker AU added `ControlDeadlines.connect` (default 30 s, clamped 1-120 s): a control connection attempt that finds no gateway in time emits `.disconnectControl` (which also stops the Mac's scan), spends one recovery attempt, keeps the grace window from the first loss and, once the budget is spent, leaves `offline(.controlLost)`; the deadline is part of `nextDeadline`, so one wake per event holds (D29). `userConnect` for the same peer now starts over a session that gave up, because the menu offers Connect for an offline status. Third compression pass: SessionMachine 851 to 829 lines, BLEFlow 828 to 813. New ConnectDeadlineTests and an opt-in soak fault for unanswered connections; exact effect expectations updated with comments in SessionMachineTests, ControlDeadlineTests, PowerTests, RecoverySettingsTests and SoakTests. Parallel worker AV moved repeated fixtures into one support file per test target (SplitMix64, patternBytes, drain, plaintext pairs, trace lines; repeatedKey, framed, stream pairs in a new TopspotSecurityTests/Support.swift) with every test name, input and assertion kept. The integrator added the SessionDriver trace of a missed connection deadline and D29.
- Evidence: Nothing compiled (no Swift toolchain here); CI runs on push. Test files 13,385 to 13,324 lines in AV's scope with 503 test methods before and after; AU's effect lists derived by hand with FixedRandom(0.5) backoff delays. Soak thresholds for the new fault are estimates, not measured.
- Blockers: None besides CI. Duplicates left in AU-owned tests (AdversarialTests fixedKey and frame, SoakTests SoakRandom, RecoverySettingsTests RecoveryFake*) for a later pass.
- Next: CI; if green, remove the remaining test duplicates; device check RT1 (no scan after a missed deadline).

## 2026-12-19 · P2 · Claude workers AW and AY · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker AW did a third app pass: early-return guards, a shared `loseControl()` on the Mac, `try?` guards on BLE data paths, one current-link check in the gateway's wiring, pairing-lock publish only on change, `NSLock.withLock` in LocalProxy and RecordByteStream, unused proxy counters and tracer API removed, `LiveValue.update(_:)` added; the Mac demand sample reads the BLE flow metrics once. Kept `central.stopScanning()` in connectGateway because ControlCentral.connect returns early without stopping the scan when it cannot retrieve the peripheral; no shared formatter because the two apps format bytes and rates differently. Parallel worker AY added tools/bench-ab.sh and tools/bench-compare.py (standard library): on claude/** pushes CI builds topspot-bench for HEAD and for the push's base (git archive, HEAD's benchmark source), runs three interleaved pairs with alternating order and prints per-case median change with faster/slower flags beyond 10%; other events keep the plain benchmark. Checkout uses fetch-depth 0, job timeout 25 min, A/B step 12 min. PERFORMANCE, POWER, APP-POWER and RADIO merged into docs/EFFICIENCY.md (442 to 287 lines with pointers); the integrator marked the scan-length finding closed by D29.
- Evidence: Topspot/ Swift 3670 to 3566 lines (per-file table in docs/SIMPLIFY.md). Workflow parsed with yaml.safe_load; bench scripts exercised with a fake swift and synthetic tables (normal, all-zero base, unknown base, failing base build, base without topspot-bench). Nothing compiled; the A/B step has never run.
- Blockers: First Xcode build (risk spots in docs/SIMPLIFY.md). Found, not changed (behaviour changes for a reviewed pass): the Mac shows Paired. even when storing the peer fails, where the iPhone aborts; the iPhone's rate text would crash on a non-finite rate.
- Next: Read the A/B table and its duration in this push's CI run and record it in docs/EFFICIENCY.md#measurements; fix the two found defects with tests where possible.

## 2026-12-19 · P2 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Read CI run 50459355170 on 59ba374 and fixed the Benchmark A/B step: git in the swift:6.2-noble container (root) refused the runner-owned checkout ("dubious ownership"), so the step now adds $GITHUB_WORKSPACE to git's safe.directory before tools/bench-ab.sh.
- Evidence: Run 50459355170: Test step success, Executed 511 tests, with 0 failures (503 + 8 new connection-deadline and soak tests); Benchmark A/B failed with exit 128 before building. Workflow parsed with yaml.safe_load after the change.
- Blockers: None.
- Next: Read the A/B table on the next run and record it in docs/EFFICIENCY.md#measurements.

## 2026-12-19 · P2 · Claude workers BA, BB and BD · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker BA compressed the TopspotCore sources outside SessionMachine, BLEFlow, SessionDriver, Trace and TraceReport (20 files, 4326 to 4186 lines) and removed per-message work: one shared sorted-keys JSON encoder and decoder (`TopspotJSON`) for ControlCodec, ResumeRecord and RouteJournal, no second array in `Deadline.earliest`, no body copy in ResumeRecord decoding; the gateway's control-link reset moved into the `controlUp` didSet. No public or testable API changed. Parallel worker BB did a second test pass: removed the round-1 leftovers (Adversarial fixedKey/frame, SoakRandom, RecoveryFake*), added shared wake helpers, a test-only `SessionHandling` protocol for bring-up sequences, `onlineMachine`, `TimerQueue` and `SteadyRandom`; one driver-log expectation now names the peer, which is stricter. Parallel worker BD did a second data-path pass: the record length prefix is one append (#16), the control envelope is one exact allocation (#17), and a test-only `CipherState.init(key:testingNonce:)` reaches the counter-exhaustion check (#18, internal; flagged for review as protective code). It added 12 known-answer tests whose expected bytes come from an independent Python Noise KK reference, now kept in tools/noise-ref, and benchmark rows for open-only, 16 KiB seal and control messages. The integrator recorded the first A/B run (a null comparison) in docs/EFFICIENCY.md.
- Evidence: Not compiled locally (no Swift toolchain). Run 50459617645 on 24be9b6: 511 tests passed; Benchmark A/B base 59ba374 against 24be9b6 (CI-only change) stayed within ±6.4% on every case, timer control +0.1%, no flags, step about 3 min. tools/noise-ref/check_vectors.py prints True for all six existing NoiseTests vectors here. Test lines 13,558 to 13,362 with 511 test methods kept, plus 12 new.
- Blockers: None besides CI.
- Next: CI (523 tests expected) and its A/B table; revert #16 if a codec or stream row is flagged slower.

## 2026-12-19 · P2 · Claude worker BC · claude/topspot-foundation-yctv24 · active
- Work: Fixed the two defects found in the last app pass: the Mac now aborts pairing and says "Pairing could not be saved on this Mac. Nothing was paired." when the Keychain refuses the key (no phone listed, no driver built); the iPhone's rate text shows zero instead of trapping on an infinite or huge rate. Network adapters: N1 peer Wi-Fi and USB reads wait for the rest of the current `[length:2][body]` frame instead of 1 byte; N2 records sealed while a write is with the stack go out together when it completes (64 KiB cap, a lone record is never held, close flushes first, handshake unaffected); N3 RecordByteStream hands records to the mux without its two copies. Wire bytes and order unchanged. BLELinkCore became the BLE adapters' base class and HandshakeListener the listeners' base class; adapters 1629 to 1553 lines. Documented in docs/EFFICIENCY.md "Network adapters" (committed with the previous record) and docs/SIMPLIFY.md.
- Evidence: Nothing compiled (Apple-only code, no SDK here). A Python simulation of the N1 frame tracker over 3,000 random streams never waited for more bytes than were available. Expected effects (about 724 to 64 read callbacks per MB worst case) are computed, not measured.
- Blockers: Xcode build; device checks of N1-N3 (callbacks and packets per MB on awdl0, small-request round trip p50/p99, memmove time under RecordByteStream). Remaining edge: the iPhone may already have saved the Mac when the Mac's save fails, so it lists a Mac that cannot connect until removed or paired again.
- Next: First Apple build; device checks listed in docs/EFFICIENCY.md.

## 2026-12-19 · P2 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Read CI on round 12 and recorded its A/B table in docs/EFFICIENCY.md#measurements.
- Evidence: Run 50460842294 on 242ac15: Executed 523 tests, with 0 failures (511 + 12 DataPathAllocationTests), first compile of round 12's package changes. Benchmark A/B base 24be9b6: no case beyond ±10%; codec 1024 B +7.0%, codec 64 B +5.3%, stream 1024/all +5.8%, stream 65536/all and 65536/1448 −4.6% with base spread 52% and 35%.
- Blockers: None.
- Next: Round 13.

## 2026-12-19 · P2 · Claude workers BE and BF · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker BE did a third pass on Trace, TraceReport and SessionDriver (1657 to 1635 lines): trace export and report screening use the shared TopspotJSON coders (settings identical), TraceRecorder became a ring buffer so a full recorder no longer shifts 4096 entries per event, record builds no per-event array, screening allocates nothing per line, `pool` and summary totals are single-pass (sums in the same order), `usage` is built once and UsageProblem folded into InputError with the same text; SessionDriver reads its counters in one tuple. No test expectation changed. Parallel worker BF added IdleTrafficTests (10 tests) pinning per simulated hour the control messages, demand reports, credit grants, wakes and readings of an idle session for the default and heartbeat variants; the defaults already send nothing while idle. ControlHeartbeat now treats any pong as covering the next interval and skips the wake for it, halving idle pings and Mac wakes in the W2.3 heartbeat variants (hb5 720 to 360 an hour) with the same (3+1) x interval loss bound; a live gateway must answer within two intervals instead of three. API rename inside ControlHeartbeat (notePong, answeredThisInterval); no app uses it. Two PowerTests and one RecoverySettingsTests expectation updated with comments. The integrator added D30 and the matching RECOVERY.md sentence.
- Evidence: Nothing compiled locally. BF checked the heartbeat logic against a Python copy over the unit traces and 3,000 random scripts; idle counts derived by hand. Expected 533 tests in CI.
- Blockers: CI. The shorter answer window needs watching in the RT radio trials.
- Next: CI and A/B; device trial of the heartbeat variants in W2.

## 2026-12-19 · Q1 · Claude workers BH and BG · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker BH condensed 14 docs (ARCHITECTURE, LINKS, USB, ROUTING, SECURITY, RECOVERY, SOCKS-PRIVACY, APPSTORE, ROADMAP, agents/MAP, and the W1, W2, B2.2 and S1 procedures): each fact stated once and linked, applied integrator code blocks replaced by summaries checked against source, stale status fixed (RECOVERY edits 1-5 and T1.4 trace events are wired, the D24 BLE setup deadline closes the LINKS and SECURITY gap 11 note, D29), ARCHITECTURE and MAP brought to D29 and the current layout. SECURITY gap and RECOVERY edit numbers that code cites, and headings the templates link to, are kept; HELP and PRIVACY-TOPSPOT unchanged. Two headings renamed with their only links updated. Parallel worker BG did a hand compile read of every Apple-only file (apps, TopspotNetwork, TopspotBluetooth), checked each call into the packages and PassthroughCore against its declaration, gave a verdict on each SIMPLIFY risk, and wrote docs/BUILD-RISKS.md with 16 uncertain spots ordered by likelihood (the top one, a main-actor read outside body in GatewayView, fails only with Xcode 15.x); no Swift edited because nothing was certain to fail. The integrator linked BUILD-RISKS from MAP and ARCHITECTURE.
- Evidence: Docs 215,634 to 193,551 bytes and 1,759 to 1,489 lines; a link and anchor checker over the docs plus README, DESIGN, EFFICIENCY, SIMPLIFY, UPSTREAM and templates found 0 bad links. Each stale claim was checked by grep against source (file:line in BH's report). Nothing compiled (no Apple SDK).
- Blockers: First Xcode build.
- Next: Build on a Mac with docs/APPSTORE.md, looking up each error in docs/BUILD-RISKS.md.

## 2026-12-19 · P2 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Read CI on round 13 and recorded its A/B table in docs/EFFICIENCY.md#measurements.
- Evidence: Run 50463224044 on c214ac0: Executed 533 tests, with 0 failures (523 + 10 IdleTrafficTests), first compile of round 13's package changes. A/B base 3eec113: no case beyond ±10%; stream 65536/1448 −6.3%, codec 1024 B +3.1%.
- Blockers: None.
- Next: Round 14 (dead-code sweep, stream receive path, condense SIMPLIFY and EFFICIENCY).

## 2026-12-19 · P2 · Claude workers BI, BJ and BK · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker BJ rewrote `SealedRecordCodec.decodeRecords` (#19-#21): a held partial record takes only the bytes it lacks from the next read and is opened from the buffer, later records in that read are opened in place, and the buffer's storage is reused instead of freed and reallocated per split record; checks, their order, errors, the bound and `bufferedBytes` unchanged, plaintext still only after its tag verifies. New StreamReceivePathTests (6) compare the codec read by read with a plain reference reader over read-size sweeps, tampering, truncation and resume, and buffer bounds. Parallel worker BI scripted a reference count of 2,526 declarations and removed only what nothing uses: the write-only `GatewayMachine.acceptedMode`, `ControlProbeConfiguration` (only built with defaults; now `ControlLatencyProbe.interval` and `.timeout`, 5 s each), and never-passed parameters of `TransportCoordinator.init` and `RecoveryExperiment.overnight`; kept `RouteJournal.setPolicy` as DESIGN's fail-closed setter (docs/DEADCODE.md). Parallel worker BK condensed docs/SIMPLIFY.md into one table of 13 passes plus defects, open items and short notes (1270 to 266 lines), replacing the build-risk lists with BUILD-RISKS.md and keeping five runtime or test risks it lacks; trimmed repetition in EFFICIENCY.md.
- Evidence: Nothing compiled locally. BJ checked the new decoder's index logic with a throwaway Python port against a reference reader on 3000 random streams (records, errors, bytes held, never over 65536 held). BI's four files went from 1,172 to 1,149 lines. SIMPLIFY 82,759 to 20,215 bytes; link check over both notes 44 links, 0 bad.
- Blockers: CI. If the A/B flags stream 65536/1448 or 262144/16384 slower, revert #19 and #20 together.
- Next: CI (539 tests expected) and A/B; check that USB reads stay under the codec's 262,148-byte bound per read.

## 2026-12-19 · B2 · Claude · claude/topspot-foundation-yctv24 · active
- Work: While applying worker BJ's note that both apps copy the BLE data session out of its stored property before `receive`, found that `sendBluetoothData` in ClientController and GatewayController stored the session back before calling `takeOutput()` on the local copy. `SecureStreamSession` is a struct, so the stored copy kept the output and the next send's `takeOutput()` would return the old records again; the peer would fail to open the repeated records (counter mismatch) and close BLE data. Present since BLE data was first wired (0b9f775). Fixed by taking the output before storing. Both send and receive now set `bleData = nil` while the session works, so it is the sole owner and a held partial record is not copied on each read (restored before the failure path on send, and on the iPhone's receive failure so `hasPath` still sees the link it reports closed).
- Evidence: Traced by reading SecureStreamSession (struct; `takeOutput` resets `output` with defer) and the app call sites at 59ba374, 3d82756, b2f1fcf and 0b9f775. Not compiled (Apple-only); no Linux test can reach these app paths.
- Blockers: Xcode build; a device trial that sends more than one BLE data message.
- Next: B2.2 BLE data trial on devices must carry many messages in a row with no data-link failure.

## 2026-12-19 · P2 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Read CI on round 14 and recorded its A/B table in docs/EFFICIENCY.md#measurements.
- Evidence: Run 50466743823 on a527234: Executed 539 tests, with 0 failures (533 + 6 StreamReceivePathTests). A/B base a85d299: stream send+receive 262144/16384 +11.1% flagged faster in every run (639.79 to 710.85 MB/s); 65536/1448 +0.3%; no case slower beyond 1%. 8311279 (apps only) does not trigger CI.
- Blockers: None.
- Next: Round 15.

## 2026-12-19 · S1 · Claude workers BO, BN and BM · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker BO tested how PairingLedger loads damaged records: missing keys, nulls, wrong types, out-of-range counts and truncation already fail safe (2-minute lockout) and are now pinned (PairingLedgerFailSafeTests, 11). Two cases loaded unlocked and are fixed in `decode`: stored times beyond ±1e12 s (rounding at 1e300 erased the lockout) now fail safe, and an over-long lockout is capped from the later of `lastSeen` and now, so an impossibly old `lastSeen` no longer ends a running lockout. One internal `counterIncrease` replaces DemandMeter's delta arithmetic and TraceAnalysis.counterDelta with identical results (CounterDeltaTests, 5). USB reads reaching SecureStreamSession are at most 64 KiB, well within the codec's 262,148-byte bound; no change needed. Parallel worker BN found that last round's #20 never kept the buffer (swift-foundation 6.2 `Data.removeAll(keepingCapacity:)` frees storage of an index-0 Data), so every split record still allocated and freed 69,632 bytes; #22 keeps scratch storage for the link's life with `held`/`heldSize` counters and copies in with copyMemory, #23 keeps the codec outside `Phase` so reads decode in place; checks, order, errors and bound unchanged. New benchmark row `codec encode+decode 65519/1448` and SmallReadTests (5). Parallel worker BM added `BluetoothDataChannel` (TopspotSecurity, final class) owning a BLE SecureStreamSession and its 1 MiB backlog behind send/receive/drain/close, mirroring both apps exactly, with 18 Linux tests (many messages in a row both ways would have caught the 8311279 repeat bug) and docs/BLE-DATA-CHANNEL.md, the adoption plan (about −91 app lines).
- Evidence: Nothing compiled locally. BO checked both unsafe ledger cases' double arithmetic in Python. BN's finding comes from reading swift-foundation release/6.2 Data.swift. Expected 539 + 11 + 5 + 5 + 18 = 578 tests in CI.
- Blockers: CI. If a multi-read A/B row is flagged slower revert #22; if 1024/all or 65536/all is, revert #23.
- Next: CI and A/B (BN expects 65536/1448 +15 to +35% if the allocator is the cause); adopt BluetoothDataChannel in both apps and delete SealedBacklog.

## 2026-12-19 · Q1 · Claude worker BL · claude/topspot-foundation-yctv24 · active
- Work: Correctness audit of ClientController, GatewayController, the shared helpers, the BLE adapters and PeerWiFiLink for copied-struct, reentrancy, late-callback, ordering and power-leak bugs. Fixed 8: SealedBacklog.drain could call removeFirst on a backlog a synchronous flow failure had emptied (crash; now an epoch stops the drain); the Mac's BLE receive failure left the stream, backlog and queued fragments alive (now failBluetoothData); the Mac's BLE open queued the handshake before storing the session, so a close during queuing was undone (now stored first); the Mac's BLE stream close was not reported, leaving the machine online over BLE with no mux; the Mac's peer Wi-Fi listener failure failed a healthy bound link and leaked it (now only when no link is bound); missing identity checks on the Mac's resume reply and the iPhone's positions send for a replaced link; the iPhone could report ready for a BLE path queuing had just closed; an unused pairing window left BLE advertising on with the gateway stopped (now stopped at the window's end). Nine uncertain findings (R1-R9) listed in docs/BUILD-RISKS.md "Runtime findings".
- Evidence: Reading only; each fix follows a traced call path (BLELinkCore.pump and stageSealedGrant, SecureConnection.close, Mux.resume, SessionMachine.dataFailed, GatewayMachine.dataLinkBound). Nothing compiled; no Linux test reaches these files.
- Blockers: Xcode build and device trials.
- Next: Adopt BluetoothDataChannel in both apps (replaces SealedBacklog and the BLE glue BL touched); device trials R1, R3, R5, R6.

## 2026-12-19 · P2 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Read CI on round 15 and recorded its A/B table in docs/EFFICIENCY.md#measurements.
- Evidence: Run 50468557536 on 1ff674a: Executed 578 tests, with 0 failures (539 + 39 new), first compile of round 15's package changes. A/B base a8bd120, flagged faster in every run: stream 65536/1448 +56.3%, codec 65519/1448 +55.7%, stream 262144/16384 +23.8%; all other rows within ±4%.
- Blockers: None.
- Next: Round 16: adopt BluetoothDataChannel in both apps.

## 2026-12-19 · D1 · Claude workers BR and BQ · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker BR fixed BUILD-RISKS R7 and R4 in TopspotCore. R7: SessionDriver now runs each event to completion; events, control bytes, readings and samples handed to it from inside an effect, trace or status callback are queued and handled first in first out after the current pass, so no older effect runs after a newer event and the last wake is always the machine's (a refused control send is still loss at once). R4: `TransportCoordinator.isWaitingForUser` (started, offline, control neither up nor connecting, no data path, no machine deadline) makes `recommendedSampleInterval` return `DemandMeterConfiguration.unattendedInterval` (30 s, D28), cutting a gave-up Mac's sampler from 900 to 120 wakes an hour with no app change. DriverReentrancyTests (6) and GaveUpSamplingTests (4); no existing expectation changed. Parallel worker BQ found the one-read path did a subset of the split path's work, and traced the gap to glibc heap trimming and page faults depending on which large blocks stay alive (a C replay under glibc 2.39, a model, not a measurement). #25 opens every record from the kept scratch storage, copying a whole record in once after its length check; #26 internal `CipherState.decrypt(associated:sealedAfterNonceIn:count:)` and `NoiseTransport.open(sealedAfterNonceIn:count:)` write the nonce in front of the record and open with `SealedBox(combined:)`, one exact-size allocation; #27 benchmark row `codec encode+decode 65519/kept`. OneReadPathTests (9). Checks, order, errors, counter and plaintext-after-tag unchanged.
- Evidence: Nothing compiled locally. Round 15 log decomposition per 65,519-byte record: one-read codec 161.5 µs, split 138.9 µs, noise seal+open 129.4 µs. Expected 578 + 6 + 4 + 9 = 597 tests.
- Blockers: CI. Revert #25 on a one-read slower flag, #25 and #26 on a split-row one.
- Next: CI and A/B (BQ expects 65519 B and 65536/all +15 to +30% if the heap layout is the cause); the iPhone's GatewayController.apply has the same reentrancy pattern as R7.

## 2026-12-19 · B2 · Claude worker BP · claude/topspot-foundation-yctv24 · active
- Work: Adopted BluetoothDataChannel in ClientController and GatewayController per docs/BLE-DATA-CHANNEL.md, keeping the intent of every 1ff674a fix (stored-first open: the channel writes message 1 only on the drain after it and its stream are stored; receive failure fails the path; stream close reported; identity checks; no ready for a closed path). `bleData` is the channel; send, receive, drain and close go through it; demand samples use `backlogBytes`; the iPhone's ready deadline checks `channel.isEstablished`. Deleted queueBluetooth, drainBluetooth and SealedBacklog. Behaviour differences are the four the plan lists (delivery stops when the path is closed or replaced mid-read, a nested drain does nothing, a failed or closed channel writes nothing, a failed open leaves the old channel closed). Updated BLE-DATA-CHANNEL (adopted), ARCHITECTURE, SIMPLIFY and BUILD-RISKS (rows re-lined, row 17 for the new glue; BR's R4 and R7 resolved rows ride in this commit).
- Evidence: Nothing compiled (Apple-only). No Swift code still uses SealedBacklog, queueBluetooth, drainBluetooth or bluetoothBacklog. ClientController 919 to 899, GatewayController 1067 to 1042, SessionSupport 99 to 65 lines.
- Blockers: Xcode build (BUILD-RISKS row 17) and a BLE-only device trial.
- Next: First Xcode build; BLE-only trial with handshake, bulk transfer under backpressure and a mode switch away from and back to BLE.

## 2026-12-19 · P2 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Read CI on round 16 and recorded its A/B table in docs/EFFICIENCY.md#measurements.
- Evidence: Run 50471583115 on 61245dd: Executed 597 tests, with 0 failures (578 + 19 new), first compile of round 16's package changes. A/B base df9a254, 9 cases flagged faster in every run: codec 65519 B +77.6%, codec 65519/1448 +140.7%, codec 65519/kept +103.9%, stream 65536/all +77.3%, stream 65536/1448 +123.8%, stream 262144/16384 +16.5%, codec 1024 B +20.9%, codec 64 B +18.2%, stream 1024/all +18.2%; no case slower.
- Blockers: None.
- Next: Round 17.

## 2026-12-19 · D1 · Claude workers BT and BS · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker BT added `GatewayDriver` (TopspotCore, final class), which runs the iPhone's GatewayMachine to completion as SessionDriver does for the Mac (the iPhone half of BUILD-RISKS R7): `post(_:tracing:then:)`, `onEffects`/`onTrace`/`onStatus`, wakes through `WakeScheduler` posting `.tick`, the app's demand-sampling glue and sample interval, and `traceStatus` moved from the app. GatewayDriverTests (16): equivalence with the bare machine over 3 scripts and 4 seeded runs of 400 events, callbacks that post, and a wake-order proof (the app's old nested loop requests [35, 20] so a keep-latest timer never wakes the 30 s grace end; the driver requests [20, 35]). docs/GATEWAY-DRIVER.md holds exact before/after code for GatewayController and the behaviour differences. Parallel worker BS traced one seal through swift-crypto 3.15.1, its vendored BoringSSL and swift-foundation 6.2: about 8 allocations and two whole copies per seal happen inside swift-crypto, and the API that could seal into a caller's buffer is not exported, so no seal-side analogue of #26 exists. Corrected P2.2: the per-call AEADContext copies the key and does no key schedule. #28 appends the sealed tail without a slice Data (identical bytes); #29 adds bench rows `codec encode 64 B` and `65519 B`. In-place open for control was rejected (the apps copy the control struct per message, so a kept scratch would be copied each time). SealPathTests (12) reuse DataPathAllocationTests' known answers verbatim.
- Evidence: Nothing compiled locally. BS checked the fixed-key answers and nonce layout independently with Python `cryptography`. Expected 597 + 16 + 12 = 625 tests.
- Blockers: CI. Revert #28 if a seal row is flagged slower.
- Next: CI and A/B (no row expected to move); adopt GatewayDriver in GatewayController.

## 2026-12-19 · Q1 · Claude worker BU · claude/topspot-foundation-yctv24 · active
- Work: Re-read BUILD-RISKS runtime findings R1-R3, R5, R6, R8 and R9 against the code and fixed six certain bugs on the Mac. R1: pairing ends after the iPhone's 120 s pairing window when no code shows ("No iPhone was ready to pair. On your iPhone, tap Pair a Mac, then try again."), the code confirmation's own 120 s deadline now runs, and Connect, Pair another and a new Cancel pairing menu button end pairing (abort sent first if an exchange started); the pairing scan lasts at most about 2 minutes. R2: an abort before any offer is a refused commit; that iPhone is skipped for 10 s while scanning continues. R3: new quiet `ControlCentral.disconnect(flushingControlWithin:)` keeps the link until the control queue drains plus 0.25 s, never over 1 s, after a queued goodbye and when pairing ends (also covers a pairing confirmation cut off when the iPhone confirmed first). R5: the Mac retires its mux on the iPhone's goodbye, on pairing and when Connect changes iPhone; a suspended mux waits at most 10 s for positions on a new link, then starts afresh. R8: early USB open failures are dropped once the path closed or reopened. R9: Connect to another iPhone clears knownGateway. R6 unchanged (needs a device); the listener-reuse variant keeps advertising.
- Evidence: Code reading only; nothing compiled (Apple SDK). No tests: the changed code is CoreBluetooth and app-only.
- Blockers: Xcode build; device trials (whether CoreBluetooth sends a write just handed before cancelPeripheralConnection; the 10 s positions wait on BLE; R6 energy). Quit still terminates right after Disconnect, so its goodbye can be lost.
- Next: Device trials listed in BUILD-RISKS; adopt GatewayDriver in the iPhone app.

## 2026-12-19 · P2 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Read CI on round 17 and reverted #28 (the seal path's `withUnsafeBytes` plus `append(contentsOf:)` copy) to the previous `output.append(box.combined.dropFirst(12))`, and recorded why in docs/EFFICIENCY.md.
- Evidence: Run 50473573513 on cb46f1f: Executed 625 tests, with 0 failures (597 + 16 GatewayDriverTests + 12 SealPathTests). A/B base d216bb8: large-record rows fell in the median with head-only spreads of 47-56% (stream 65536/all −34.3%, stream 65536/1448 −30.6%, codec 65519 B −33.4%, codec 65519/1448 −33.2%, codec 65519/kept −25.6%, codec encode 65519 B −10.2%); none flagged because runs overlapped; 16 KiB and smaller rows unchanged. #28 was forecast at 10-30 ns per seal, so the risk outweighed it. Likely cause: the generic sequence path of `Data.append(contentsOf:)` for an UnsafeRawBufferPointer.
- Blockers: None.
- Next: Confirm on the next A/B that the large-record rows return; then adopt GatewayDriver in the iPhone app.

## 2026-12-19 · P2 · Claude workers BW and BX · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker BW read swift-foundation release/6.2 Data and classified every copy form as block or element by element (table in docs/EFFICIENCY.md "Data copy forms"). `append(contentsOf: UnsafeRawBufferPointer)` takes the ContiguousBytes branch and is a block copy, so the first guess for the #28 slowdown is not supported; #28 stays reverted and the integrator corrected the revert note. Fixes: #30 codec length prefix through a pointer append; #31 BLE fragment header in one pointer append instead of 2-4 single-byte generic replaces; #32 and #33 the kind byte of the BLE application envelope and the sealed control envelope; #34 credit grant built inline. #35 benchmark case `data append` with seven forms at 64 and 65519 B. Parallel worker BX merged the three character-identical stream reference readers and their run, feed, stream, link, random, hex, digest and key helpers into the security Support.swift (security tests 5280 to 5005 lines, 179 test methods kept; expected bytes unchanged).
- Evidence: Nothing compiled locally. Run 50474287411 on f016b9f (the revert): 625 tests passed; large-record rows steady on the head (spreads 1-3%) and erratic on the base this time (31-37%), medians within −5%. BW's source read via raw.githubusercontent.com at 7242fa9.
- Blockers: CI. Revert #31 on a BLE slower flag, #30 on a codec or stream one.
- Next: CI and A/B, including the data append rows (rawseq/65519 against slice/65519 settles the #28 question); fix RecordByteStream's per-read copy of the remainder and BluetoothDataChannel's O(n) removeFirst.

## 2026-12-19 · D1 · Claude worker BV · claude/topspot-foundation-yctv24 · active
- Work: Adopted GatewayDriver in GatewayController per docs/GATEWAY-DRIVER.md: `gateway` reads `driver.machine`, all 11 call sites post through the driver (tracing:/then: where planned), `.wake` in apply is now scheduled by the driver, sampling and trace status come from the driver, and a file-scope GatewayWakeScheduler wraps WakeTimer. Authenticated control after `.clientAuthenticated` runs in a new receivedControl, which checks quarantine first. Every recent fix's intent kept (BluetoothDataChannel, identity checks, pairing-window advertising stop, USB listener guard). Behaviour differences are the plan's: posts from inside a pass are queued, the wake is scheduled after apply, linkFailed's trace now follows close(kind), sampling checks the machine's running flag.
- Evidence: No `gateway.handle` remains under Topspot/. GatewayController 1042 to 1037 lines. Nothing compiled (Apple SDK).
- Blockers: Xcode build (BUILD-RISKS spot 18) and the device check: end control during a BLE proposal and confirm grace ends at 30 s.
- Next: First Xcode build; device check.

## 2026-12-19 · P2 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Read CI on round 18 and recorded its A/B table in docs/EFFICIENCY.md#measurements.
- Evidence: Run 50475238697 on c6c8b07: Executed 625 tests, with 0 failures (first compile of BX's test merge and BW's fixes). A/B base f016b9f, flagged faster in every run: ble fragment+reassemble +37.2/+43.2/+42.9%, ble flow send+receive +26.2/+29.6/+30.9%. data append at 65519 B: slice 37,537, rawseq 37,955, ptr 38,559 MB/s, so #28's form was not the cause. Large-record rows swung on one side again (spreads 29-50%) with no change on their path.
- Blockers: None.
- Next: Round 19: RecordByteStream remainder copy, BluetoothDataChannel O(n) removeFirst, steadier large-record benchmark.

## 2026-12-19 · D1 · Claude workers CA, BY and BZ · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker CA added DriverPairSoakTests: a seeded world running the Mac's SessionDriver against the iPhone's GatewayDriver, wired like both apps (ControlCodec messages, latest-only wake timers, posts from inside effects), checking after every action wakes, the D19 grace bound, stale effects and app-to-machine path consistency, cross-end peer Wi-Fi and USB agreement, agreed paths only, the transport set (BLE, peer Wi-Fi, USB; no Personal Hotspot) and convergence after faults stop. Fixed two defects found while building it: SessionDriver dropped the closes later in a pass after a refused control send (Disconnect with a refused goodbye, or a mode change with refused settings, left a path open with no owner); GatewayMachine closed the working link when dropping an arm on the transport it already served. Three direct tests fail without the fixes. Open design question recorded as BUILD-RISKS R10: a BLE data close is not signalled to the other end. Parallel worker BY: RecordByteStream keeps the unread rest as a slice (one bounded copy frees read bytes) instead of copying it per partial read; BluetoothDataChannel drains through a head index instead of `[Data].removeFirst()`; BLECreditGrant.decode reads in place; ControlCodec.encode reserves its size; BluetoothDataChannelQueueTests (5) and CopyFixTests (6). Parallel worker BZ runs both benchmark sides under fixed glibc allocator settings (trim_threshold 256 MiB, top_pad 1 MiB, mmap_threshold 4 MiB; benchmark processes only) to remove the heap trim and page-fault cycle behind the large-record swings, and bench-compare.py now reports overlap counts and noisy sides.
- Evidence: Nothing compiled locally. BZ's ctypes probe under glibc 2.39: 18 pages faulted per round with defaults, 0 with the settings. Expected 625 + 11 + CA's tests in CI. MB/s from this run on are not comparable with earlier rounds in absolute terms.
- Blockers: CI. Owner decision on R10 (gateway timeout or a new control message).
- Next: CI and A/B; read the DriverPairSoak lines for BLE divergence counts.

## 2026-12-19 · P2 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Fixed the compile error that stopped CI on 7b608a5: in BluetoothDataChannelQueueTests, a `try` inside `XCTAssertNoThrow` within a non-throwing `onWrite` closure made Swift infer the closure as throwing; replaced with an explicit do/catch that fails the test on a throw.
- Evidence: Run 50478952089: BluetoothDataChannelQueueTests.swift:233 "invalid conversion from throwing function of type '(Data) throws -> Void' to non-throwing function type '(Data) -> Void'"; no other compile error reported.
- Blockers: None.
- Next: CI rerun.

## 2026-12-19 · P2 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Read CI on the round 19 fix and recorded the A/B steadiness result and the soak's BLE divergence counts.
- Evidence: Run 50479133536 on d4149e7: Executed 642 tests, with 0 failures (625 + 6 DriverPairSoakTests + 5 BluetoothDataChannelQueueTests + 6 CopyFixTests). DriverPairSoak lines: default run 11,617 messages, 436 binds, 129 refused sends, 462 re-entrant posts, BLE divergences 61 (longest 36.3 s); convergence run BLE divergences 27 (longest 2.0 s). A/B base 7b608a5 (test-only difference) under GLIBC_TUNABLES: every row within ±3.6%, 40 of 44 within ±1%, spreads at most 9%, nothing flagged or noisy.
- Blockers: Owner decision on BUILD-RISKS R10 (BLE data close signal).
- Next: Final handoff or round 20 if credit remains.

## 2026-12-19 · S1 · Claude worker CB · claude/topspot-foundation-yctv24 · active
- Work: Modelled the reconnect gap noted by worker CA. A `controlConnected` while control was up (the central ControlPeripheral already holds subscribing again before its loss is reported) cleared authentication but kept the client, active and armed paths and any pairing hold, and started no grace window: data could run without authenticated control for the 10 s authentication deadline plus the 30 s grace, or without bound under a pairing hold. GatewayMachine now handles that event as the old link's loss first, like controlLost (D31). Another paired Mac could never take the data path (clientAuthenticated for another peer already ends the session). ReconnectGraceTests (7 scenarios and 1 seeded D19 and ownership test); SECURITY.md gap 12. The integrator added D31.
- Evidence: Nothing compiled locally. A Python copy of GatewayMachine (not committed): fixed, all expectations hold and 0 breaches in 12,145 grace checks; unfixed, 6 of 7 scenario tests fail and the scripts find 2,550 breaches, longest 75 s. No existing test sends a duplicate controlConnected.
- Blockers: CI; device check whether iOS reports a re-subscription before the unsubscribe.
- Next: App side: on a repeated subscription GatewayController could close BLE data and end pairing as onClientGone does.

## 2026-12-19 · P2 · Claude worker CC · claude/topspot-foundation-yctv24 · active
- Work: Condensed docs/BLE-DATA-CHANNEL.md (568 to 70 lines) and docs/GATEWAY-DRIVER.md (427 to 90) into adoption records with every behaviour difference, kept security check and open device check, pointing to the commits for the code. Condensed BUILD-RISKS (27.7 to 22.1 KB): resolved runtime rows cut to the fix and commit with device trials kept, all 18 spots kept with corrected line numbers, spot 19 added. GatewayController 1037 to 1021 lines (queueControl, sendRecord and wire folded in, a dead `bleData = nil` removed, the 30 s taken from DemandMeterConfiguration.unattendedInterval). ClientController: unused `import Network` removed, `trace` private, stale comments fixed, and the unattended 30 s reading gets a 3 s timer leeway as on the iPhone. MAP and ARCHITECTURE link GatewayDriver.
- Evidence: Nothing compiled (Apple SDK). Link and anchor check over the edited docs: none broken. No Swift under Topspot/ names SealedBacklog, queueBluetooth, drainBluetooth, takeOutput or gateway.handle.
- Blockers: Xcode build (spots 17-19).
- Next: First Xcode build.

## 2026-12-19 · S1 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Read CI on round 20 and recorded the A/B result.
- Evidence: Run 50480652841 on fc1abc3: Executed 650 tests, with 0 failures (642 + 8 ReconnectGraceTests), first compile of the D31 fix. A/B base 13d7ca2: no row confirmed; six noise rows +16.4 to +16.6% in the median only, 1-3 of 3 runs overlapping, base spreads 15-17%; no data-path code changed, so runner variance.
- Blockers: None.
- Next: Round 21 or the final handoff.

## 2026-12-19 · S1 · Claude workers CE, CD and CF · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker CE reviewed the rewritten receive path line by line (SealedRecordCodec scratch and in-place open, CipherState/NoiseTransport sealedAfterNonceIn, SecureStreamSession's codec, BluetoothDataChannel's head-indexed backlog) for bounds, split prefixes, record lengths 0-65535, stale scratch, nonce and counter order, failure latching, copy-on-write independence, overflow and the buffer bound; all checked safe except one defect: BluetoothDataChannel.receive could report `becameEstablished` twice when a receive from inside `write` had already made the session ready; it is now decided before the output is written. FastPathReviewTests (12): a seeded differential fuzzer against ReferenceReader with eight mutation kinds and junk-wrapped slices, plus targeted edge tests; SECURITY.md "Fast receive path review" note. Parallel worker CD closed the app side of gap 12: on a repeated subscription GatewayController now runs the client-loss cleanup (moved into `controlLinkGone()`: pairing ends, BLE data closes and is reported, control session reset, controlLost) before the new control session; peer Wi-Fi and USB keep the machine's grace. Parallel worker CF compressed GatewayDriver, SessionDriver, TransportCoordinator, GatewayMachine and CounterIncrease (1130 to 1071 lines): one loseControl for the control-loss paths that also ends a pairing hold, expireArm reusing disarm; no shared run queue (a helper class would cost more lines than it saves).
- Evidence: Nothing compiled locally. CE's Python model of the fuzzer predicts about 10,700 reads covering invalidMessage, decryptFailed and messageTooLarge with no assertion violated. No test file changed by CF; every test-used symbol unchanged.
- Blockers: CI. ControlPeripheral keeps its BLE flow state across a repeated subscription (package fix pending, fails closed meanwhile). Whether either app's radio pump can deliver a read synchronously inside a write is unchecked.
- Next: CI; reset ControlPeripheral's flow on re-subscription; update SECURITY gap 5 (counter exhaustion now tested).

## 2026-12-19 · S1 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Read CI on round 21.
- Evidence: Run 50482431940 on 2e7fc97: Executed 663 tests, with 0 failures (650 + 13 FastPathReviewTests), first compile of round 21. testDifferentialFuzzAgainstTheReference passed in 0.352 s. A/B base 726164c: 0 cases changed, 0 in the median only, 0 noisy.
- Blockers: None.
- Next: Round 22: ControlPeripheral flow reset on re-subscription, SECURITY gap 5 status, synchronous read inside write in the BLE adapters.

## 2026-12-19 · S1 · Claude workers CG and CH · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker CG: ControlPeripheral now treats the held central subscribing again to a characteristic it already has as a new link: it reports onClientGone and resets the flow (reassembly, credits, credit mode) at that first subscription, then takes the new subscription fresh; `dropClient()` now clears the subscription set before reporting, so nothing queued during onClientGone is written to the new link. The app's gap-12 branch stays as a backstop. Traced every path into BLELinkCore, ControlCentral and ControlPeripheral: no inbound data read can be delivered from inside BluetoothDataChannel's write (data reads come only from CoreBluetooth delegate callbacks dispatched on the manager's queue); recorded as settled and written into BLELinkCore's contract. SECURITY gap 5 updated (counter limit tested via test-only counters; no rekeying) and gap 12 updated; BUILD-RISKS line references refreshed. Parallel worker CH merged the core test target's gateway and driver bring-up helpers and shared constants into Support.swift (13,917 to 13,859 lines, 466 test methods unchanged per file).
- Evidence: Nothing compiled locally (CG's code is Apple-only). CH grepped every new name and per-file test counts.
- Blockers: CI; Apple build; device check whether iOS sends a repeated subscription without an unsubscribe first.
- Next: CI.

## 2026-12-19 · S1 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Read CI on round 22 and refreshed the board's Next and Then lines as the standing handoff: the first Apple build command, BUILD-RISKS (19 spots), the device checks owed from rounds 11-22, and the open owner decision R10.
- Evidence: Run 50483728271 on 7fca59c: Executed 663 tests, with 0 failures (first compile of CH's test merge); A/B base 921b2e7: 0 cases changed, 0 in the median only, 0 noisy.
- Blockers: Apple toolchain and devices for everything left on the board; owner decision on R10.
- Next: `xcodegen generate --spec Topspot.yml`, then build both apps with `CODE_SIGNING_ALLOWED=NO` on a Mac. Risk: the Apple-only code (apps, TopspotBluetooth, TopspotNetwork) has never been compiled; 19 uncertain spots are listed. Rollback: revert any round's commits.

## 2026-12-19 · S1 · Claude workers CJ and CI · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker CJ read every decoder of peer or stored bytes (ControlCodec, BLEReassembler, BLECreditGrant, ResumeRecord, RouteJournal, TraceReport screener and CSV reader, pairing messages and steps, Noise reads, SecureControl, SealedRecordCodec, SecureStreamSession handshake and confirmation, PairingLedger) for traps and unbounded memory, and added seeded tests for the gaps (slices with non-zero start, every truncation, boundary lengths, every kind and version byte, small-order keys, hostile JSON). One trap fixed: RouteJournal.record overflowed after a stored journal ending at sequence UInt64.max; it now throws sequenceNotIncreasing after the existing tooManyEntries check. DecoderFuzzTests (13), SecurityDecoderFuzzTests (10), SECURITY.md "Decoder fuzzing" note (RouteJournal.decode and TraceReport have no size limit of their own; the screener's host-name pattern is quadratic on long dotted lines, offline tool only). Parallel worker CI made the Test step run `swift test --enable-code-coverage` (one run) and added a non-blocking Coverage step with tools/coverage-summary.py printing per-target and per-file line and function coverage, lowest first, to the log and job summary; docs/COVERAGE.md.
- Evidence: Nothing compiled locally. CI's script was run end to end with real LLVM 18 llvm-cov and llvm-profdata on an instrumented C stand-in laid out like the package. Expected 686 tests.
- Blockers: CI (the swift image must ship llvm-profdata and llvm-cov for the coverage flag).
- Next: CI; aim new tests at the lowest-covered files.

## 2026-12-19 · P2 · Claude workers CK, CM and CL · claude/topspot-foundation-yctv24 · active
- Work: Round 23 CI recorded first (run 50486495946 on 405a3ff: Executed 686 tests, with 0 failures; Coverage step 8 s: TopspotCore 98.1% of lines (4698/4788), TopspotSecurity 98.7% (1107/1122), all measured 98.2% lines and 96.3% functions; lowest PairingFlow 91.3%, Backoff 94.7%, RouteJournal and SessionDriver 96.1%; A/B base e88df5b unchanged; job about 6 min). Parallel worker CK did a BLE path pass (#36-#42): the fragmenter frames each message into one exact buffer and hands out fragments as slices, BLEOutbox.enqueue checks size by formula before framing and pushes straight into its queue, BLEQueue.pop moves its element out, the reassembler writes payloads in place into one exact buffer, flow receive skips a duplicate expiry pass, nextFragment no longer re-peeks and compares; new bench rows ble fragment, ble reassemble and ble flow peek+commit; BLEFastPathTests (6) against reference implementations. Only the first fragment of a message now starts at index 0; every reader uses startIndex. Parallel worker CM compressed TopspotSecurity (excluding KeychainDeviceStore) 1954 to 1851 lines: shared KK message helpers (writeMessage, readEphemeral, mixDH), raw-valued kind enums, tuple failure resets; every check, constant, error order and wire byte unchanged; redundant-but-kept checks listed in SIMPLIFY. Parallel worker CL condensed docs/EFFICIENCY.md (126.8 to 94.2 KB): one results table for every A/B round, one row per change #1-#35, the #28 revert kept whole; tightened SECURITY.md with no status changed.
- Evidence: Nothing compiled locally for round 24. Expected 692 tests.
- Blockers: CI and A/B. CK's revert rules: ble fragment slower, revert #36-#37; ble reassemble, #39; flow rows only, #40-#41.
- Next: CI and A/B; add new tests at PairingFlow's uncovered lines.

## 2026-12-19 · P2 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Read CI on round 24 and added its row (and round 23's) to the results table in docs/EFFICIENCY.md#results-linux-ci.
- Evidence: Run 50487871839 on 2e4fa6b: Executed 692 tests, with 0 failures (first compile of CK's and CM's changes). A/B base 405a3ff, 13 rows confirmed faster in every run: ble fragment+reassemble +179.1/+138.6/+98.2%, ble flow send+receive +163.9/+138.5/+107.5%, ble fragment +956.8/+511.8/+299.5%, ble reassemble +35.1/+29.8/+19.2%, ble flow peek+commit +89.9%; no row slower.
- Blockers: None.
- Next: Round 25.

## 2026-12-19 · S1 · Claude workers CP, CO and CQ · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker CP read the lowest-covered files against the tests and added PairingFlowCoverageTests (13) and CoverageGapTests (21) for the uncovered branches of PairingFlow, Backoff, SessionDriver and the public API of RouteJournal and TraceReport. Three fail-open defects fixed: `PairingWindow.open` with a non-finite clock or window length left pairing open at every later time (now refused unless now + windowLength is finite); a PairingConfirmation whose deadline was not finite, or a NaN clock reading, never timed out (a non-finite deadline now counts as passed and every check uses `!(now < deadline)`); a NaN random draw in RetryBackoff made a NaN delay that stalled recovery (now counts as 0). Parallel worker CO did the BLE receive pass (#43-#47): BLEReassembler reads each fragment through one pointer, keeps the two partials as stored optionals written in place, and expires without building arrays; flow receive reads the fragment once; new bench rows ble flow receive; BLEReceivePathTests (6) against an independent reference. Parallel worker CQ compressed TraceReport, TraceAnalysis, RouteJournal and topspot-trace (2207 to 2069 lines) with a shared sideTable and tableHead, one-pass FlowTotals; output bytes unchanged by design.
- Evidence: Nothing compiled locally. CP's failing inputs: `PairingWindow().open(now: .infinity)` returned true; `PairingConfirmation(outcome:, now: .nan)` never timed out; RetryBackoff with a `.nan` draw returned NaN. Expected 732 tests.
- Blockers: CI and A/B. CO's revert rules: ble reassemble slower, revert #44 then #43; flow rows only, #46 then #45. CQ's overflow-row literals are not covered by older tests (CP's new path-table test covers one).
- Next: CI, A/B and coverage against run 50486495946.

## 2026-12-19 · P2 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Read CI on round 25 and added its row to docs/EFFICIENCY.md#results-linux-ci.
- Evidence: Run 50490177502 on a04cc36: Executed 733 tests, with 0 failures (first compile of round 25; CP's TraceReport tests pass against CQ's rewritten tables). Coverage: TopspotCore 99.0% of lines, TopspotSecurity 99.6%, all 99.1% lines and 97.6% functions; lowest GatewayDemand 96.5%, Heartbeat 96.7%. A/B base 517f1b1, 13 rows confirmed faster in every run: ble reassemble +113.2/+99.8/+81.0%, ble fragment+reassemble +72.1/+61.8/+49.9%, ble flow send+receive +66.1/+55.2/+43.2%, ble flow peek+commit +39.7%, ble flow receive +135.7/+110.0/+84.3%; ble fragment unchanged.
- Blockers: None.
- Next: Round 26.

## 2026-12-19 · P2 · Claude workers CR and CS · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker CR did the BLE send pass (#48-#54): nextFragment moves the outbox head out instead of copying it and dropping a second copy; commitFragment compares the head in place (`Data ==` still checks identity before bytes, and the compare stays because it makes retrying a refused write safe); committed fragments take their channel from their queue and their header length from the released-message state instead of the flags byte (debug-asserted on every flow test); releaseData returns first while a message is in flight and grantDue tests grantOwed first; BLEQueue compacts on push; outbox message IDs are two stored bytes; the unused BLEChannel.slotCount is removed. New bench rows ble flow send and ble flow send peek+commit. BLESendPathTests (3) against a reference sender. Parallel worker CS merged the semantically identical reference fragmenters and reassemblers of BLEFastPathTests and BLEReceivePathTests into BLETestReference.swift and folded duplicate random, slice, hex and control-frame helpers (test lines 22,924 to 22,823, 733 test methods unchanged).
- Evidence: Nothing compiled locally. CR's Python check of the outbox test's random walk: queues of 137-247 fragments, about 2,700 messages per channel. Expected 736 tests.
- Blockers: CI and A/B. CR's revert rules: flow rows slower, revert #52 then #50; only peek+commit, revert #49.
- Next: CI and A/B.

## 2026-12-19 · P2 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Read CI on round 26 and added its row to docs/EFFICIENCY.md#results-linux-ci.
- Evidence: Run 50492230945 on be9b98b: Executed 736 tests, with 0 failures (first compile of round 26). A/B base 76bbb0c, 6 rows confirmed faster in every run: ble flow send+receive +26.5/+23.3/+14.6%, ble flow send +54.6/+39.8/+32.3%; peek+commit rows +6.4% and +8.2% not flagged. Absolute w=20 send+receive across runs (different runners, not comparable within ±runner noise): 18.50 MB/s at round 18's base, 165.18 now.
- Blockers: None.
- Next: Round 27.

## 2026-12-19 · P2 · Claude workers CT and CU · claude/topspot-foundation-yctv24 · active
- Work: Parallel worker CT added topspot-bench cases `ble data send+receive` (1024 and 16384 B at w=20/185/512; 4078 and 4096 B at w=185) and `ble data plaintext credit` (1024 and 16384 B at w=185): client and gateway BluetoothDataChannel over a real BLEFlowEndpoint pair with the handshake through the flows and sealed grants through a real control session, bursts that fill the flow buffer and use the backlog. BLEDataPathTests (4): many sizes both ways with credit, a large send, backlog hold and drain, overflow once. Reviewed BluetoothDataChannel and SecureStreamSession per chunk and found nothing removable with identical behaviour. Findings for owners: one sealed grant per data message (coalescing could cut grants about 4x at 1 KiB sends); a full mux frame seals to four 4096-byte messages plus a 25-byte tail; enqueueDataStream copies a chunk that fits one message; a send over about 80 KiB is never taken by the all-or-nothing flow (not reachable from the apps). Parallel worker CU removed leftover helpers after the BLE speed passes (acceptExpired, dropUnreleased, BLEFlowConfiguration.wireLength and largestGrantMessage folded into callers): BLEFlow 847 to 820, BLEFraming 399 to 368 lines, all speed shapes and debug asserts kept.
- Evidence: Nothing compiled locally. Expected 740 tests; new bench rows appear new on both sides of the A/B.
- Blockers: CI and A/B.
- Next: Read the ble data rows; if sealed grants dominate, coalesce grants in BLEFlow with the rows as the measure.

## 2026-12-19 · P2 · Claude · claude/topspot-foundation-yctv24 · active
- Work: Read CI on round 27 and recorded the first end-to-end BLE data rows in docs/EFFICIENCY.md#results-linux-ci.
- Evidence: Run 50494060035 on a01e036: Executed 740 tests, with 0 failures. A/B base 62d414a: no change beyond ±5% (CU's tidy pass). New rows (HEAD): ble data send+receive 1024/w=185 93.43 MB/s against plaintext credit 152.74 (sealed grants about 39% of the time), 16384/w=185 232.70 against 346.46 (33%); 4096/w=185 168.99 against 4078/w=185 221.25 (the 18-byte tail message about 24%).
- Blockers: None.
- Next: Round 28: coalesce BLE credit grants without any stall (new design entry), measured by these rows.

## 2026-12-19 · N1.1 · Topspot integrator · feature/topspot-continuation · active
- Work: Retired former active claims without rewriting history and split application builds, Mac client, iPhone and widget, session correctness, transport, and trust evidence into six isolated lanes. Prioritized an unsigned Apple baseline over benchmark changes.
- Evidence: The foundation tip is 7e29f63 and retains the full inherited range, 104 commits ahead of main; no continuation branch or open fork pull request was found. The last recorded Linux run reports 740 passing tests at a01e036. This Linux workspace has no Swift, Xcode or XcodeGen; no fresh Swift or device tests were run here.
- Blockers: Apple build and foreground relay have not been demonstrated. R10 wire behavior remains unchanged pending a decision.
- Next: In a clean Mac checkout run `xcodegen generate --spec Topspot.yml`, then run unsigned `xcodebuild` for TopspotMac and TopspotPhone on macOS and generic iOS Simulator respectively. Keep signing and physical networking separate. If this records an incorrect state, revert this checkpoint on the continuation branch only.

## 2026-12-19 · Q1.2 · Trust and evidence · feature/topspot-continuation · active
- Work: Add a controlled HTTPS payload probe that cannot silently honor a local proxy exclusion, and separate transfer, path and egress proof in the trial record.
- Evidence: Four independent Python fixture cases passed: matching SOCKS-hostname transfer, digest/redirect rejection, unavailable proxy, and invalid input. No actual radios or carrier were used.
- Blockers: Physical demo and Apple build remain open; GitHub App write authorization is unavailable.
- Next: After unsigned builds and explicit device authorization, run the W1 procedure and require independent path and carrier proof. Revert this evidence-only commit to roll back.

## 2026-12-19 · N1.1 · Apple packaging · feature/topspot-continuation · active
- Work: Generate the inherited project with checksum-verified XcodeGen 2.49.1 and build the Mac scheme without signing. Add a disposable two-job smoke runner with shared dependencies, separate build outputs and a low-disk guard.
- Evidence: Xcode 27.2: xcodegen generate and TopspotMac build passed at 7e29f63. USBLink sendability warnings remained. Python smoke-tool fixtures passed 8 of 8. iPhone simulator build not yet verified for this record.
- Blockers: No physical connection, signature or entitlements-on-device proof. GitHub App write authorization is unavailable.
- Next: On an authorized Mac, run python3 tools/apple-smoke.py at committed HEAD and independently verify the widget embed. Revert this tools-only commit to remove the helper.

## 2026-12-19 · D1.11 · Session correctness · feature/topspot-continuation · active
- Work: Distinguish confirmed cellular from unavailable and unknown while preserving the already-bound data path. Keep the existing UI control-only until the first positive gateway report.
- Evidence: A deterministic regression failed against the parent and passed after the fix; 743 tests passed in the combined Linux suite. Two fixtures now supply explicit cellular status without relaxing assertions. R10 no-cable and peer-only closure were independently reproduced in simulation; these end-to-end acceptance probes remain outside the green suite.
- Blockers: R10 repair requires a separate wire-behavior decision. No physical device test was run.
- Next: In W1 verify that control-only, known offline and confirmed online are visibly distinct through cellular loss. Revert this commit if state presentation regresses.

## 2026-12-19 · B2.1 · Data transport · feature/topspot-continuation · active
- Work: Recheck room for an owed grant after a committed control fragment frees queue capacity. Exercise the production pump with fake radio callbacks; no new wire messages or changes to security contracts.
- Evidence: Regression failed before the change and passed after, including full and partial drains; combined integrated Linux suite ran 743 tests with zero failures.
- Blockers: Actual CoreBluetooth readiness and radio behavior need physical trials.
- Next: Run swift test --package-path Packages/TopspotCore --filter BLELinkPumpTests; revert this commit if a readiness loop or delivery regression appears.

## 2026-12-19 · B2.1 · Data transport · feature/topspot-continuation · active
- Work: Require scope or unambiguous interface-class evidence; mixed or conflicting route evidence fails closed. Keep explicit hotspot refusal.
- Evidence: Red-to-green classifier fixtures cover preference orders, no scope, conflicting scope and same-class peer candidates. The combined Linux suite ran 743 tests with zero failures. No physical route or throughput claim.
- Blockers: Post-ready path revalidation is a separate change; W1 still requires independent route evidence.
- Next: Run swift test --package-path Packages/TopspotCore --filter PathClassifier; revert this classification-only commit if a verified peer route is incorrectly rejected.

## 2026-12-19 · W1.1 · Mac client · feature/topspot-continuation · active
- Work: Track actual listener readiness without treating a negotiated data link as local proxy readiness. Keep the bind on IPv4 loopback, guard stale listener callbacks, retry explicitly without re-pairing and cleanly stop the listener.
- Evidence: Inherited macOS and iOS Simulator builds passed on Xcode 27.2. Both rebuilt after this and the first iOS patches. An actual Network.framework loopback fixture passed occupied port, retry, accept, refusal after stop, and stale callbacks. No signing, login item, network configuration or radio use.
- Blockers: Physical W1 remains open.
- Next: Run sh tools/test-local-proxy.sh on macOS before signed trials. Revert this commit to roll back the local listener change.

## 2026-12-19 · I1.1 · iPhone and widget · feature/topspot-continuation · active
- Work: Refuse Pocket Mode when not foreground, already seriously hot or known critically low while unplugged. Restore original brightness and idle timer once. Hide old traffic, counts and timers when an activity expires.
- Evidence: Production pure Swift fixtures for Pocket Mode and stale widget readouts passed on Swift 6.2 Linux and on Mac. Xcode 27.2 unsigned iPhone Simulator build passed after patches. Device behavior was not tested.
- Blockers: No simulator radio proof, signed install, lock trial or live ActivityKit display observation.
- Next: Rebuild TopspotPhone unsigned, then in the authorized W1/W2 device test record entered/refused/restored states separately. Revert this commit to roll back both presentation changes.

## 2026-12-19 · D1.11 · Session correctness · feature/topspot-continuation · active
- Work: Exercise explicit reconnect and delayed duplicate old endpoints and status. Keep the two deliberately failing R10 one-sided closure probes outside the main suite.
- Evidence: Focused Swift 6.2 Linux test run passed all seven DriverPairSoakTests plus two BLE pump tests. A separate local Mux test saw data watchdog suspension at 30 seconds with an outstanding stream; not physical evidence.
- Blockers: R10 still requires matched physical measurement before a wire decision.
- Next: After W1 run the data-only interruption on each side while keeping authenticated control alive. Revert this test-only commit if needed; do not alter protocol behavior.

## 2026-12-19 · B2.1 · Data transport · feature/topspot-continuation · active
- Work: Use two shipping pump instances and bounded synthetic writes to simulate a switch, discard an old partial message and resume exactly once after fragmented control credit.
- Evidence: Focused Swift 6.2 Linux run passed both BLELinkPumpTests; the companion negative control stranded the final byte when the wake was removed. No production or protocol change.
- Blockers: Apple radio pacing still unverified.
- Next: Run swift test --package-path Packages/TopspotCore --filter BLELinkPumpTests and repeat with real BLE after W1. Revert this test-only record if needed.

## 2026-12-19 · Q1.2 · Trust and evidence · feature/topspot-continuation · active
- Work: Make active socket evidence and independent carrier classification explicit. Treat available interfaces or a green probe without corroboration as unknown. Keep raw identifiers private and require authorization before changing cellular settings.
- Evidence: Confirmed procedure and template link targets. Four existing loopback probe fixtures passed; nettop, cellular accounting and origin observations were not run for Topspot.
- Blockers: Physical trial needs matching signed foreground builds, owner authorization and one controlled origin.
- Next: Follow the W1 procedure after explicit device authorization. Revert this documentation-only commit to roll back.

## 2026-12-19 · D1.11 · Session correctness · feature/topspot-continuation · active
- Work: Record the difference between driver simulation and the production mux watchdog. Require explicit run conditions and independent device evidence before considering a protocol change.
- Evidence: Two simulated one-sided shutdowns still diverged at 11 seconds. A separate in-memory mux fixture suspended after 30 seconds on one run. The passing suite covers stale callbacks but does not demonstrate physical recovery.
- Blockers: W1 and a sanctioned data-only fault are prerequisites. Actual hardware timing is unknown.
- Next: After W1 run each controlled foreground case three times with BLE control intact; report old-path retirement time, stream outcome and any fallback. Revert this evidence-only commit if the document needs withdrawal.

## 2026-12-19 · Q1.2 · Trust and evidence · feature/topspot-continuation · active
- Work: Remove generated Python bytecode while retaining all source and dependency notices.
- Evidence: The Git index contains no .pyc; representative cache paths are ignored. No runtime or crypto source changed.
- Blockers: None for cache hygiene. W1 remains open.
- Next: Recreate any local caches normally from source; revert this commit only if a specific tracked fixture is needed.

## 2026-12-19 · N1.1 · Apple packaging · feature/topspot-continuation · active
- Work: Bundle the existing fork and pinned dependency notices, check deployed platform and OS floors, and distinguish the generic iPhone SDK build from running on hardware.
- Evidence: XcodeGen 2.49.1 generated one privacy copy per target and exactly one widget embed. Combined candidate compiled unsigned in macOS, generic iOS Simulator and generic iOS using Xcode 27.2. Mac and Simulator bundles passed executable, privacy and exact notice-byte checks; device-SDK app/widget platform, iOS 17.5 and iPhone family checked. Twelve Python fixtures passed. No claims of binary linkage or legal clearance.
- Blockers: No signed provisioning or physical pairing, route, or egress proof.
- Next: Run python3 tools/apple-smoke.py on a clean authorized Mac checkout. Continue physical W1 only with owner permission. Revert this packaging/checker commit to roll back.

## 2026-12-19 · W1.1 · Mac client · feature/topspot-continuation · active
- Work: Re-seed Bluetooth and USB availability without carrying session keys or link state into a new driver. Require an accessible durable identity and known peer inventory before constructing any radio or USB client; offer explicit retry.
- Evidence: Swift 6.2 adapter-side synthetic fixtures covered forty state combinations and persistent store failures. Xcode 27.2 unsigned combined Mac build succeeded. No real Keychain or pairing fixture has been run.
- Blockers: W1 requires signed matching apps and a physical phone.
- Next: On authorized devices pair once, then connect without toggling Bluetooth. Confirm preserved USB-only behavior separately. Revert this app commit if necessary.

## 2026-12-19 · I1.1 · iPhone and widget · feature/topspot-continuation · active
- Work: Use one presentation for transport and cellular state; never display sharing over a bound link while cellular is unavailable. Require durable identity and persisted peer inventory before user-started pairing or sharing; Retry only reloads.
- Evidence: Portable source-linked Swift fixtures covered three transports, absent cellular, reconnect and store read/write failures. Both iOS Simulator and generic iPhone SDK builds passed unsigned on Xcode 27.2. No radio, device Keychain or restoration-on-lock claim.
- Blockers: App is not installed or signed. Late restoration and pairing-ledger follow-ups remain distinct.
- Next: On signed authorized hardware verify explicit start and foreground pairing, then W1 controlled relay. Revert this commit if startup gating shows a regression.

## 2026-12-19 · W1.1 · Mac client · feature/topspot-continuation · active
- Work: Guard the actual discovery handler after cancel. Stop access before deleting a saved pairing; keep a failed removal visible, blocked for this run and explicitly retryable. Preserve unrelated peer attempts.
- Evidence: Synthetic actual-handler checks passed ten discovery/refusal cases and locked-store removal, retry, and unrelated-peer checks. Final unsigned Xcode 27.2 Mac build and actual loopback fixture passed.
- Blockers: No physical BLE or Keychain failure test. In-process block is not a durable removal.
- Next: After owner authorization, verify both devices agree after enrolling a fresh test pairing and ensure removal drops active data. Revert this commit to roll back.

## 2026-12-19 · I1.1 · iPhone and widget · feature/topspot-continuation · active
- Work: Require successful ledger persistence before a pairing offer, fence only the removed peer, and recheck consent before storing. Clean up stale restored BLE services when storage is unavailable without starting sharing.
- Evidence: Portable Swift 6.2 fixtures exercised ledger write failure, both user confirmations, a late valid confirmation after removal, and intentional retry. Final iOS Simulator and generic iPhoneOS built unsigned on Xcode 27.2. Neither single local confirmation is proof of the peer’s durable save.
- Blockers: No device ActivityKit, BLE restoration or physical revocation test.
- Next: In the signed W1 trial, require both saved-device lists and reauthenticate before treating the pairing as usable. Revert this app commit to roll back.

## 2026-12-19 · Q1.2 · Trust and evidence · feature/topspot-continuation · active
- Work: In strict cellular-only mode, keep Network.framework cellular requirements authoritative for the TCP and UDP parameter factory. Preserve inherited behavior for non-strict callers.
- Evidence: Four Xcode Swift XCTest cases using Network.framework passed on macOS, including strict TCP/UDP parameters, inherited policy, DNS fallback opt-out and REFUSED encoding. Final Apple app builds passed; no live carrier policy claim.
- Blockers: No device carrier observation, DNS server identity or provider-billing evidence.
- Next: Run swift test --package-path Packages/PassthroughCore --filter TopspotEgressPolicyTests on Mac. Then collect independent W1 observations only with authorization. Revert this policy commit to roll back.

## 2026-12-19 · B2.1 · Data transport · feature/topspot-continuation · active
- Work: Revalidate established peer paths on update and at app I/O boundaries. Stop once, discard held output and ignore stale callbacks on rejection. Adopted USB and ordinary close behavior remain independent. Network writes already handed to the system are outside the held-output guarantee.
- Evidence: Eleven synthetic production-adapter cases passed. The exact integrated Linux core suite passed 745 tests with zero failures. Xcode 27.2 compiled final macOS, Simulator and generic iPhoneOS unsigned; all three packaged bundles passed product checks and loopback fixture passed again. No radio trial.
- Blockers: Physical W1 and R10 timing are open. Signed-device installation and test settings need the owner.
- Next: Resume from the checked continuation tip: follow evidence/W1-first-demo-procedure.md after signing and permission, record independently matched peer route and carrier egress, then measure R10. Revert this transport commit to roll back.
## 2026-12-19 · R1.1 · Miško · feature/topspot-safe-routing · active
- Work: Start an off-by-default Mac routing helper; no Wi-Fi proxy writes.
- Evidence: Two explicit proxy transfers succeeded before a service proxy change disrupted normal browsing. Owner reports removal. No root service registered.
- Blockers: Mac disconnected. Owner approval for code only, not a live routing test.
- Next: Reproduce misleading status; verify lease termination without network mutations.
## 2026-12-19 · R1.1 · Miško · feature/topspot-safe-routing · blocked
- Work: Add a gated Mac routing trial and relay-only status; leave registration and activation disabled.
- Evidence: Failing baseline: one status test, three assertions. Swift 6.4.3 Linux full suite 224 + 525 + 2 = 751 passing including six routing checks. Swift frontend parse and 12 Apple smoke-tool fixtures pass; not Xcode or live traffic.
- Blockers: No Mac execution connection. XPC, signing, DNS, lease cleanup, real routing and recovery unverified. No live activation approved.
- Next: Regenerate Topspot.yml on a connected Mac and compile the disabled target. Review ROUTING.md gates; revert this commit to drop the trial.

## 2026-12-19 · R1.1 · Topspot integration · feature/topspot-overnight-reliability · active
- Work: Import the off-by-default routing seed and claim isolated work for proxy, gateway, peer Wi-Fi, BLE, routing safety and Live Activity.
- Evidence: The complete seed index tree matches the handoff. The pre-seed revision matches the existing fork branch. No new product checks are claimed at intake.
- Blockers: Signed installation, actual route change and physical testing are excluded overnight.
- Next: Reproduce failing stages locally, review independent patches and rebuild unsigned on Apple SDKs. Revert this commit to remove the routing seed.

## 2026-12-19 · W1.2 · Peer Wi-Fi · feature/topspot-overnight-reliability · active
- Work: Retry a fresh socket for unknown candidate paths and end dead discovery without discarding a healthy in-flight dial.
- Evidence: 24 scoped Linux tests passed; prior candidate and browser cases failed before their fixes. Apple adapter syntax parsed.
- Blockers: No Apple runtime or physical route measurement; the trace failure cause is still unknown.
- Next: Compile the adapter and verify bounded rejection/recovery during a controlled session. Revert this commit to roll back.

## 2026-12-19 · I1.1 · Gateway · feature/topspot-overnight-reliability · active
- Work: Reject callbacks from retired gateway links and deduplicate repeated lifecycle events.
- Evidence: Swift Linux production-linked gateway seam and NotificationCenter fixtures passed; Apple sources parsed. The queued OPEN and old data defects reproduced in the fixtures.
- Blockers: No device lock, lifecycle or physical greeting claim.
- Next: Build the iPhone target and test the real greeting after a controlled reconnect. Revert this commit to roll back.

## 2026-12-19 · R1.1 · Routing safety · feature/topspot-overnight-reliability · active
- Work: Require fresh relay proof before helper registration and enforce a shared hard trial ceiling; default stays off.
- Evidence: Scoped Linux lease tests and static disabled-build gates pass; Swift helper sources parse.
- Blockers: Crash cleanup, signing, actual routes, DNS, UDP, and restoration remain unverified; activation prohibited.
- Next: Verify the inert Apple build only, then design attended rollback checks. Revert this commit to roll back.

## 2026-12-19 · W1.2 · Peer Wi-Fi · feature/topspot-overnight-reliability · active
- Work: Reject late peer readiness against the current candidate and setup deadlines.
- Evidence: 28 scoped Linux candidate and path tests passed after a reproduced late-ready ordering failure.
- Blockers: Apple event ordering and actual peer traffic remain untested.
- Next: Compare a timely versus delayed ready in an attended transport recovery trial. Revert this commit to roll back.

## 2026-12-19 · B2.1 · BLE policy · feature/topspot-overnight-reliability · active
- Work: Rate-limit repeated idle demotion attempts that fail after acceptance.
- Evidence: Two new tests failed on the original retry and all 56 scoped scheduler or deadline tests now pass.
- Blockers: No real BLE transport or contention evidence; the alternative initial preference remains unshipped.
- Next: Verify recovery after repeated failures with a controlled transfer. Revert this commit to roll back.

## 2026-12-19 · W1.1 · Mac relay · feature/topspot-overnight-reliability · active
- Work: Refuse fresh clients on suspended mux and bound unfinished SOCKS method negotiation.
- Evidence: A real Linux loopback client and production Mux reproduced the stall. Patched production proxy passed suspended, stalled, partial and healthy fixture cases with no retained splices.
- Blockers: Apple round-trip still pending; this does not establish the cause of the physical greeting failure.
- Next: Run the macOS controlled SOCKS/HTTP/digest fixture; revert this commit to roll back.

## 2026-12-19 · W1.1 · Mac relay · feature/topspot-overnight-reliability · active
- Work: Exercise real loopback admission at the SOCKS greeting deadline.
- Evidence: Sixteen concurrent Linux fixture admissions drained underlying sockets and splices exactly once after reply or timeout.
- Blockers: No physical phone or Mac socket proof on this fixture.
- Next: Repeat on Apple using the production transport and bound port. Revert this fixture if needed.

## 2026-12-19 · I1.1 · Gateway · feature/topspot-overnight-reliability · active
- Work: Retire terminal gateway mux generations and report capabilities only on authenticated control.
- Evidence: Fortified lifecycle seam reproducers and sixty focused Linux core cases passed.
- Blockers: No physical egress or lock evidence.
- Next: Repeat reconnect with control and cellular lost independently; revert this commit to roll back.

## 2026-12-19 · W1.2 · Peer Wi-Fi · feature/topspot-overnight-reliability · active
- Work: Reject expired incoming link readiness before adopting the socket.
- Evidence: Five deterministic incoming callback fixtures pass against production queue logic with synthetic adapters.
- Blockers: No claim that a rejected socket never exchanged handshake bytes or that a physical peer is stable.
- Next: Use the controlled peer replay matrix after Apple eligibility; revert this commit to roll back.

## 2026-12-19 · R1.1 · Routing safety · feature/topspot-overnight-reliability · active
- Work: Do not report routing off when helper cleanup is unverified.
- Evidence: Seven scoped Swift policy checks and four static build wiring guards passed.
- Blockers: Real process death, kernel route cleanup, and rollback remain unverified; routing is inactive.
- Next: Keep disabled and document independent cleanup observation before any attended trial. Revert this commit to roll back.

## 2026-12-19 · I1.1 · Gateway · feature/topspot-overnight-reliability · active
- Work: Require proof before labeling replacement Bluetooth control authenticated.
- Evidence: Three pre-fix assertions reproduced; 530 Foundation cases and dedicated adapter simulation passed after.
- Blockers: Phone UI receiving real control proof remains a device test.
- Next: Run a controlled reconnect and compare handset and Mac status; revert this commit to roll back.

## 2026-12-19 · I1.2 · Live Activity · feature/topspot-overnight-reliability · active
- Work: Add a read-only Live Activity refresh, scoped session links and consistent truthful status.
- Evidence: Portable command, stale-state, bounded publisher, gateway and menu fixtures passed. All modified Swift parsed.
- Blockers: No Apple build, rendered preview or lock-screen intent behavior verified for this change.
- Next: Compile iPhone and widget with the matching SDK, then test one authenticated refresh and one expired tap; revert this commit to roll back.

## 2026-12-19 · W1.1 · Mac relay · feature/topspot-overnight-reliability · active
- Work: Ignore queued reads from the retired mux transport and correlate controlled proxy phases without persistent logs.
- Evidence: Linux loopback regression showed two stale greeting bytes before the change and none after; resumed delivery and sixteen admission interleavings passed.
- Blockers: No proof of the cause of the original incident; integrated Apple controlled path not run.
- Next: Run the Mac SOCKS fixture with local controlled echo or HTTP; revert this commit to roll back.

## 2026-12-19 · N1.1 · Apple packaging · feature/topspot-overnight-reliability · active
- Work: Require the expected inert helper payload and session URL metadata in Apple product checks.
- Evidence: Platform-independent product fixtures now reject missing helper and incorrect session registration. Static synthetic binaries are not run.
- Blockers: Real integrated unsigned bundle, signatures, launch trust, and route cleanup are not verified.
- Next: Run the read-only product checker on disposable macOS and iOS SDK builds; revert this commit to roll back.

## 2026-12-19 · W1.1 · Mac relay · feature/topspot-overnight-reliability · active
- Work: Reject an OPEN at registration when its mux lost transport, and retire local record streams once.
- Evidence: Loopback race reproduced on the stock path; patched admission refused before the broader greeting deadline. Production record-stream tests rejected send and receive after retirement and coalesced duplicate cancel.
- Blockers: Not a physical trial or a guarantee against already queued transport writes.
- Next: Run the local Mac fixture against the linked app protocols; revert this grouped fix to roll back.

## 2026-12-19 · I1.1 · Gateway · feature/topspot-overnight-reliability · active
- Work: Record resume only after a live gateway mux accepts the work on its own queue.
- Evidence: Three baseline adapter assertions failed and then passed after gating on current live stream and mux.
- Blockers: A resume trace does not prove remote application bytes, egress, or a physical uninterrupted connection.
- Next: Verify numbered controlled data across an approved foreground handoff; revert this fix to roll back.

## 2026-12-19 · W1.2 · Peer Wi-Fi · feature/topspot-overnight-reliability · active
- Work: Retain bounded retry history across peer discovery withdrawal and reappearance.
- Evidence: 192 deterministic runs found four seeds exceeding per-target budget before the fix. All 32 scoped candidate tests and five callback replay cases passed after.
- Blockers: No physical peer stability or discovery cause claimed.
- Next: Start with one controlled matched HTTPS transfer before running the graded peer matrix; revert this patch to roll back.

## 2026-12-19 · I1.2 · Live Activity · feature/topspot-overnight-reliability · active
- Work: Keep the original relay mark readable across compact and minimal widths.
- Evidence: Actual-size vector comparison selected the curved mark; six glyph sizes pass the clearance fixture.
- Blockers: Vector design artifact, not an ActivityKit screenshot or device animation.
- Next: Inspect real Lock Screen and Dynamic Island layouts with one live refresh when authorized; revert this patch to roll back.

## 2026-12-19 · W1.1 · Verification · feature/topspot-overnight-reliability · active
- Work: Align the first attended relay procedure with distinct relay and Internet states.
- Evidence: Procedure and blank template now differentiate BLE fallback, greeting failure and matched cellular evidence. No device used.
- Blockers: Signed test and routing approval are separate; ordinary browsing remains unverified.
- Next: Start with one same-build awake Mac-to-iPhone controlled HTTPS object through explicit SOCKS and stop if the greeting fails.

## 2026-12-19 · N1.1 · Apple packaging · feature/topspot-overnight-reliability · active
- Work: Fail the unsigned Mac smoke if resolved app or helper compiler settings enable the trial.
- Evidence: Fourteen Python smoke tests pass; the concatenated compiler definition variant was caught by a failing fixture before correction.
- Blockers: Xcode resolved-setting invocation was not run while the Mac was disconnected.
- Next: Verify both schemes with the real Xcode JSON before treating a package as an inert build.

## 2026-12-19 · N1.1 · Apple packaging · feature/topspot-overnight-reliability · active
- Work: Reject a bundled helper requiring a newer OS than Topspot supports.
- Evidence: Three synthetic minimum-version cases failed before the validator change; fourteen smoke and six helper bundle tests now pass.
- Blockers: Real arm64 helper deployment metadata awaits Apple inspection.
- Next: Run the bundle validator on the actual unsigned helper; revert validation-only change if necessary.

## 2026-12-19 · I1.2 · Live Activity · feature/topspot-overnight-reliability · active
- Work: Publish only measured current-link rates and refuse a skipped ActivityKit refresh receipt.
- Evidence: Production rate and publisher fixtures passed expiry, invalid and unchanged samples, duplicated completion and skipped SDK writes. No additional radio or timers.
- Blockers: Actual App Intent host process and widget rendering are not verified.
- Next: On the real signed iPhone confirm a fresh authenticated refresh and an expired tap; revert this change to roll back.

## 2026-12-19 · W1.1 · Mac relay · feature/topspot-overnight-reliability · active
- Work: Constrain the Mac proxy fixture to one owned loopback origin and cover exhausted greeting slots.
- Evidence: The Linux shared-proxy fixture admits and drains six real sockets. Thirty synthetic allowlist checks and the echo driver self-test passed.
- Blockers: Apple socket fixture and SOCKS stack still await actual Mac execution.
- Next: Run the fixture only in a disposable Apple checkout; revert this change to roll back.

## 2026-12-19 · I1.1 · Gateway · feature/topspot-overnight-reliability · active
- Work: Exercise a real in-process gateway mux through fragmented open, suspension and resume.
- Evidence: Production mux, record stream and gateway callbacks carried 339802 deterministic bytes and exact EOF. Terminal OPEN failed before the lifecycle fix.
- Blockers: Authorized transport and echo handler are controlled doubles; no actual radios or egress measured.
- Next: Rerun this production-source fixture before the attended signed W1 probe; revert this fixture to roll back.

## 2026-12-19 · B2.1 · Transport · feature/topspot-overnight-reliability · active
- Work: Verify actual mux and resume bridge with repeated candidate failure and transport replacement.
- Evidence: Portable controlled check delivered 213152 bytes in both directions across six simulated handoffs without duplicate bytes.
- Blockers: In-memory transport only; no radio or latency claim. BLE-first and strict-mode transition changes are not enabled.
- Next: Repeat on a real foreground pair after the known-object W1 gate, then incorporate controller gating; revert this fixture to roll back.

## 2026-12-19 · I1.1 · Gateway · feature/topspot-overnight-reliability · active
- Work: Keep existing streams during authenticated recovery grace but refuse new OPEN until current control proof returns.
- Evidence: Production two-mux regression shows one existing echo continues, new OPEN fails without payload during control loss, and new authenticated OPEN succeeds after recovery.
- Blockers: Test uses controlled in-process transport; no Apple lifecycle or carrier claim.
- Next: Verify exactly one fresh request after a real authorized same-device control reconnect; revert this fix to roll back.

## 2026-12-19 · B2.1 · BLE policy · feature/topspot-overnight-reliability · active
- Work: Drop prior control generation latency on loss without dropping local demand counters.
- Evidence: Two failing measurements reproduced obsolete pong influence. All 65 scoped control and demand policy tests pass after reset.
- Blockers: No claim of a radio latency improvement or strict mode transition change.
- Next: Keep BLE-first opt-in disabled pending end-to-end measurement; revert this metric reset to roll back.

## 2026-12-19 · I1.2 · Live Activity · feature/topspot-overnight-reliability · active
- Work: Make gateway lifetime totals explicit and consolidate portable presentation checks.
- Evidence: All seven standalone actual-source Activity fixtures passed with no Apple APIs, network or account changes.
- Blockers: No physical visual render or actual widget dispatch claim.
- Next: Use the fixture then build against the iPhone SDK; revert this presentation refinement to roll back.

## 2026-12-19 · W1.1 · Gateway · feature/topspot-overnight-reliability · active
- Work: Run the inherited SOCKS greeting parser over the production gateway mux fixture.
- Evidence: Split and coalesced greetings got exactly the expected two-byte selection and preserved following bytes. Rejected or incomplete greetings did not report success.
- Blockers: Post-greeting sink is inert; CONNECT, egress, and physical incident cause are still open.
- Next: Use the actual Apple fixture on a disposable Mac then one signed peer trial; revert only this fixture to roll back.

## 2026-12-19 · I1.2 · Live Activity · feature/topspot-overnight-reliability · active
- Work: Show selected versus active transport and verify the actual refresh registry.
- Evidence: Portable Activity fixtures passed the cold registry, timeout, late completion, protected current token and all mode/transport combinations.
- Blockers: No strict-mode enforcement claim or Lock Screen integration pass.
- Next: Verify no stuck refresh on Apple and do not present old-path traffic as the requested forced path; revert this patch to roll back.

## 2026-12-19 · B2.1 · BLE policy · feature/topspot-overnight-reliability · active
- Work: Reset spent promotion budget only when a genuinely new user session starts.
- Evidence: Three fresh-session reproducers failed before and 106 targeted tests passed after; duplicate Connect, mode change and automatic reconnect preserve live-session backoff.
- Blockers: No carrier, battery or actual handoff timing claim.
- Next: Audit fresh Connect on the signed foreground pair after W1 success; revert this policy fix to roll back.

## 2026-12-19 · W1.1 · Mac relay · feature/topspot-overnight-reliability · active
- Work: Separate local allocation, idle and method negotiation deadlines.
- Evidence: Controlled real loopback tests reproduced a timed-out preconnect and expired allocation; all named cases and deadline interleavings then passed.
- Blockers: Defaults are not calibrated against Safari or iPhone hardware; no claim of physical cause.
- Next: Run the Apple local fixture and measure one actual attended handshake; revert this patch to restore the previous greeting deadline.

## 2026-12-19 · N1.1 · Apple packaging · feature/topspot-overnight-reliability · active
- Work: Make the generic iPhoneOS SDK a selectable unsigned build gate with separate output.
- Evidence: Fifteen Python smoke fixtures pass, including exact generic destination, no provisioning and app/widget SDK checks.
- Blockers: Actual integrated Apple compile still waits for the Apple executor; fixture does not prove device run.
- Next: Run python3 tools/apple-smoke.py --device-sdk from clean HEAD when a Mac reconnects.

## 2026-12-19 · W1.1 · Gateway · feature/topspot-overnight-reliability · active
- Work: Exercise the real SOCKS method negotiation through an interrupted partial greeting.
- Evidence: Controlled interruption after one byte resumed the original handler, selected once and preserved following bytes. Shared source extraction can build a second local fixture.
- Blockers: No CONNECT, RF, carrier, or actual OS path claim.
- Next: Rerun the shared-source fixture and Apple local controlled path before paired W1; revert these fixture changes to roll back.

## 2026-12-19 · W1.1 · Mac relay · feature/topspot-overnight-reliability · active
- Work: Join a real local client, production Mac relay and the real gateway method parser in one repeatable check.
- Evidence: Four Linux TCP connections verified split/coalesced negotiation, refusal and EOF; all sessions and splices closed.
- Blockers: Controlled transport and post-greeting sink are local. Ordinary app Internet, Apple CONNECT and physical handshake remain unverified.
- Next: Run the confined Mac fixture before one attended same-build paired object; revert this fixture to roll back.

## 2026-12-19 · W1.1 · Mac relay · feature/topspot-overnight-reliability · active
- Work: Verify the actual SOCKS CONNECT parser and byte pumps against one owned loopback origin.
- Evidence: Linux fixture used real TCP client and owned origin sockets, actual production parser and in-process muxes. Exact bidirectional echo, half-close, bounded refusal, and teardown passed.
- Blockers: The fixture substitutes an allowlisted IPv4 adapter for Apple Network.framework. No claim for DNS/UDP, cellular or system routing.
- Next: Run the native confined Mac fixture and then one separately authorized paired controlled request. Revert this fixture to roll back.

## 2026-12-20 · Q1.6 · Dot integrator · feature/topspot-overnight-reliability · active
- Work: Opened a second review of the overnight relay, gateway, transport, build, routing and Activity changes. Separate review checkouts preserve the published baseline.
- Evidence: Starting at 115b4fe; the overnight engineering guard, Linux package suite and confined loopback evidence stand.
- Blockers: Native integrated revision and physical egress are not yet verified.
- Next: Verify fixes at each entry point and leave an exact owner-run device checklist.

## 2026-12-20 · N1.1 · Build review · feature/topspot-overnight-reliability · done
- Work: Reject global Xcode overrides before any smoke build and report malformed product plists per target.
- Evidence: 17 packaging and six inert-helper fixtures passed; previous behavior could run later SDKs after a global preflight failure.
- Blockers: Physical and native Apple verification are separate.
- Next: Run the unsigned three-SDK smoke; revert this commit to undo the tooling and documentation change.

## 2026-12-20 · W1.1 · Mac relay review · feature/topspot-overnight-reliability · done
- Work: Close both relay directions when the final write fails.
- Evidence: New default loopback regression failed on the old splice; 12 groups passed after the fix, plus 389121 exact bytes each direction through confined CONNECT.
- Blockers: Apple network callbacks and device behavior remain untested.
- Next: Run the Mac-only confined roundtrip and foreground W1 transfer; revert this commit to restore the previous half-close behavior.

## 2026-12-20 · N1.1 · Build review · feature/topspot-overnight-reliability · done
- Work: Make the packaging fixtures independent of the caller’s Xcode configuration.
- Evidence: All 17 packaging fixtures passed with a synthetic global override set in the caller; existing unreadable plist handling remains explicit.
- Blockers: Native SDK compile not performed by this fixture.
- Next: Run the unchanged unsigned smoke command from a clean device-test checkout.

## 2026-12-20 · B2.1 · Auto review · feature/topspot-overnight-reliability · done
- Work: Restart Auto demand windows when the sampler loses continuity.
- Evidence: Four regression tests exercise the real driver and coordinator; the combined 793-test portable suite passed.
- Blockers: No field power or handoff measurement; thresholds and retry budget are unchanged.
- Next: Check a real wake only after W1, or revert this commit for previous behavior.

## 2026-12-20 · W1.2 · Peer review · feature/topspot-overnight-reliability · done
- Work: Avoid redundant peer discovery timer submissions while preserving eligibility and setup deadlines.
- Evidence: The shipping dialer under an inert event harness submitted one timer instead of 1001 for 1000 duplicate snapshots; all seven scenarios passed.
- Blockers: No RF or device energy measurement.
- Next: Observe the physical peer path only after W1; revert this commit for the previous scheduling behavior.

## 2026-12-20 · I1.2 · Activity review · feature/topspot-overnight-reliability · done
- Work: Drop queued Live Activity observations from retired gateway generations.
- Evidence: The shipping presenter with a recording SDK double sent Serving then Waiting before the fix and sends only Waiting now; eight portable presentation fixtures passed.
- Blockers: ActivityKit on the actual lock screen remains unverified; updates already submitted to the operating system cannot be withdrawn by this check.
- Next: After the foreground relay passes, observe disconnect on the phone; revert this commit to restore previous submission handling.

## 2026-12-20 · Q1.6 · Peer UI review · feature/topspot-overnight-reliability · done
- Work: Distinguish unsupported Bluetooth hardware from a powered-off radio in the Mac status label.
- Evidence: The old unsupported title failed the new assertion; all three production presenter tests passed with the fix.
- Blockers: Mac UI on hardware was not exercised.
- Next: Verify the actual menu if this state occurs; no need to change radio settings for W1.

## 2026-12-20 · T1.1 · Gateway review · feature/topspot-overnight-reliability · done
- Work: Attribute iPhone control recovery only to the retained client and count trace entries without copying the ring.
- Evidence: Two driver-to-JSON regressions proved the false/missing recovery events; 29 trace and gateway tests passed including wrapped count checks.
- Blockers: Apple runtime diagnostics and physical control recovery were not exercised.
- Next: If W1 passes, observe standard reconnect and diagnostics against the recorded grace behavior; revert this commit for the prior trace bookkeeping.

## 2026-12-20 · B2.1 · Auto review · feature/topspot-overnight-reliability · done
- Work: Show an unmeasured Mac relay rate at startup and after a sampler gap, rather than stale throughput or zero.
- Evidence: Production field and formatter replay matched all six readings and retained real zero only after a valid sample; regression added to the portable meter suite.
- Blockers: The actual Xcode menu and wake behavior remain for an attended device check.
- Next: After foreground W1, compare a post-wake gap label with a valid idle sample; revert this commit for previous rate display.

## 2026-12-20 · Q1.6 · Dot integrator · feature/topspot-overnight-reliability · blocked
- Work: Clarify the exact-revision unsigned build and attended W1 test handoff.
- Evidence: Four isolated probe fixtures and four routing guard fixtures passed; no helper or system routing was enabled.
- Blockers: Apple SDK build, pairing and physical peer or carrier confirmation remain unverified.
- Next: Owner runs the three-SDK smoke, confined Mac loopback, then one foreground W1 transfer. Disconnect after the run.

## 2026-12-20 · R1.1 · Dot integrator · main · active
- Work: Start native routing integration from the latest already-published relay fixes.
- Evidence: Starting commit a6c32d0, 797 Linux package tests and exact Core CI passed; six disjoint review lanes use independent checkouts.
- Blockers: Native routed browsing and restoration not yet verified. No live device changes authorized.
- Next: Fix generated metadata first; integrate the engine, helper, planner, transport, lifecycle and UI against controlled tests.

## 2026-12-20 · N1.1 · Dot integrator · main · done
- Work: Match checked-in app and widget metadata to XcodeGen and restore the iPhone session URL scheme.
- Evidence: All three plist files parse with exact product types and expected URL registration; all 17 unsigned-smoke tooling fixtures passed.
- Blockers: Actual regeneration and compile on Apple SDKs have not yet run in this workspace.
- Next: Run the unchanged unsigned SDK checks before installing; revert this commit only to roll back the metadata correction.

## 2026-12-20 · N1.1 · Dot integrator · main · done
- Work: Add an unsigned native routing build profile with matching helper and Mac compiler checks.
- Evidence: All 19 tooling fixtures passed, covering both profiles and denying the obsolete trial flag. XcodeGen 2.49.1 on Apple generated the three expected package types and the iPhone session URL.
- Blockers: The native helper profile must still compile and the app must not claim runtime proof based on it.
- Next: Build the candidate using python3 tools/apple-smoke.py --device-sdk --native-routing; keep the default inert until implementation is verified.

## 2026-12-20 · W1.2 · Transport review · main · done
- Work: Reject a replacement link at its actual setup deadline while preserving the working path.
- Evidence: Both shipping drivers passed exactly-before, due, and after-deadline cases, independently rerun in integration; no physical timer cause established.
- Blockers: The observed ten-second peer drop remains unproven on hardware; no permission change for unknown interfaces.
- Next: Re-run a real same-build relay test before measuring peer-to-BLE transition latency.

## 2026-12-20 · R1.1 · Dot integrator · main · blocked
- Work: Integrate the native engine, narrow helper, coexistence policy, Connect lifecycle and truthful status as a compile-only candidate.
- Evidence: 809 portable Swift tests passed; separate engine, helper, 66 coexistence and UI fixtures passed. Integrated candidate and ordinary Mac builds compiled unsigned on Xcode 27.2.
- Blockers: Apple does not support registration of this unsandboxed job from the sandboxed Mac host. Native runtime, forwarding hangs and physical restoration are unverified; default stays relay-only.
- Next: Retain macOS approval and sandbox protections; choose a supported deployment design, then rerun signed attended restoration and route evidence before enabling. See evidence/NATIVE-ROUTING-CHECKPOINT.md.

## 2026-12-20 · W1.2 · Transport review · main · done
- Work: Add backward-compatible peer-loss signaling and exact-byte handoff regressions.
- Evidence: Existing and new control syntax cross-decoded in both directions; package tests passed, and discovery churn preserved 259200 exact bytes while candidates failed.
- Blockers: Physical cause of peer interface ambiguity and fallback latency not established; unknown paths remain rejected.
- Next: Test the same revision on both devices with one controlled relay request and compare event order without changing system settings.

## 2026-12-20 · R1.1 · Passthrough integration · main · active
- Work: Restore original tunnel execution, not the Ethernet prototype; keep existing secure phone relay and transport selection. Integration owns manifests, build verification and documentation.
- Evidence: Source SHA-256 for the original TunnelEngine matches the fork baseline; Topspot.yml and RouteService on current main select the custom TrialTunnel. No runtime activation.
- Blockers: Signed, owner-approved physical connectivity and independent rollback evidence are outstanding.
- Next: Wire one engine owner, distinguish sandboxed and direct distribution, verify owner-scoped teardown, then compile all Apple application targets.

## 2026-12-20 · R1.1 · Passthrough integration · main · active
- Work: Add a small direct-distribution XcodeGen spec inheriting the original targets, plus a read-only effective-settings gate. Keep the normal project sandboxed and the direct host hardened with its original application Keychain group.
- Evidence: Generated the combined project twice. An initial plain build-setting override still selected the sandboxed entitlements. Replaced the entitlement specification and verified that the generated host now selects only the direct entitlement path and correct Keychain group. No sign, install, registration or live changes.
- Blockers: Needs restored source membership, integrated product checks and separate approved physical proof.
- Next: Check resolved host and helper settings in both projects and the compiled helper's nonmutating engine marker.

## 2026-12-20 · R1.1 · Helper owner · main · active
- Work: Connect the existing signed, single-owner helper boundary to Passthrough and implement bounded, owned teardown.
- Evidence: Compared the original helper and engine at the pinned baseline with the current route service. The old immediate process exit does not ask a separate engine child to stop.
- Blockers: No live install or privileged registration is authorized. Signed or physical success is not inferred.
- Next: Exercise failure and ownership paths offline and integrate with the direct-profile owner.

## 2026-12-20 · R1.1 · Helper owner · main · paused
- Work: Version the signed direct-helper identify handshake, reject sandboxed hosts before registration, drop forwarding-child privileges and funnel all owner losses through one bounded stop.
- Evidence: Two app-client build modes passed with OS doubles, four static guards passed, and the actual signing gate typechecked on the Apple SDK. Four dummy-engine entry modes and concurrent/stalled cleanup passed. See evidence/PASSTHROUGH-HELPER-OWNERSHIP.md.
- Blockers: No signed install, on-device helper registration, real Hev activation or physical recovery was performed. No user network or VPN was changed.
- Next: Independently compile the integrated source with the real adapter. Before any hardware run, obtain permission and follow the evidence handoff; Disconnect applies only to the owned session.

## 2026-12-20 · W1.1 · Independent acceptance · main · active
- Work: Claim a separate clean checkout for reproducing baseline target selection and checking the integrated source and safe test entry point.
- Evidence: At 8237b9d, the upstream TunnelEngine matches c5096ae, but TopspotRouting includes the custom source and RouteService starts TrialTunnel.
- Blockers: No signed, attended system-wide test is authorized.
- Next: Add a bounded, explicitly unproxied system test that attributes the actual transfer to the reported interface; verify the integrated helper membership separately.

## 2026-12-20 · W1.1 · Independent acceptance · main · active
- Work: Added direct system DNS/HTTPS diagnostic, generated helper membership/link checker, and bounded physical verification procedure.
- Evidence: Fourteen offline system-probe cases plus five membership cases pass. Previous compiled helper was correctly rejected for missing upstream sources. No real network call or helper execution.
- Blockers: Integrated product evidence pending. Signed physical Connect, ordinary Internet and complete Disconnect remain unverified.
- Next: Re-run membership on a fresh unstripped Debug product for the integrated revision. The separate attended test uses a unique controlled TLS endpoint with normal OS DNS and independent phone evidence. Revert the diagnostic commit to roll back.

## 2026-12-20 · W1.1 · Independent acceptance · main · active
- Work: Address reviewer feedback: reject active/unreadable global and scoped proxy/PAC settings before lookup and recheck after transfer. Use no proxy override options. Look for the old linked engine as well as generated input membership.
- Evidence: Eighteen inert route-probe cases and seven build-membership cases passed; they include enabled PAC, scoped proxy, missing settings, late changes and residual old symbols.
- Blockers: Real Mac networking, the carrier path and live rollback remain untested.
- Next: Run the nonexecuting product checks on the integrated Debug helper. Roll back by reverting this diagnostic-only change.

## 2026-12-20 · W1.2 · Restore transport · main · active
- Work: Trace relay entry, selected transport and route evidence in the Passthrough restore.
- Evidence: Confirmed source at 8237b9d binds the IPv4 loopback listener and attaches the authenticated mux. A ready-to-ready resume can occur without any change to coarse relay state.
- Blockers: Current active route, underlay binding and carrier reachability cannot be inferred from the source.
- Next: Reproduce stale route proof in the isolated Mac fixture; verify the guard after a same-kind resume.

## 2026-12-20 · W1.2 · Restore transport · main · done
- Work: Gate local listener readiness on a live attached mux; invalidate old HTTPS evidence on every authorized replacement, including same-kind resumes. Retain an already-owned interface during the bounded verification handoff; do not re-register the helper. Separate the menu's DNS and Internet evidence.
- Evidence: A new offline assertion failed before the fix and passed after, with stale and current callbacks distinguished. Apple listener and 12 production-path SOCKS admissions to one controlled origin passed. See evidence/RESTORE-PASSTHROUGH-TRANSPORT.md.
- Blockers: Ordinary macOS DNS, IPv6, carrier egress, physical handoffs, live interface installation and rollback were not exercised by these checks.
- Next: Repeat the same isolated scripts on the integrated revision, then run the attended acceptance protocol only with permission. Revert this lane's changes alone to roll back.

## 2026-12-20 · R1.1 · Engine restore · main · active
- Work: Claim the original helper engine, child, staging and Mac adapter in an isolated worktree.
- Evidence: Baseline and main TunnelEngine.swift share Git blob 1b8bbe542185d56b349e442f2913d36055cd5697; the current Topspot helper calls TrialTunnel.
- Blockers: No signed device or live routing approval.
- Next: Verify upstream compilation before changing target membership; leave system network untouched.

## 2026-12-20 · R1.1 · Engine restore · main · done
- Work: Reuse original TunnelEngine and EngineProcess, preserving child and route ordering; isolate executable staging and scoped service ownership, remove in-process production rewrite.
- Evidence: Original complete helper compiled arm64; direct engine adapter typecheck passed; actual Hev socketpair child started, returned stats and terminated twice. Portable historical controls passed. See evidence/PASSTHROUGH-ENGINE-RESTORE.md.
- Blockers: Unsigned/offline work does not establish signed helper activation, real internet or route restoration.
- Next: Run python3 tools/tests/passthrough-child/run.py at the integrated revision; arrange attended physical acceptance before calling routing proven. Revert adapter with target membership to roll back.

## 2026-12-20 · R1.1 · Passthrough integration · main · active
- Work: Integrate the reviewed helper, engine, transport and verifier; select original engine sources through the helper target, with separate direct activation and sandboxed default.
- Evidence: Engine and helper interfaces agree on a versioned identify selector, start, maintain and owned stop. Independent local child and registration fixtures complete; no runtime route mutation.
- Blockers: Exact integrated compile, evidence reconciliation and physical path verification outstanding.
- Next: Generate both projects, check actual Swift target inputs and named compiled engine, build the phone SDKs, and rerun the probe matrix.

## 2026-12-20 · R1.1 · DNS verification · main · active
- Work: Compare the original client resolver defaults and Topspot phone egress under an isolated fixture, before any resolver change.
- Evidence: Verified base 8237b9d, original app callers use persisted resolver preferences and the custom verifier probes only a root SOA over numeric UDP.
- Blockers: No approved live route or phone-side carrier observation.
- Next: Exercise the production relay parser with identical root SOA and A questions, distinct no-target/timeout results, and wire-level UDP and TCP controls.

## 2026-12-20 · R1.1 · DNS verification · main · done
- Work: Build a pinned upstream/candidate Apple SOCKS fixture and bounded public-question, no-fallback attended diagnostic; retain stock phone egress and resolver privacy.
- Evidence: tools/tests/restore-dns/run.py passed the same 8 cases on both versions, including 2 transports and silence versus explicit refusal. test_attended.py passed 23 socketpair/classification checks. Corrected a fixture-only Python timeout portability mismatch and an incorrect initializer call before reruns. See evidence/PASSTHROUGH-RESTORE-DNS.md.
- Blockers: The first unresolved physical DNS boundary is a reply from the chosen resolver after relay admission. No carrier DNS server, interface or system resolver was observed; no DoH substitution or physical connectivity claim.
- Next: Repeat the offline commands on the integrated revision. With approval, run the phone-role diagnostic, independently test system resolution, controlled HTTPS and phone cellular counters, disconnect and compare prior state. Offline rollback is to revert these fixture and documentation changes.

## 2026-12-20 · R1.1 · Engine restore · main · done
- Work: Tighten the existing staging path after helper-owner review. Require both directories to be owner-only root directories and never recursively remove a collision in the Topspot build.
- Evidence: Six synthetic file metadata assertions passed; the two real unprivileged child cycles passed again. The original Passthrough target rebuilt arm64 after factoring its shared staging source.
- Blockers: This is not an actual privileged install, staging or connection result.
- Next: Repeat the packaged-helper tests on the integrated source. Revert the engine with its associated target wiring to roll back.

## 2026-12-20 · R1.1 · Passthrough integration · main · active
- Work: Restored the bounded response check against the selected resolver after the real child starts and macOS elects its service. Previous intermediate wiring checked election only. An exception still unwinds the owned engine. Corrected the handoff test’s synthetic manifest to the package’s actual macOS 14 deployment floor.
- Evidence: Code inspection showed the previous helper called verifyResolverResponse, while the initial restore did not. The new injected three-outcome harness checks order, early stop and propagation. The old handoff test previously targeted macOS 12 and failed compilation against Duration, unlike the actual app.
- Blockers: A returned root-SOA packet is not proof of ordinary name resolution. No real selected-resolver answer or physical system-wide request has been observed.
- Next: Repeat the engine child and mux fixtures, clean-build the direct app, and do not authorize installation or routing from these fixtures.

## 2026-12-20 · R1.1 · Passthrough integration · main · active
- Work: Preserve known route inventory and selected-DNS failures as fixed labels rather than collapsing everything to an unidentified error. New stage labels never forward command text, paths or arbitrary NSError details. Updated stale recording doubles in the Mac removal fixture; a rejected peer must make zero route requests.
- Evidence: The previous helper converted every start error to the same generic message and the previous removal harness failed to compile after native Connect was added. Tested fixed stage mapping with sensitive synthetic strings; exercised real child startup in a socketpair, fake helper cleanup and unavailable/available peer paths.
- Blockers: Runtime failures on a real signed installation remain to be measured.
- Next: Compile these reviewed labels into both Mac products and publish the final build and physical verification matrix. If needed revert this diagnostic-only change without removing the previous DNS gating fix.

## 2026-12-20 · R1.1 · Passthrough integration · main · blocked
- Work: Consolidated all six restore lanes, preserved the original app's selected-resolver readiness gate, corrected stale handoff/removal test fixtures, documented modified upstream components and separated the tested direct and standard Mac profiles. Updated the homepage, roadmap, design, operator guide, evidence map and handoff.
- Evidence: Fresh unsigned Apple target builds and actual generated/linked helper membership; 809 Swift package tests; real embedded child on a private socketpair; compared actual loopback DNS forwarding on original/candidate (8 each), 23 stage tests, 66 coexistence assertions, 12 local SOCKS admissions and checked teardown/handoff fixtures. See evidence/PASSTHROUGH-RESTORE-HANDOFF.md for what each did and did not exercise.
- Blockers: No approved signed install/activation on this candidate, no real system DNS + unproxied known-body HTTPS and independently corroborated phone cellular egress, and no observed live cleanup. Generic iOS SDK compile is not a simulator or device execution.
- Next: With separate owner authorization for the exact build, meet the physical gates in the handoff and retain stage-level evidence rather than relaxing checks. Code rollback is a reviewed revert of restore changes; no installed product or system state changed during this run.

## 2026-12-20 · R1.1 · DNS coordination · main · active
- Work: Investigate selected-resolver readiness on restored routing at a445a34.
- Evidence: Confirmed one UDP SOA request per resolver. Parallel scopes: helper probe, parser fixtures, phone forwarding, activation deadlines and local UDP harness.
- Blockers: Earlier device timeout not diagnosed.
- Next: Exercise the unchanged and revised gate against local responders.

## 2026-12-20 · R1.1 · DNS coordination · main · blocked
- Work: Retry DNS startup on the selected resolver; recheck routes and forwarding before success.
- Evidence: Linux Swift 6.4.3: 86 coexistence assertions, six loopback scenarios and 23 diagnostic checks passed. See [baseline comparison](../evidence/DNS-STARTUP-AUDIT.md).
- Blockers: Updated Mac target and physical cellular DNS still unverified.
- Next: Run python3 tools/tests/dns-startup/run.py on macOS and follow the signed direct test handoff. Revert the readiness change for rollback.

## 2026-12-20 · R1.1 · Mac route election · fix/mac-route-election-26713f4 · active
- Work: Investigate the protected-row comparison after disassociation; recover local election and receipt changes on the restored engine.
- Evidence: A passive observer counted five protected rows while associated and seven without Wi-Fi association. The new IPv4 link rows had /4 and /32 lengths. The observer lost its baseline during a partial installation. No exact failing prefix is established.
- Blockers: Physical Connect stopped on a route mismatch. Prefix lengths alone do not justify an exemption.
- Next: Replay the exact local multicast and limited-broadcast scope transition in fixtures, test negative cases and preserve all other routing protections.

## 2026-12-20 · R1.1 · Mac route election · fix/mac-route-election-26713f4 · blocked
- Work: Limit scope transition handling to two IPv4 direct-link prefixes. Require the original VPN's scoped row and unique usable replacement. Preserve split DNS, VPN unicast and failure checks.
- Evidence: Before the change, the synthetic scope transition failed with CoexistenceIssue.changed. Afterward python3 tools/test-native-coexistence.py passed 115 assertions, route orchestration passed 56 checks, and six DNS cases passed. The signed direct Mac build succeeded.
- Blockers: The precise failing physical route, multicast forwarding behavior, cellular DNS and end-to-end application traffic remain unverified.
- Next: Run an attended no-AP test with the same VPN, capture redacted row classes, and verify DNS, ordinary HTTPS and restoration. Revert this commit for the prior policy.

## 2026-12-20 · W1.2 · Peer startup · fix/mac-route-election-26713f4 · active
- Work: Isolate peer establishment in PeerWiFiLink and pending-links replay on 99a47b1.
- Evidence: Mac registered Bonjour; both peers missed readiness, including in forced mode. Bluetooth routed probe passed separately.
- Blockers: No physical iPhone exposed by xcdevice. Discovery versus connection failure unresolved.
- Next: Replay absent browse results and check bounded session-specific resolution. Preserve authentication and path gates.

## 2026-12-20 · W1.2 · Peer startup · fix/mac-route-election-26713f4 · blocked
- Work: Publish an ephemeral session-derived instance and resolve it after two seconds without a dial. Keep TXT browsing, limits, path validation and authentication. Add phone dial and failure markers.
- Evidence: sh tools/tests/topspot-network/pending-links/test.sh went from two failed assertions to zero across nine scenarios. 24 focused peer tests passed. Signed Mac and phone builds verified; Mac installed and launched.
- Blockers: Xcode CoreDevice plugin load failure, first-launch status 69. No phone deployment or physical P2P proof. Silent browsing is a hypothesis.
- Next: Complete Xcode setup, run xcrun devicectl list devices, deploy matching phone app and check forced peer-only connection with phone foreground and Mac disassociated. Compare peerBrowseDial/peerDirectDial, pathAccepted, routed probe and restoration. Restore prior Mac bundle to roll back.

## 2026-12-20 · R1.1 · Peer DNS · fix/mac-route-election-26713f4 · active
- Work: Diagnose selected resolver failure after peer establishment on the local W1.2 build.
- Evidence: Phone accepted peer and Mac reported ready on AWDL. No proof of ordinary browsing.
- Blockers: No attended retest during investigation.
- Next: Trace resolver selection and test startup using isolated fixtures.

## 2026-12-20 · R1.1 · Peer DNS · fix/mac-route-election-26713f4 · blocked
- Work: Extend selected VPN DNS response budget to six seconds, retry later within each server budget and distinguish the VPN failure from the relay. No alternate resolver.
- Evidence: System resolver recorded repeated VPN SERVFAIL during peer session. Recovery fixture failed after four probes before change and passed on fifth after. Eight DNS scenarios, 115 coexistence assertions and two unprivileged child starts passed. Signed Mac app installed and launched.
- Blockers: Persistent upstream failure remains a hard stop. No attended route test.
- Next: Force peer without infrastructure association; check selected DNS, ordinary browsing and restoration. Restore previous Mac bundle for rollback.

## 2026-12-20 · W1.2 · Peer startup · fix/mac-route-election-26713f4 · paused
- Work: Allow fixed peer dial and failure labels through trace filtering.
- Evidence: Peer accepted on hardware. Marker test failed before change; 35 focused tests and nine replay scenarios passed after. Signed phone diagnostic build not deployed.
- Blockers: Existing phone trace cannot distinguish browse and direct dial. Peer establishment is not proof of routed internet.
- Next: Compare forced peer session to automatic selection after resolver recovery. Previous phone build remains compatible.

## 2026-12-20 · R1.1 · Relay isolation · fix/mac-route-election-26713f4 · active
- Work: Separate direct phone DNS from VPN forwarding with no system route changes.
- Evidence: Longer startup retry did not resolve physical failure.
- Blockers: No live route or access point changes authorized for this run.
- Next: Test the authenticated relay only and inspect VPN ownership.

## 2026-12-20 · R1.1 · Relay isolation · fix/mac-route-election-26713f4 · paused
- Work: Used a separate signed relay-only Mac build with routing compiled out and a loopback bridge limited to fixed verifier questions over the paired phone. No installed app replacement or resolver assignment.
- Evidence: Physical phone, peer-only. The native verifier accepted 16 consecutive root authority checks, then 10 consecutive address checks in a separate run suppressing the authority query. Each run ended with a separate successful HTTPS request by name. An earlier spaced run stalled after four passes. Bluetooth comparison passed eight spaced checks. Numeric IPv4 and phone resolver timed out in comparison runs; the phone resolver succeeded once. Resolver comparisons do not establish a carrier restriction.
- Blockers: The diagnostic IPv6 resolver is not the system VPN resolver. Native helper launch count remained unchanged. No system DNS, no-access-point or sustained idle acceptance claimed.
- Next: Isolate peer idle gaps and phone resolver address-family selection. Keep VPN ownership and private suffix protections. No live changes to roll back.

## 2026-12-20 · R1.1 · DNS integration · fix/mac-route-election-26713f4 · active
- Work: Integrate the tested IPv6 resolver as an explicit choice in the direct Mac build. Keep VPN precedence, private DNS rules and the phone default. Use isolated SSD copies for implementation and review.
- Evidence: Prior peer-only comparison supports this specific resolver, not a general address-family diagnosis.
- Blockers: Physical VPN DNS and intermittent peer loss remain open. No live routing changes planned.
- Next: Check the real selection, publication and verification paths against ordinary, absent and VPN DNS; sign and compare the installed bundle.

## 2026-12-20 · R1.1 · DNS integration · fix/mac-route-election-26713f4 · active
- Work: Integrated the Advanced setting, Boolean XPC start request, helper selection policy and loopback coverage. Preserve VPN primary and split DNS. No provider fallback or changes to phone policy.
- Evidence: On the prior Mac build the ordinary policy fixture could only select the phone placeholder. The helper exit double also failed compilation after receipt tracking; updated its interface. Reviewed changes against c692a37.
- Blockers: The development Mac has no push credential. Combined prior local work on the same base in a separate authenticated checkout, excluding generated package lock changes and private signing information. No live activation.
- Next: Run python3 tools/test-native-coexistence.py, python3 tools/tests/dns-startup/run.py, the IPC and child fixtures and Apple build checks. Restore the prior signed bundle for rollback.

## 2026-12-20 · W1.2 · Trace integration · fix/mac-route-election-26713f4 · active
- Work: Check every new peer marker at report screening as well as recording. Keep the existing privacy filter.
- Evidence: Review of 8852dc4 found a disallowed separator in peer failure markers. Routing, DNS and signed IPC review found no blocker. Unsigned Mac, simulator and iPhoneOS builds passed.
- Blockers: Physical peer liveness after idle is not established.
- Next: Reproduce the screening failure, update the fixed labels at both ends and re-run Trace and Peer tests.

## 2026-12-20 · W1.2 · Trace integration · fix/mac-route-election-26713f4 · active
- Work: Matched the phone emitter and recorder on dash-separated names and checked all eight failure labels through report screening.
- Evidence: The prior build ran one focused screening test and failed one assertion: two sample markers were rejected. The revised test checks the complete marker list.
- Blockers: The revised source needs an Apple rebuild and test run.
- Next: Run swift test --package-path Packages/TopspotCore --filter 'Trace|Peer' and the unsigned Apple gate before signing.

## 2026-12-20 · W1.2 · Trace integration · fix/mac-route-election-26713f4 · done
- Work: Reviewed the revised fixed names and ran the full portable suite against an archive of 70689c4.
- Evidence: swift test --package-path Packages/TopspotCore --jobs 4 --skip-update passed 809 distinct XCTest cases on Linux, including 122 Trace or Peer cases and the previously failing export assertion. An unrelated zero-test suite in the earlier Mac log was not a failure: counting actual case results confirmed 122 distinct passes on 8852dc4 before the revised assertion.
- Blockers: None for trace screening. This does not establish physical peer stability.
- Next: For a future marker change run swift test --package-path Packages/TopspotCore --filter TraceTests and keep the screening filter intact.

## 2026-12-20 · R1.1 · DNS integration · fix/mac-route-election-26713f4 · blocked
- Work: Checked VPN precedence, loopback DNS, helper IPC and Apple builds without starting system routing.
- Evidence: At 8852dc4, 163 policy assertions, 11 DNS scenarios, 56 lifecycle checks and 484 presentation combinations passed. A read-only snapshot produced the same VPN default servers and search suffixes with the setting on and off. The routing sources were unchanged at 70689c4; unsigned Mac, simulator and device SDK gates passed there. Independent review found no release blocker.
- Blockers: Build host disconnected while signing. Signed product, installation, and ordinary Mac DNS through the relay are not verified. No push yet.
- Next: Reconnect the build host, inspect the signed build result and run codesign --verify --deep --strict on the product. Compare identity and entitlements before replacing the idle app; retain the prior signed bundle for rollback. Verify launch and unchanged network settings before pushing.

## 2026-12-20 · R1.1 · Relay egress · fix/mac-route-election-26713f4 · paused
- Work: Compared the previous installation’s peer, helper, browser and VPN events. Tested the remaining phone relay through its local listener without installing system routes.
- Evidence: The helper reported resolver success. Browser IPv4 stalls preceded the VPN stop. Helper cleanup followed that stop by less than a second; the peer connection closed later. Two literal IPv4 destinations timed out before a SOCKS connect reply. Two literal IPv6 destinations and a hostname completed TLS on the same listener.
- Blockers: The helper failure text combines multiple causes. The phone-side reason for the IPv4 stalls is unknown. The listener test after the peer closed was not forced peer Wi-Fi.
- Next: With system routing off, compare numeric TCP connect states on the phone’s cellular path and the matching SOCKS replies on a forced peer link. Keep VPN ownership and local-destination safeguards intact.

## 2026-12-20 · R1.1 · DNS integration · fix/mac-route-election-26713f4 · done
- Work: Reconnected the build host, repeated the signed build after the incomplete command record, and installed 70689c4 after checking the old helper was stopped and no local client was connected.
- Evidence: The rebuild succeeded. All ten Mac gate groups passed, including 163 policy assertions, 11 loopback cases, 122 trace and peer tests and 56 lifecycle checks. Verified signature, identities, entitlements, embedded job, resolver selection code, installed bundle bytes and relaunch. DNS snapshot and helper run count were unchanged across installation. Ordinary Wi-Fi HTTPS returned 200.
- Blockers: No live routing on the new build. The opt-in was correctly inactive in a replay of the current VPN-owned DNS configuration. It does not repair IPv4 egress.
- Next: Run python3 tools/test-native-coexistence.py for policy regression checks. For rollback, quit while idle and restore the retained signed bundle. Keep system-wide acceptance open pending the separate egress test.

## 2026-12-20 · R1.1 · Relay egress · fix/mac-route-election-26713f4 · active
- Work: Isolate strict cellular numeric IPv4 versus IPv6 before changing phone dialing. Trace the helper status lost on renewal.
- Evidence: At bb07a3b, direct IPv4 requests through the previous phone relay stalled before a SOCKS reply while IPv6 TLS completed. The Mac renewal catch discards the helper failure label.
- Blockers: The phone-side reason is unknown. A new signed install alone does not prove a website loads.
- Next: Compare native endpoint forms on the same phone; run the route lifecycle fixture against renewal failure with a fixed safe reason. Preserve rollback builds and existing route protections.

## 2026-12-20 · R1.1 · Relay egress · fix/mac-route-election-26713f4 · active
- Work: Separate endpoint selection from the Mac helper. Compare the same numeric IPv4 target using a cellular type constraint and a concrete cellular interface from the cellular monitor. Keep the diagnostic build out of the repository.
- Evidence: Before the change, forced peer HTTPS worked by name and IPv6 but two numeric IPv4 connects stalled before a SOCKS reply. On the phone alone, the interface-bound connection became ready over IPv6 twice in under 300 ms; the type-only, explicit IP-version and numeric name variants timed out both times. The Mac fixture passed 63 checks with the candidate renewal reporting change.
- Blockers: Connection readiness is not an HTTP response. The earlier generic route renewal error does not identify the lost invariant. No live route changes during isolation.
- Next: Replay production DNS and numeric TLS over forced peer Wi-Fi and verify idle recovery, then separately verify ordinary application traffic with the VPN intact. Keep the signed pre-change builds for rollback.

## 2026-12-20 · R1.1 · Relay egress · fix/mac-route-election-26713f4 · active
- Work: Bind new strict TCP and UDP connections to a concrete cellular interface on a satisfied cellular path. Use only the cellular type when there is no usable interface. Forget stale monitor state on stop and path loss. Display allowlisted helper renewal failure reasons without changing protection or cleanup policy.
- Evidence: On the integrated source, 809 distinct portable XCTest cases, 63 controlled route checks, eight Mac egress tests and eight local DNS/UDP paths passed. The signed phone build contains the cellular monitor change and no diagnostic test entry point. The earlier phone diagnostic timed out for numeric IPv4 with a type-only constraint even though hostname TLS succeeded over the isolated peer.
- Blockers: System-wide routing, renewal under VPN churn, sustained peer traffic and disconnect restoration still require device acceptance. The timer review did not establish a cause for the earlier intermittent stalls.
- Next: Run python3 tools/tests/restore-dns/run.py --revision candidate on macOS, then test real DNS answers followed by certificate-verified HTTPS to the returned IPv4 address, including after idle. Restore the earlier signed apps while idle to roll back.

## 2026-12-20 · R1.1 · Relay egress · fix/mac-route-election-26713f4 · active
- Work: Continued the strict cellular relay trial from bc8979a. Built the direct Mac app in the logged-in session after remote signing failed. Verified identity, helper and entitlements and compared the installed files with the signed product. Retained the prior bundle.
- Evidence: The three unsigned Apple targets, 809 distinct portable cases, nine local Mac test groups and 122 selected peer-related cases passed. Physical forced peer Wi-Fi with the updated phone and an isolated Mac client passed two numeric IPv4, IPv6 and hostname HTTPS controls on first use. In a separate DNS-first trial both explicit resolver families returned matching A records, followed by verified HTTPS and expected content through the relay. The device resolver trial timed out. These are not system DNS checks.
- Blockers: Repeated greetings stalled even without DNS. Four earlier peer connections ended near ten seconds, but another lasted longer. One DNS-first run stopped on changed resolver inventory; the OS reported a network change. No routing helper start, system proxy change or loss of the Wi-Fi default route was observed. Ordinary direct HTTPS passed afterward; that run did not prove exact DNS restoration.
- Next: Compare paced and idle requests with the same resolver, check per-link closure reasons and verify unchanged networking. Do not change VPN precedence. Roll back with the retained signed apps only while idle.

## 2026-12-20 · R1.1 · Relay egress · fix/mac-route-election-26713f4 · active
- Work: Compared DNS over Bluetooth and peer Wi-Fi on the signed phone build from bc8979a. Used an isolated Mac build with routing excluded and temporary local diagnostics.
- Evidence: Bluetooth returned a matching answer from the explicit control resolver but timed out through the device resolver over UDP and TCP. In a paced peer run all 108 submitted writes completed locally; the Mac then received a reset on the established peer path. Control accepted the next proposal.
- Blockers: The reset source is not yet known. The peer trial also failed the immediate network snapshot check. A subsequent check matched the original DNS, default interface and helper launch count, with system SOCKS off and ordinary HTTPS working.
- Next: Correlate the first phone-side link event with the Mac reset, classify device resolvers without recording addresses and repeat the isolated trials. Retain the previous signed apps for rollback.

## 2026-12-21 · R1.1 · Relay egress · fix/mac-route-election-26713f4 · active
- Work: Resumed isolated testing from bc8979a with private instrumentation on both endpoints. No route takeover.
- Evidence: The phone received A, AAAA and SOA results using its system resolver scoped to cellular. Its only enumerated default resolver was private IPv4. Direct UDP and TCP through the relay timed out; the established phone path was rejected as unavailable before the control session ended. Restoration checks passed.
- Blockers: Need to distinguish discovery lifetime from transport loss and test the scoped API through the relay itself. No system-wide acceptance.
- Next: Compare explicit-resolver traffic and peer discovery lifetime. Preserve the paired signed apps for rollback; never relax the path gate.

## 2026-12-21 · R1.1 · Relay egress · fix/mac-route-election-26713f4 · active
- Work: From 7cd8e49, added a cellular-scoped system resolver for redirected UDP and TCP DNS, including interface retirement, input bounds and backpressure. Explicit resolvers, VPN precedence, pairing and peer acceptance are unchanged. Corrected the initial compile errors in the start result and test wire bytes.
- Evidence: The initial slow-reader replay admitted 12 queries instead of eight and held one session after EOF. The revised isolated Mac suite passed 19 egress tests. A separate Mac-only control using a real system resolver on the ordinary interface with in-memory SOCKS framing matched 32 UDP and 32 TCP responses, including A, AAAA, root SOA and HTTPS. Eight local restore-DNS paths, gateway handoff and nine pending-link cases passed. The signed iOS app built without QA launch flags.
- Blockers: A locked phone prevented paired acceptance. The resolver inventory changed between observations even while the routing helper stayed idle. No live routing or DNS setting was changed.
- Next: Run the isolated command-5 and TCP tests on an unlocked phone, then repeat HTTPS after idle. Compare scoped peer dialing and discovery retention separately. Keep the previous signed apps for rollback.

## 2026-12-21 · R1.1 · Relay egress · fix/mac-route-election-26713f4 · active
- Work: Check service targets in both SVCB modes and reject late DNS work from a session retired during interface selection. Recheck session ownership and the monitored interface together before enqueueing a query.
- Evidence: The original parser admitted disallowed service targets. A paused old session submitted one query after restart. Both regression tests now pass, including a live replacement session. All 21 egress cases passed on the Mac. A separate run with two system-resolver controls passed 23 tests and matched 32 responses per SOCKS transport. Eight local DNS paths, the gateway handoff and nine pending-link scenarios passed against the same source. The signed phone build and an instrumented copy passed signature and source checks.
- Blockers: A locked phone and a temporary developer connection timeout interrupted the paired check before installation. The resolver snapshots differed only in the ordering of the same VPN blocks. The Mac default interface, helper run count and proxy setting were unchanged.
- Next: Check the signed test build on an unlocked phone. Require phone DNS and verified HTTPS on forced peer Wi-Fi, repeat after idle, and compare both endpoints on any stall. Do not infer system-wide routing from this probe.

## 2026-12-21 · R1.1 · Relay egress · fix/mac-route-election-26713f4 · active
- Work: Tested the DNS changes from 7de9184 in a signed, instrumented phone build with a routing-disabled Mac client. Claimed peer discovery lifetime in PeerWiFiLink.swift and the pending-links harness. Keep the original peer interface and all trust and path checks.
- Evidence: Wireless device access returned after unlock. Both redirected DNS transports matched A and root SOA. Eleven verified HTTPS loads succeeded before the greeting stalled after five idle seconds. A separate eight-second idle trial passed 13 of 16 checks. Changing interface pinning alone also passed only 13 of 16. Keeping discovery open with the original pin passed 16 of 16, including HTTPS after eight, twelve and fifteen idle seconds. The Mac helper stayed idle and the original network settings were restored.
- Blockers: This comparison used test launch flags. It does not establish the normal build, background operation or system routing. No infrastructure Wi-Fi disconnection was required.
- Next: Repeat the retention test. Bind discovery lifetime to the accepted link, cover teardown, late callbacks and replacement, then test a signed build without the experimental switch. Retain the previous signed app for rollback.

## 2026-12-21 · R1.1 · Relay egress · fix/mac-route-election-26713f4 · active
- Work: Starting at b3a6c20, transfer the detached discovery browser to the authenticated peer link, clear its callbacks and release it on shutdown or deallocation. A missing handoff consumer cancels the link. Kept the original interface pin, trust checks and timers. Expanded the pending-links replay.
- Evidence: A second isolated instrumented run passed all 16 checks with exact resolver restoration, including 12 certificate-checked page loads. The new replay failed ten assertions against the previous dialer, then passed all 12 scenarios. It uses the real dialer but a simulated connection. On the Mac, 122 distinct peer and trace tests passed. Independent review found no blocker. The signed iOS build contains the new browser lifetime and cellular resolver code without test launch flags. Resolved package revisions matched the previous signed build.
- Blockers: The phone locked again before the normal signed build could be installed and tested. Instrumented foreground trials are not proof of the normal app, background continuity or routing.
- Next: On an unlocked phone, install the signed build, start sharing and rerun isolated peer DNS, mixed traffic and idle checks. Preserve the prior signed build and compare the Mac network state before and after.

## 2026-12-21 · R1.1 · Relay egress · fix/mac-route-election-26713f4 · blocked
- Work: Installed the signed phone build from 371ab6a wirelessly and launched without diagnostic switches. Tested from the isolated Mac client with ordinary Wi-Fi connected and system routing disabled.
- Evidence: Installation readback and a live phone process were confirmed. Three attempts each reached Bluetooth authentication and timed out. None reached the data path. All closed the isolated listener and passed network restoration checks.
- Blockers: Launching the normal app does not start sharing. The phone gateway state was not observed. These runs neither verify nor disprove the peer discovery change.
- Next: Confirm the gateway is running via the phone Start button, then retry the mixed and idle tests. If already running, inspect the control exchange before attempting any new pairing. Preserve the previous signed build for rollback.

## 2026-12-21 · R1.1 · Relay egress · fix/mac-route-election-26713f4 · done
- Work: After the owner tapped Start on the signed phone build from 371ab6a, the isolated Mac client authenticated and selected peer Wi-Fi in three fresh sessions. No re-pairing or diagnostic phone switches. Infrastructure Wi-Fi stayed connected. The Mac test client had system routing disabled.
- Evidence: Spaced traffic passed 16/16, mixed traffic 19/19 and a longer pause 13/13. The 48 checks comprised 12 matching DNS responses (A and root SOA over command 5 and TCP), 30 page loads using an IPv4 answer from the phone with certificate, HTTP 200 and body verification, and six additional HTTPS probes by hostname and numeric IPv4 and IPv6. The last session loaded two pages after 45 seconds without application requests.
- Teardown: Each peer connection closed at the client’s request after the last check. All three listeners closed, the raw resolver snapshots matched, the Wi-Fi default route and proxy settings were unchanged and the routing helper did not start.
- Blockers: No independent carrier attribution, phone background test, access-point removal, QUIC or ordinary Mac system routing. The isolated result does not complete either parent gate.
- Next: Only with approval for live routing, follow docs/NATIVE-MAC-CHECK.md on the signed direct Mac app. Check ordinary DNS and HTTPS without proxy flags, VPN exclusions, then Disconnect and compare network state. Keep the prior signed builds for rollback.

## 2026-12-21 · R1.1 · Routed follow-up · fix/mac-route-election-26713f4 · active
- Work: Record the physical result and begin separate work on Mac health and phone labels, iOS background transitions, Live Activity visuals, VPN coexistence, upload and loaded latency.
- Evidence: Local monitor: two matching HTTP 200 responses using the new tunnel source. Private name still resolved when ping failed. Later baseline and direct HTTPS restored. Seven membership and 18 system-probe fixtures passed.
- Blockers: Foreground only. VPN continuity failed and no controlled before/after performance comparison yet.
- Next: Test failure and recovery with isolated fixtures, then build both Apple targets. Retain the prior signed builds for rollback.

## 2026-12-21 · R1.1 · Routed follow-up · fix/mac-route-election-26713f4 · done
- Work: Add recurring routed checks and a shorter menu with local phone names. Handle finite iPhone transfer completion and foreground recovery. Refresh the Live Activity. Protect VPN DNS route selection, preserve batching on reads and avoid aborting a draining stream on late credit.
- Evidence: Unsigned direct Mac and iOS builds including helper and widget succeeded. 589 portable core tests, 484 menu combinations, 64 route checks, 177 coexistence assertions, eight activity fixtures and both mux tests passed. Twelve repeated loopback upload runs passed after a failure before the fix. Independent review caught an ambiguous activity counter; a failing regression now passes by ending the extension on any new connection.
- Blockers: No new signed install, device rendering, sustained background result, VPN reachability result or new throughput measurement. Protected DNS redirection was reproduced in a fixture, not established as the private outage cause.
- Next: With local recovery available, compare the signed builds with the foreground baseline, including app switches, private peer reachability under load and restoration after Disconnect. See evidence/FOREGROUND-ROUTING.md.

## 2026-12-21 · R1.1 · integration · fix/mac-route-election-26713f4 · active
- Work: Check a user-started video-only PiP monitor and the direct Mac helper at 9796b84. Preserve the standard phone build.
- Evidence: The Mac network monitor paused when only tunnel interfaces remained. This matches the upstream Darwin interface filter.
- Blockers: Devicectl lists the paired phone as unavailable. No live routing changes.
- Next: Exercise a narrow compatibility lease and music-safe monitor with isolated tests, then build both apps.
## 2026-12-21 · R1.1 · integration · fix/mac-route-election-26713f4 · paused
- Work: Over 9796b84, added opt-in direct phone PiP, a Pocket Mode handoff and local background sample accounting. Added passive ordinary-address classification. Rejected wrong-interface DNS and missing or reused tunnel identity. Excluded experimental link creation from normal builds.
- Evidence: Linux passed the monitor and production transition harness, seven source checks, eight activity fixtures, Pocket Mode, lifecycle, mux handoff, lease and pipe checks, four routing gates and 197 coexistence assertions. Reproduced a stale gateway-mux fixture on base and candidate; corrected the double and checked for stale return warnings. Correction: the earlier network-down report does not establish which interfaces remained or why the VPN stopped. See evidence/RELAY-DISPLAY.md.
- Blockers: Apple SDK build unresolved and device work paused. No installation, music, locked relay, Tailscale or speed claim. Independent review and crash cleanup proof pending before any privileged experiment.
- Next: Rerun bash tools/tests/relay-display/test.sh and python3 tools/test-native-coexistence.py. After device authorization, generate isolated builds with the experimental link disabled and compare real requests against the previous signed baseline. Keep the prior installs for rollback.

## 2026-12-22 · R1.1 · integration · fix/mac-route-election-26713f4 · active
- Work: Freeze the iOS display, lifecycle, routing helper, specs and fixtures above 9796b84 for a six-part read-only code review. No release or deployment.
- Evidence: Swift was not on the initial PATH. Re-ran relay-display and VPN-link tests with Swift 6.4.3 on Linux; both passed. Seven relay source checks, seven progress guards and 197 coexistence assertions passed. The staged patch matched the saved review snapshot before this log update.
- Blockers: Independent findings, Apple compilation and hardware validation are outstanding.
- Next: Verify the published review head, collect each review with file and line evidence and reproduce actionable defects in isolation. Keep experimental link creation disabled and leave installed builds unchanged.

## 2026-12-22 · R1.1 · Dot integration · dot/topspot-r11-fixes-adcc5b1 · active
- Work: Claim six offline reliability lanes and shared integration records, preserving the base and main.
- Evidence: Confirmed base adcc5b1 and tracked TrafficPiP blob ada8cce against the pinned source.
- Blockers: No Apple SDK or physical testing authorized in this round.
- Next: Run baseline regression cases, isolate focused fixes and integrate portable evidence.

## 2026-12-22 · R1.1 · Dot integration · dot/topspot-r11-fixes-adcc5b1 · active
- Work: Integrate separate phone metadata paths and build membership checks, preserving each profile’s intended modes.
- Evidence: Shared output reproduced on adcc5b1. On Linux, 22 build-tooling checks and seven progress guards passed; the Swift 6.2.4 compiler builds the isolated fixtures.
- Blockers: Actual XcodeGen generation, Apple SDK compilation and device checks remain unsupported on this runner.
- Next: Integrate PiP, Pocket Mode, diagnostics, helper ownership and independent tests. Revert this commit to undo the plist split.

## 2026-12-22 · R1.1 · Dot integration · dot/topspot-r11-fixes-adcc5b1 · done
- Work: Integrated isolated lifecycle and diagnostics lanes, guarded experimental lease ownership, and added independent audio, counter and resolved-build fixtures. Kept the experiment off. Split the DNS fixture packet construction into typed appends to unblock the Swift 6.2.4 checker without changing bytes.
- Evidence: On Linux, 815 package tests, 197 coexistence assertions, the selected phone and helper regressions, 22 build-tooling checks and seven progress fixtures passed. The Swift parser accepted both phone flags and the Darwin-conditional helper. See evidence/RELAY-DISPLAY.md.
- Blockers: Apple SDK compile and signed/runtime behavior not verified. Darwin name-based checks and mutation are not atomic; keep the lease disabled. No device, music, background transfer or real routing acceptance.
- Next: Run python3 tools/apple-smoke.py --device-sdk on a macOS runner. Request approval before physical checks. Revert these branch-only commits to undo the candidate; main and the review pin were not targeted.

## 2026-12-23 · R1.1 · Dot integration · dot/topspot-polish-3e3a450 · active
- Work: Claim a focused native phone and Mac polish and correctness pass. Isolate each owner and reserve an independent integrated review.
- Evidence: Fetched 3e3a4502370b8e35f5050ac283ff394469937402 from the prior follow-up branch; gateway view blob matches 119a790da542d0036f6a3e3ef0da0fa59bbe8ef6.
- Blockers: Apple SDK and rendered views are not established in the isolated runner. No personal devices or live route testing.
- Next: Run portable regression baselines, then integrate bounded changes with red-to-green evidence.

## 2026-12-23 · R1.1 · Dot integration · dot/topspot-polish-3e3a450 · active
- Work: Integrated distinct iPhone and Mac UI, Live Activity, Mac handoff and recovery, and Auto demand changes. Preserve independent safety and consent gates.
- Evidence: 815 Swift tests and 197 coexistence assertions passed on the pinned baseline; targeted shipping-code fixtures reproduced the reported defects and are green in their isolated lanes. See evidence/NATIVE-POLISH.md.
- Blockers: The isolated Linux runner cannot build or render Apple UI. Full aggregate and independent acceptance pending.
- Next: Review the frozen application diff before any functional push, resolve actionable findings, rerun portable tests and verify the authorized ref.

## 2026-12-23 · R1.1 · Dot integration · dot/topspot-polish-3e3a450 · active
- Work: Resolve independent review findings in both native apps. Gate all Mac Connect effects while removal is pending, preserve retained handoff on Retry, notify on retry eligibility changes, and measure iPhone display rates within a fresh data scope.
- Evidence: The first integration passed 817 Swift tests and 197 routing checks. New inert regressions reproduced the inverse removal race, route retirement during held handoff, stale eligibility, and stale or cross-scope iPhone rates. Owners reran the repaired paths.
- Blockers: Only isolated logic, profile settings and syntax are accessible here. No Apple SDK type checking or UI rendering.
- Next: Independently recheck this exact revision and rerun aggregate and profile checks. Publish only the reviewed final tree to the return branch.

## 2026-12-23 · R1.1 · Dot integration · dot/topspot-polish-3e3a450 · done
- Work: Finish the native app polish and resolve findings in helper removal, held handoff retry and iPhone rate freshness; keep the Standard and Direct policies separate.
- Evidence: Exact corrective source tree passed 817 Swift package tests, 197 coexistence assertions and all 21 additional portable entry points. Independent recheck passed held-handoff and iPhone rate replays and Apple-target syntax. See evidence/NATIVE-POLISH.md.
- Blockers: Apple SDK type checking, signed builds, simulator rendering, VoiceOver, radio, real routing and device power behavior remain unverified; no private device or network changes.
- Next: Run python3 tools/apple-smoke.py --device-sdk on an isolated Apple runner, then separately authorize physical verification. Use 3e3a450 for a source rollback.

## 2026-12-23 · R1.1 · Dot integration · dot/topspot-refine-592b5ca · active
- Work: Claim native refinement with distinct owners and independent frozen review.
- Evidence: Fetched 592b5caac32b813a3e61ff965df46b62ffc25924; Mac menu blob f68c6463c27a33a96dc412aa6919b8161b31e990.
- Blockers: Linux only; Apple SDK type checks, rendering and device behavior are unverified.
- Next: Run the native-polish portable baseline, then address verified findings; use the pinned base for a source rollback.

## 2026-12-23 · R1.1 · Dot integration · dot/topspot-refine-592b5ca · active
- Work: Establish the baseline first, keep app/controller ownership separate and isolate each candidate.
- Evidence: Swift 6.2.4 on Linux: 817 package tests, 21 other portable entry points (including 197 coexistence assertions), and syntax parses of four Apple profile configurations passed.
- Blockers: Apple SDK builds, rendering and physical checks remain unverified.
- Next: Complete focused fail-first regressions, inspect integrated ownership and pass the frozen source to independent review.

## 2026-12-23 · R1.1 · Dot integration · dot/topspot-refine-592b5ca · active
- Work: Integrate disjoint changes to pairing presentation, rate continuity, stale cable watcher events, Auto delay provenance and actual project selection for unsigned builds.
- Evidence: Inert before/after fixtures reproduced expired/answered prompts, suspension/reset rates, direct PiP retirement, stale USB callbacks and old-delay promotions; separate profile fixtures verified the new build command matrix.
- Blockers: Independent review and full integrated checks pending; no Apple SDK on this executor.
- Next: Review frozen sources, fix blockers with original owners, and publish only verified changes to this branch.

## 2026-12-23 · R1.1 · Dot integration · dot/topspot-refine-592b5ca · active
- Work: Correct iPhone pairing instructions for a Mac that already has a paired phone; show the Advanced path as well as the first-use action.
- Evidence: Independent review traced the real action labels on a fresh and already paired Mac. The first integrated tree passed 818 package tests, 22 other portable checks and five Apple-target syntax parses.
- Blockers: Final recheck pending; no Apple SDK compile or rendering.
- Next: Rerun exact portable gates, independently verify the correction and push only to the refinement branch.

## 2026-12-23 · R1.1 · Dot integration · dot/topspot-refine-592b5ca · active
- Work: Match the relay headline to the usable pairing prompt; suppress obsolete setup hints without removing the relay status or Stop action.
- Evidence: The prior tree reproduced the contradictory active-invite hint. The correction uses the same explicit invitation expiry schedule for the headline and pairing controls.
- Blockers: Exact final portable and independent review checks in progress.
- Next: Verify both prompt fixes on the exact tree, then document and publish the return branch.

## 2026-12-23 · R1.1 · Dot integration · dot/topspot-refine-592b5ca · done
- Work: Recheck both independent pairing findings on corrected sources; finish portable acceptance and document the Apple handoff.
- Evidence: Exact reviewed code and fixtures passed 818 Swift tests, 22 other portable entry points, 197 coexistence assertions and five Apple-target syntax parses. Independent gateway replay passed after both UI corrections; see evidence/NATIVE-REFINE.md.
- Blockers: No Apple SDK/type-check, native rendering, signed apps or physical networking verified.
- Next: Run python3 tools/apple-smoke.py --device-sdk on an isolated Apple runner; seek separate approval for devices and live routing. Pinned source 592b5ca is the rollback.
