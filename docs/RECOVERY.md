# Topspot · recovery variant switches (W2.3)

The locked-screen trials ([procedure](../evidence/W2-lock-trial-procedure.md), [D14](DESIGN.md#d14--locked-screen-evidence--2026-12-19), [D22](DESIGN.md#d22--recovery-variant-switches--2026-12-19)) compare a control against variants that each change one recovery variable (`RecoveryExperiment.Variable`). This page says what each switch changes, why it stays inside Topspot policy, how to set it, and where the apps wire it.

Status 2026-12-19: core logic and tests in `TopspotCore` (`RecoverySettings`, `Heartbeat`, `SessionMachine`, `SessionDriver`, `Trace`); app wiring (edits 1–5 below) and `PeerWiFiListener.acceptNext()` in source, not compiled or run on a device. No variant has any evidence.

## Switches

`RecoverySettings` holds one value per variable. Its default, `RecoverySettings.control`, is every switch off and reproduces the machine's effects from before the switches existed (`RecoverySwitchMachineTests.testDefaultSettingsReplayTodaysEffectsExactly`), plus the setup-deadline wake every accepted data path schedules in every variant (D24). The label is the strategy token that `topspot-trace --variant` takes.

| Label | Variable | Where it acts | What changes | Runnable |
|---|---|---|---|---|
| `control` | none | none | Nothing. | Yes |
| `hb5`, `hb15`, `hb30`, `hb60` | `heartbeat` | Mac `SessionMachine` | Sealed BLE control ping every 5, 15, 30 or 60 s while authenticated; silence is declared control loss. | Once built (edits 1, 2) |
| `listener` | `listenerRecreation` | Mac `ClientController` | The peer Wi-Fi listener and its advertisement are kept for the authenticated control session and recreated only after a confirmed failure. | Once built (edits 1, 4) |
| `rediscovery` | `selectiveRediscovery` | Mac `ClientController` | BLE control recovery reconnects straight to the iPhone peripheral that last authenticated instead of scanning, with a scan fallback after 10 s. | Once built (edits 1, 3) |
| `bleTrigger` | `bleTriggeredReconnection` | Mac `SessionMachine` | The first capability advert after each authentication restarts data reconnection at once. | Once built (edits 1, 2) |
| `warmSession` | `warmAuthenticatedSession` | none yet | Flag only. | No: not implemented |

`RecoverySettings.validationErrors` refuses a mix of variables and refuses `warmSession` (`notImplemented`), so a build cannot run either by mistake.

### Heartbeat (`hb5` … `hb60`)

`ControlHeartbeat` runs inside the Mac's `SessionMachine`. It starts when the peer authenticates and stops on any control loss, disconnect, goodbye, revocation or authentication failure. At each interval it sends `ControlMessage.ping` with an identifier in the upper half of the 32-bit space, so it never matches a D18 latency probe. Since P2.2 an interval in which any pong arrived, a D18 probe's or the heartbeat's own, needs no heartbeat ping, and the Mac does not wake for that due time ([D30](DESIGN.md#d30--idle-control-traffic--2026-12-19)); so while BLE carries data one ping serves both, and on an idle link the heartbeat pings every other interval (misses are counted as before, so the loss bound is unchanged). Pings are ordinary `SessionEffect.send` messages: the adapter seals them in the authenticated Noise session like every control message, they go out only while `peerMessagesAccepted` is true, and only after the gateway's advert on this link shows `ControlFeatures.controlPing`. A gateway without the feature gets no heartbeat, because an older build cannot decode a ping.

Any control message from the authenticated peer counts as an answer, because the gateway answers at most one ping a second and the D18 probe may have used that answer. Each interval with no message from the peer is a miss. After `ControlHeartbeat.defaultMissBudget` (3) misses the next due time declares control lost, so loss comes at most `(3 + 1) × interval` after the last message: 20, 60, 120 or 240 s. Before the gateway's advert arrives no ping is sent but intervals still count, so a link that authenticates and then goes silent is caught too. A late wake (a suspended Mac) sends one ping, never a burst.

A declared loss is `SessionEffect.disconnectControl` followed by the machine's ordinary control-loss path: a candidate path closes, live data keeps only the 30 s grace from that moment (D19), and bounded recovery starts (1–30 s, 6 attempts). The heartbeat cannot extend grace or reset the recovery budget, since only re-authentication does that. The driver records `heartbeat` (the interval) in the Mac trace when this happens, so an outage the heartbeat declared can be told from a radio loss.

The gateway needs no change: `GatewayMachine` already answers pings (D18).

### Listener recreation (`listener`)

Today the Mac starts a new `PeerWiFiListener`, with a new random Bonjour instance name, on every `openData(.peerWiFi)` and stops it on every `closeData(.peerWiFi)`. With the switch on, `RecoverySettings.peerWiFiListenerOnOpen` returns `.reuse` when a listener is already running for the same authenticated control session, and `peerWiFiListenerOnClose` returns `.keep` while that session continues. The listener is stopped, and the next open starts a new one, only after a confirmed failure: the listener reports its own failure, BLE control is lost or the session ends (its advertisement tag and handshakes are bound to the control session hash). The hypothesis is that a stable advertisement lets the iPhone find the Mac again faster while locked than a re-registered one.

Nothing about binding changes: every data link still runs its own session-bound Noise KK handshake with D20 key confirmation, and with app edit 4 the Mac adopts a bound link only while the machine's candidate is peer Wi-Fi.

### Selective rediscovery (`rediscovery`)

Today every `connectControl` clears the known peripheral and scans for the Topspot service. With the switch on, `RecoverySettings.controlConnectPlan(hasKnownGateway:)` returns `.reconnectKnown(fallbackAfter: 10)` when the Mac holds the identifier of the peripheral whose control link last authenticated in this session: it reconnects to that peripheral only, without scanning. If no link is up after 10 s it cancels, forgets the identifier for the rest of the session and scans as today. The identifier is CoreBluetooth's local handle; it proves nothing, the new link authenticates from the start, and it is never traced or stored.

### BLE-triggered reconnection (`bleTrigger`)

Today, after BLE control re-authenticates, the first capability advert proposes the preferred transport the mode allows, excluding transports that already failed in this mode, and a pending data retry waits for its timer. With the switch on, that first advert after each authentication, if no usable path is active and nothing is being negotiated, clears the failed-transport exclusion and the waiting retry and proposes at once. The proposal still goes over BLE control and nothing opens until the gateway accepts. The data-retry budget is not reset, so each authentication allows at most one extra attempt. The trial asks whether a BLE control event, which the iPhone app may receive while locked under its declared `bluetooth-peripheral` mode, lets the iPhone arm and dial peer Wi-Fi. The switch matters in Peer Wi-Fi only and in Auto when BLE data is also unavailable; in Auto with BLE carrying data, demand still decides promotion (D13).

### Warm authenticated session (`warmSession`)

Not implemented. Skipping a full handshake on reconnection would need session resumption in `TopspotSecurity` with fresh key confirmation, replay protection and a security review (Q1.2). The core will not treat anything as authenticated except `SessionEvent.peerAuthenticated`, so grace and recovery bounds hold whatever the security layer does. Until resumption exists and is reviewed, this variant is "not run, not implemented".

## Policy

No switch adds a background mode, entitlement, audio, location, VoIP, dummy VPN, silent push, timer-based keep-alive on the iPhone or Personal Hotspot use; none can be expressed in `RecoveryExperiment` or `RecoverySettings`. The heartbeat is sent by the Mac, which has no background execution limits; the iPhone only answers control writes on the BLE link it already serves under `bluetooth-peripheral`, the use that mode is documented for. Its purpose is to detect a dead control link sooner, not to keep the iPhone app running; no interval may ship without the trial's battery and thermal measurements and a review against App Store guideline 2.5.4. Listener reuse and selective rediscovery run on the Mac. BLE-triggered reconnection only changes when the Mac proposes; whether iOS lets the locked iPhone act on it is what the trial measures, not an assumption. BLE stays the mandatory control channel and no data path opens without authenticated control and the gateway's acceptance (D03).

## Setting a variant

The switches are a debug-only setting, read once at launch by both apps, never a user setting:

- Key `TopspotRecoveryVariant` (`RecoverySettings.debugSettingKey`), value one label from the table, exactly.
- Set it as a launch argument in the Xcode scheme of each app (`-TopspotRecoveryVariant hb15`; arguments land in `UserDefaults`), or on the Mac with `defaults write <Mac bundle id> TopspotRecoveryVariant hb15`.
- `RecoverySettings.fromDebugSetting` returns the control for no value, an unknown label, a mix or `warmSession`, so a typo runs the control rather than an unplanned mix.
- Release builds compile the read out (`#if DEBUG`) and always run the control. There is no Settings bundle entry and no UI.
- Set the same label on both devices. Both traces then start their session with a `recovery` entry holding the label; a run whose two labels differ, or whose label differs from its `RecoveryExperiment.identifier`, is invalid.

## App wiring (edits 1–5)

Applied in source, not compiled. Code comments cite these numbers.

1. **Both apps read the setting.** `RecoverySettings.forThisBuild` (`Topspot/Shared/SessionSupport.swift`) parses the debug setting under `#if DEBUG` and is `.control` otherwise; `ClientController.recovery` and `GatewayController.recovery` use it.
2. **Mac machine.** `ClientController.makeDriver(pairedPeers:)` sets `configuration.recovery`, which carries the heartbeat, the BLE trigger and the trace label. `SessionDriver` records `recovery` at each session start and `heartbeat` when the heartbeat declares a loss.
3. **Mac selective rediscovery.** `ClientController` keeps `knownGateway`, the peripheral whose control link last authenticated, set where the Noise handshake completes and cleared on disconnect, pairing and revocation. `connectControl` follows `controlConnectPlan(hasKnownGateway:)`: scan, or connect to the known peripheral and, if control is still connecting after `fallbackAfter`, forget it, disconnect and scan for the rest of the session. A cancelled pending connection that reports a link loss uses one recovery attempt; the budget stays bounded, and the D29 connection deadline (30 s) still applies.
4. **Mac listener recreation.** `ClientController` keeps `listenerSession`, the control session hash of the running listener, and builds `PeerWiFiListenerState` from it. `openData(.peerWiFi)` calls `listener.acceptNext()` when `peerWiFiListenerOnOpen` says `.reuse`, else starts a new listener; `closeData(.peerWiFi)` stops it only when `peerWiFiListenerOnClose` says `.stop`; the listener's own failure, control disconnect and control loss stop it (the last two gated by `recreateListenerOnConfirmedFailure`, so the control is unchanged). Under the variant, `onBound` adopts a link only while the machine's candidate is peer Wi-Fi. `acceptNext()` keeps the instance name, session tag and `makeSession`, so every new link runs its own session-bound handshake with key confirmation, under the same `maximumPending` and `handshakeTimeout`; a link already handed over is left to its owner, and `stop()` never closes one, so live data still gets the grace window.
5. **iPhone label.** `GatewayController` records `.recovery(Self.recovery)` at launch and on Start; the gateway's behaviour does not change for any variant.

## Tests

`Packages/TopspotCore/Tests/TopspotCoreTests/RecoverySettingsTests.swift`: labels, validation, the debug setting, versioned encoding, safe trace lines, the adapter plans, `ControlHeartbeat` timing, the machine with each switch (default replay against effects derived from the previous code, adapter-only switches unchanged step for step, BLE trigger once per authentication, heartbeat pings, loss bound, gateways without the feature, silence before the advert), the driver's trace entries, and a two-ended soak of every variant. `SoakWorld` takes the settings and an optional silent-link fault (the link stays up but carries nothing), and with a heartbeat checks after every step that a silent link is declared lost within `(missBudget + 1) × interval`. The default soak draws no new random values, so its existing seeds replay unchanged. Logic only; no radio, timing or lifecycle behaviour of real devices is exercised.

## Gap found while wiring this

The Mac's peer Wi-Fi candidate once had no deadline, so when the iPhone's dialer gave up silently the Mac waited until control loss or a mode change. Closed in logic by the data-path setup deadlines ([D24](DESIGN.md#d24--data-path-setup-deadlines--2026-12-19)): an outage that loses peer Wi-Fi now ends in a fallback or a bounded retry within about 20 s. The seeded soak has a stalled-setup fault and checks after every step that no candidate or arm outlives its deadline. Not compiled, no device evidence.
