# Topspot: privacy policy (draft)

*Draft of 21 December 2026, for the maintainer's review. Not legal advice and not yet published. This describes candidate code, not verification of a released build; check the actual release before publishing. Text in [square brackets] is for the maintainer to fill in.*

This policy covers the Topspot apps for Mac and iPhone. It is not the inherited Passthrough Remote policy in [PRIVACY.md](PRIVACY.md), which describes a different app with relay servers and saved sign-ins; none of that applies here.

Topspot lets your own Mac use your own iPhone's cellular data. The two devices talk to each other directly, over Bluetooth plus peer-to-peer Wi-Fi, Bluetooth alone, or a USB cable you choose. Topspot never uses Personal Hotspot.

## The short version

- **We collect nothing.** Topspot has no server, no accounts, no analytics, no advertising, no crash reporting and no tracking. The apps do not send a diagnostics feed to the maintainer. Mac route verification does contact external connectivity services, as described below.
- **Your traffic goes where your apps send it.** It travels from your Mac, encrypted, to your iPhone, and leaves through your iPhone's cellular connection. Topspot does not record which sites or services you use.
- **Diagnostics leave your device only if you share them**, and they contain no addresses, sites, device names, identifiers, keys or traffic.

## What stays on each device

| What | Where | Details |
|---|---|---|
| The device's own key | Keychain, on each device | A private key made on the device. Kept only on this device: not synced through iCloud Keychain and not usable on another device. |
| Paired devices | Keychain, on each device | Public pairing keys, not the phone’s system name. The Mac displays “iPhone” with a number when needed. |
| Optional phone labels | Mac app preferences | A name you choose under Advanced → Rename. It stays separate from the pairing key, is not sent to the phone or exported with diagnostics, and can be cleared by saving a blank name. |
| Failed pairing attempts | Keychain, on each device | On the iPhone: the times of recent failed pairing attempts (at most 32) and when any pairing lockout ends, so that repeated guessing stays slowed down across restarts. The Mac saves an empty record and does not use it. |
| Settings | iPhone: the app's own storage | Only whether you have seen the welcome screen. The Mac app stores no settings: its data mode returns to Auto and Keep awake to off each time it opens. |
| Connection timeline | Memory only, on each device | A list of connection events (see "Diagnostics" below), up to 4,096 session entries, plus up to 64 routing milestones on the Mac. It is lost when the app quits and is never written to disk by Topspot. |
| Traffic totals | Memory only, on each device | Upload and download rates and byte counts for the current session, shown in the apps. |

Removing a Mac in the iPhone app deletes its key from the iPhone. Whether Keychain items remain after you delete the app, or come back when you restore a backup to the same device, has not yet been checked [to be confirmed before release].

## What nearby devices can see

Topspot's links are encrypted and only paired devices can use them, but some radio activity is visible to anyone nearby:

- **Bluetooth.** While sharing is started, or while a pairing window is open, and no Mac is connected, the iPhone advertises Topspot's Bluetooth service. The advertisement carries Topspot's fixed service number and no name or key of Topspot's, so a nearby scanner can tell that a Topspot iPhone is near. Whether iOS lets a device that connects read the iPhone's own Bluetooth name has not yet been checked [to be confirmed on devices]. The Mac only scans; it does not advertise.
- **Peer-to-peer Wi-Fi.** When a peer Wi-Fi link starts, the Mac publishes a local network service (`_topspot._tcp`) with a random name and a short tag that changes with every session and cannot be used to link sessions. Topspot is designed to publish it only on Apple's peer-to-peer Wi-Fi interface; until that is confirmed on devices, assume that other devices on the same Wi-Fi network may see that a Topspot Mac is accepting a connection.
- **Traffic patterns.** Anyone who can receive the radio signals can see how much is sent and when, but not what.

## Your internet traffic

- When you press **Connect** in the native-routing build, Topspot verifies the route with an HTTPS request to Apple’s connectivity page, with example.org as an alternative. While routed, Topspot schedules another check 60 seconds after a successful check. A temporary DNS, network or timeout failure on a previously verified route schedules a retry after 30 seconds. An explicit retry or a path change can also trigger a check. Disconnect cancels pending checks. The contacted service can see ordinary HTTPS connection metadata, including a source network address and timing. These requests do not send your diagnostics or your browsing history. A separate local relay handshake does not contact an external site.

- The native routing helper uses a local relay on the Mac at 127.0.0.1, port 17890. It accepts connections only from the Mac itself. Any app or user account on the Mac can use it while Topspot is connected.
- The traffic travels to the iPhone over an encrypted link that only your paired devices can open. The iPhone then opens the connection your app asked for, over cellular only (never over Wi-Fi), and it refuses private and local network addresses.
- The iPhone has to read the address of each connection in order to open it. Topspot does not record those addresses or the content of your traffic. The connection code Topspot inherits from Passthrough is set so that its messages to Apple's on-device system log name no site, address, port or DNS server; they record only events such as a connection failing and why, with counts.
- When your app gives a name rather than an address, the iPhone looks it up using the iPhone's own DNS servers, which are normally your carrier's.
- If an app on your Mac sends a DNS lookup to a local address (for example your Wi-Fi router), Topspot asks iOS to resolve supported questions on the cellular connection instead. If that connection is unavailable, the lookup fails. The phone does not choose a public resolver as a fallback.
- Sites reached through the phone see the cellular connection’s public network address. Your carrier carries the traffic as it carries the iPhone's own.

In a native-routing build, choosing **Connect** requests changes to the Mac’s routing and DNS through a signed helper. macOS may require approval in System Settings. **Disconnect** requests restoration of the settings Topspot owns. If restoration has not been independently confirmed, the menu says so. Do not enable a persistent Wi-Fi proxy for Topspot.

The Mac helper may log a short series of local VPN observations while routing. The entries describe packet direction, interface roles, default route availability and DNS binding. They omit names, addresses, packet contents and exact counts. They do not test a specific private peer.

## Diagnostics you choose to share

Each app keeps a timeline of connection events in memory so that problems can be investigated. It contains:

- status changes, which link was proposed, used, ready or failed (Bluetooth, peer-to-peer Wi-Fi, USB), what kind of network path a link actually used (for example "peerToPeer" or "infrastructureWiFi"), resumed stream counts, queued byte counts and timings;
- Bluetooth on or off, cellular available or not;
- on the Mac, observed route stages and outcomes such as helper approval, interface creation, connection checks and restoration;
- on the iPhone, app lifecycle events from a fixed list (for example launch, background, locked, unlocked), so the timeline shows when the iPhone was locked;
- for each event, the seconds since the app started. No dates or clock times.

It contains no websites, host names or IP addresses, no device names or identifiers, no keys, no traffic contents and no free text from the other device: every entry is a fixed kind of event with a fixed kind of value.

It leaves the device only when you choose: **Share diagnostics** in the iPhone app's Diagnostics screen opens the share sheet, and **Copy diagnostics** in the Mac menu copies it to the clipboard. Where it goes then is up to you, and the privacy terms of the app or person you send it to apply. On a Mac, Universal Clipboard may make copied text available to your other Apple devices.

## On the Lock Screen

While sharing is started, the iPhone shows a Live Activity on the Lock Screen and in the Dynamic Island: status, how many Macs are connected, which link is used, a rough activity level (Idle, Light, Moderate, Heavy), bytes this session and how long it has run. Anyone who can see your Lock Screen can see this. It never shows sites, addresses, names or keys. It is updated by the app on the device; Topspot uses no push service for it.

## Permissions

Topspot asks for Bluetooth (on both devices, to find and control the paired device and sometimes to carry data) and local network access (on both devices, for the direct peer-to-peer Wi-Fi link). It does not ask for location, contacts, photos, camera, microphone, notifications or tracking.

## Your carrier and data plan

Traffic shared through Topspot uses your iPhone's cellular data and counts against your plan like the iPhone's own. Some carriers' terms limit using a phone's data for other devices. Topspot does not change how your carrier classifies or charges for traffic and makes no promise about it; check your plan's terms.

## Children

Topspot is not directed at children and collects no data from anyone.

## Changes

If this policy changes, the new version will be published at [policy address] with a new date at the top. [The maintainer decides how users are told about material changes.]

## Contact

Questions about this policy: [maintainer contact].
