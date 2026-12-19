# Inherited SOCKS privacy options · S1.6

Status: written 2026-12-19 against the inherited `SOCKS5Server` and `DNSRedirect` in `Packages/PassthroughCore`. Not compiled, not run and not tested on a device: this environment has no Apple toolchain, and the code uses Network.framework. Nothing on this page has passed a device trial.

## Why

Topspot's iPhone app forwards the Mac's traffic through the inherited `SOCKS5Server` (`listens = false`, `strictCellular = true`). D05 says diagnostics and logs never hold destinations. A review of the inherited code found two problems for Topspot:

1. Several `ptLog` calls in `SOCKS5.swift` named the destination (host or address and port) through `ptPrivate`, and one logged the iPhone's DNS server address in plain text. `ptPrivate` hides a value only in release builds, and even there sends it to the unified log as a private value. In debug builds it appears in clear text in the unified log and in the in-memory `PassthroughLog` ring.
2. A DNS query the Mac aims at a local address (for example its Wi-Fi router) is redirected to the iPhone's own DNS server, and to the public resolver `DNSRedirect.fallback` (1.1.1.1) when the iPhone has none.

## What changed

Two options on `SOCKS5Server.Configuration`. Their defaults reproduce the inherited behaviour exactly, so the inherited Passthrough apps are unaffected.

| Option | Default (inherited) | Topspot sets | Effect when set |
|---|---|---|---|
| `logsDestinations: Bool` | `true` | `false` | No destination host, address or port and no DNS server address reaches `ptLog` in any build. Each affected line logs a fixed event and at most an error kind or counts. The UDP "flowing" line, logged only for flows that are not on port 443 or 53, is dropped, because whether it appears hints at the port. |
| `localDNSFallback: LocalDNSFallback` | `.inherited` | `.deviceResolverOnly` | A local DNS query goes to the iPhone's own DNS server or nowhere; `DNSRedirect.fallback` is never used. With no device server, a TCP query is answered SOCKS "network unreachable" and the stream is closed; a UDP query that is a standard DNS question gets a DNS REFUSED answer (RCODE 5) under the address the Mac asked, so the Mac's resolver fails at once; any other datagram to that address is dropped. No peer is opened and no other peer is evicted. |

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
| `Local DNS now goes to this phone's DNS server` | `dnsRedirectTarget`, once per change of server |
| `Local DNS refused: this phone has no DNS server` | `dnsRedirectTarget`, once per change to "none" |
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
5. Local DNS: `nc -X 5 -x 127.0.0.1:17890 192.168.1.1 53` should connect while the iPhone has a DNS server, and the log should show `Local DNS now goes to this phone's DNS server` without the address. The no-resolver path (REFUSED, or "network unreachable" on TCP) is hard to reach on a real carrier, since cellular always supplies a resolver; cover it with a unit test of `DNSRedirect.refusal(for:)` and `deviceServer(from:)` on an Apple toolchain.
6. Alternatively, collect a log archive on the Mac (`sudo log collect --device --last 10m`) and search it with `log show --archive <file> --predicate 'subsystem == "<PassthroughID>"' --debug --info`.

Record the result under `evidence/` per the trial protocol.

## Blocker found during this work (fixed in source)

`PassthroughProtocol.identifier` reads the `PassthroughID` Info.plist key and calls `fatalError` in an `.app` without it. Neither Topspot app had the key, so the first use of `SOCKS5Server` (its queue labels) or `ptLog` (the `Logger` subsystem) would have stopped the app. Since 2026-12-19 `Topspot.yml` and both apps' Info.plist set `PassthroughID` to `$(TOPSPOT_ID)`, which is also the Console subsystem above. Not yet confirmed on a device.

## Rows for docs/UPSTREAM.md (integrator applies)

Replace the existing SOCKS5.swift row and add the DNSRedirect.swift row in "Modified upstream files":

```
| `Packages/PassthroughCore/Sources/PassthroughCore/SOCKS5.swift` | Added `Configuration.listens` (skip the loopback listener) and `Configuration.strictCellular` (require cellular for every outbound socket). Added `Configuration.logsDestinations` (keep destinations, ports and the DNS server out of every log line) and `Configuration.localDNSFallback` (`.deviceResolverOnly`: never the public fallback resolver; refuse a local DNS query cleanly when the phone has no resolver). Defaults preserve Passthrough behavior. Marked in the file header and at each change. See [SOCKS-PRIVACY.md](SOCKS-PRIVACY.md). | 2026-12-19 |
| `Packages/PassthroughCore/Sources/PassthroughCore/DNSRedirect.swift` | Added `deviceServer(from:)` (the phone's resolver or nil) and `refusal(for:)` (a DNS REFUSED answer). `server(from:)` result unchanged. Marked in the file header. | 2026-12-19 |
```

## Lines for docs/PRIVACY-TOPSPOT.md (integrator applies)

Under "Your internet traffic", replace the paragraph beginning "The iPhone has to read the address of each connection" with:

> The iPhone has to read the address of each connection in order to open it. Topspot does not record those addresses or the content of your traffic. The connection code Topspot inherits from Passthrough is set so that its messages to Apple's on-device system log name no site, address, port or DNS server; they record only events such as a connection failing and why, with counts.

Replace the bullet beginning "If an app on your Mac sends a DNS lookup to a local address" with:

> If an app on your Mac sends a DNS lookup to a local address (for example your Wi-Fi router), the iPhone sends it to the iPhone's own DNS server instead. If the iPhone has no usable DNS server, the lookup fails; Topspot never sends it to a public resolver.

Both sentences must be checked again against the first release build, per the draft's header.
