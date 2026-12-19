# Build risks for the first Xcode build

2026-12-19, N1, Claude worker BG. A compile read, by hand, of every Apple-only Swift file: the apps
under `Topspot/` (macOS, iOS, Shared, Activity, Widgets) and the package targets `TopspotNetwork` and
`TopspotBluetooth`. **Nothing was compiled.** This host has no Swift toolchain, no Xcode and no Apple
SDK, so this is a reading, not a build result.

## What was checked

- Every call into TopspotCore, TopspotSecurity and PassthroughCore was checked against its
  declaration in this tree: name, argument labels, argument types, optionals, `throws`, access level
  and defaults. The apps cannot use `@testable`, so every symbol they call must be `public`. Every
  symbol they call is `public`.
- Exhaustive switches on package enums: `GatewayEffect`, `GatewaySessionStatus`, `PairingMessage`,
  `PairingConfirmation.Action`, `PeerWiFiLinkEvent`, `ControlConnectPlan`, `PeerCandidateDecision`,
  `BluetoothAvailability`, `GatewaySummary.Health` and `USBMux.Event`. All cover every case. No app
  code switches on `ControlTimeout`, `TraceEvent`, `SessionEffect` or `SessionStatus` (it only
  compares them with `==`).
- Name clashes between the modules each file imports together (PassthroughCore with
  TopspotCore, TopspotSecurity, TopspotNetwork and TopspotBluetooth, and SwiftUI with TopspotCore):
  no top-level public name clashes. `MuxError` exists in both PassthroughCore and `USBMux`, and the
  code always qualifies it as `USBMux.MuxError`.
- Concurrency in Swift 5 mode with `SWIFT_STRICT_CONCURRENCY: minimal` (`Topspot.yml`). No closure
  passed to an explicitly `@Sendable` PassthroughCore parameter (for example `USBMux.listen`,
  `USBMux.connect` or `Mux.streamStates`) mutates or reads a captured local `var`. Weak captures in
  capture lists are immutable bindings, and upstream code uses the same pattern
  (`DeviceWatcher.swift`). Capturing values that are not `Sendable` gives at most a warning in
  Swift 5 mode.
- CoreBluetooth and NSObject: `BLELinkCore` is an `NSObject` subclass. It overrides only members
  declared in class bodies, and every delegate method matches the SDK selector.
- Network.framework: every signature used exists for iOS 17 and macOS 14.
- SwiftUI and Observation: every model is `ObservableObject` with `@Published`, used through
  `@StateObject` or `@ObservedObject`. Nothing uses `@Observable`.
- Imports: every file imports the modules whose top-level names it uses. Upstream files such as
  `HotspotModel.swift` show that `ObservableObject` is visible through Foundation.

No spot was certain to fail, so **no source file was changed**. The spots below are the uncertain
ones, ordered from most to least likely to need a fix. "Likely fix" means the smallest change if the
compiler objects. Do not apply a fix before the compiler asks for it.

## Uncertain spots

| # | File:line | What may fail | Likely fix |
|---|---|---|---|
| 1 | `Topspot/iOS/GatewayView.swift:83-88` | `warningsSection` reads `conditions.thermalWarning` and `batteryWarning`, which belong to the `@MainActor` class `DeviceConditions`. The property is not `body`. In SDKs where `View` is not `@MainActor` as a whole (Xcode 15.x), this is an access from a non-isolated synchronous context, which Swift 5 mode reports as an error. Xcode 16 and later make every `View` member `@MainActor`, so it compiles there. | Build with a current Xcode (docs/APPSTORE.md). If Xcode 15 must be used, mark `warningsSection` `@MainActor`. |
| 2 | `Topspot/macOS/KeepAwake.swift:44-47, 82-85` | `?.takeRetainedValue()` and `?.takeUnretainedValue()` on IOKit results only compile while the SDK imports those functions without nullability annotations, as `Unmanaged<…>!`. If an SDK marks them `_Nonnull`, `?.` on a value that is not optional is an error. | Drop the `?` and keep the guard on the converted value. |
| 3 | `Topspot/macOS/KeepAwake.swift:65-67` | `kIOPMAssertionTypePreventUserIdleSystemSleep as CFString` assumes the `CFSTR` macro imports as `String`. | Use `"PreventUserIdleSystemSleep" as CFString`, which is the same value. |
| 4 | `Packages/TopspotCore/Sources/TopspotBluetooth/ControlCentral.swift:202-203` | `centralManager(_:willRestoreState:)` and `CBCentralManagerRestoredStatePeripheralsKey` are compiled for macOS too. Both should be available on macOS 10.13 and later. If an SDK marks either unavailable on macOS, the build fails. | Wrap the method in `#if os(iOS)`, as is already done for the restore option key. |
| 5 | `Topspot/macOS/MenuView.swift:14-111` | One `VStack` has 13 children. That needs SwiftUI's variadic `ViewBuilder` (macOS 14 SDK and deployment target, both met). The large `body` may also hit "unable to type-check this expression in reasonable time". | Move groups of children into private computed views. |
| 6 | `Topspot/Shared/RecordByteStream.swift:119-135`, called at `Topspot/macOS/ClientController.swift:715-717` and `Topspot/iOS/GatewayController.swift:721-723` | Generic `Owner` is inferred from `owner: self` while three shorthand closures (`$0.streams`, `$0.sendBluetoothData($1)`) call private members. | Write `forBluetoothSession(owner: self as ClientController, …)` (or `GatewayController`), or give the closure parameters types. |
| 7 | `Topspot/iOS/GatewayView.swift:66` | `gateway.activeClient.map(Self.label)`: with `View` `@MainActor` (Xcode 16 and later), `Self.label` is a `@MainActor` function value converted to a non-isolated parameter of `Optional.map`. Swift 6.0 and later accept this in the same isolation (SE-0434). An older compiler might not. | `gateway.activeClient.map { Self.label($0) }`. |
| 8 | `Packages/TopspotCore/Sources/TopspotBluetooth/ControlCentral.swift:115, 196` | `if let peripheral` shorthand: the stored property `peripheral` shares its base name with the `CBPeripheralDelegate` methods `peripheral(_:…)`. Only the property is optional, so the property should win. | `if let peripheral = self.peripheral`. |
| 9 | `Topspot/macOS/ClientController.swift:891`, `Topspot/iOS/GatewayController.swift:925` | `pairing = (initiator, nil)` assigns an unlabeled tuple with a `nil` element to an optional tuple with labels. | `pairing = (initiator: initiator, confirmation: nil)` (likewise `responder:`). |
| 10 | `Topspot/Shared/RecordByteStream.swift:58` | `completion(refused ? DataLinkClosed() : nil)`: the ternary must join to `Error?`. | `refused ? DataLinkClosed() as Error : nil`. |
| 11 | `Topspot/Shared/RecordByteStream.swift:25-26` | `NSLock.withLock` returning a value. It is available on macOS 14 and iOS 17, both met. | Use `lock.lock(); defer { lock.unlock() }`. |
| 12 | `Packages/TopspotCore/Sources/TopspotBluetooth/BLELinkCore.swift:156, 178-180` | The double-optional patterns `.creditGranted??` and `.control(let message)??` on `BLEFlowInbound??`. These are valid nested optional patterns. | `.some(.some(.creditGranted))`. |
| 13 | `Topspot/macOS/USBLink.swift:180` | A nested ternary with `.none`. The annotated type is the non-optional `Attachment`, so `.none` is `Attachment.none`. | `Attachment.none`. |
| 14 | `Topspot/macOS/ClientController.swift:849`; `Topspot/iOS/GatewayController.swift:775` (`deliver` in both) | The only statement in a function or closure body is an `if`/`else` whose branches return `()` and `()?`. In a function that returns `Void`, Swift keeps it a statement (SE-0380), and it compiles. | Add `_ =` before the optional-chained call. |
| 15 | `Topspot/iOS/DeviceConditions.swift:15-23` | A `nonisolated init()` of a `@MainActor` class with `@Published` default values. This matters only in Swift 6 mode (SE-0411), and the project is Swift 5. | Initialize the three properties in the initializer. |
| 16 | `Packages/TopspotCore/Sources/TopspotSecurity/KeychainDeviceStore.swift` (whole file; read only, outside this pass's edit scope) | The file is wrapped in `#if canImport(Security) && (os(macOS) || os(iOS))`, so Linux CI never compiled it, although TopspotSecurity "passes CI". No error was found. | Fix there if the first build reports one. |
| 17 | `Topspot/macOS/ClientController.swift:708-710, 838`, `Topspot/iOS/GatewayController.swift:714-716, 898` (B2 adoption of `BluetoothDataChannel`, added after this read) | The channel's `write` closure mixes a capture list (`[central = self.central]`, `[peripheral = self.peripheral]`) with the anonymous `$0` as a trailing closure to `init(session:write:)`, and `do { try bleData?.send(bytes) } catch { … }` uses `try` on an optional chain. Both are valid Swift; the first build is the first check. | Name the parameter (`{ [central = self.central] chunk in … chunk … }`), or write `guard let bleData else { return }` before the `do`. |
| 18 | `Topspot/iOS/GatewayController.swift:70-72, 142-149, 396, 626-629, 767, 1024-1030` (D1 adoption of `GatewayDriver`, worker BV, added after this read) | `driver` is a `let` set in `init` and its callbacks capture `[weak self]` right after it, before `pairedClients` is set; every other stored property has a default, so phase 1 should be complete there. `driver.post(.clientAuthenticated(peer)) { … }` and `post(_:tracing:) { … }` rely on the forward-scan trailing closure rule (SE-0286) skipping the defaulted `tracing:` array to reach the optional `then:` closure. `sampleDemand`'s trailing closure has two statements and returns a labeled tuple, inferred from the parameter type, and uses implicit `self` (`peripheral`, `bleData`) because it is not escaping. The file-scope `private final class GatewayWakeScheduler: WakeScheduler` satisfies a public `AnyObject` protocol with an internal method. All should compile. | Move the two callback assignments after `pairedClients = …`; write `then: { … }` with its label; give the closure `() -> (bytes: Int, oldestAge: TimeInterval) in` and `self.`; mark the class `fileprivate`. |
| 19 | `Topspot/macOS/ClientController.swift:1-7` (P2 app pass, worker CC, after this read) | `import Network` was removed: the file names no Network type (it reaches `SecureConnection`, `PeerWiFiListener` and `USBLink` through TopspotNetwork and its own target). Members whose signatures mention Network types stay usable without importing it in Swift 5 mode. | Put `import Network` back. |

19 uncertain spots. Spots 1 to 4 depend on the SDK and Xcode version, and spots 5 to 19 on how the
type checker resolves the code.

## SIMPLIFY risk spots: verdicts

Verdicts on the "Risks for the first Xcode/Apple build" items the compression passes listed for
Apple-only code (dropped from docs/SIMPLIFY.md; they remain in the commits it names). Still
uncertain, and tracked above: generic inference in `forBluetoothSession` with its local
`whileCurrent` closure and `[weak owner]` (spot 6), `completion(refused ? DataLinkClosed() : nil)`
(spot 10), `NSLock.withLock` in a computed property (spot 11), the nested ternary with `.none` in
`USBLink` (spot 13), `gateway.activeClient.map(Self.label)` (spot 7) and the double optional patterns
in `BLELinkCore` (spot 12, read as fine).

Fine on reading (one rule each): nested `End` enum of generic `PendingLinks<Key>` in closure types
(nested types in generic classes are inferred from context); `return connection.cancel()` and
`return exhaust(...)` in `Void` functions (returning `()` is allowed); `USBDataListener.start(port:)`
and `onConnection` removed (no caller; `GatewayController` calls `start(makeSession:)`);
`PeerWiFiListener.start` still `throws` (need not throw; the caller uses `try`); implicit `self` in
closures passed to `pumping`, `reportingFailure`, `confirm`, `drain` and `update` (non-escaping);
`BLELinkCore: NSObject` with internal `init(clock:)` and overridable internal members (same-module
subclasses; body members override without `@objc`); `public override func acceptNext()` over an
internal method (an override may be more accessible); `try run(NWListener(using:on:), generation:)`
(one `try` covers the expression); `waiting = (sends + 1, bytes + n)` into a labeled tuple (implicit
conversion); `let all = links.values; links = [:]` (copy-on-write keeps the storage); `RecordByteStream`
handing the mux a `Data` with a non-zero `startIndex` (`Mux` appends it to its own buffer); static
stored properties in extensions of TopspotCore types (allowed for non-generic types);
`RecordByteStream` importing TopspotNetwork (both apps link it; the widget does not compile
`Shared`); `update { (cancelled, finished) = (true, true) }` (destructuring, non-escaping);
`SessionMachine<SystemRandomSource>(pairedPeers:localTransports:configuration:)` (public constrained
extension init).

No longer present: forwarding computed properties on the public listeners and a public NSObject class
conforming to an internal protocol (both replaced by the `HandshakeListener` base class, worker BC);
`guard (try? x.send(…)) != nil` on a `Void` throwing call (BLE data send now goes through
`BluetoothDataChannel.send`, 61245dd).

## First build

Follow docs/APPSTORE.md, "First build on a Mac · checklist", steps 1 to 6. In short:

1. Use a current Xcode with the iOS and macOS SDKs. With Xcode 15.x, expect spot 1.
2. `cp Config/TopspotSigning.xcconfig.example Config/TopspotSigning.xcconfig`, set your own
   `TOPSPOT_ID`, and never commit the file.
3. `xcodegen generate --spec Topspot.yml`, then check that the regenerated plists and
   entitlements match the committed copies.
4. `xcodebuild -project Topspot.xcodeproj -scheme TopspotMac -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO build`
5. `xcodebuild -project Topspot.xcodeproj -scheme TopspotPhone -destination 'generic/platform=iOS Simulator' build`
   (this also builds TopspotWidgets).
6. For each error, look it up in the table above before changing anything. Apply the smallest fix
   listed, or the compiler's fix-it if the spot is not listed. Record every fix in an engineering
   record. Run `swift test` in `Packages/TopspotCore` again if a package source changed.
7. Delete each row of this file once its spot compiles. When the table is empty, say so in the
   README gate.

## Runtime findings

Found by reading the app controllers and adapters end to end (worker BL, 2026-12-19). Nothing here
was compiled or run. The certain bugs found in the same pass were fixed in place (1ff674a) and are
not listed. Fixed rows keep only what was fixed and where; their device trial is still open.

| # | File | Finding | How a device trial would show it |
|---|---|---|---|
| R1 | `ClientController.swift` `startPairing`, `connect`, `cancelPairing`, `armPairingDeadline`; `MenuView.swift` | **Fixed** (worker BU, cb46f1f, not compiled): pairing scan had no end and Connect during pairing ran a pairing exchange; now pairing ends after the iPhone's 120 s window if no code shows, a shown code's 120 s deadline runs, and Connect, Pair another… and **Cancel pairing** end it first. | Start pairing with no iPhone nearby: the scan stops after about 2 min and the menu says no iPhone was ready (PacketLogger or `log stream --predicate 'subsystem == "com.apple.bluetooth"'`). Start pairing, then press Connect: status goes to connecting and the trace shows control authenticating, not a pairing exchange. |
| R2 | `ClientController.swift` `discovered`, `receivedPairing`, `pairingRefused` | **Fixed on the Mac** (BU, cb46f1f): a serving iPhone with no window refused the commit and the Mac showed "cancelled"; now an `abort` before any offer skips that iPhone for 10 s and the scan restarts (at most one short BLE connection per refusing iPhone every 10 s). A window hint in the advertisement would avoid even that but needs both apps. | Pair a second iPhone while the first is serving nearby: the Mac may connect to the first once (its trace or PacketLogger shows the short connection), then pairs with the second; the first shows nothing. Pair with no window open anywhere: the menu ends with "No iPhone was ready to pair…" after about 2 min, not "cancelled". |
| R3 | `TopspotBluetooth/ControlCentral.swift` `disconnect(flushingControlWithin:)`; `ClientController.swift` `sendControl`, `disconnectControl`, `endPairing` | **Fixed** (BU, cb46f1f): a queued `goodbye` or pairing confirmation could be cut by the disconnect in the same pass; now the link stays up, quietly, until the control queue is empty plus 0.25 s, at most 1 s. **Still open:** whether CoreBluetooth transmits a write without response handed to it just before `cancelPeripheralConnection`, and Quit (which terminates at once after Disconnect). | Disconnect from the Mac and watch the iPhone trace: the session should end cleanly at once, not `controlRecovering` for 30 s. Pair with the iPhone confirming first, then the Mac: both should list the pairing. |
| R4 | `ClientController.swift` `scheduleNextSample`, `SessionDriver.recommendedSampleInterval` | **Resolved in the package** (worker BR, 3dccd5f): a session that gave up (offline, recovery spent) sampled every 4 s until Disconnect; `TransportCoordinator.isWaitingForUser` now returns `DemandMeterConfiguration.unattendedInterval` (30 s, D28). Tests: `GaveUpSamplingTests`. The Mac now also gives that reading 3 s timer leeway, as the iPhone does (P2, worker CC). | Leave the Mac offline after a lost iPhone for an hour; count timer wakeups in Activity Monitor's Energy tab or `powermetrics`: expect about 120, not 900. |
| R5 | `ClientController.swift` `attachMux`, `received` (goodbye), `connect`, `startPairing` | **Fixed on the Mac** (BU, cb46f1f): the Mac kept a suspended mux the iPhone had ended; now it retires the mux on goodbye, on pairing and when Connect switches iPhones, and a suspended mux waits at most 10 s on a new link for positions. **10 s is a hypothesis:** later positions would reach the new mux as data and close it. | Stop and Start the gateway during a session, Connect again, then load a page: it should load at once (goodbye case). Turn the iPhone's Bluetooth off for longer than its 30 s grace and back on: pages should load within about 10 s of the new link, not 2 min. |
| R6 | `Packages/TopspotCore/Sources/TopspotNetwork/PeerWiFiLink.swift` (`PeerWiFiListener`), `ClientController.swift` `closeData` | **Needs a device; no change (worker BU, 2026-12-19).** Network.framework keeps an `NWListener`'s Bonjour registration for as long as the listener runs; accepted connections are separate objects, and nothing Apple documents says cancelling the listener ends them, but that is unverified here. While a link is bound the iPhone's dialer has stopped browsing, so the advertisement answers no queries, and AWDL is up for the data link anyway, so the extra cost in the control variant is probably small; that variant already stops the listener when the link closes. The listener-reuse variant (RECOVERY.md edit 4) keeps it on purpose after the link closes (its hypothesis is a stable advertisement), so it must not be stopped while bound: `acceptNext` would then need a new registration, which is what the variant avoids. Unknown: whether an advertised peer-to-peer service keeps AWDL active when no peer Wi-Fi link is up (reuse variant with data on BLE). | 1. Control variant: confirm a bound link survives `listener.cancel()` (debug build that cancels in `onBound`), then compare 10 min idle energy on both devices with and without that cancel. 2. Reuse variant: switch data to BLE and check whether `awdl0` stays active and Mac energy stays higher than in the control variant. |
| R7 | `TopspotCore/SessionDriver.swift`, `ClientController.swift`; `TopspotCore/GatewayDriver.swift`, `GatewayController.swift` | **Resolved** (not compiled). An adapter call inside an effect could post a new event before the driver ran the rest of the effects it had computed (e.g. a refused credit grant during `sendControl` handled `.controlLost` mid-pass, and a later `openData` still ran). Mac: `SessionDriver` runs to completion (BR, 3dccd5f; `DriverReentrancyTests`). iPhone: `GatewayController` posts through `GatewayDriver` ([GATEWAY-DRIVER.md](GATEWAY-DRIVER.md); BV, c6c8b07; `GatewayDriverTests`). | Hard to reach on purpose: watch traces for `dataLinkFailed` right after `controlLost` in the same millisecond with an `openData` between them. iPhone: hold a session on peer Wi-Fi, end control during a BLE proposal, and confirm the trace shows the grace ending at 30 s. |
| R8 | `USBLink.swift` `open`, `ClientController.swift` `select` | **Fixed** (BU, cb46f1f): an early USB `open` failure arriving after `close()` or a newer `open` set a stale note or failed the new attempt; now dropped, and choosing a non-USB mode shows only what the cable reports. | Choose USB only with no cable, then switch to Auto at once: the menu shows no USB reason. Choose USB only, unplug and plug the cable quickly: no extra `dataLinkFailed(usb)` in the trace. |
| R9 | `ClientController.swift` `connect` | **Fixed** (BU, cb46f1f): in the debug `rediscovery` variant `knownGateway` survived a Connect to another iPhone; Connect now forgets it (and the mux, R5) when the iPhone changes. | Debug variant `rediscovery`: switch phones and Connect. The trace shows no authentication failure before the scan. |
| R10 | `SessionMachine` / `GatewayMachine` BLE data close (both apps) | **Open, needs a design decision (found by worker CA's DriverPairSoakTests, 2026-12-19).** When one end closes BLE data while BLE control stays up, the other end is not told: a peer Wi-Fi or USB close reaches the peer through the link itself, but a BLE data close sends nothing. Examples: in Auto on BLE, choosing USB only without a cable makes the Mac retire BLE silently, and the iPhone keeps showing "serving over Bluetooth"; a BLE data channel failing on the iPhone only leaves the Mac online over BLE. Options: a gateway timeout that closes a disallowed active path when settings are not followed by a proposal within the answer deadline, or a new control message ("data path closed") behind a feature flag. The soak measures these divergences (`DriverPairSoak` lines) but does not fail on them. | Auto on BLE, then USB only with no cable: watch the iPhone's status; break the iPhone's BLE data only (debug) and watch the Mac's. |
