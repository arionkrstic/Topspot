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
