# Topspot · recovery variant switches (W2.3)

The locked-screen trials ([procedure](../evidence/W2-lock-trial-procedure.md), [D14](DESIGN.md#d14--locked-screen-evidence--2026-12-19)) compare a control against variants that each change one recovery variable (`RecoveryExperiment.Variable`). This page says how one debug build runs every variant: what each switch changes, why it stays inside Topspot policy, how to set it, and the app edits that wire it in.

Status 2026-12-19: core logic and tests are written in `TopspotCore` (`RecoverySettings.swift`, `Heartbeat.swift`, `SessionMachine.swift`, `SessionDriver.swift`, `Trace.swift`), and `PeerWiFiListener.acceptNext()` exists in `TopspotNetwork` (D1.5). Nothing here has been compiled or run on a device. App edits 1 to 5 below are applied in source. No variant has any evidence.

## Switches

`RecoverySettings` holds one value per variable. Its default, `RecoverySettings.control`, is every switch off, and with it the session machine's effects are exactly those it had before the switches existed (`RecoverySwitchMachineTests.testDefaultSettingsReplayTodaysEffectsExactly` replays two scripts against effects derived from the previous code), apart from one addition that is not a switch: since D1.5 every accepted data path also schedules a wake at its setup deadline, in every variant alike, and the replay scripts expect it. The label is the strategy token that `topspot-trace --variant` takes.

| Label | Variable | Where it acts | What changes | Runnable |
|---|---|---|---|---|
| `control` | none | none | Nothing. | Yes |
| `hb5`, `hb15`, `hb30`, `hb60` | `heartbeat` | Mac `SessionMachine` | Sealed BLE control ping every 5, 15, 30 or 60 s while authenticated; silence is declared control loss. | Once the app edits are in |
| `listener` | `listenerRecreation` | Mac `ClientController` | The peer Wi-Fi listener and its advertisement are kept for the authenticated control session and recreated only after a confirmed failure. | Once the app edits are in (applied in source, not yet compiled) |
| `rediscovery` | `selectiveRediscovery` | Mac `ClientController` | BLE control recovery reconnects straight to the iPhone peripheral that last authenticated instead of scanning, with a scan fallback after 10 s. | Once the app edits are in |
| `bleTrigger` | `bleTriggeredReconnection` | Mac `SessionMachine` | The first capability advert after each authentication restarts data reconnection at once. | Once the app edits are in |
| `warmSession` | `warmAuthenticatedSession` | none yet | Flag only. | No: not implemented |

`RecoverySettings.validationErrors` refuses a mix of variables and refuses `warmSession` (`notImplemented`), so a build cannot run either by mistake.

### Heartbeat (`hb5` … `hb60`)

`ControlHeartbeat` runs inside the Mac's `SessionMachine`. It starts when the peer authenticates and stops on any control loss, disconnect, goodbye, revocation or authentication failure. At each interval it sends `ControlMessage.ping` with an identifier in the upper half of the 32-bit space, so it never matches a D18 latency probe. Since P2.2 an interval in which the peer already answered a D18 probe needs no heartbeat ping, so while BLE carries data one ping serves both (misses are counted as before, so the loss bound is unchanged). Pings are ordinary `SessionEffect.send` messages: the adapter seals them in the authenticated Noise session like every control message, they go out only while `peerMessagesAccepted` is true, and only after the gateway's advert on this link shows `ControlFeatures.controlPing`. A gateway without the feature gets no heartbeat, because an older build cannot decode a ping.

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

## App edits for the integrator

Status 2026-12-19: edits 1 to 5 are applied in source (not yet compiled); edit 4's candidate check in `onBound` is gated by the variant so the control is unchanged.

### 1. Both apps: read the setting

```swift
// In ClientController and in GatewayController.
/// W2.3 recovery switches, from a debug-only setting (docs/RECOVERY.md). Release builds run the control.
static let recovery: RecoverySettings = {
    #if DEBUG
    return RecoverySettings.fromDebugSetting(UserDefaults.standard.string(forKey: RecoverySettings.debugSettingKey))
    #else
    return .control
    #endif
}()
```

### 2. Mac: give the machine the settings (heartbeat, BLE trigger, trace label)

In `ClientController.makeDriver(pairedPeers:)`:

```swift
var configuration = SessionConfiguration()
configuration.recovery = Self.recovery
let machine: SessionMachine<SystemRandomSource> = SessionMachine(pairedPeers: pairedPeers,
                                                                  localTransports: [.bluetooth, .peerWiFi, .usb],
                                                                  configuration: configuration)
```

`SessionDriver` then records `recovery` at each session start and `heartbeat` when the heartbeat declares a loss, through the existing `driver.onTrace`.

### 3. Mac: selective rediscovery

```swift
// New state.
/// The peripheral whose control link last authenticated in this session (W2.3 `rediscovery`).
private var knownGateway: UUID?
private var knownGatewayAttempt = 0

// received(_:on:), where the Noise handshake completes:
if !wasEstablished && link.isEstablished {
    knownGateway = gatewayDevice
    driver.post(.peerAuthenticated(phone))
}

// disconnect(), startPairing() and revoke(_:): forget it.
knownGateway = nil

// ControlLinkAdapter
func connectControl(to peer: PeerID) {
    gatewayDevice = nil
    switch Self.recovery.controlConnectPlan(hasKnownGateway: knownGateway != nil) {
    case .scan:
        central.startScanning()
    case .reconnectKnown(let fallbackAfter):
        guard let known = knownGateway else { return central.startScanning() }
        gatewayDevice = known
        central.connect(known)
        knownGatewayAttempt &+= 1
        let attempt = knownGatewayAttempt
        DispatchQueue.main.asyncAfter(deadline: .now() + fallbackAfter) { [weak self] in
            guard let self, self.knownGatewayAttempt == attempt, self.driver.machine.controlConnecting else { return }
            // Not back in time: scan for the rest of the session, as the control does.
            self.knownGateway = nil
            self.central.disconnect()
            self.gatewayDevice = nil
            self.central.startScanning()
        }
    }
}
```

If cancelling the pending connection reports a link loss, the machine counts one recovery attempt; the budget stays bounded.

### 4. Mac: listener recreation

`PeerWiFiListener` (`Packages/TopspotCore/Sources/TopspotNetwork/PeerWiFiLink.swift`) has the one method this needs, so a bound listener can take the next handshake without re-registering its service (added in D1.5; not yet compiled):

```swift
/// W2.3 listener recreation: accept the next handshake on the running listener, keeping its
/// advertisement and session. Does nothing on a stopped listener.
public func acceptNext() {
    guard listener != nil, makeSession != nil else { return }
    bound = false
}
```

Its doc comment states the rules it keeps: the same instance name, session tag and `makeSession`, so every new link runs its own session-bound handshake with key confirmation; at most `maximumPending` handshakes of at most `handshakeTimeout` each; the first that completes goes to `onBound`; a link already handed over is left to its owner. Between `start` and the asynchronous registration it also does nothing, which is harmless because a listener that has not bound yet still accepts.

In `ClientController`:

```swift
// New state: the control session hash the running listener was started for; nil when stopped.
private var listenerSession: Data?

private func listenerState() -> PeerWiFiListenerState {
    PeerWiFiListenerState(running: listenerSession != nil,
                          sameControlSession: listenerSession != nil && listenerSession == secure?.sessionHash,
                          controlAuthenticated: driver.machine.peerMessagesAccepted)
}

private func stopListener() {
    listener.stop()
    listenerSession = nil
}

// openData(.peerWiFi): keep the three callbacks as they are, with these changes.
listener.onBound = { [weak self] link in
    guard let self, self.dataLinks[.peerWiFi] == nil, self.driver.machine.candidate == .peerWiFi else { return link.cancel() }
    // ... unchanged ...
}
listener.onFailure = { [weak self] _ in
    self?.stopListener()  // a confirmed failure: the next open starts a new listener
    self?.driver.post(.dataFailed(.peerWiFi))
}
if Self.recovery.peerWiFiListenerOnOpen(listenerState()) == .reuse {
    listener.acceptNext()
} else {
    let identity = self.identity
    do {
        try listener.start(sessionHash: sessionHash) {
            try SecureStreamSession(initiator: identity, gatewayKey: key, sessionHash: sessionHash, transport: .peerWiFi)
        }
        listenerSession = sessionHash
    } catch {
        listenerSession = nil
        driver.post(.dataFailed(.peerWiFi))
    }
}

// closeData(.peerWiFi): replace `listener.stop()` with
if Self.recovery.peerWiFiListenerOnClose(listenerState()) == .stop { stopListener() }
dataLinks.removeValue(forKey: .peerWiFi)?.close()

// disconnectControl() and central.onLinkLost: a kept listener ends with its control session.
// Gated so the control keeps today's behaviour exactly.
if Self.recovery.recreateListenerOnConfirmedFailure { stopListener() }
```

`PeerWiFiListener.stop()` does not close a link it already handed over, so stopping the listener at control loss leaves live data to the grace window as before.

### 5. iPhone: record the label

The gateway's behaviour does not change for any variant; it records the label so both traces carry it. In `GatewayController.init`, after `record(.lifecycle("launch"))`, and in `start()`, before `apply(gateway.handle(.userStart, now: now))`:

```swift
record(.recovery(Self.recovery))
```

## Tests

`Packages/TopspotCore/Tests/TopspotCoreTests/RecoverySettingsTests.swift`: labels, validation, the debug setting, versioned encoding, safe trace lines, the adapter plans, `ControlHeartbeat` timing, the machine with each switch (default replay against effects derived from the previous code, adapter-only switches unchanged step for step, BLE trigger once per authentication, heartbeat pings, loss bound, gateways without the feature, silence before the advert), the driver's trace entries, and a two-ended soak of every variant. `SoakWorld` takes the settings and an optional silent-link fault (the link stays up but carries nothing), and with a heartbeat checks after every step that a silent link is declared lost within `(missBudget + 1) × interval`. The default soak draws no new random values, so its existing seeds replay unchanged. Logic only; no radio, timing or lifecycle behaviour of real devices is exercised.

## Known gap found while wiring this (closed in logic by D1.5)

As read in the source on 2026-12-19: when the iPhone's peer Wi-Fi dialer gives up (`onExhausted`), the gateway releases its arm but sends the Mac nothing, and the Mac's peer Wi-Fi candidate had no deadline, so the Mac waited until control was lost or the mode changed. That would have affected every lock trial that loses peer Wi-Fi.

D1.5 adds a setup deadline on both ends (`DataSetupDeadlines`: 20 s for peer Wi-Fi and USB, 15 s for BLE by default, always clamped to 1–300 s). The Mac's `SessionMachine` schedules a wake when the gateway accepts a path; a candidate not ready by then is closed and handled as a failed setup, so Auto falls back to BLE at once and a manual mode retries with the existing bounded backoff and shows `dataPathFailed`. A peer Wi-Fi promotion that misses its deadline counts as a failed promotion in `TransportCoordinator`. The iPhone's `GatewayMachine` disarms a path not bound by its deadline (`closeData`, which stops the dialer or listener) and counts it in `dataSetupTimeouts`; a link that arrives later is refused. No message was added to the control protocol, so older peers are unaffected. The seeded soak has a stalled-setup fault (the dialer gives up silently, or the iPhone keeps waiting) and checks after every step that no candidate or arm outlives its deadline. For the trials this means an outage that loses peer Wi-Fi now ends in a fallback or a bounded retry within about 20 s instead of waiting for control loss; logic only, not compiled, no device evidence.
