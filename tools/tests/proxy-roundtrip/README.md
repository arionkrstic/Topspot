# Local proxy forwarding checks

All sockets used here are ephemeral IPv4 loopback sockets. None of these commands installs an app, needs a phone, changes a system service, turns on a proxy, or grants a live-device relay pass.

| Command, from the repo root | What crosses the boundary |
|---|---|
| `sh tools/test-local-proxy.sh` on macOS | The production Apple listener: occupied port, explicit retry, accept, stop, stale callbacks. It does **not** negotiate SOCKS. |
| `python3 tools/tests/proxy-roundtrip/run.py` on macOS with Xcode selected | Real TCP client → production listener/LocalProxy/Splice → two production muxes over loopback → production phone SOCKS handler → known loopback origin. Requires correct method and CONNECT replies, payload digest/length and EOF; also covers silent/partial method selection, suspension and refusal of other origins. |
| `python3 tools/tests/proxy-roundtrip/test-linux.py` with Linux Swift | A real client TCP socket, production LocalProxy/Mux/Splice, and deterministic listener/connection/downstream adapters. Covers silent and split replies, timeout vs completion, old callback after detach, suspended-at-registration, concurrent capacity and recovery, and teardown after an injected final-write error on an otherwise open client. `--case handoff` runs one case. |
| `python3 tools/tests/proxy-roundtrip/test-linux.py --case gateway` with Linux Swift | Combines the real client TCP adapter, LocalProxy/Splice, both muxes and record streams, and the shared production gateway-admission/SOCKS-greeting fixture. It intentionally stops at the request boundary without CONNECT or egress. |
| `python3 tools/tests/proxy-roundtrip/test-linux.py --case connect` with Linux Swift | Also compiles the production SOCKS command parser, CONNECT handler and TCP pumps. Linux opens a real connection to the fixture’s single numeric loopback origin only: split and pipelined exact echoes in both directions, half-close, unsupported requests, an actual refusal from a bound port with no listener, and cleanup. This does **not** exercise Apple connect/path callbacks, DNS, UDP or interface policy. |
| `python3 tools/tests/proxy-roundtrip/test-record.py` with Swift | The actual terminal-buffer state machine in RecordByteStream, using callbacks, not a live radio. |

A platform skip is exit 77, not success. Run from a disposable checkout if comparing a baseline; `TOPSPOT_TEST_BASELINE=1` uses the older LocalProxy initializer on macOS. It does not switch the source underneath the fixture.

## How to interpret a failure

- Local bind or accept alone says nothing about the relay.
- If the client does not get both method bytes, the client has not yet needed to request a destination. Examine the local admission, mux allocation, and downstream read/reply stages before attributing the failure to DNS or cellular.
- A method reply is not proof that CONNECT succeeded. CONNECT success is not proof an entire response survived. The driver checks them separately.
- The Apple fixture's cross-boundary check matches the Mac's method-byte observation against the real gateway's first client read and first completed reply write. The client separately checks the exact SOCKS and HTTP results. IDs only exist inside this test process; the summary prints a count. No live route, authentication, carrier, battery, or lock behavior is inferred.

The Apple fixture compiles a temporary package from local sources, without fetching external packages. Only its test-owned IPv4 HTTP/echo endpoint is permitted as a destination. The Linux tests replace Apple-only adapters, not the production proxy or mux logic being exercised. Timing values in the fixture are shortened for reproducibility, not field latency measurements.

The Linux CONNECT origin is bound before the relay starts. The adapter derives
the sole allowed port from the inherited origin socket descriptor, checks both
numeric IPv4 address and port before opening any socket, and has no resolver
or UDP path. Only client and origin boundaries use real TCP; the controlled
transport between the two muxes is in-process.
The normal gateway test still uses the no-dial sentinel.
