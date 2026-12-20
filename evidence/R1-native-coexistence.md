# R1.1 — Native routing and DNS coexistence

Tested in an isolated Linux workspace from `a6c32d0a` using Swift 6.2. Run
`python3 tools/test-native-coexistence.py` with a Swift compiler on the path.
It reads no system routes or DNS configuration; the only datagrams use a socket
owned by the test on 127.0.0.1 and are closed before the test finishes.

The helper reads both address families, per-interface flags and the macOS resolver
configuration before claiming a new interface. An active tunnel's unscoped default,
competing split-default route or existing address space overlapping the virtual
endpoints is a conflict; the mere presence of a utun or its scoped default isn't.
The policy doesn't invent interface names or reserve another provider's prefixes.
Unrelated VPN and LAN networks are selected by the kernel's more-specific routes.
Bluetooth and USB control aren't IP routes; peer IPv6 and Bonjour still require
their original interface scope. No Wi-Fi default is assumed on BLE. No preexisting
route, VPN setting, proxy preference or DNS service is removed or repaired.

Changing the default DNS service must not discard the prior search list. A
default resolver deliberately reached through a split VPN remains in use;
otherwise ordinary queries use the virtual phone resolver. Prior search suffixes
without a more-specific resolver are sent to their existing reachable LAN
resolver using Topspot-owned temporary supplemental registrations. Post-election
checks examine actual resolver configuration and paths, not merely a successful
write to the dynamic store. The independent three-second bounded DNS check sends
a root SOA query to the selected numeric server; no fallback/public probe or
user's hostname is used. The iPhone's local DNS redirection still requires a
real device resolver; REFUSED, truncation, an empty result, or a mismatched
reply does not count as success.

Successful fixture coverage includes both families, Tailscale-like split routes,
arbitrary advertised subnets, exit/full tunnel conflicts, private/supplemental
DNS paths, resolver precedence changes, scoped mDNS, a missing physical default,
interrupted activation, and an actual valid or refused answer from the owned
fixture. The receipt check rejects missing observations, interface reuse, or
surviving temporary keys (including supplemental DNS). It never deletes leftovers.

**Not proven here:** Darwin output and resolver election on the owner's Mac;
third-party VPN behavior during network/provider transitions; a live virtual-DNS
datagram through tun2socks and the real phone; device egress, sustained browsing,
or crash/idle recovery. A private-domain rule whose resolver only works via
a replaced ordinary default fails explicitly instead of changing the user's VPN.
The read-only inventory can detect active routing conflicts and changes, not a
provider's latent exit-node preference. The release acceptance needs approved
on-device comparison of ordinary public traffic, an owned private peer,
short-name and fully-qualified split DNS, and restoration after Disconnect.
