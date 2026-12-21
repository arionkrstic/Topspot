# System routing and safety (R1.1)

## R1.1 · Phone resolver path · 2026-12-21

The Wi-Fi router can be the phone’s default DNS server even though relay sockets must use cellular. Sending a packet to that router over cellular timed out on the test pair. For redirected local DNS, the strict gateway now requests records from the system on the monitored cellular interface. It refuses a missing interface instead of using the unscoped resolver. This applies to UDP and DNS-over-TCP, not arbitrary traffic on port 53. See [limits and privacy](SOCKS-PRIVACY.md). This does not change the Mac’s resolver election or its handling of VPN DNS.

## D35 · Choosing DNS in the direct Mac build · 2026-12-20

In **Advanced**, turn on **Use Cloudflare IPv6 DNS via phone** before connecting. Disconnect and reconnect to apply a change. This selects one specific resolver over IPv6; it does not limit answers to IPv6 addresses. Queries leave the phone as ordinary, unencrypted DNS on port 53. Turn the setting off to return to the phone resolver on the next connection.

The switch is off by default. If a VPN owns default DNS, its resolvers still take precedence. A failure there is not permission to send those names to Cloudflare. Split DNS and protected search suffixes keep their existing paths. An unreachable selected resolver fails startup rather than silently switching providers. The preference does not edit Wi-Fi settings or change the iPhone's local DNS fallback policy.

## D34 · Restored direct-distribution engine · 2026-12-20

The default app remains sandboxed and relay-only. A separate hardened direct Mac build now wires Connect to the **original** Passthrough utun and Hev child. It refuses unexpected service identities, conflicting routes and resolver failures. Neither the sandboxed build nor manually toggling its old compile flag is an alternative. See [Passthrough restore: build, evidence and next device test](../evidence/PASSTHROUGH-RESTORE-HANDOFF.md). D33 and earlier trial notes below describe the preceding candidate.

## D33 · Native Connect lifecycle · 2026-12-20

**D33 activation blocker (historical sandboxed candidate):** [macOS 14.2 and later](https://developer.apple.com/documentation/macos-release-notes/macos-14_2-release-notes) do not allow a sandboxed app to register an unsandboxed job through SMAppService. Topspot’s current Mac app is sandboxed and the candidate helper is not. Normal builds remain relay-only; no entitlement or operating-system approval is bypassed. The unsigned `--native-routing` profile only verifies compilation. Do not sign and run that profile as a workaround. Revisit activation with a documented supported deployment architecture and an attended restoration test.

The product goal supersedes the earlier 60-second experiment below. Native Connect prepares the authenticated relay, uses macOS approval for the embedded service, establishes an owned virtual interface, and observes route and DNS state before claiming routing is active. A verified routed HTTPS response is separate evidence. Registration may persist; active routes and DNS are held only during an authorized, healthy connection. A renewable watchdog addresses loss of the app, helper, relay or expected route, not the length of a healthy session.

The candidate reuses the baseline utun pattern, Hev forwarding through loopback, interface-scoped split routes and temporary SystemConfiguration service keys. It does not write the Mac’s Wi-Fi proxy preference, copy the inherited global recovery sweep, install a synthetic keepalive interface, or delete another service’s routes. Preserve more-specific owned-by-others routes and scoped DNS configuration; block conflicting default/split tunnels rather than silently overriding them. Tailscale exit-node and physical coexistence claims require a real observed result. Compile-only and fixture checks do not approve, install, or start the service.

Disconnect ends the owner session. Independent removal evidence must identify that session’s interface and temporary service keys, not delete guessed prefixes. Unknown evidence remains unverified. The [native Mac check](NATIVE-MAC-CHECK.md) requires an attended console and an independent recovery path for first activation. No terminal privilege changes or shared Mac settings should be used to work around a denied approval.


### D32 trial branch — not enabled, not verified on macOS

After a manual persistent Wi-Fi proxy disrupted connectivity, the owner approved building a helper but not activating it. Normal builds have no registration control and the helper exits immediately. Never change the Wi-Fi service or apply the inherited recovery sweep. A working SOCKS request alone is not proof of system routing.

The trial uses a signed console-client XPC session, new kernel-assigned utun, fixed interface-scoped IPv4/IPv6 split routes, unique temporary service keys and private DNS gateway for the phone redirect. No permanent fallback, global DNS edits, shell commands from clients or saved enable preference. The helper drops privileges before the linked Hev engine handles packets. Process exit is intended to release all resources; this still needs crash proof. RouteJournal remains for future durable mutations, not these process-owned resources.

Before enabling the separate TOPSPOT_ROUTING_TRIAL compilation condition on both targets, reproduce the inert Xcode build, verify helper signatures, entitlements, team restrictions, LaunchDaemons plist and disabled behavior. Review owner isolation and loopback port ownership, actual DNS forwarding, preexisting VPN/routing conflicts, effective sandbox permission and interface-specific exclusions. Do not trial on a Mac whose only recovery channel is the route under test. Obtain separate owner consent, use an independent console and approve registration locally. Test only with unrelated VPNs and proxies off. One tap per trial; example.org HTTPS checks are disclosed in the confirmation, never sent by normal builds. Require proxy metrics before activation, then nonproxy tunnel source metrics. Missing evidence stops the trial. This is neither a kill switch nor proof against all leaks.

Compare routes, DNS, proxy settings and direct browsing before/after Stop, unplug, phone stop, sleep, stalled relay, app crash, helper crash and failure at each setup step. Require ordinary Wi-Fi recovery without manual edits; verify BLE without infrastructure, AWDL and IPv6 separately. The lease expires after 12 s without renewals or 60 s total; a 60 s process alarm backs up setup. Use Unregister after testing. Do not extend until measured on hardware. Revert the trial patch to remove the prototype after unregistering.

### Original design (historical)

Status 2026-12-19: design and pure logic only ([D15](DESIGN.md#d15--system-routing-ownership--2026-12-19)). The Mac app offers a loopback SOCKS5 proxy at 127.0.0.1:17890 (`LocalProxy.defaultPort`) and changes no system network state; the opt-in keep-awake (R1.2, `KeepAwake.swift`) takes only an idle-sleep assertion and needs no helper. Everything below about system-wide routing is a plan that reuses the inherited privileged helper, which Topspot does not build or link (D10), and needs the authorization at the end. Nothing here was compiled or run on a Mac. *(inference)* marks what comes from reading code and macOS behavior, not from a trial.

## Inherited components

Paths are relative to the repository root; line numbers in `macOS/` and `HelperLogic/` are at the baseline pin `c5096ae` ([UPSTREAM.md](UPSTREAM.md)), unchanged since; `SOCKS5.swift`, the one modified upstream file, is cited at its current lines.

| Component | What it does | Kind |
|---|---|---|
| `macOS/Helper/main.swift:114-120` | Runs as root under launchd (SMAppService); runs `RecoverySweep` before accepting clients. | Protective |
| `macOS/Helper/main.swift:15-27, 65-77` | Accepts XPC only from apps signed by the same Team ID; Release refuses debuggable clients. | Protective |
| `HelperLogic/XPCInput.swift:7-58` | Typed, range-checked reads of XPC values (ports, strings without control characters, numeric IP lists). | Protective |
| `macOS/Helper/HelperService.swift:90-120` | `startTunnel`: validates SOCKS port, credentials, IPv6, DNS list, MTU, then starts `TunnelEngine`. | Reusable |
| `macOS/Helper/HelperService.swift:32-57` | Client gone: stops the tunnel it owned, lifts the hotspot guard and the sleep override when the last client leaves. | Reusable pattern |
| `macOS/Helper/TunnelEngine.swift:80-113` | Opens a utun (`185-214`), addresses it 10.7.0.2 and fd00:7::2 (`89-92`), starts hev-socks5-tunnel against 127.0.0.1:<port> (`94`, config `271-303`), adds 0.0.0.0/1, 128.0.0.0/1, ::/1, 8000::/1 into the utun (`102-107`). The default route is never modified. | Reusable |
| `macOS/Helper/TunnelEngine.swift:362-402` | Publishes the utun as a first-ranked network service with IPv4, IPv6 and DNS keys, as **temporary** SCDynamicStore values that configd drops if the helper dies. | Reusable |
| `macOS/Helper/TunnelEngine.swift:120-132` | When the phone's network has no IPv6, swaps the IPv6 halves for reject routes so apps fall back to IPv4 at once. Delete and add, because XNU ignores `-reject` on `route change`. | Reusable |
| `macOS/Helper/TunnelEngine.swift:134-167` | Stop: retracts service keys, destroys the keepalive, deletes its routes (reject routes explicitly, since they outlive the utun, `143-145`), stops the engine, closes the utun. | Reusable |
| `macOS/Helper/TunnelEngine.swift:327-343` | `feth` dummy interface at 10.83.0.1 so VPN clients that ignore `utun*` still see a network. | Optional, VPN coexistence |
| `macOS/Helper/TunnelEngine.swift:59-76` | Demotes its service rank and swaps DNS when the inherited VPN layer sits on top. | VPN layer only |
| `macOS/Helper/HotspotGuard.swift:10-49` | While the Mac is joined to a phone's Personal Hotspot and passthrough is down, /4 reject routes over all unicast space so the hotspot carries nothing but the link. | Protective, **hotspot-dependent**: not reused |
| `macOS/App/Session/SessionCoordinator.swift:115, 330-336, 518-521` | Detects a hotspot as metered Wi-Fi (`isExpensive`) and drives the guard. | **Hotspot-dependent**: not reused |
| `macOS/App/Session/SessionCoordinator.swift:1041-1047` | Mirrors the phone's IPv6 availability into the helper. | Reusable pattern |
| `macOS/Helper/PacketFilter.swift:14-104` | Loads kill-switch rules into `com.apple/100.<id>.killswitch`, takes a pf reference (`pfctl -E`, kept on disk) and releases it, restoring pf's prior enabled state. | Protective, reusable for fail-closed |
| `HelperLogic/KillSwitch.swift:27-166` | Stateless pf ruleset: pass loopback, the tunnel interface, named endpoints, the phone link, DHCP, ND, link-local, link-scoped multicast and private local subnets (DNS to them blocked); drop the rest. | Protective, reusable for fail-closed |
| `HelperLogic/KillSwitch.swift:207-257` | Root-only state files written whole (temp file, mode 0600, rename). | Reusable pattern |
| `HelperLogic/KillSwitch.swift:261-280` | `KillSwitchHold`: hold the block when the app crashes or the helper restarts with the VPN wanted; lift on intentional off. | Same split as Topspot's fail-closed |
| `HelperLogic/Routes.swift:4-69, 88-143` | CIDR parsing, the non-public ranges, `netstat -rn` parsing including classful abbreviations. | Reusable |
| `HelperLogic/Routes.swift:146-180` | `RejectRoutes`: a route is "ours" if it goes to loopback at one of our prefixes. | Protective, heuristic |
| `HelperLogic/Routes.swift:189-217` | `ForeignRoutes`: finds more-specific public routes pushed around the tunnel (TunnelVision, DHCP option 121) and hostile netmasks (TunnelCrack LocalNet). | Protective |
| `HelperLogic/LocalNetworks.swift:9-66` | Private connected subnets only, never a netmask that claims public space; Tailscale interfaces recognized only as point-to-point `utun`s in its ranges. | Protective |
| `macOS/Helper/Shell.swift:146-204` | `RecoverySweep` at helper start: kills stray engines, deletes /2 and /1 leftovers, reject routes, guard routes, `feth` keepalives, `disablesleep`, service keys. | Protective, heuristic |
| `macOS/Helper/VPNEngine.swift:502-550` | Host routes pinning each VPN endpoint to the underlay before the VPN's routes go in. | Pattern for exclusions |

Two inherited cleanup gaps that the journal closes *(inference from reading)*: `RecoverySweep` deletes any route at 0.0.0.0/2 … 192.0.0.0/2 and ::/2 … c000::/2 without checking who added it (`Shell.swift:154-159`), and it sets `disablesleep 0` whenever it finds it set (`Shell.swift:187-190`), which would undo a user's own setting. Ownership by prefix or by "points at loopback" is a guess; Topspot records what it changed.

## What Topspot would reuse

The utun plus hev-socks5-tunnel engine (`TunnelEngine`), pointed at Topspot's own loopback SOCKS proxy instead of Passthrough's forwarder; the /1 split routes, so the default route and the Wi-Fi service are never edited; the temporary first-ranked SCDynamicStore service for DNS; the IPv6 reject swap; `XPCInput` validation and the code-signing requirement; and, only for the opt-in fail-closed setting, `PacketFilter` with a Topspot ruleset. Not reused: `HotspotGuard`, hotspot detection, the VPN engines, the `feth` keepalive unless a VPN conflict needs it, the iroh/LAN phone-link rule (`KillSwitchRules.PhoneLink`), and `RecoverySweep`'s prefix heuristics, which `RouteJournal` replaces.

## Exclusions

Every one of these must stay off the tunnel, or the tunnel would carry itself or cut its own control.

- **BLE control.** Not IP; routing cannot affect it. It must keep working while the data path is down, since it is how the session recovers.
- **Peer Wi-Fi (AWDL) data link.** Link-local IPv6 on `awdl*`/`llw*`. fe80::/10 lies inside 8000::/1, but link-local destinations are scoped to their interface and the kernel keeps per-interface fe80 routes, so the /1 does not capture them *(inference, verify in a trial)*. Hard requirement anyway: the link must not use the utun. The peer link parameters prohibit `.other` (which covers utun) by type and every non-peer interface present at start by instance ([LINKS.md](LINKS.md)); a utun created later is kept out by type only, which LT5 must confirm before system routing ships. `PathClassifier.accepts(_:for:)` reports a link through the utun as `unknown` and drops it.
- **USB.** usbmuxd over a local socket; the iPhone's `USBDataListener` accepts loopback only (`requiredInterfaceType = .loopback`). Unaffected.
- **Discovery.** Bonjour uses link-scoped multicast (224.0.0.251, ff02::fb). The interface's multicast routes are more specific than 128.0.0.0/1 *(inference, verify)*; the fail-closed ruleset must pass link-scoped multicast as `KillSwitchRules` does.
- **Loopback and the engine.** hev-socks5-tunnel connects to 127.0.0.1; 127/8 routes via lo0 and is never captured.
- **The relay's own endpoints.** The relay is the iPhone, reached only over the links above. If Topspot ever adds a server endpoint (rendezvous or relay), pin each resolved address with a /32 or /128 host route through the underlay before the split routes go in, as `VPNEngine.installEndpointRoutes` does, and journal those routes.
- **Local networks.** Connected private subnets are more specific than /1 and stay local. Public-space netmasks and pushed routes are detected with `ForeignRoutes` and reported; with fail-closed, pf drops them.

## Protocols

- **IPv4.** 0.0.0.0/1 and 128.0.0.0/1 into the utun. Default route untouched.
- **IPv6.** ::/1 and 8000::/1 into the utun when the phone's network has IPv6; reject routes otherwise, so nothing leaks to the Mac's own IPv6 and nothing hangs. The swap is journaled as two changes to the same target and restores in one step.
- **DNS.** Published as a temporary first-ranked service, so a crash removes it and the user's Wi-Fi DNS is never edited. Inherited default resolvers are 1.1.1.1 and 1.0.0.1 (`TunnelEngine.swift:11`); Topspot should not pick a third-party resolver silently. Proposal: use the phone network's resolver by sending queries to a placeholder that the phone forwards, as the inherited `DNSRedirect` does for private resolvers *(proposal; needs its own check)*. DNS to a LAN resolver must not leave in the clear when fail-closed is on (`KillSwitch.swift:139-147`).
- **UDP.** hev runs `udp: 'tcp'` (`TunnelEngine.swift:283`): datagrams go inside the SOCKS TCP stream with the UDP-in-TCP framing (`Packages/PassthroughCore/Sources/PassthroughCore/SOCKS5.swift:10, 153-161`), which the phone's inherited `SOCKS5Server` accepts (`allowUDP`, `SOCKS5.swift:191`). Whether Topspot's mux path carries `FWD UDP` end to end is untested.
- **QUIC.** Rides the same UDP-in-TCP path, so it inherits TCP head-of-line blocking over the mux *(inference)*. Measure HTTP/3 against TCP fallback in the trials before deciding whether to block UDP 443 (browsers then fall back to TCP).
- **MTU.** 8500 on the utun is local only; the phone opens real sockets, so no fragmentation crosses the link.

## Conflicts and environments

- **Loop prevention.** Exclusions above, plus: the engine and the proxy talk only over loopback; the data link prohibits the utun; the path classifier refuses any link that is not the agreed kind; the helper should refuse to add routes until the data link is ready, so traffic never enters a tunnel with nothing behind it.
- **VPN conflicts.** Other VPNs (Network Extension or utun based) may own the default route or more specific routes. The /1 routes beat a VPN's default route but lose to its /2s or narrower *(inference from longest-prefix match)*. Topspot must detect another tunnel owning default or split routes at connect, tell the user which one, and let them choose; it never edits another tool's routes. The journal makes that true at restore too: a route someone else changed is preserved. The inherited layering (`VPNEngine`, PrimaryRank demotion) is not reused.
- **Captive networks.** The data path does not use the Mac's Wi-Fi, so a captive Wi-Fi does not block it. With the tunnel up, macOS's captive probe would succeed through the phone and the Wi-Fi sign-in sheet may not appear *(inference)*: pausing system routing (an intentional disconnect) restores ordinary networking for sign-in. A captive portal on the phone's network shows up as failed upstream connections on the phone and is reported there.
- **Sleep and wake.** Sleep drops the peer link. Routes stay pointed at the utun, so traffic stalls rather than leaking. Short outages are session continuity (D02, M1). Past a timeout the helper treats it as an unexpected failure and applies the policy below. On wake the adapter observes again and plans again; DHCP changes to the Wi-Fi service are not Topspot's and are never touched.
- **Crash recovery.** Temporary SCDynamicStore keys vanish with the process. Interface routes go with the utun when its last descriptor closes (`TunnelEngine.swift:160-162`; *inference* that no route outlives it). Reject routes, pf rules and any host routes do not, so they are journaled. The journal is written ahead of each change, in the root-only state directory, whole and atomically (the `KillSwitchStateStore` pattern). At helper start, a journal found means a crash: plan with `.crashRecovery`.

## Restore and fail-closed

`RouteJournal` (`Packages/TopspotCore/Sources/TopspotCore/RouteJournal.swift`) is the pure part:

- Each change is a typed, Codable entry: target (route by family and full prefix, DNS resolvers of a service, a proxy setting of a service), the value observed just before, and the value set. Malformed targets or values are refused when recorded and when a persisted journal is read, so nothing from the file reaches a command line unchecked.
- A plan restores only what Topspot owns, newest change first. A target restores only if it still holds what Topspot set; if it already holds the value Topspot found it is done; anything else was changed by the user or another tool and is preserved and reported. Several changes to one target restore in one step to the value Topspot first found in its latest unbroken run of changes.
- Every step carries the value it expects, so the executor compares and sets at the moment it acts. A plan can be run again: what is restored stays restored, and a failed or unreadable target stays in the journal and is surfaced as unresolved cleanup.
- **Default:** any end of the session restores ordinary networking.
- **Fail-closed (opt-in):** stored in the journal so it survives a crash. After an unexpected failure or a crash, nothing is restored and the user is told the Mac is blocked and how to unblock it; the block itself (reject routes, pf anchor) is journaled like any other change. An **intentional disconnect always restores**, fail-closed or not, so the user can always get back to ordinary networking from the menu.

## Authorization before any privileged helper runs

1. **Project authorization.** Adding a privileged helper to Topspot is a separate decision by the project owner (D10 keeps it out of the apps; the board's R1.2 closed-lid keep-awake question waits on the same authorization). Until then, system routing stays a design.
2. **User consent in the app.** Off by default. Before registering anything, the app says what changes: a tunnel interface, routes for all IPv4 and IPv6 internet traffic, DNS while connected, and, if chosen, fail-closed blocking. It names how to undo it and that routes are restored on disconnect.
3. **macOS approval.** The helper is registered with `SMAppService.daemon`; macOS requires the user to approve it in System Settings › Login Items before it runs. Whether a sandboxed `TopspotMac` can register and talk to it as configured is unverified *(inference to test)*.
4. **Least privilege.** The helper accepts only the signed Topspot app (`main.swift:15-27`), validates every XPC value (`XPCInput`), starts no engine from the user-writable bundle (`TunnelEngine.swift:222-233`), never touches Personal Hotspot, and offers an uninstall path that unregisters it and restores from the journal first.
