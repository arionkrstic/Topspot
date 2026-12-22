# Check the Mac connection

**Internet verified** means an ordinary HTTPS request used Topspot’s interface. The phone link alone does not prove that. Expand **Advanced** for relay, routing and restoration details, or choose **Rename** to give a paired iPhone a local name. **Tailscale: Not tested** means Topspot has not verified your private peer. Leave the VPN on. Traffic figures are relay measurements, not your carrier bill or a speed test.

## Automated check, no changes to your computer’s network

Run `sh tools/tests/topspot-macos/native-menu/test.sh` in the checkout with Swift installed. It takes synthetic phase, transport, listener and restoration inputs into the presentation code used by the actual menu and menu bar icon. The fixture also checks that exported routing events stay bounded and use only fixed labels. It does not run the app or install anything.

## Current release gate

The **standard sandboxed app** is relay-only. The signed **TopspotDirect** app routed ordinary IPv4 HTTPS on a physical pair. [Foreground run and limits](../evidence/FOREGROUND-ROUTING.md). Keep the gateway visible. Do not depend on private VPN access during a test: private reachability failed while public HTTPS kept working. Keep a local way to disconnect. Do not change the system proxy or disable a VPN to make a test pass.

## Attended check on your own Mac and iPhone

These are checks to perform, **not results**. An unsigned build does not confirm that Safari can use your phone. Install or approve a helper **only if you separately choose to** on a candidate expressly cleared for signed, attended testing, when temporarily losing Internet is acceptable. Keep both devices accessible, leave existing private networking enabled, and use your own paired devices and destinations. Do not install a service or change routes just to run the portable fixture.

1. **Starting point:** With Topspot disconnected, open one public HTTPS page and a private service you normally reach through Tailscale, by its usual name. Note which work. Leave the phone gateway in the foreground for this first check.
2. **Connect:** Choose your paired phone, then **Connect**. If prompted, approve Topspot in System Settings and return to the menu. Before approval and verification, the menu and menu bar must not indicate a verified connection. If you decline approval, you should be able to stop without losing ordinary networking.
3. **Verify independently:** Once the menu says **Internet verified**, open a new public HTTPS page in Safari, without configuring a browser proxy, then reopen the private service by its private name. If the system has ordinary Wi-Fi too, a page loading on its own does not identify its path. Compare the Mac route evidence with the phone’s counters for the same transfer; report anything not independently attributable as unknown. Record IPv4, IPv6, public DNS and private DNS separately if you can test them.
   Keep the session active for at least six minutes. Observe a new check about a minute after each success, without pressing Retry. Verify public HTTPS, private DNS and actual private peer traffic separately throughout. On a transient public failure, the menu must stop claiming verified access. A name resolving is not a peer reachability test.
4. **Recovery:** First test explicit **Disconnect**. Recheck both original destinations and note if the menu reports that restoration is unconfirmed. Only after that passes in a controlled environment, repeat with an interrupted phone link and then sleep/wake. Never treat an old green icon or a previous transfer as proof after a change.
5. **If a stage fails:** Note the displayed stage, the link in use, and what still worked. **Advanced → Copy diagnostics** exports the app’s redacted observations. Review the text before sharing. If restoration is unconfirmed, use **Check restoration** and keep the failure visible; do not remove unrelated routes, edit Wi-Fi proxy settings or disable Tailscale to make the test pass. Stop if ordinary connectivity is affected.

A successful portable fixture or unsigned build is not evidence of approval, DNS correctness, Safari routing, Tailscale coexistence, or recovery on an actual device.
