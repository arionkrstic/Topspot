# Inherited SOCKS privacy options · S1.6

Updated 2026-12-21. The Mac tests exercise the gateway code, not iPhone radio behavior. See [modified upstream files](UPSTREAM.md) and [user-facing wording](PRIVACY-TOPSPOT.md#your-internet-traffic).

## Why

Topspot's iPhone app forwards the Mac's traffic through the inherited `SOCKS5Server` (`listens = false`, `strictCellular = true`). D05 says diagnostics and logs never hold destinations. A review of the inherited code found two problems for Topspot:

1. Several `ptLog` calls in `SOCKS5.swift` named the destination (host or address and port) through `ptPrivate`, and one logged the iPhone's DNS server address in plain text. `ptPrivate` hides a value only in release builds, and even there sends it to the unified log as a private value. In debug builds it appears in clear text in the unified log and in the in-memory `PassthroughLog` ring.
2. A DNS query the Mac aims at a local address (for example its Wi-Fi router) is redirected to the iPhone's own DNS server, and to the public resolver `DNSRedirect.fallback` (1.1.1.1) when the iPhone has none.

## What changed

Two options on `SOCKS5Server.Configuration`. Their defaults reproduce the inherited behaviour exactly, so the inherited Passthrough apps are unaffected.

| Option | Default (inherited) | Topspot sets | Effect when set |
|---|---|---|---|
| `logsDestinations: Bool` | `true` | `false` | No destination host, address or port and no DNS server address reaches `ptLog` in any build. Each affected line logs a fixed event and at most an error kind or counts. The UDP "flowing" line, logged only for flows that are not on port 443 or 53, is dropped, because whether it appears hints at the port. |
| `localDNSFallback: LocalDNSFallback` | `.inherited` | `.deviceResolverOnly` | With strict cellular egress, ask the system resolver on the monitored cellular interface. No router socket or public fallback. Without a validated interface, refuse a new TCP CONNECT or return REFUSED to a valid UDP query. |

`CellularDNS.swift` handles single Internet-class A, AAAA, CNAME, SOA, TXT, SVCB and HTTPS questions. It validates the response chain and rebuilds DNS messages rather than forwarding arbitrary wire data. It does not provide DNSSEC validation or a general-purpose recursive server. Unsupported types return NOTIMP; malformed input may be dropped. The phone never adds a public fallback. The direct Mac build’s explicit resolver option is separate.

Supporting additions in `DNSRedirect.swift`:

- `deviceServer(from:)`: the first usable server the iPhone provides, or nil. `server(from:)` is now `deviceServer(from:) ?? fallback`, so its result is unchanged (the `protocol/fixtures.json` cases still hold).
- `refusal(for:)`: builds the REFUSED answer. It keeps the message ID, the RD bit and the question, and drops additional records (EDNS). It returns nil for anything that is not opcode 0 with one question and no answer or authority records, or whose question name is malformed or compressed.

`GatewayController` sets both options where it builds the gateway's `SOCKS5Server.Configuration`.

## What Topspot's gateway can still log from these files

All of these are public in the unified log and contain no destination, port or resolver. Topspot's iPhone app does not attach a log file (`PassthroughLog.attachFile`) and does not show the ring.

| Event | Source |
|---|---|
| `SOCKS session cap reached (4096); refusing` | `SOCKS5Server.accept` |
| `SOCKS5 stopped` | `SOCKS5Server.stop` |
| `Local DNS now uses the cellular system resolver` | Strict cellular redirect available; not proof of an answer |
| `Local DNS refused: no validated cellular interface` | Strict cellular redirect unavailable |
| `Refused a private/local destination` | CONNECT to a local address |
| `Connect failed: <error kind>` | CONNECT failure (for example `timed out`, `connection refused`, `DNS error -65554`) |
| `Refused a name that resolves to a private/local address` | CONNECT whose name resolved to a local address |
| `Stream ended: <error kind>` | a relayed stream's own failure |
| `UDP to the Mac is backed up; dropped N datagram(s) so far` | UDP backlog (unchanged; never had a destination) |
| `UDP dropped: a name resolves to a private/local address` | UDP peer |
| `UDP flow reset: <reason>` | UDP peer failure; the reason is an error kind or `no route for Ns (...)` |
| `UDP flow <problem>, last N s: counts` | 15 s report for a stalled long-lived flow (`backed up toward the Mac`, `unanswered`, `not reaching the Mac`, `went quiet`) |

Not reachable in Topspot's configuration: the listener lines (`listens = false`), the egress lines (`cellularOnly` is false; `strictCellular` does not log), and `SOCKS auth rejected` (no authenticator). None of these holds a destination either. The inherited `Mux` also logs `wireless: link resumed with N stream(s)` and `wireless: link interrupted (...)`, with no destinations.

Remaining exposure: event times. A line such as `Connect failed: timed out` carries its timestamp, which with other evidence could be linked to traffic. It names nothing.

## How to verify on a device

1. Build TopspotPhone in **Debug** (the build where `ptPrivate` would show values in clear text), run it on an iPhone and connect a paired Mac.
2. On the Mac, open Console, select the iPhone, enable **Action > Include Info Messages** and **Include Debug Messages**, and filter on `subsystem:<the app's PassthroughID>` (the unified-log subsystem is `PassthroughProtocol.identifier`, category `core`). See the blocker below first.
3. Through Topspot, browse several sites, run `curl --socks5-hostname 127.0.0.1:17890 https://example.com`, try a refused destination (`curl --socks5 127.0.0.1:17890 http://192.168.1.1/`) and a failing one (`curl --socks5-hostname 127.0.0.1:17890 http://nonexistent.invalid/`).
4. Expected: only the events in the table above. No host name, IP address, port number or DNS server address appears in any line, and no line ends in a bracketed private value (`[...]` or `<private>`).
5. With the phone on Wi-Fi and cellular, send a public A question and a root SOA question through the local DNS redirect over SOCKS command 5 and TCP CONNECT. Require matching IDs, questions and answers. Check that neither the resolver nor the question appears in the gateway log. A successful CONNECT alone proves nothing about the reply. Use the egress tests to exercise interface loss and delayed callbacks.
6. Alternatively, collect a log archive on the Mac (`sudo log collect --device --last 10m`) and search it with `log show --archive <file> --predicate 'subsystem == "<PassthroughID>"' --debug --info`.

Record the result under `evidence/` per the trial protocol.

## Blocker found during this work (fixed in source)

`PassthroughProtocol.identifier` reads the `PassthroughID` Info.plist key and calls `fatalError` in an `.app` without it, so the first use of `SOCKS5Server` or `ptLog` would have stopped either Topspot app. `Topspot.yml` and both apps' Info.plist now set `PassthroughID` to `$(TOPSPOT_ID)`, which is also the Console subsystem above. Not yet confirmed on a device.
