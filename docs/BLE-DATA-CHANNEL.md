# BLE data channel (B2)

`BluetoothDataChannel` (`Packages/TopspotCore/Sources/TopspotSecurity/BluetoothDataChannel.swift`,
tests in `Tests/TopspotSecurityTests/BluetoothDataChannelTests.swift`, run on Linux in CI) owns one
BLE data `SecureStreamSession` and its sealed outbound backlog. It replaced the pair each app kept by
hand (`bleData: SecureStreamSession?` plus `SealedBacklog`) and the take-output, store-back and queue
steps both apps repeated; getting that order wrong once made every send repeat earlier records
(fixed in 8311279), and no Linux test reached it.

**Status: adopted in both apps, 2026-12-19 (B2.6, worker BP, commit 61245dd). Not compiled** (no
Swift toolchain or Apple SDK here); compile risk is [BUILD-RISKS.md](BUILD-RISKS.md) spot 17. The
plan's full before/after code for each app site is in e9b169c (plan) and 61245dd (as applied).

## The type

A `final class`, so a stale copy can never be stored back, the session is mutated in place (a held
partial record is not copied on a read) and output leaves only through `write`.

| Call | What it does |
|---|---|
| `init(session:write:)` | Takes over the session (set `readyDeadline` first) and queues its pending output (the client's message 1) **without writing it**. `write` hands one sealed chunk to the radio and returns false when it has no room. |
| `send(_:) throws` | Seals and queues behind earlier output, then drains. |
| `receive(_:now:) throws -> Inbound` | Queues and drains the session's output, **then** returns `records` and `becameEstablished` (true at most once). `now` enforces `readyDeadline` (gateway); `nil` skips it (client). |
| `drain()` | Offers waiting chunks oldest first until `write` refuses one. Called on the radio's space callback, and once after storing a new channel. |
| `close()` | Drops the backlog; nothing more is written or read. Not a failure. |
| `isOpen`, `isEstablished`, `hasFailed`, `failure`, `backlogBytes`, `backlogLimit` (`1 << 20`) | State for the guards, the arm deadline and the demand sample. |

Rules: a chunk is appended, then the total checked; past `1 << 20` (strictly greater) the backlog is
dropped and the call throws `.backlogOverflow`; empty output is never queued. The first failure
(`.session` or `.backlogOverflow`) is thrown once by the call that caused it; later calls do nothing,
so the app's fail path runs once. `receive` writes output (key confirmation, reply) before returning
records, and returns none with `becameEstablished == false` if that write closed the channel. A
`write` that closes the channel stops the drain at once; a `drain` from inside `write` is a no-op.

## In the apps

`Topspot/macOS/ClientController.swift` and `Topspot/iOS/GatewayController.swift`: `bleData:
BluetoothDataChannel?`; `onDataSpace` calls `bleData?.drain()`; the demand sample adds
`backlogBytes`; `openData(.bluetooth)` / the BLE arm close any earlier channel, build the new one
over `central`/`peripheral.send(_:on: .data)`, store it with its stream, then (Mac) `drain()` to
write message 1; close is `bleData?.close(); bleData = nil`; `sendBluetoothData` is a `do`/`catch`
around `send`; `receivedBluetoothData` reports ready on `becameEstablished` and delivers records only
`where bleData === channel`. The intent of each 1ff674a audit fix is kept (stored-first open, receive
failure closes and reports, stream close reported, identity checks on resume replies, no ready after
a close in queuing, drain stops after a synchronous close).

## Behaviour that changed

Everything else (failure handling, the overflow bound and its fail path, close, the ready report,
output before records, the B2.4 cancel and cut calls, traces) is unchanged.

1. **Records after a close are dropped on the Mac too.** Both apps stop delivering once `bleData` is
   no longer the same channel (closed, or closed and re-opened during delivery), so a later session's
   stream never gets an older session's records. The gateway already stopped on `nil`.
2. **Nested drain is a no-op.** `SealedBacklog.drain` from inside its own `write` would offer the
   head chunk again. Neither adapter calls `onDataSpace` synchronously from `send` today: hardening.
3. **A failed or closed channel writes nothing more.** Matters only if a reference outlives the close.
4. **`openData(.bluetooth)` closes the earlier channel instead of only clearing its backlog.** If the
   new session cannot be built (it cannot with a stored key), the old channel stays in `bleData`,
   inert; `bleData != nil` checks see the same value as before.

## Open

- **Xcode build** (spot 17): the `write` closures' capture lists with `$0`, `try` on the optional
  chain in `sendBluetoothData`, and the assumption that `send(_:on: .data)` throwing means "no room"
  exactly as `try? … == true` did. Not testable on Linux.
- **Device trial (BLE only):** handshake, bulk transfer under backpressure, and a mode switch away
  from and back to BLE.
- The package's doc comments and one test message still name `SealedBacklog` as history (outside the
  app scope).
