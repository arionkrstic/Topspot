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
