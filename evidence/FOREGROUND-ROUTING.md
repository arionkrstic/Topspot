# Foreground routing · 2026-12-21

The installed direct Mac build (bc8979a) and signed iPhone build (371ab6a) carried web traffic outside the isolated client. No change to the system SOCKS setting was needed. The owner reported working Safari access and supplied a speed test: 265.17 Mbps down, 4.44 Mbps up; 41 ms idle, 372 ms during download, 717 ms during upload. These are measurements of one complete path, not the cellular radio alone.

| Observation | Ordinary HTTPS | Private network |
|---|---|---|
| Before Connect | Expected body on ordinary Wi-Fi | Name and peer reachable |
| Early in the session | HTTP 200 on the new IPv4 tunnel, source matched, digest matched | Private route retained; name and ping passed |
| Near the end of four minutes of observation | Same route, source and digest checks passed | Name still resolved; ping failed and remote access dropped |
| Later spot check | Original route, resolver inventory and HTTPS restored; helper idle | Name and peer reachable again |

The last timed sample was **still connected**, not a disconnect measurement. The later baseline cannot establish exact teardown timing. The saved route to a private address does not prove that the VPN can reach its own peers or relay servers. The owner also reported interrupted internet when the phone app left the foreground and an aging Mac status after five minutes.

Earlier isolated runs exposed an independent local cause of failed peer discovery: an external utility repeatedly brought down the peer Wi-Fi interface. With that suppression stopped, the same mixed workload passed 19/19. Do not override system or user radio policy in the app.

This is not the [controlled acceptance test](RESTORE-SYSTEM-ACCEPTANCE.md). No fresh controlled origin, paired carrier-side measurement, system IPv6 proof, QUIC result, or verified unattended background lifetime. Keep these separate from the web result. Repeat after changes with an independent recovery path and compare private traffic under sustained load, not just at connection time.

## Follow-up build · not the speed test build

- **Mac:** a successful routed HTTPS check schedules the next in 60 seconds. A temporary outage after success withdraws the verified label and retries after 30 seconds. Connection loss, replacement and Disconnect invalidate pending work. Local names change presentation, not pairing.
- **Phone:** only a live transfer can request finite completion time on departure. Stop, expiration, inactivity, new connections or return end that request. On return, the gateway rechecks deadlines and can restart discovery. Keep the app visible for sustained use. Pocket Mode is a foreground option, not a lock-screen relay.
- **Live Activity:** the lock screen and Island show a moving light pattern driven by the last reported rate. Stale data does not count as current traffic. Motion is reduced when requested. The extension built; its rendering still needs a device check.
- **Private networking:** reject a route that diverts protected DNS even when the broader VPN prefix survives. Bounded passive observations help distinguish an idle tunnel from one carrying traffic in only one direction. Neither is proof that the original Tailscale outage is fixed.

### Reproductions

| Test | What it showed |
|---|---|
| `sh tools/tests/topspot-network/secure-connection-load/test.sh` | 100 incoming reads triggered 100 premature writes before the change and zero afterward. Held bytes still flush in order. This is a scheduling replay, not a latency measurement. |
| `python3 tools/tests/test-mux-handoff.py` | A delayed credit update triggered a reset after both ends had sent FIN. The receiver lost the stream while draining accepted data. The late-credit test and the existing rebind test now pass. |
| `python3 tools/tests/proxy-roundtrip/test-upload.py` on Linux | A half-close cut an upload short before the fix. Twelve consecutive loopback runs then passed backpressure, isolation, byte comparison, half-close and cleanup. The socket adapter is not the iPhone cellular stack. |

Compare the next device run with a phone-only measurement at the same location and time. Use the same test server, repeat both directions and record idle and loaded latency. Check actual VPN peer traffic before, during and after transfers. Do not infer carrier capacity from one routed run.
