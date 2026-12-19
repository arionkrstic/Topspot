# Topspot: privacy policy (draft)

*Draft of 19 December 2026, for the maintainer's review. Not legal advice and not yet published. Written from the current source code; Topspot has not yet been built, run on devices or submitted, so every statement below must be checked again against the first release. Text in [square brackets] is for the maintainer to fill in.*

This policy covers the Topspot apps for Mac and iPhone. It is not the inherited Passthrough Remote policy in [PRIVACY.md](PRIVACY.md), which describes a different app with relay servers and saved sign-ins; none of that applies here.

Topspot lets your own Mac use your own iPhone's cellular data. The two devices talk to each other directly, over Bluetooth plus peer-to-peer Wi-Fi, Bluetooth alone, or a USB cable you choose. Topspot never uses Personal Hotspot.

## The short version

- **We collect nothing.** Topspot has no server, no accounts, no analytics, no advertising, no crash reporting and no tracking. The apps send nothing to [maintainer name] or to any third party.
- **Your traffic goes where your apps send it.** It travels from your Mac, encrypted, to your iPhone, and leaves through your iPhone's cellular connection. Topspot does not record which sites or services you use.
- **Diagnostics leave your device only if you share them**, and they contain no addresses, sites, device names, identifiers, keys or traffic.

## What stays on each device

| What | Where | Details |
|---|---|---|
| The device's own key | Keychain, on each device | A private key made on the device. Kept only on this device: not synced through iCloud Keychain and not usable on another device. |
| Paired devices | Keychain, on each device | The public key of each device you paired with. No device names, no times. The apps label a paired device "Mac" or "iPhone" followed by six characters derived from its key. |
| Failed pairing attempts | Keychain, on each device | On the iPhone: the times of recent failed pairing attempts (at most 32) and when any pairing lockout ends, so that repeated guessing stays slowed down across restarts. The Mac saves an empty record and does not use it. |
| Settings | iPhone: the app's own storage | Only whether you have seen the welcome screen. The Mac app stores no settings: its data mode returns to Auto and Keep awake to off each time it opens. |
| Connection timeline | Memory only, on each device | A list of connection events (see "Diagnostics" below), at most 4,096 entries. It is lost when the app quits and is never written to disk by Topspot. |
| Traffic totals | Memory only, on each device | Upload and download rates and byte counts for the current session, shown in the apps. |

Removing a Mac in the iPhone app deletes its key from the iPhone. Whether Keychain items remain after you delete the app, or come back when you restore a backup to the same device, has not yet been checked [to be confirmed before release].

## What nearby devices can see

Topspot's links are encrypted and only paired devices can use them, but some radio activity is visible to anyone nearby:

- **Bluetooth.** While sharing is started, or while a pairing window is open, the iPhone advertises Topspot's Bluetooth service. The advertisement carries Topspot's fixed service number and no name or key of Topspot's, so a nearby scanner can tell that a Topspot iPhone is near. Whether iOS lets a device that connects read the iPhone's own Bluetooth name has not yet been checked [to be confirmed on devices]. The Mac only scans; it does not advertise.
- **Peer-to-peer Wi-Fi.** When a peer Wi-Fi link starts, the Mac publishes a local network service (`_topspot._tcp`) with a random name and a short tag that changes with every session and cannot be used to link sessions. Topspot is designed to publish it only on Apple's peer-to-peer Wi-Fi interface; until that is confirmed on devices, assume that other devices on the same Wi-Fi network may see that a Topspot Mac is accepting a connection.
- **Traffic patterns.** Anyone who can receive the radio signals can see how much is sent and when, but not what.

## Your internet traffic

- Apps on your Mac reach Topspot through a proxy on the Mac at 127.0.0.1, port 17890. It accepts connections only from the Mac itself. Any app or user account on the Mac can use it while Topspot is connected.
- The traffic travels to the iPhone over an encrypted link that only your paired devices can open. The iPhone then opens the connection your app asked for, over cellular only (never over Wi-Fi), and it refuses private and local network addresses.
- The iPhone has to read the address of each connection in order to open it. Topspot's own code does not record those addresses or the content of your traffic, and they are not in the diagnostics. Some connection code Topspot inherits from Passthrough writes a few connection messages to Apple's on-device system log; in release builds the addresses in them are marked private, which Apple's logging hides unless the device is set up to reveal them. These messages stay on the device and Topspot does not show or export them. [Maintainer: decide whether to remove these messages before release, then update this paragraph.]
- When your app gives a name rather than an address, the iPhone looks it up using the iPhone's own DNS servers, which are normally your carrier's.
- If an app on your Mac sends a DNS lookup to a local address (for example your Wi-Fi router), the iPhone sends it to the iPhone's own DNS server instead. If the iPhone has no usable DNS server, it sends that lookup to the public resolver 1.1.1.1, run by Cloudflare, whose own privacy policy then applies.
- Sites and services you use see your iPhone's cellular IP address. Your carrier carries the traffic as it carries the iPhone's own.

Topspot does not change your Mac's network settings. If you set your Mac or its apps to use Topspot's proxy, you choose which traffic goes through it.

## Diagnostics you choose to share

Each app keeps a timeline of connection events in memory so that problems can be investigated. It contains:

- status changes, which link was proposed, used, ready or failed (Bluetooth, peer-to-peer Wi-Fi, USB), what kind of network path a link actually used (for example "peerToPeer" or "infrastructureWiFi"), resumed stream counts, queued byte counts and timings;
- Bluetooth on or off, cellular available or not;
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
