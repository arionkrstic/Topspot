# Restored routing: DNS and phone egress

**Gate: relay framing is testable offline. System DNS and cellular forwarding need an attended run.** The branch did not install a resolver, alter the phone or choose a public DNS service.

## What changed and what did not

- **Original caller:** `macOS/App/Session/SessionCoordinator.swift` passes its stored `dnsList` to the helper. Initial app preference and engine fallback: 1.1.1.1 and 1.0.0.1. That is not a measurement of the system-selected resolver. The upstream engine's transient service publishes the configured resolver addresses.
- **Topspot:** the candidate should publish the coexistence snapshot, not silently use the upstream public defaults. The unscoped resolver is normally the virtual gateway (10.7.0.1); a VPN that owns the primary namespace can retain that role if independently reachable. Independently scoped suffixes must not go to the phone/public service. Refuse activation if the existing policy cannot be preserved.
- **Phone:** `Topspot/iOS/GatewayController.swift` requires cellular on every SOCKS TCP/UDP connection, accepts application streams only, suppresses destination logging, and uses `.deviceResolverOnly`. For numeric private port 53, `DNSRedirect` selects from the phone's system resolver list; if empty, the gateway returns SOCKS network-unreachable for TCP or DNS REFUSED for a well-formed UDP question. A directly addressed public resolver is not redirected. A DNS server returned by the system's `res_getservers` is **not proof** it came from cellular or that port 53 on it is reachable. Strict cellular constraints on a socket are **not proof** bytes traversed it.
- **Earlier failure:** the old helper required an answer to a numeric UDP root SOA probe before completing activation: up to 1 second per resolver, 3 seconds aggregate. The phone allows up to 30 seconds for a waiting connection and retains an unanswered DNS UDP peer for 10 seconds. A physical relay can produce a valid HTTPS JSON DNS response even when DNS-over-UDP/TCP on port 53, the system resolver, or a scoped configuration fails. Neither the deadline discrepancy nor a successful JSON API call identifies the cause. Publishing correct settings or receiving an answer for one root SOA alone does not prove normal application connectivity. A missing private resolver must never trigger public fallback.

## Reproduce offline

On macOS (Xcode with Swift, Python 3), from the repository root with the original fork commit available:

```sh
python3 tools/tests/restore-dns/run.py
PYTHONDONTWRITEBYTECODE=1 python3 tools/tests/restore-dns/test_attended.py
```

The first test extracts only checked-in core sources from pinned `c5096aef10e6503a26e3ed9f977a47b51f412022` and compares them to the current working tree. It builds two temporary, dependency-free fixture packages. Both use their real SOCKS parser, TCP CONNECT and UDP-in-TCP forwarding sockets; the destinations are exclusively test-owned, unprivileged ephemeral loopback ports. A temporary password-authenticated loopback listener matches both versions. The harness separately inspects the current strict cellular configuration without using it for loopback traffic.

The same wire questions (root SOA and example.org A) go over both transports, including segmented writes, DNS REFUSED, a confirmed-reached silent UDP server, and a non-DNS UDP control. Each returned name/type/ID, address and payload is compared against the expected bytes. REFUSED means the resolver answered negatively, not a forwarding timeout. These are **not** private-address redirection, a port-53 carrier test or tests of live Hev, paired radio, macOS resolver election, or iPhone cellular egress. No internet or DNS settings are involved.

## Short attended comparison (not run)

After approval, with the existing authenticated relay ready and one operator in control:

1. Run `python3 tools/tests/restore-dns/attended.py --run-through-paired-phone --resolver phone`. It only connects to the numeric Mac loopback SOCKS endpoint and asks the two public test questions above. It reports handshake, SOCKS command result, DNS response and elapsed duration. For TCP, SOCKS success establishes the connection; command 5 success only opens the datagram association, not a connection to or response from its destination. A DNS REFUSED or SERVFAIL is different from silence. A CNAME-only response is labeled “no direct matching answer,” not a packet loss.
2. If **explicitly** testing the original public resolver choice in isolation, repeat with `--resolver upstream-primary` or `--resolver upstream-secondary`. This sends the same public-only questions via the phone to the selected resolver; it does not install those DNS providers or query private names. Use identical `--budget` values for A/B (default 12 seconds for each whole exchange). Comparing budgets is a separate timing experiment; don't extend timeouts as a product fix without evidence.
3. With separate approval for route activation, compare ordinary macOS system resolution for a fresh name in an operator-controlled public zone, an unproxied HTTPS transfer of known bytes, and independent phone-side cellular counters. Recheck existing VPN-restricted names only using their authorized scoped resolver; never put them into a public-resolver test. Tests using this command-5 diagnostic cannot satisfy system DNS or real internet acceptance.
4. At first failure, retain only stage, transport, anonymized resolver role, outcome and elapsed time. No raw data, device IDs or names from user traffic. Do not switch providers, disable a VPN, or install a DoH implementation to conceal an unlocated failure. A physical reply at the device but not the Mac warrants a return-path check; no response while HTTPS through the same phone works still does not distinguish carrier policy from resolver/path selection.

Stop with Ctrl-C. The diagnostic makes no configuration changes and owns no helper, route or service to remove. For a live routing run, use the app's Disconnect and compare prior routes/DNS/VPN state through the acceptance handoff.
