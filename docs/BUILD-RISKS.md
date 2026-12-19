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
| 6 | `Topspot/Shared/RecordByteStream.swift:119-135`, called at `Topspot/macOS/ClientController.swift:648-650` and `Topspot/iOS/GatewayController.swift:710-712` | Generic `Owner` is inferred from `owner: self` while three shorthand closures (`$0.streams`, `$0.sendBluetoothData($1)`) call private members. | Write `forBluetoothSession(owner: self as ClientController, …)` (or `GatewayController`), or give the closure parameters types. |
| 7 | `Topspot/iOS/GatewayView.swift:66` | `gateway.activeClient.map(Self.label)`: with `View` `@MainActor` (Xcode 16 and later), `Self.label` is a `@MainActor` function value converted to a non-isolated parameter of `Optional.map`. Swift 6.0 and later accept this in the same isolation (SE-0434). An older compiler might not. | `gateway.activeClient.map { Self.label($0) }`. |
| 8 | `Packages/TopspotCore/Sources/TopspotBluetooth/ControlCentral.swift:115, 196` | `if let peripheral` shorthand: the stored property `peripheral` shares its base name with the `CBPeripheralDelegate` methods `peripheral(_:…)`. Only the property is optional, so the property should win. | `if let peripheral = self.peripheral`. |
| 9 | `Topspot/macOS/ClientController.swift:812`, `Topspot/iOS/GatewayController.swift:922` | `pairing = (initiator, nil)` assigns an unlabeled tuple with a `nil` element to an optional tuple with labels. | `pairing = (initiator: initiator, confirmation: nil)` (likewise `responder:`). |
| 10 | `Topspot/Shared/RecordByteStream.swift:58` | `completion(refused ? DataLinkClosed() : nil)`: the ternary must join to `Error?`. | `refused ? DataLinkClosed() as Error : nil`. |
| 11 | `Topspot/Shared/RecordByteStream.swift:25-26` | `NSLock.withLock` returning a value. It is available on macOS 14 and iOS 17, both met. | Use `lock.lock(); defer { lock.unlock() }`. |
| 12 | `Packages/TopspotCore/Sources/TopspotBluetooth/BLELinkCore.swift:147, 169-171` | The double-optional patterns `.creditGranted??` and `.control(let message)??` on `BLEFlowInbound??`. These are valid nested optional patterns. | `.some(.some(.creditGranted))`. |
| 13 | `Topspot/macOS/USBLink.swift:180` | A nested ternary with `.none`. The annotated type is the non-optional `Attachment`, so `.none` is `Attachment.none`. | `Attachment.none`. |
| 14 | `Topspot/macOS/ClientController.swift:769`; `Topspot/iOS/GatewayController.swift:768, 846` | The only statement in a function or closure body is an `if`/`else` whose branches return `()` and `()?`. In a function that returns `Void`, Swift keeps it a statement (SE-0380), and it compiles. | Add `_ =` before the optional-chained call. |
| 15 | `Topspot/iOS/DeviceConditions.swift:15-23` | A `nonisolated init()` of a `@MainActor` class with `@Published` default values. This matters only in Swift 6 mode (SE-0411), and the project is Swift 5. | Initialize the three properties in the initializer. |
| 16 | `Packages/TopspotCore/Sources/TopspotSecurity/KeychainDeviceStore.swift` (whole file; read only, outside this pass's edit scope) | The file is wrapped in `#if canImport(Security) && (os(macOS) || os(iOS))`, so Linux CI never compiled it, although TopspotSecurity "passes CI". No error was found. | Fix there if the first build reports one. |
| 17 | `Topspot/macOS/ClientController.swift:641-643, 758`, `Topspot/iOS/GatewayController.swift:703-705, 895` (B2 adoption of `BluetoothDataChannel`, added after this read) | The channel's `write` closure mixes a capture list (`[central = self.central]`, `[peripheral = self.peripheral]`) with the anonymous `$0` as a trailing closure to `init(session:write:)`, and `do { try bleData?.send(bytes) } catch { … }` uses `try` on an optional chain. Both are valid Swift; the first build is the first check. | Name the parameter (`{ [central = self.central] chunk in … chunk … }`), or write `guard let bleData else { return }` before the `do`. |
| 18 | `Topspot/iOS/GatewayController.swift:69-73, 142-148, 378, 615-618, 739, 1021-1027` (D1 adoption of `GatewayDriver`, worker BV, added after this read) | `driver` is a `let` set in `init` and its callbacks capture `[weak self]` right after it, before `pairedClients` is set; every other stored property has a default, so phase 1 should be complete there. `driver.post(.clientAuthenticated(peer)) { … }` and `post(_:tracing:) { … }` rely on the forward-scan trailing closure rule (SE-0286) skipping the defaulted `tracing:` array to reach the optional `then:` closure. `sampleDemand`'s trailing closure has two statements and returns a labeled tuple, inferred from the parameter type, and uses implicit `self` (`peripheral`, `bleData`) because it is not escaping. The file-scope `private final class GatewayWakeScheduler: WakeScheduler` satisfies a public `AnyObject` protocol with an internal method. All should compile. | Move the two callback assignments after `pairedClients = …`; write `then: { … }` with its label; give the closure `() -> (bytes: Int, oldestAge: TimeInterval) in` and `self.`; mark the class `fileprivate`. |

18 uncertain spots. Spots 1 to 4 depend on the SDK and Xcode version, and spots 5 to 18 on how the
type checker resolves the code.

## SIMPLIFY risk spots: verdicts

Verdicts on the "Risks for the first Xcode/Apple build" items that the compression passes listed for
Apple-only code (those lists were dropped from docs/SIMPLIFY.md; they remain in the commits it names).

| SIMPLIFY item | Verdict | Rule |
|---|---|---|
| Forwarding computed properties on the public listeners (AL) | No longer present | Worker BC replaced them with the `HandshakeListener` base class. |
| Nested `End` enum of generic `PendingLinks<Key>` in closure types | Fine | Nested types in generic classes are allowed and inferred from context. |
| `return connection.cancel()` and `return exhaust(...)` in `Void` functions | Fine | Returning an expression of type `()` from a `Void` function or closure is allowed. |
| `USBDataListener.start(port:)` / `onConnection` removed | Fine | No caller remains. `GatewayController` calls `start(makeSession:)` with the default port. |
| `PeerWiFiListener.start` still `throws` | Fine | A `throws` function need not throw. The caller uses `try`. |
| Double optional patterns in `BLELinkCore` | Fine (spot 12) | `pattern??` is a nested optional pattern. |
| Implicit `self` in closures passed to `pumping`, `reportingFailure`, `confirm`, `drain` and `update` | Fine | Implicit `self` is required to be explicit only in escaping closures. These parameters are non-escaping. |
| Public NSObject class conforming to an internal protocol (AJ) | No longer present | Now a base class (BC). |
| `public class BLELinkCore: NSObject` with internal `init(clock:)` and overridable internal members | Fine | Subclasses in the same module may call an internal initializer. Members declared in the class body can be overridden without `@objc`, and the overrides sit in the subclass bodies. |
| `public override func acceptNext()` over an internal method | Fine | An override may be more accessible than the member it overrides. |
| `try run(NWListener(using:on:), generation:)` | Fine | One `try` covers every throwing call in the expression. |
| `waiting = (sends + 1, bytes + n)` and `waiting = (0, 0)` into a labeled tuple | Fine | An unlabeled tuple converts implicitly to a labeled tuple of the same arity. |
| `let all = links.values; links = [:]` | Fine | `Values` holds its own reference to the storage, which copy-on-write keeps alive. |
| `RecordByteStream` hands the mux a `Data` with a non-zero `startIndex` | Fine | `Mux` appends delivered data to its own buffer (`buffer.append`), so indices start again from 0. |
| Generic inference in `forBluetoothSession`; local `whileCurrent` closure with `[weak owner]` | Uncertain (spot 6) | Local closures may have `@escaping` function parameters, and `weak` captures of an `AnyObject` generic parameter are allowed. |
| Static stored properties in extensions of TopspotCore types | Fine | Static stored properties are allowed in extensions of non-generic types, including types from other modules. |
| `RecordByteStream` imports TopspotNetwork | Fine | Both app targets link TopspotNetwork. The widget target does not compile `Shared`. |
| `completion(refused ? DataLinkClosed() : nil)` | Uncertain (spot 10) | Context gives `Error?`. |
| `update { (cancelled, finished) = (true, true) }` | Fine | Assignment to a tuple of lvalues is destructuring assignment, and the non-escaping closure may use implicit `self`. |
| Nested ternary with `.none` in `USBLink` | Uncertain (spot 13) | The annotated type is not optional. |
| `gateway.activeClient.map(Self.label)` | Uncertain (spot 7) | SE-0434. |
| `SessionMachine<SystemRandomSource>(pairedPeers:localTransports:configuration:)` | Fine | A `public extension SessionMachine where Random == SystemRandomSource` init exists (SessionMachine.swift). |
| `NSLock.withLock` in a computed property | Uncertain (spot 11) | Available on macOS 14 and iOS 17. |
| `guard (try? x.send(…)) != nil` on a `Void`-returning throwing call | No longer present | The BLE data send now goes through `BluetoothDataChannel.send` in a `do`/`catch` (B2). |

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

Found by reading the app controllers and adapters end to end (worker BL, 2026-12-19). Nothing
here was compiled or run. These were uncertain: each needed a device trial or a design decision
before code changes. The certain bugs found in the same pass were fixed in place and are not
listed. Worker BU re-read R1–R3, R5, R6, R8 and R9 on 2026-12-19: six were certain bugs and are
fixed (not compiled); R6 still needs a device.

| # | File:line | What might go wrong | How a device trial would show it |
|---|---|---|---|
| R1 | `Topspot/macOS/ClientController.swift` `startPairing`, `connect`, `cancelPairing`, `armPairingDeadline`; `MenuView.swift` | **Fixed, 2026-12-19 (worker BU, not compiled).** Was certain: the pairing scan had no end, the code confirmation's `tick` was never called, and Connect during pairing left `pairingMode` set, so the next link ran a pairing exchange instead of control. Fix: pairing ends by itself after the iPhone's pairing window (`PairingWindow().windowLength`, 120 s) if no code is shown yet ("No iPhone was ready to pair…"); once a code is shown, its confirmation's 120 s deadline is run (as on the iPhone), which aborts it. Connect, Pair another… and a new **Cancel pairing** button end pairing first (an iPhone already in the exchange is sent `abort`). Power: the BLE scan now lasts at most 2 min per pairing. | Start pairing with no iPhone nearby: the scan stops after about 2 min and the menu says no iPhone was ready (PacketLogger or `log stream --predicate 'subsystem == "com.apple.bluetooth"'`). Start pairing, then press Connect: status goes to connecting and the trace shows control authenticating, not a pairing exchange. |
| R2 | `Topspot/macOS/ClientController.swift` `discovered`, `receivedPairing`, `pairingRefused` | **Fixed on the Mac, 2026-12-19 (worker BU, not compiled).** Was certain: the advertisement carries only the service UUID, so in pairing mode the Mac took the first Topspot iPhone it saw; a serving iPhone with no window open refuses the commit with `abort` (`GatewayController.receivedPairing`, `window.beginAttempt` false) and the Mac showed "Pairing was cancelled on the iPhone." Fix: an `abort` before any offer is read as a refused commit: the Mac leaves that iPhone, skips it for 10 s and keeps scanning, then restarts the scan so it is reported again in case its window has opened since. An `abort` after the offer still ends pairing with the old message. Cost: at most one short BLE connection to each refusing iPhone every 10 s, within the 2 min pairing deadline (R1). No protocol change; a pairing-window hint in the advertisement would avoid even that, but needs both apps. | Pair a second iPhone while the first is serving nearby: the Mac may connect to the first once (its trace or PacketLogger shows the short connection), then pairs with the second; the first shows nothing. Pair with no window open anywhere: the menu ends with "No iPhone was ready to pair…" after about 2 min, not "cancelled". |
| R3 | `TopspotBluetooth/ControlCentral.swift` `disconnect(flushingControlWithin:)`; `ClientController.swift` `sendControl`, `disconnectControl`, `endPairing` | **Fixed, 2026-12-19 (worker BU, not compiled).** Was certain when the control queue could not drain at once (radio not ready, a multi-fragment message), and possible otherwise: `central.disconnect()` reset the flow and cancelled the connection in the same effects pass that queued `goodbye`. The same race could cut the Mac's pairing confirmation when the iPhone had confirmed first, leaving the iPhone unpaired. Fix: after a queued `goodbye`, and when pairing ends, the central ends the link quietly but keeps it up until its control queue is empty plus 0.25 s for CoreBluetooth to send the last fragment, and at most 1 s; nothing it receives is delivered and its loss is never reported. A Connect, a scan result or a plain disconnect meanwhile ends it at once; a protocol failure still disconnects at once. Still open: whether CoreBluetooth transmits a write without response handed to it just before `cancelPeripheralConnection`, and Quit (which terminates at once after Disconnect). | Disconnect from the Mac and watch the iPhone trace: the session should end cleanly at once, not `controlRecovering` for 30 s. Pair with the iPhone confirming first, then the Mac: both should list the pairing. |
| R4 | `Topspot/macOS/ClientController.swift:227`, `SessionDriver.recommendedSampleInterval` | **Resolved in the package, 2026-12-19 (worker BR, not compiled).** After control recovery is spent (offline, `.controlLost`), the session is still started, so the demand sampler woke every 4 s until Disconnect. Fix: `TransportCoordinator.isWaitingForUser` is true for a started session that is offline with BLE control neither up nor connecting, no data path open or coming up and no machine deadline left (`offline(.controlLost)` once recovery is spent, `offline(.gatewayStopped)`); `recommendedSampleInterval` then returns `DemandMeterConfiguration.unattendedInterval` (30 s, D28, the iPhone's interval with no client). Each such reading starts a new meter baseline; Connect restarts the sampler as before. No app change needed (120 sampler wakes an hour instead of 900). Tests: `GaveUpSamplingTests` in PowerTests. | Leave the Mac offline after a lost iPhone for an hour; count timer wakeups in Activity Monitor's Energy tab or `powermetrics`: expect about 120, not 900. |
| R5 | `Topspot/macOS/ClientController.swift` `attachMux`, `received` (goodbye), `connect`, `startPairing` | **Fixed on the Mac, 2026-12-19 (worker BU, not compiled).** Was certain: the iPhone ends its mux whenever its client changes or goes (`GatewayController.apply` ends it when `gateway.client != muxOwner`: Stop, the Mac's goodbye, a grace that expired, quarantine), while the Mac kept a suspended mux until its 120 s timeout and waited on every new link for positions the iPhone's new mux never sends. Fix: the Mac retires its mux when the iPhone says goodbye, when pairing starts and when Connect switches iPhones; and a suspended mux (no link carries it) waits at most 10 s on a new link for the positions, then is replaced by a new mux on that link. A mux still running on a live link keeps waiting as before, so make-before-break is unchanged. 10 s is a hypothesis: if the iPhone's positions ever took longer, they would reach the new mux as data and close it, and the link would carry no mux until it is replaced. | Stop and Start the gateway during a session, Connect again, then load a page: it should load at once (goodbye case). Turn the iPhone's Bluetooth off for longer than its 30 s grace and back on: pages should load within about 10 s of the new link, not 2 min. |
| R6 | `Packages/TopspotCore/Sources/TopspotNetwork/PeerWiFiLink.swift` (`PeerWiFiListener`), `ClientController.swift` `closeData` | **Needs a device; no change (worker BU, 2026-12-19).** Network.framework keeps an `NWListener`'s Bonjour registration for as long as the listener runs; accepted connections are separate objects, and nothing Apple documents says cancelling the listener ends them, but that is unverified here. While a link is bound the iPhone's dialer has stopped browsing, so the advertisement answers no queries, and AWDL is up for the data link anyway, so the extra cost in the control variant is probably small; that variant already stops the listener when the link closes. The listener-reuse variant (RECOVERY.md edit 4) keeps it on purpose after the link closes (its hypothesis is a stable advertisement), so it must not be stopped while bound: `acceptNext` would then need a new registration, which is what the variant avoids. Unknown: whether an advertised peer-to-peer service keeps AWDL active when no peer Wi-Fi link is up (reuse variant with data on BLE). | 1. Control variant: confirm a bound link survives `listener.cancel()` (debug build that cancels in `onBound`), then compare 10 min idle energy on both devices with and without that cancel. 2. Reuse variant: switch data to BLE and check whether `awdl0` stays active and Mac energy stays higher than in the control variant. |
| R7 | `Packages/TopspotCore/Sources/TopspotCore/SessionDriver.swift:139-167`, `ClientController.swift:569`; `Packages/TopspotCore/Sources/TopspotCore/GatewayDriver.swift`, `GatewayController.swift` | **Resolved for the Mac's driver, 2026-12-19 (worker BR, not compiled). iPhone: `GatewayController` posts through `GatewayDriver` (docs/GATEWAY-DRIVER.md; worker BV, 2026-12-19, not compiled): every machine event goes through `driver.post`, an event posted from inside an effects pass (a failed arm, `dropControl`, the session end after a control message that could not be queued) is queued behind it, and the driver schedules the wake after the pass, so the last wake requested is the machine's latest. Package tests: `GatewayDriverTests`. Device check: hold a session on peer Wi-Fi, end control during a BLE proposal, and confirm the trace shows the grace ending at 30 s.** Mac fix: `SessionDriver` runs to completion. An event, control bytes, a reading or a sample handed to it while it is handling one (from an effect, a trace or a status callback) is queued and handled after the current pass, its traces and its status, first in first out; so the last wake requested is always the machine's latest. The driver's own loss on a refused send is still handled at once and drops the rest of its pass. A reentrant `record` returns nil and a reentrant `observe` the previous recommendation. Tests: `DriverReentrancyTests`. Was: an adapter call inside an effect can post a new event before the driver has run the rest of the effects it already computed. Example: a sealed credit grant that fails to queue during `sendControl` reports a protocol failure, so `.controlLost` is handled inside the send, and later effects from the same pass, such as `openData`, still run. The machine may then see `dataFailed` for a path it no longer expects. The same pattern existed in the iPhone's `apply` until the D1 adoption above. | Hard to reach on purpose. Watch traces for `dataLinkFailed` right after `controlLost` in the same millisecond with an `openData` between them. |
| R8 | `Topspot/macOS/USBLink.swift` `open`, `ClientController.swift` `select` | **Fixed, 2026-12-19 (worker BU, not compiled).** Was certain: an early `open` failure (no cable, several iPhones, usbmuxd unreachable) was delivered a turn later without the generation check, so after a `close()` it still set `usbNote`, and after a `close()` and a new `open` it posted `dataFailed(.usb)` against the new attempt, which the machine would close. Fix: early failures are dropped if `close()` or a newer `open` ran since. Also, choosing a mode other than USB only replaces any USB failure reason with what the cable itself reports, since the note was otherwise only refreshed on a cable change. | Choose USB only with no cable, then switch to Auto at once: the menu shows no USB reason. Choose USB only, unplug and plug the cable quickly: no extra `dataLinkFailed(usb)` in the trace. |
| R9 | `Topspot/macOS/ClientController.swift` `connect` | **Fixed, 2026-12-19 (worker BU, not compiled).** Was certain in the debug `rediscovery` variant: `knownGateway` survived a Connect to a different iPhone, so the first control attempt reconnected the old iPhone's peripheral, failed its handshake and spent a recovery attempt. Fix: Connect forgets `knownGateway` (and the mux, R5) when the iPhone changes. The control build never used it. | Debug variant `rediscovery`: switch phones and Connect. The trace shows no authentication failure before the scan. |
