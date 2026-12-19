# BLE data channel (B2)

`BluetoothDataChannel` (`Packages/TopspotCore/Sources/TopspotSecurity/BluetoothDataChannel.swift`)
owns one BLE data `SecureStreamSession` and its sealed outbound backlog. Both apps today keep the
pair by hand (`bleData: SecureStreamSession?` plus `SealedBacklog`) and repeat the same
take-output, store-back and queue steps in `sendBluetoothData`, `receivedBluetoothData`,
`queueBluetooth` and `drainBluetooth`. Getting that order wrong once made every send repeat earlier
records (fixed in 8311279), and no Linux test reached it. This page is the adoption plan for the
integrator: exact before and after code for each site in both apps, and what changes.

**Status: adopted (2026-12-19, B2, worker BP).** Both apps now hold `bleData: BluetoothDataChannel?`;
`queueBluetooth`, `drainBluetooth` and `SealedBacklog` are deleted. The apps were **not compiled**
(no Swift toolchain or Apple SDK here); the channel and its 18 tests run on Linux in CI. The sections
below are kept as the record of what changed; see [Adoption record](#adoption-record) for where the
code as committed differs from them.

## The type

A `final class`, not a struct: the apps' bug was a struct copy stored back before its output was
taken. A class reference cannot be stored back stale, the session inside is mutated in place (so a
held partial record is never copied on a read, which the apps' `bleData = nil` dance did by hand),
and output never leaves the class except through `write`.

| Call | What it does |
|---|---|
| `init(session:write:)` | Takes over the session (set `readyDeadline` first) and queues its pending output (the client's message 1) **without writing it**. `write` hands one sealed chunk to the radio and returns false when it has no room. |
| `send(_:) throws` | Seals and queues behind earlier output, then drains. |
| `receive(_:now:) throws -> Inbound` | Feeds a read; queues and drains the session's output, **then** returns `records` and `becameEstablished` (true at most once). `now` enforces `readyDeadline` (gateway); `nil` skips it (client). |
| `drain()` | Offers waiting chunks oldest first until `write` refuses one. Call on the radio's space callback, and once after storing a new channel. |
| `close()` | Drops the backlog; nothing more is written or read. Not a failure. |
| `isOpen`, `isEstablished`, `hasFailed`, `failure`, `backlogBytes` | State for the apps' guards, the arm deadline and the demand sample. |
| `backlogLimit` | `1 << 20`, as `SealedBacklog.limit`. |

Rules the type enforces:

- **Backlog bound, as `SealedBacklog`.** A chunk is appended, then the total is checked; past
  `1 << 20` (strictly greater) the backlog is dropped and the call throws `.backlogOverflow`.
  Exactly at the bound is accepted. Empty output is never queued.
- **Failure is thrown once.** The first failure (`.session`: failed handshake, tampering, replay,
  missed ready deadline, a send before ready; or `.backlogOverflow`) is thrown by the call that
  caused it. The channel then drops its backlog and every later call does nothing and throws
  nothing, as a `nil` session did, so the app's fail path runs once.
- **Output before records.** `receive` writes the session's output (the client's key
  confirmation, the gateway's reply) before returning records, so anything the app sends in answer
  goes behind it. If that write closed the channel (a flow failure the radio's pump reports
  synchronously ends the path), `receive` returns no records and `becameEstablished == false`.
- **Write can close.** If `write` closes or fails the channel, the drain stops at once; it never
  removes from an emptied backlog (the crash the auditor's `epoch` fixed in `SealedBacklog`). A
  `drain` from inside `write` (a synchronous `onDataSpace`, or a `send` that drains) does nothing
  and the outer drain goes on, so no chunk is offered twice.
- **First write after storing.** `init` does not write, so the app stores the channel and its
  stream before message 1 can trigger a close, as the auditor's stored-first `openData` does.

## Adoption

One commit per app is fine; the order does not matter. Then delete `SealedBacklog` from
`Topspot/Shared/SessionSupport.swift` (its doc comment and class, 34 lines) and update its
mentions in `docs/ARCHITECTURE.md` and `docs/SIMPLIFY.md`. The apps already
`import TopspotSecurity`. Lines below are counted on the snippets shown (the `...` is not code).

### Mac client (`Topspot/macOS/ClientController.swift`)

| Site | Before | After |
|---|---:|---:|
| Stored state | 3 | 1 |
| Demand sample | 2 | 2 |
| Radio space | 1 | 1 |
| `openData(.bluetooth)` | 19 | 19 |
| `closeData(.bluetooth)` | 3 | 3 |
| `sendBluetoothData` | 9 | 3 |
| `receivedBluetoothData` | 17 | 10 |
| `// MARK: BLE data backpressure` | 12 | 0 |
| **Total** | **66** | **39** (−27) |

#### Stored state

The `private var bleData` and the `bluetoothBacklog` property with its doc comment.

Before:

```swift
    private var bleData: SecureStreamSession?
    ...
    /// Sealed BLE data waiting for room in the flow controller (bounded; see `SealedBacklog`).
    private let bluetoothBacklog = SealedBacklog()
```

After:

```swift
    private var bleData: BluetoothDataChannel?
```

#### Demand sample

In `sampleDemand`.

Before:

```swift
        if bleData != nil {
            queued = flow.queuedDataBytes + bluetoothBacklog.byteCount
```

After:

```swift
        if let bleData {
            queued = flow.queuedDataBytes + bleData.backlogBytes
```

#### Radio space

In the central setup.

Before:

```swift
        central.onDataSpace = { [weak self] in self?.drainBluetooth() }
```

After:

```swift
        central.onDataSpace = { [weak self] in self?.bleData?.drain() }
```

#### `openData(.bluetooth)`

Before:

```swift
        case .bluetooth:
            // B2.4: an earlier session's sealed bytes never follow the new handshake.
            bluetoothBacklog.removeAll()
            guard var session = try? SecureStreamSession(initiator: identity, gatewayKey: key,
                                                         sessionHash: sessionHash, transport: .bluetooth) else {
                return driver.post(.dataFailed(.bluetooth))
            }
            // Stored before the first message is queued: queuing can end the path (a backlog
            // overflow, or a flow failure the pump reports), and that close must find this
            // session and stream rather than be undone by storing them afterwards.
            let output = session.takeOutput()
            bleData = session
            // Only this stream may use or close the BLE path, as on the iPhone. Its close is like
            // a peer Wi-Fi or USB link closing under the mux: close and report it, so the
            // machine does not keep BLE active with nothing open.
            streams[.bluetooth] = RecordByteStream.forBluetoothSession(
                owner: self, current: { $0.streams[.bluetooth] },
                send: { $0.sendBluetoothData($1) }, close: { $0.failBluetoothData() })
            queueBluetooth(output)
```

After:

```swift
        case .bluetooth:
            // B2.4: an earlier session's sealed bytes never follow the new handshake.
            bleData?.close()
            guard let session = try? SecureStreamSession(initiator: identity, gatewayKey: key,
                                                         sessionHash: sessionHash, transport: .bluetooth) else {
                return driver.post(.dataFailed(.bluetooth))
            }
            // Stored with its stream before message 1 is written: a close the write causes must find them.
            let channel = BluetoothDataChannel(session: session) { [central = self.central] in
                (try? central.send($0, on: .data)) == true
            }
            bleData = channel
            // Only this stream may use or close the BLE path, as on the iPhone. Its close is like
            // a peer Wi-Fi or USB link closing under the mux: close and report it, so the
            // machine does not keep BLE active with nothing open.
            streams[.bluetooth] = RecordByteStream.forBluetoothSession(
                owner: self, current: { $0.streams[.bluetooth] },
                send: { $0.sendBluetoothData($1) }, close: { $0.failBluetoothData() })
            channel.drain()
```

#### `closeData(.bluetooth)`

The rest of the case (B2.4 comment, `central.cancelPendingData()`) is unchanged.

Before:

```swift
        case .bluetooth:
            bleData = nil
            bluetoothBacklog.removeAll()
```

After:

```swift
        case .bluetooth:
            bleData?.close()
            bleData = nil
```

#### `sendBluetoothData`

Before:

```swift
    private func sendBluetoothData(_ bytes: Data) {
        guard var session = bleData else { return }
        bleData = nil  // sole owner while sending, so the session's buffers are not copied
        guard (try? session.send(bytes)) != nil else { bleData = session; return failBluetoothData() }
        // Take the output before storing: a stored copy would keep it and send it again.
        let output = session.takeOutput()
        bleData = session
        queueBluetooth(output)
    }
```

After:

```swift
    private func sendBluetoothData(_ bytes: Data) {
        do { try bleData?.send(bytes) } catch { failBluetoothData() }
    }
```

#### `receivedBluetoothData`

Before:

```swift
    private func receivedBluetoothData(_ bytes: Data) {
        guard var session = bleData else { return }
        // Sole owner while receiving, so a held partial record is not copied on every read.
        bleData = nil
        let wasEstablished = session.isEstablished
        // Closed, not only dropped, as when a send fails: the stream, its sealed backlog and the
        // unsent fragments of the failed session must not linger under the mux.
        guard let records = try? session.receive(bytes) else { return failBluetoothData() }
        // Store the session first: a backlog overflow in queueBluetooth closes the BLE
        // path, and that close must not be undone by writing the old session back.
        let output = session.takeOutput()
        bleData = session
        queueBluetooth(output)
        guard bleData != nil else { return }
        if !wasEstablished && session.isEstablished { dataEvent(.ready, kind: .bluetooth) }
        for record in records { deliver(record, on: .bluetooth) }
    }
```

After:

```swift
    private func receivedBluetoothData(_ bytes: Data) {
        guard let channel = bleData else { return }
        // Closed, not only dropped, as when a send fails: the stream, its sealed backlog and the
        // unsent fragments of the failed session must not linger under the mux. The channel
        // writes its output (the key confirmation) before it returns, and returns nothing if
        // that write closed the path.
        guard let inbound = try? channel.receive(bytes) else { return failBluetoothData() }
        if inbound.becameEstablished { dataEvent(.ready, kind: .bluetooth) }
        for record in inbound.records where bleData === channel { deliver(record, on: .bluetooth) }
    }
```

#### `// MARK: BLE data backpressure`

`queueBluetooth` and `drainBluetooth`: deleted.

Before:

```swift
    // MARK: BLE data backpressure

    private func queueBluetooth(_ bytes: Data) {
        guard !bytes.isEmpty else { return }
        guard bluetoothBacklog.append(bytes) else { return failBluetoothData() }
        drainBluetooth()
    }

    private func drainBluetooth() {
        bluetoothBacklog.drain { (try? central.send($0, on: .data)) == true }
    }
```

After: nothing (deleted).

### iPhone gateway (`Topspot/iOS/GatewayController.swift`)

| Site | Before | After |
|---|---:|---:|
| Stored state | 3 | 1 |
| Radio space | 1 | 1 |
| Demand sample | 1 | 1 |
| BLE arm | 18 | 21 |
| `close(.bluetooth)` | 3 | 3 |
| `receivedBluetoothData` | 22 | 9 |
| `sendBluetoothData` | 9 | 3 |
| `// MARK: BLE data backpressure` | 12 | 0 |
| **Total** | **69** | **39** (−30) |

#### Stored state

The `private var bleData` and the `bluetoothBacklog` property with its doc comment.

Before:

```swift
    private var bleData: SecureStreamSession?
    ...
    /// Sealed BLE data waiting for room in the flow controller (bounded; see `SealedBacklog`).
    private let bluetoothBacklog = SealedBacklog()
```

After:

```swift
    private var bleData: BluetoothDataChannel?
```

#### Radio space

In the peripheral setup.

Before:

```swift
        peripheral.onDataSpace = { [weak self] in self?.drainBluetooth() }
```

After:

```swift
        peripheral.onDataSpace = { [weak self] in self?.bleData?.drain() }
```

#### Demand sample

In `sampleGatewayDemand`.

Before:

```swift
            queued = flow.queuedDataBytes + bluetoothBacklog.byteCount
```

After:

```swift
            queued = flow.queuedDataBytes + (bleData?.backlogBytes ?? 0)
```

#### BLE arm

In the `.bluetooth` case of the arm, from the session guard to the deadline closure's `linkFailed` (the closing braces after it are unchanged).

Before:

```swift
            guard var session = try? SecureStreamSession(responder: identity, clientKey: clientKey,
                                                         sessionHash: sessionHash, armed: .bluetooth) else {
                record(.dataLinkFailed(.bluetooth))
                return apply(gateway.handle(.dataLinkClosed(.bluetooth), now: now))
            }
            // Bounded like the other links (D20): not ready by the deadline, the arm fails.
            session.readyDeadline = now + Self.bluetoothReadyTimeout
            bleData = session
            bluetoothArm &+= 1
            let generation = bluetoothArm
            // Only this stream may use or close the BLE path. Its close is like a peer Wi-Fi or
            // USB link closing under the mux: close and report it.
            streams[.bluetooth] = RecordByteStream.forBluetoothSession(
                owner: self, current: { $0.streams[.bluetooth] },
                send: { $0.sendBluetoothData($1) }, close: { $0.linkFailed(.bluetooth) })
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.bluetoothReadyTimeout) { [weak self] in
                guard let self, self.bluetoothArm == generation, let session = self.bleData, !session.isEstablished else { return }
                self.linkFailed(.bluetooth)
```

After:

```swift
            guard var session = try? SecureStreamSession(responder: identity, clientKey: clientKey,
                                                         sessionHash: sessionHash, armed: .bluetooth) else {
                record(.dataLinkFailed(.bluetooth))
                return apply(gateway.handle(.dataLinkClosed(.bluetooth), now: now))
            }
            // Bounded like the other links (D20): not ready by the deadline, the arm fails.
            session.readyDeadline = now + Self.bluetoothReadyTimeout
            // The responder writes nothing before message 1, so there is nothing to drain yet.
            bleData = BluetoothDataChannel(session: session) { [peripheral = self.peripheral] in
                (try? peripheral.send($0, on: .data)) == true
            }
            bluetoothArm &+= 1
            let generation = bluetoothArm
            // Only this stream may use or close the BLE path. Its close is like a peer Wi-Fi or
            // USB link closing under the mux: close and report it.
            streams[.bluetooth] = RecordByteStream.forBluetoothSession(
                owner: self, current: { $0.streams[.bluetooth] },
                send: { $0.sendBluetoothData($1) }, close: { $0.linkFailed(.bluetooth) })
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.bluetoothReadyTimeout) { [weak self] in
                guard let self, self.bluetoothArm == generation, let channel = self.bleData, !channel.isEstablished else { return }
                self.linkFailed(.bluetooth)
```

#### `close(.bluetooth)`

The rest of the case (B2.4 comment, `peripheral.cancelPendingData()`) is unchanged.

Before:

```swift
        case .bluetooth:
            bleData = nil
            bluetoothBacklog.removeAll()
```

After:

```swift
        case .bluetooth:
            bleData?.close()
            bleData = nil
```

#### `receivedBluetoothData`

Before:

```swift
    private func receivedBluetoothData(_ bytes: Data) {
        guard var session = bleData else { return }
        // Sole owner while receiving, so a held partial record is not copied on every read.
        bleData = nil
        let wasEstablished = session.isEstablished
        // Failed handshake, tampering or replay on the BLE data path.
        guard let records = try? session.receive(bytes, now: now) else {
            bleData = session
            return linkFailed(.bluetooth)
        }
        let output = session.takeOutput()
        bleData = session
        queueBluetooth(output)
        // Queuing can close the path (a backlog overflow or a flow failure): a closed session
        // is not reported ready, as on the Mac.
        guard bleData != nil else { return }
        if !wasEstablished && session.isEstablished { linkReady(.bluetooth) }
        for record in records {
            guard bleData != nil else { return }
            deliver(record, on: .bluetooth)
        }
    }
```

After:

```swift
    private func receivedBluetoothData(_ bytes: Data) {
        guard let channel = bleData else { return }
        // Failed handshake, tampering, replay, a missed deadline or a backlog overflow on the BLE
        // data path. The channel writes its output (the reply) before it returns, and returns
        // nothing if that write closed the path, so a closed session is not reported ready.
        guard let inbound = try? channel.receive(bytes, now: now) else { return linkFailed(.bluetooth) }
        if inbound.becameEstablished { linkReady(.bluetooth) }
        for record in inbound.records where bleData === channel { deliver(record, on: .bluetooth) }
    }
```

#### `sendBluetoothData`

Before:

```swift
    private func sendBluetoothData(_ bytes: Data) {
        guard var session = bleData else { return }
        bleData = nil  // sole owner while sending, so the session's buffers are not copied
        guard (try? session.send(bytes)) != nil else { bleData = session; return linkFailed(.bluetooth) }
        // Take the output before storing: a stored copy would keep it and send it again.
        let output = session.takeOutput()
        bleData = session
        queueBluetooth(output)
    }
```

After:

```swift
    private func sendBluetoothData(_ bytes: Data) {
        do { try bleData?.send(bytes) } catch { linkFailed(.bluetooth) }
    }
```

#### `// MARK: BLE data backpressure`

`queueBluetooth` and `drainBluetooth`: deleted.

Before:

```swift
    // MARK: BLE data backpressure

    private func queueBluetooth(_ bytes: Data) {
        guard !bytes.isEmpty else { return }
        guard bluetoothBacklog.append(bytes) else { return linkFailed(.bluetooth) }
        drainBluetooth()
    }

    private func drainBluetooth() {
        bluetoothBacklog.drain { (try? peripheral.send($0, on: .data)) == true }
    }
```

After: nothing (deleted).

### Total

Client 66 → 39, gateway 69 → 39, `SealedBacklog` 34 → 0: about **−91** app lines, for a
161-line channel (and 18 tests) in the package, where CI runs them.

## Behaviour that changes

Everything else (failure handling, overflow bound and its fail path, close, the ready report, the
order of output and records, the B2.4 cancel and cut calls, traces) is meant to be unchanged.

1. **Records after a close are dropped on the Mac too.** The deliver loop is
   `for record in inbound.records where bleData === channel`. The gateway already stopped once
   `bleData` was nil; the Mac delivered every record of the read even if an earlier one closed BLE.
   Both now stop, and both also stop if BLE was closed and re-opened during delivery (identity, not
   just non-nil), so a later session's stream never gets an older session's records.
2. **Nested drain is a no-op.** `SealedBacklog.drain` called from inside its own `write` would
   offer the head chunk again; the channel ignores it. Neither adapter calls `onDataSpace`
   synchronously from `send` today, so this is hardening, not a fix of a seen fault.
3. **A failed or closed channel writes nothing more.** In every app path the session's failure was
   already followed by a close that cleared the backlog, so this only matters if a reference
   outlives the close.
4. **`openData(.bluetooth)` closes the earlier channel instead of only clearing its backlog.**
   If creating the new session fails (it cannot with a stored key), the old channel stays in
   `bleData` but is inert, where the old session could still seal and send without a backlog.
   `bleData != nil` checks see the same value as before.

Not testable on Linux: the app glue itself (`write` closures over `central`/`peripheral`, the
`[central = self.central]` capture list, `do { try bleData?.send(bytes) } catch`), and the
assumption that `send(_:on: .data)` throwing means "no room" exactly as `try? ... == true` did.

## Adoption record

2026-12-19, B2, worker BP. Read against the tree after 1ff674a (the eight app fixes); the "before"
snippets above already matched it, so no site needed reconciling beyond the plan. Each of those
fixes keeps its intent:

- **Stored-first `openData` (Mac).** `init` queues message 1 without writing it; the channel and
  its stream are stored, then `channel.drain()` writes. A flow failure the pump reports inside that
  write closes the stored channel and stream through `controlProtocolFailed`.
- **Receive failure closes and reports (Mac).** A thrown `Failure` from `receive` still calls
  `failBluetoothData()`; the gateway still calls `linkFailed(.bluetooth)`.
- **Stream close reported.** `forBluetoothSession(... close: failBluetoothData / linkFailed)` is
  unchanged.
- **Identity checks on resume replies.** Untouched: the reply still goes through
  `sendBluetoothData` only while `streams[kind] === stream`.
- **No ready after a close in queuing.** `receive` returns an empty `Inbound` (no records,
  `becameEstablished == false`) when its own write closed the channel, so neither app reports
  ready on a closed session.
- **Drain after a synchronous close.** The channel's drain stops once `write` closed it, as the
  `SealedBacklog` epoch did.

What differs from the snippets above: comments only. `receivedBluetoothData` on the Mac names the
backlog overflow among the failures and both apps say why the deliver loop checks identity; both
`sendBluetoothData` functions got a two-line doc comment; both `bleData` declarations got a
one-line doc comment pointing here. Code is as planned. Line counts (whole files):
`ClientController.swift` 919 → 899 (−20), `GatewayController.swift` 1067 → 1042 (−25),
`SessionSupport.swift` 99 → 65 (−34), so −79 against the planned −91; the 12 lines are the
comments. Behaviour changes are the four listed above, no others. The package's doc comments
and one test message still name `SealedBacklog` as history; they are outside the app edit.
