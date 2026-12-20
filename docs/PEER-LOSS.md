# Peer loss after readiness: diagnosis and fallback

Two owner-reported iPhone observations showed a bound peer Wi-Fi link, an
`unknown` path about ten seconds later, then a failure. In one observation
Bluetooth data was ready about nineteen seconds after that failure. These are
observations, not proof of radio sleep, TCP failure, a particular interface
or sustained Internet service.

| Candidate cause | What the source establishes |
| --- | --- |
| 10 s TCP idle keepalive | Present in both TopspotBonjour and the original Passthrough WirelessLink. This is a TCP probe setting on an idle stream, not a timer that closes a healthy session. A connection between a probe and a path update has not been measured. |
| 10 s data-link readiness deadline | SecureConnection disarms the timer upon establishment; an already queued expiry checks establishment again. It cannot on its own expire an established link. |
| Discovery / candidate / arm windows | Candidate dials have 6 s attempt and 30 s overall bounds; the peer arm has a default 20 s window. These govern pending attempts, not an already bound healthy link. |
| BLE control and mux timers | Pairing cooldown and queue trace cadence do not update a peer path. The Mac's 10 s mux-resume wait applies only while a suspended mux awaits positions on an identified replacement stream. Optional BLE heartbeat uses control silence and reports control loss, not `unknown` network path. |
| Actual phone close sequence | The established path-update callback, as well as send/receive checks at I/O boundaries, classifies the underlying route. A nonsatisfied path, missing interface evidence, mixed classes without resolving scopes, or unrecognized interfaces can all produce `unknown`; rejection forcibly retires the peer connection. The older upstream reader labeled the path without applying Topspot's stricter gate. Do not relax that gate to simulate a fix. |
| Delay before fallback | On older builds the gateway marks its peer path closed locally. The Mac waits for its own TCP failure or timeout. That is a possible delay, not proof that all nineteen seconds came from one timer. |

With the optional `peerLossNotice` capability, the phone reports the lost
bound peer's proposal number via ordinary authenticated BLE gateway status.
The Mac closes only that exact candidate or active peer path and starts its
existing fallback logic. An accepted candidate on another transport continues
instead of receiving a conflicting second proposal. A Bluetooth link still
requires agreement, binding and resumption before it can carry data. This
does not open a parallel standby session or guarantee lossless application
traffic. Old builds exchange their usual status; a control reconnection
never adopts a previous link's proposal number for this shortcut.

The portable two-driver regression with virtual time verifies immediate
proposal generation without a Mac socket-failure callback. It does not
measure radio setup, network identity, packet routing or physical recovery
latency. For an attended comparison, keep ordinary network settings
unchanged, capture timestamps on both devices during an idle run and a
separate active run, and compare: accepted path, first unknown observation,
phone link failure, Mac fallback proposal, BLE ready, first resumed useful
byte. A known allowed interface must be verified again for a new peer
connection. Do not treat a ready label alone as a successfully resumed flow.
