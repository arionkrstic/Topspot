# Mac-local DNS boundary (isolated R1.1 experiment)

**Resolution stays on the Mac.** The Mac receives the DNS message, checks the scope, selects the one consented resolver path if appropriate, and validates and returns the answer. The paired iPhone is only a socket relay in the intended design. It is not asked to resolve the name or choose an upstream DNS server. This experiment does not register a resolver, intercept a system DNS packet, configure an Ethernet provider, or change the shipping apps.

```
explicit Mac DNS client → local UDP message or length-framed TCP stream
    → Mac split-scope and authenticated-generation gate
       protected / unknown / unsupported → preserve existing scoped resolver
       allowed public query → one already-owned authenticated relay socket path
          → explicit upstream HTTPS resolver → matched DNS reply → same Mac client
```

The existing optional RFC 8484 transport remains separate. Its public egress is selected only with consent and complete current split/search/supplemental DNS inventory, goes over the generation-bound explicit SOCKS proxy, and uses system TLS trust without direct fallback, no cleartext DNS retry, and no recursive resolver bootstrap. This new adapter does not wire that path into an app or make it the default. A backend is responsible for cancellation, enforcing the socket deadline and proving its own link; matching the exchange and generation here corroborates provenance within the adapter, not independent proof of authentication. Revoke and replace the generation whenever the owned relay **or the scope inventory** changes. The callback owner cancels its transport at retirement; late replies cannot produce a receipt.

A selection layer must consult `disposition` **before** diverting any DNS. Protected suffixes (including configured private/split domains, .local and Tailscale), single-label, reverse and unlisted queries stay with the existing scoped system resolver. If mistakenly handed to this adapter they get no public answer and no outbound connection. The adapter cannot preserve system selection after a catch-all takeover; do not deploy it that way. No private-resolver forwarder, opportunistic alternate, global DNS replacement, or automatic plaintext fallback exists here. Only one bound backend may receive a request. Query preparation uses the same narrow policy as the existing DoH candidate (IN A/AAAA only, rewritten transaction ID, stripped EDNS options).

`MacDNSTCPInput` handles fragmented and coalesced network-order client DNS lengths, with max 4,096 bytes per input message, 8,192 per read, eight complete messages per read and a closed-stream signal on framing error. The socket owner must bound connection counts and feed read chunks accordingly. The DNS boundary has eight concurrent opens; UDP returns only a bounded response or a truncated question, TCP returns the full validated wire message with framing added by the caller. Header code only is reported, not extended EDNS/DNSSEC nor connectivity. No payloads are logged by this boundary.

## Exact check

From repository root, run `sh tools/tests/mac-local-dns/check.sh` with Swift 6. It uses ephemeral AF_UNIX socketpairs owned by one test process: real datagram and stream boundaries, and a separate already-admitted relay stand-in socket. A controlled upstream generates exact replies. It does not bind a TCP/UDP IP listener, dial any remote resolver, disable TLS, start a provider, send a phone request or change a system setting. Also run `sh tools/tests/ethernet-dns/check.sh` on macOS for the existing opt-in TLS adapter's offline checks. Do not treat either command as observed TLS, cellular egress, provider activation or a normal macOS lookup pass.

**Next acceptance:** Independently establish a supported Mac-side resolver selection/ownership mechanism. Before changing routes, in an attended test verify one opted-in DNS response and one intentionally unavailable relay using the app's actual authenticated socket path and standard certificate validation. Independently observe that an ordinary macOS lookup chose the intended owned path and that protected queries stayed with their prior resolver. A DNS response alone does not establish either result. The phone is transport-only for this path. Rollback is removing or not building this isolated fixture; no preferences, entitlements, provisioning or device state have changed.
