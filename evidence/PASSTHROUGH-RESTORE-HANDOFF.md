# Topspot: original Passthrough routing restore

**Outcome: development build, not a verified system-wide internet connection.** The direct Mac app’s Connect action now requests the original Passthrough utun engine and its Hev forwarding child. The standard sandboxed app remains relay-only. No installation, privileged helper registration, live route/DNS modification, phone test, or change to existing VPNs was performed in this engineering run.

## What changed, and why

At the starting revision, `8237b9d2cb1429047cb87af52d341bc33b19d182`, the stock engine file matched fork reference `c5096aef10e6503a26e3ed9f977a47b51f412022`. It was **not compiled into the app's helper**: the live entry called the independent in-process `TrialTunnel`. That is a confirmed source/packaging divergence, **not** evidence that we found the cause of a physical DNS timeout.

Current path: **Connect → authenticated phone relay ready → direct host verifies/registers its same-team embedded service → versioned XPC identify/start → PassthroughRouteEngineAdapter → upstream TunnelEngine.start → original Hev child → existing Mac loopback SOCKS/mux → unchanged iPhone socket relay**. No Ethernet frames go to the phone, no new Apple network extension, and no global proxy is set. BLE, peer Wi-Fi and USB retain their existing roles. A real underlay change invalidates old route-verification evidence even if the mux stays ready.

- Original engine, original child launch protocol and linked Hev archive; not a second TCP/IP implementation. Config is IPv4 loopback port 17890, upstream default MTU 8500, IPv6 enabled, SOCKS command 5 for UDP-in-TCP. [Source map, reference configs and deliberate deviations](PASSTHROUGH-ENGINE-RESTORE.md).
- Topspot isolates the signed service, refuses unexpected staging objects, drops privileges before child processing, owns only its temporary routes and DNS service, and avoids upstream repair sweeps. [Ownership and rollback](PASSTHROUGH-HELPER-OWNERSHIP.md).
- Admission still requires service election **and** a real bounded root-SOA response from the selected resolver. Conflict, no valid reply or failure to preserve split DNS means no successful start. A response alone is not proof of ordinary resolution or browsing. [DNS findings and paired-device differential](PASSTHROUGH-RESTORE-DNS.md).
- The standard and direct distributions use separate generated project names and entitlement files. Neither is an installed development credential. Nothing changes the existing application until an owner separately approves and installs a matching signed build.

## Evidence: what actually ran

| Boundary | Result | Limit |
|---|---|---|
| Direct Mac target | Clean unsigned arm64 Debug build; actual helper compile list includes the original engine and child, linked symbols include Hev, old TrialTunnel absent. Identification-only invocation returns `passthrough-utun-hev-child-v1`. | Does not contact launchd or create a utun. |
| Embedded executable | Independent reviewer started the **packaged helper’s child-only entry** twice on a private Unix datagram socketpair; valid statistics, clean SIGTERM exits. Repeated separately in a source/config fixture. | Ordinary account; no system utun, forwarded Internet packets or claim of signed staging. |
| Standard targets | Unsigned sandboxed Mac, iOS simulator SDK and iPhone device SDK builds. | No simulated or physical app launch. Host toolchain reported CoreSimulator/CoreDevice version mismatch; compile success does not resolve it. |
| Core | 809 XCTest cases (583 core, 224 security, 2 Bluetooth), zero failures on macOS. | Portable/synthetic tests; no radio or pass-through physical evidence. |
| Mac traffic | Actual Apple Network.framework relay: 12 matched local admissions; nine known 524,296-byte downloads; three 768 KiB bidirectional echoes and EOF. Listener, admission refusal, explicit stop and handoff state tested. | Single controlled **loopback** origin; no paid cellular or public Internet. [Details](RESTORE-PASSTHROUGH-TRANSPORT.md) |
| DNS | 8 original plus 8 candidate controlled loopback cases exercising matching DNS A/SOA over TCP and command 5, REFUSED, silent UDP and ordinary UDP. 23 offline diagnostic cases; 66 network coexistence assertions. | Not a carrier port-53 or real macOS public/private resolver result. |
| Safety and acceptance | 7 generated-product membership fixtures; 18 no-override ordinary system workload fixtures; 4 helper entry modes, 128 concurrent stops, bounded stuck fake cleanup, 3 startup sequencing outcomes; menu tests invalidate stale HTTPS evidence. | A simulated rollback, root-SOA packet or fixed stage label cannot stand in for physical restoration or phone attribution. |
| Actual UI Connect → ordinary DNS + HTTPS → phone cellular → Disconnect | **NOT RUN / requires attended approval.** | No verified registration on this revision, system browsing, IPv6/QUIC, radio transition, sleep/lock, Tailscale coexistence, or rollback on the real pair. |

The repository's test plan separates each stage. Do not mark R1 or W1 done, extend the timeout, switch resolvers, disable a VPN, or relabel direct SOCKS as system Internet to pass a gate.

## Build without installing

From a fresh checkout of this revision on an Apple-silicon Mac with Xcode, XcodeGen, and the resolved packages available:

```sh
xcodegen generate --spec Topspot.yml
xcodegen generate --spec TopspotDirect.yml
xcodebuild -project TopspotDirect.xcodeproj -scheme TopspotMac -configuration Debug \
  -destination 'generic/platform=macOS' -derivedDataPath /tmp/topspot-review-direct \
  ARCHS=arm64 CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
xcodebuild -project Topspot.xcodeproj -scheme TopspotMac -configuration Debug \
  -destination 'generic/platform=macOS' -derivedDataPath /tmp/topspot-review-standard \
  ARCHS=arm64 CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
xcodebuild -project Topspot.xcodeproj -scheme TopspotPhone -configuration Debug \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath /tmp/topspot-review-ios \
  ARCHS=arm64 CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
xcodebuild -project Topspot.xcodeproj -scheme TopspotPhone -configuration Debug \
  -destination 'generic/platform=iOS' -derivedDataPath /tmp/topspot-review-ios \
  ARCHS=arm64 CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
```

Use otherwise empty DerivedData locations. The engineering run used Xcode 27.3, a local XcodeGen binary and an existing dependency cache with automatic package resolution disabled. No signing material was copied. Do **not** use the old simulator-only or sandboxed trial profile as a native networking candidate. The old upstream installer does not install the Topspot direct app. To compare the tested source set across identical Git trees:

```sh
git ls-tree -r HEAD -- Config Packages Topspot Topspot.yml TopspotDirect.yml macOS Vendor | shasum -a 256
# 8fc79bc24b076aac84d35e058b0abe2d77b7d0744ebb5b490f0f61ea0915686a
```

## Your shortest next test

1. Choose an attended window when the foreground iPhone and Mac are available, a temporary network interruption is acceptable, and any existing VPN/managed proxy can remain protected. Review signing and the proposed installation separately; do not replace a working app or grant a service permission merely to inspect this candidate.
2. Prepare one controlled public HTTPS resource with a fresh public hostname and independently known, nonempty digest. Keep Personal Hotspot off. With no alternative ordinary Mac internet path, verify the independent request fails *before* Connect. Record current network/VPN state locally.
3. In the signed **direct** Mac app, select your paired phone and choose **Connect**. Approve only the matching helper through normal macOS UI. Stop at the first specific stage failure; never run a generic privileged repair script.
4. Perform the [ordinary-system test and independent phone verification](RESTORE-SYSTEM-ACCEPTANCE.md#shortest-meaningful-physical-trial-requires-separate-permission). It must resolve the fresh name, get the known body over HTTPS **without a proxy or interface override**, attribute the local source to the owned utun and independently corroborate that same request at the phone and origin. A direct SOCKS request is a *separate control* if the ordinary request fails.
5. Click **Disconnect**. Confirm the owned interface, service, DNS entries and child disappear, the original ordinary route and resolver choices return, and private/VPN paths still work. Record only stage, result and duration when sharing. If restoration is unclear, stop; use the app's restoration check and exact-helper removal options, never blanket DNS resets, route deletions or process-name kills. The compiled candidate remains unverified until both forwarding and restoration pass.

Source-level rollback: revert the restore commits as a set (including target wiring) after review. That is not an operating-system cleanup, does not delete personal changes, and does not replace a previously installed app.
