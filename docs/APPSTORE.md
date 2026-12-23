# Topspot · permissions, privacy and App Review readiness

Status 2026-12-19: written from source inspection on Linux. Nothing here has been generated with XcodeGen, built, signed, run on a device or submitted. Every statement about what Apple accepts is a plan to verify, not a result. (`docs/APP_STORE.md` is the inherited Passthrough Remote page and does not apply to Topspot.)

Link policy: [ARCHITECTURE.md](ARCHITECTURE.md#what-it-does). No private APIs, misleading background modes, fake audio, location tricks or dummy VPN.

## Where things are defined

| Target | Bundle ID | Floor | Info.plist | Entitlements | Privacy manifest |
|---|---|---|---|---|---|
| `TopspotMac` (menu bar app) | `$(TOPSPOT_ID).mac` | macOS 14.5 | `Topspot/macOS/Info.plist` | `Topspot/macOS/TopspotMac.entitlements` | `Topspot/macOS/PrivacyInfo.xcprivacy` |
| `TopspotPhone` (gateway) | `$(TOPSPOT_ID).ios` | iOS 17.5 | `Topspot/iOS/Info.plist` | none | `Topspot/iOS/PrivacyInfo.xcprivacy` |
| `TopspotWidgets` (Live Activity, embedded in `TopspotPhone`) | `$(TOPSPOT_ID).ios.widgets` | iOS 17.5 | `Topspot/Widgets/Info.plist` | none | `Topspot/Widgets/PrivacyInfo.xcprivacy` |

- `Topspot.yml` is the source of truth for Info.plist and entitlements keys. XcodeGen rewrites those files on every `xcodegen generate`; the committed copies mirror the YAML plus XcodeGen's default bundle keys. Edit the YAML, not the plists.
- Privacy manifests are hand-written resources in each target's own folder (not in the shared `Topspot/Shared` or `Topspot/Activity` folders, which would copy them twice).
- The floors are PassthroughCore's (iroh-ffi's xcframework). Lowering them needs the A1 manifest split.
- `TOPSPOT_ID` is the placeholder `org.example.topspot` in `Config/Topspot.xcconfig`. Real IDs and the team go only in the gitignored `Config/TopspotSigning.xcconfig`.
- `CFBundleShortVersionString` and `CFBundleVersion` read `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in every target, so the widget always matches its app.

## Permissions

| Permission | Where | What it is for | If the user says no |
|---|---|---|---|
| Bluetooth (`NSBluetoothAlwaysUsageDescription`) | Mac and iPhone | The Mac (central) finds the paired iPhone (peripheral), runs the authenticated control session and agrees every mode change. Also carries data in BLE mode. | No mode can start: BLE control is mandatory. Both apps say that Bluetooth must be allowed for Topspot in Settings. |
| Local network (`NSLocalNetworkUsageDescription`, `NSBonjourServices` = `_topspot._tcp`) | Mac and iPhone | The Mac publishes `_topspot._tcp` and listens; the iPhone browses and dials it with peer-to-peer enabled, so the link can run over AWDL. Every link is encrypted and bound to the BLE session; unpaired peers fail the handshake. | Peer Wi-Fi is unavailable. BLE data and a selected USB link still work because they need no local-network permission. macOS shows this prompt from macOS 15. |
| Live Activities (`NSSupportsLiveActivities`) | iPhone | Status on the Lock Screen and Dynamic Island: client count, transport, coarse throughput, bytes, duration, stale or offline. No destinations or secrets. | Nothing changes except that status is only in the app. |
| Cellular data (system setting, no key) | iPhone | The gateway's egress sockets require cellular. | Outbound connections fail; the gateway never falls back to Wi-Fi egress (`strictCellular`). Settings › Cellular › Topspot must be on. |
| "Trust This Computer?" (system, not Topspot's) | iPhone, USB only | usbmuxd's own pairing. Topspot gives the cable no trust; the data link runs its own bound handshake. | usbmuxd may not forward the connection; USB only fails with a reason. Needs a device check (U1.1). |

Not requested, on purpose: location, camera, microphone, contacts, photos, notifications, tracking (ATT), Personal Hotspot, Network Extension, the multicast networking entitlement (Bonjour through `NWBrowser`/`NWListener` does not need it), Wi-Fi information (no SSID is read), App Groups, and `UIRequiredDeviceCapabilities` (none would exclude anything usefully; the app is iPhone-only through `TARGETED_DEVICE_FAMILY = 1`).

APIs used without any permission: `ProcessInfo.thermalState`, `UIDevice` battery level and state, the IOKit no-idle-sleep power assertion and power-source reading on the Mac (`KeepAwake`, opt-in), screen brightness and the idle timer in Pocket Mode (foreground only), the share sheet and the pasteboard for diagnostics the user chooses to export.

## Entitlements

**Mac (`TopspotMac.entitlements`).**

- `com.apple.security.app-sandbox`: required for the Mac App Store.
- `com.apple.security.device.bluetooth`: CoreBluetooth central in the sandbox.
- `com.apple.security.network.server`: the peer Wi-Fi listener and `LocalProxy` on 127.0.0.1:17890.
- `com.apple.security.network.client`: outgoing sockets. The Mac mostly accepts connections, so this may be removable; try the first signed build without it and keep it only if Bonjour or the USB path breaks.
- `keychain-access-groups` = `$(AppIdentifierPrefix)$(TOPSPOT_ID).mac`: `KeychainDeviceStore` uses the data protection keychain, which on macOS needs an access-group entitlement authorized by a provisioning profile (Apple TN3137). It is the app's own group; nothing is shared. Consequence: running the Mac app needs a development team. Compile-only checks still work with `CODE_SIGNING_ALLOWED=NO`.
- `ENABLE_HARDENED_RUNTIME = YES` (build setting): needed only for a notarized Developer ID build; harmless otherwise.

**iPhone and widget.** No entitlements file. The default app-ID Keychain group is enough (the widget reads nothing from the Keychain), ActivityKit needs no entitlement, and no App Group is needed because ActivityKit delivers the Live Activity's content.

## Open decision · sandbox and usbmuxd (U1.1)

`USBLink` reaches usbmuxd through the Unix socket `/var/run/usbmuxd`. The inherited Passthrough Mac app is not sandboxed, so this was never tested in a sandbox. `network.client` covers IP sockets, not a Unix socket path, so the sandbox will most likely deny it. `USBLink` then reports `.unavailable` (its note says USB only is unavailable), and Auto, peer Wi-Fi and BLE are unaffected. **Nothing is enabled for this by default.** Options, recorded as comments in `Topspot.yml`:

| Option | What | Cost |
|---|---|---|
| A | App Store build with `com.apple.security.temporary-exception.files.absolute-path.read-write` = `/private/var/run/usbmuxd` | Temporary exceptions need a written justification and are often rejected. Unverified that a file exception covers `connect()` on a socket. |
| B | Separate Developer ID build outside the App Store: sandbox off, hardened runtime on, notarized | Two distributions to maintain; USB only would not exist in the App Store build. |
| C | App Store build stays as it is; USB only is documented as unavailable there | Simplest review; loses the USB mode for App Store users. |

Decide only after a device result: build signed and sandboxed, select USB only with one iPhone attached, and record in `evidence/` (sanitized: no device identifiers or paths) whether `USBLink` reports `.unavailable` / `sandboxDenied`, then repeat with option A in a local, uncommitted entitlements change. The maintainer chooses; this page does not.

## Background mode position

Topspot is foreground-first (L1.1: the supported first path is the gateway app in the foreground; D06: the Live Activity is not an execution mechanism; D14: locked-screen behavior is decided by measurement).

- The iPhone declares exactly one background mode, `bluetooth-peripheral`. Topspot's iPhone is a real CoreBluetooth peripheral that the user's Mac connects to: the mode lets it keep advertising, answer the Mac's control requests and carry BLE data while the app is in the background, which is what the mode is for. `ControlPeripheral` also uses a state restoration identifier, which CoreBluetooth only allows with this mode.
- Limits, stated plainly: the mode does not keep the app running for peer Wi-Fi data or the proxy. iOS may suspend the app and its sockets in the background or when locked; whether and when that happens is unmeasured (W2). The app must not use Bluetooth wakes to hold Wi-Fi links open as a keepalive, and Topspot claims no locked-screen Wi-Fi behavior.
- Never declared: `audio`, `location`, `voip`, `fetch`, `processing`, `external-accessory`, `bluetooth-central` (the iPhone is never a central), and no background tasks, silent audio or dummy tunnels.
- The Mac has no background-mode concept; the menu bar app runs while open. The optional keep-awake assertion is user-chosen, released on disconnect, quit and safety stops.
- If App Review questions the mode, or W2 shows it serves nothing useful, the fallback is a foreground-only release: drop the mode and the restoration identifier together (a Swift change in `ControlPeripheral`'s caller, outside this page's files).

## Privacy manifests and the App Privacy answers

- **Tracking:** none. `NSPrivacyTracking` is false and there are no tracking domains.
- **Collected data:** none. Topspot has no server, accounts, analytics, advertising or crash reporting. Diagnostics (typed, redacted trace events with offsets from the app's own start, no destinations, identifiers or payloads) stay on the device until the user exports them with Share diagnostics (iPhone) or Copy diagnostics (Mac) to a destination of their choosing. That is user-initiated sharing, not collection, so App Store Connect's App Privacy answer is "Data Not Collected". Revisit if any automatic upload is ever added.
- **Required-reason APIs** (Mac and iPhone; the widget declares none):

| Category | Reason | Why |
|---|---|---|
| `NSPrivacyAccessedAPICategorySystemBootTime` | `35F9.1` | `ProcessInfo.systemUptime` is the monotonic clock for timers, backoff, the pairing confirmation, Live Activity throttling and the trace. Only elapsed times between the app's own events leave the device, inside a user-shared trace. |
| `NSPrivacyAccessedAPICategoryUserDefaults` | `CA92.1` | iPhone: `@AppStorage("topspot.introSeen")`. Both: inherited PassthroughCore code linked into the binary (pairing, hotspot and hosting helpers Topspot never calls). App-only data. |
| `NSPrivacyAccessedAPICategoryFileTimestamp` | `C617.1` | Inherited `PassthroughLog` reads its own log file's modification date and size in the app container when a file is attached. Topspot attaches none today; declared because the code is linked. |

swift-crypto is CryptoKit on Apple platforms and adds no required-reason API. Re-check after the A1 split: if PassthroughCore's unused code leaves the binary, drop the UserDefaults (Mac) and file timestamp declarations that no longer apply.

## Other submission items still open

- **App icons:** there is no asset catalog in `Topspot/`, so archives will fail App Store validation until original icons are added (N1.1 assets).
- **Privacy policy URL:** `docs/PRIVACY.md` is Passthrough Remote's. Topspot's draft, [PRIVACY-TOPSPOT.md](PRIVACY-TOPSPOT.md), still needs the maintainer's review and a published address.
- **Export compliance:** Topspot encrypts its links (Noise over CryptoKit). `ITSAppUsesNonExemptEncryption` is deliberately not set; the answer is the maintainer's legal decision.
- **Category:** the Mac sets `LSApplicationCategoryType = public.app-category.utilities`; change it if the store listing uses another.
- **Review risk to expect:** a connection-sharing app between the user's own devices invites questions about carrier terms and about background use (check the current App Review Guidelines 2.5.1 public APIs and 2.5.4 background services). The review notes below answer them directly.

## Review notes to give Apple (draft)

> Topspot lets you use your iPhone's cellular data on your own Mac, without Personal Hotspot. You pair the two devices once in the apps and confirm a matching code on both. The Mac controls the iPhone over Bluetooth LE; data goes over a direct, encrypted peer-to-peer Wi-Fi link, over Bluetooth LE when Wi-Fi is not available, or over USB only if the user chooses it. Only paired devices can connect, and the Mac's proxy listens on 127.0.0.1 only.
>
> Bluetooth: required in both apps for the control link. Local network: the Mac advertises one Bonjour service (`_topspot._tcp`) and the iPhone connects to it directly. Live Activity: status only.
>
> Background: the iPhone declares only `bluetooth-peripheral`, because it acts as a Bluetooth LE peripheral for the user's Mac. Topspot is designed to be used with the iPhone app open; it uses no audio, location, VoIP or other mechanism to stay running, and makes no claim to work while locked.
>
> Topspot has no server or account and collects no data. To test it you need a Mac (macOS 14.5 or later) and an iPhone (iOS 17.5 or later) with cellular data: open Topspot on the iPhone and tap Start, open Topspot from the Mac's menu bar, pair and confirm the code, then set the Mac's apps or system proxy to SOCKS5 127.0.0.1:17890. A demo video can be provided.

Adjust the last paragraph to what the shipped UI actually does (routing ownership is R1) before sending.

## First build on a Mac · checklist

Record each result in the README gate and, for device runs, a sanitized `evidence/` summary (no device names, identifiers, destinations or personal paths).

1. With XcodeGen, full Xcode, and the macOS, iOS Simulator, and iPhoneOS SDKs installed, run `python3 tools/apple-smoke.py --device-sdk` from a clean checkout of the revision to test. This unsigned gate checks both projects (Standard and Direct) on Mac, generic iPhone Simulator and generic iPhoneOS, and does **not** install or launch anything; stop if it fails. If your development shell sets a global Xcode config, use `env -u XCODE_XCCONFIG_FILE python3 tools/apple-smoke.py --device-sdk` to omit it just for this process.
2. `cp Config/TopspotSigning.xcconfig.example Config/TopspotSigning.xcconfig`, then set your own `TOPSPOT_ID` and `DEVELOPMENT_TEAM`. Never commit it.
3. `xcodegen generate --spec Topspot.yml`
4. `git status --short Topspot/` and `git diff Topspot/`: the regenerated Info.plist and entitlements files must have the same keys and values as the committed copies (formatting-only differences are acceptable; any key difference is a bug to fix in `Topspot.yml`). `plutil -lint Topspot/*/Info.plist Topspot/*/*.entitlements Topspot/*/PrivacyInfo.xcprivacy`.
5. Use the step 1 smoke result for the tested commit as the unsigned compile result. The clean smoke uses a temporary project and does not use the personal signing override in step 2; keep the generated project for your separate attended run.
6. The smoke checks the embedded widget, privacy manifests and menu-bar declaration. The absence of a Dock icon at runtime still requires launching the Mac app.
7. Signed builds: run both schemes on devices with automatic signing. Confirm the Mac's profile carries `keychain-access-groups` (`codesign -d --entitlements - <path to Topspot.app>`), and note whether a free Personal Team accepts it.
8. On devices: each permission prompt appears with the strings above; deny Bluetooth (no mode starts, clear message), deny Local Network (peer Wi-Fi unavailable, BLE still works), turn off cellular data for Topspot (sharing fails, no Wi-Fi fallback), disable Live Activities (no functional change). Pair, confirm, Start, pass traffic in the foreground.
9. Sandbox and usbmuxd: with one iPhone on the cable, choose USB only and record what `USBLink` reports (see the open decision above).
10. Background: background the iPhone app and observe BLE control with the W2 trace tools. Record, do not tune; nothing here may add another background mode.
11. Archive the iPhone app and use Xcode Organizer › Generate Privacy Report; confirm it lists only the three categories above and no collected data. Upload validation will also report the missing icons.
