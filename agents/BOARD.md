# Topspot · work board · 2026-12-19

**Active:** Live session resumed 2026-12-19 by Claude, working until the Duet credit is spent. Claims on `claude/topspot-foundation-yctv24` (last verified at 25afd47, 116/116 Linux tests):
- `S1.1 | Claude | same branch | Packages/TopspotCore/Sources/TopspotSecurity/ | Noise KK control and data-link binding, SAS pairing; Linux CI only | pairing flow verified; next Keychain store on a Mac | no Apple SDK`
- `B1.1 + D1.1 (logic) | Claude | same branch | Packages/TopspotCore/ | session, gateway, policy, framing, driver pass CI | compile TopspotBluetooth on a Mac, wire ControlCentral to SessionDriver | macOS runner declined for now`
- `W1.1 | Claude | same branch | Packages/TopspotCore/Sources/TopspotNetwork/, TopspotSecurity/SecureStreamSession.swift | stream protocol tested on Linux (127 tests at ee0851e); adapters, proxy and SOCKS wiring written, uncompiled | compile on a Mac, then run evidence/W1-first-demo-procedure.md | devices for AWDL path proof`
- `N1.1 + P1.1 | Claude | same branch | Topspot.yml, Config/Topspot.xcconfig, Topspot/ | apps written, not compiled | xcodegen and build on a Mac; split PassthroughCore so SOCKS5/Mux/USBMux link without iroh | Apple toolchain`
- `M1.1 | Claude | same branch | Packages/TopspotCore/Sources/TopspotCore/ResumeRecord.swift, Topspot/ | resume protocol wired, uncompiled | M1.2 byte-exact transfers across Wi-Fi to BLE fallback on devices | Apple toolchain and devices`
- `T1.1 | Claude | same branch | Packages/TopspotCore/Sources/TopspotCore/Trace.swift | recorder written and hooked into the Mac client; test compile fix pushed | confirm CI, then W2 trial use | devices`
- `R1.2 (keep-awake) | Claude | same branch | Packages/TopspotCore/Sources/TopspotCore/KeepAwakePolicy.swift, Topspot/macOS/KeepAwake.swift | idle-sleep assertion only, uncompiled | decide on closed-lid helper | needs authorization for privileged helper`
- `I1.2 | Claude | same branch | Packages/TopspotCore/Sources/TopspotCore/ActivityThrottle.swift, Topspot/Activity/, Topspot/Widgets/, Topspot/iOS/GatewayActivity.swift | throttle tested; widget uncompiled | device check of updates and stale state | Apple toolchain`
- `B2.1 | Claude worker A (integrated by Claude) | same branch | Packages/TopspotCore/Sources/TopspotCore/BLEFlow.swift, Sources/TopspotBluetooth/ | flow control passes CI; app backpressure added | device B2.2 measurements | Apple toolchain for adapters`
- `D1.2 + U1.1 (logic) | Claude worker B (integrated by Claude) | same branch | Packages/TopspotCore/Sources/TopspotCore/TransportCoordinator.swift and replay tests | 219/219 at 1bc06d9; fallback fix applied | wired into the Mac client with DemandMeter (worker E); 261/261 at cf34447 | gateway demand reports and control ping added (worker J); driver always coordinates | both apps wired | calibrate 3 s staleness and 5 s ping | devices`
- `W2.1 + T1.2 (tooling) | Claude worker C (integrated by Claude) | same branch | TraceAnalysis.swift, RecoveryExperiment.swift, evidence/W2-lock-trial-procedure.md, Topspot/iOS/LifecycleTracer.swift | tracer and gateway export wired (I1); topspot-trace added (worker K) | CI; recovery variant switches | devices`
- `R1.1 (design, journal) | Claude worker D (integrated by Claude) | same branch | docs/ROUTING.md, RouteJournal.swift | written | CI; utun exclusion on the peer link | authorization for privileged helper`
- `S1.2 | Claude worker G (integrated by Claude) | same branch | FuzzTests.swift, AdversarialTests.swift, docs/SECURITY.md | three defects fixed; 261/261 at cf34447; gap 1 closed in source | device test of the gap 1 fix; authenticate the gateway client only after its first sealed message | independent security review (Q1.2)`
- `I1.1 + T1 (gateway) | Claude worker F (integrated by Claude) | same branch | Topspot/iOS/ | gateway UI, trace export, failure handling and client-ownership fixes written, uncompiled | compile TopspotPhone; device checks of protocol-failure reset and Stop | Apple toolchain and devices`
- `U1.1 | Claude worker H (integrated by Claude) | same branch | Topspot/macOS/USBLink.swift, docs/USB.md, Topspot.yml | USB path wired into ClientController, uncompiled | build TopspotMac; check sandbox access to usbmuxd; device trials in docs/USB.md | Mac, iPhone and cable`
- `S1.3 | Claude worker L (integrated by Claude) | same branch | PairingLedger.swift, PairingFlow, Pairing, Noise, SecureControl, DeviceStore | gaps 4, 6, 7 closed in source; apps wired | CI; device checks | devices for restart and reinstall checks`
- `W1.2 | Claude worker I (integrated by Claude) | same branch | PeerWiFiLink.swift, ControlCentral.swift, PathClassifier.swift, PeerCandidates.swift, docs/LINKS.md | written; apps wired | CI; device trials LT1-LT7 | Mac, iPhone`
- `D1.4 | Claude worker R (integrated by Claude) | same branch | SoakTests.swift, SessionMachine.swift, GatewayMachine.swift | six defects fixed | CI run time; device trials of grace and recovery | none`
- `S1.4 | Claude worker M (integrated by Claude) | same branch | SecureStreamSession.swift, SecureDataLink.swift, PeerWiFiLink.swift, KeyConfirmationTests.swift | data-link key confirmation, wire v2; iPhone USB moved to confirmed listener | CI; device tests of replay and stalled loopback | devices`
- `N1.2 + N1.3 | Claude workers P and Q (integrated by Claude) | same branch | Topspot.yml, Config/, Topspot/**/Info.plist, entitlements, PrivacyInfo.xcprivacy, docs/APPSTORE.md, app sources | spec, plists and privacy manifests written; read-through fixes applied | xcodegen and first build on a Mac; app icons; Topspot privacy policy; export-compliance answer | Mac with Xcode`
- `A1.1 / L1.1 | Claude | same branch | docs/UPSTREAM.md | graph and capability table recorded | N1 targets and L1.2 foreground echo | Mac and devices`

**Next:** N1 Topspot app targets linking the Topspot packages without Vendor/VPNEngines (Mac needed). Linux-only fallback: pairing attempt limits and confirmation state machine. M1 per D09.

**Then:** N1 isolate the no-hotspot scheme. T1 add instrumentation. S1 + B1.1 implement authenticated BLE control before W1 traffic. Begin with a deterministic Swift session test after the scoped graph review. [Execution order](../ROADMAP.md) · [Live checks](../README.md#roadmap).

**Waiting:** A1.2 needs a reviewed graph and Mac toolchain. W2 needs physical devices and a supported host. B2 requires B1 data evidence. iPad and Wi-Fi Aware deferred.

**Done:** P0 per-commit work logging and BLE-first control policy; fork, baseline, source map, roadmap, test protocol and handoff. Last verified upstream: `c5096ae`. No runtime claims.

Claim format: `ID | owner | branch | paths | last verified | next check | blocker`. Leave precise resume instructions on interruption.
