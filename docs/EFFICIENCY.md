# Topspot · efficiency (P2.1-P2.6)

Speed and energy work on the data path, the session machines' wakeups, the apps and the BLE radio, and how each is measured. This page replaces PERFORMANCE.md (P2.1, P2.2 crypto), POWER.md (P2.2 wakeups), APP-POWER.md (P2.5) and RADIO.md (P2.4); those files now only point here.

Policy is unchanged by every item below: BLE control is mandatory and stays up for the whole session in every mode; peer Wi-Fi (AWDL) is the default data link; BLE data is the fallback and low-demand path; USB only when selected; never Personal Hotspot. No private API, background-mode trick or keep-alive is added. Wire formats, bounds, nonce, length and age checks, failure latching, the channel byte per characteristic, bounded framing and credit, sealed credit (D21), quiet disconnect and link generations (B2.4) are unchanged.

What is proven, as of 2026-12-19:

| Area | Code | Compiled and tested | Measured |
|---|---|---|---|
| [Data path](#data-path) (P2.1, P2.2 crypto) | `TopspotCore`, `TopspotSecurity` | Linux CI `swift test` (503 tests at the crypto pass, ceb1bd6; 533 at c214ac0) | Linux CI throughput only ([Measurements](#measurements)); no Mac or device numbers |
| [Wakeups](#wakeups) (P2.2) | `TopspotCore` machines; `WakeTimer` in both apps (P2.3) | Core logic in Linux CI (`PowerTests`, `SoakTests`, `IdleTrafficTests`, `IdleHeartbeatTests`); app code not compiled | Nothing; counts are computed from the logic |
| [Apps](#apps) (P2.5) | `Topspot/` | Not compiled | Nothing; counts are computed from the code |
| [Radio](#radio) (P2.4) | `TopspotBluetooth` (empty off Apple platforms), `GatewayController` | Not compiled | Nothing; expectations from Apple's documented behaviour |
| [Network adapters](#network-adapters) (worker BC) | `TopspotNetwork` `SecureConnection`, `RecordByteStream` | Not compiled | Nothing; counts are computed from the code |

## Data path

Every data link moves `[len:2][sealed record]` records through `SecureStreamSession` and `SealedRecordCodec` over Noise KK ChaChaPoly (`TopspotSecurity`); BLE data is fragmented by `BLEFraming` and paced by `BLEFlowEndpoint` (`TopspotCore`). The Noise vectors, key-confirmation, adversarial, fuzz and BLE flow tests are the regression gate.

Counts are per record or fragment, read from the code: "copy" is one more copy of the payload, "allocation" a heap allocation; those inside swift-crypto (its `SealedBox` and the plaintext it returns) are not counted as removable. Unless a row says otherwise, every change keeps the bytes on the wire, the checks and their order, the errors, the bounds, keys, nonces and counters, and a failed seal leaves the output as it was. "Round N" is the A/B run in [Results](#results-linux-ci).

### P2.1 changes

| # | Where | Change | Effect |
|---|---|---|---|
| 1 | `BLEReassembler.accept` | The partial message is taken out of its dictionary slot before the append (it was shared there, so each append copied it whole), sized to the declared length at the first fragment, and the fragment read in place (was copied to `[UInt8]`). | O(m²/w) to O(m) bytes copied for an m-byte message in w-byte payloads: a 4 KiB message at the 20-byte minimum (228 fragments) copied about 470 KB, 64 KiB about 119 MB; now each byte once, no allocation per continuation. |
| 2 | `BLEOutbox.next()` | A moving-head FIFO (`BLEQueue`, shared with `BLEFlowEndpoint`'s pending and inbox) instead of `Array.removeFirst()`. | Draining q fragments O(q²) to O(q); q is up to about 228 per 4 KiB message at 20 B, about 800 control fragments. |
| 3 | `SecureStreamSession.receive` | `case .established(var codec)` left a second reference to the buffer in `phase`; `phase` is now `.failed` while the codec decodes, then restored (a throw fails the session either way). | A record over r reads copied O(r × record), now O(record): 64 KiB in 1448-byte reads about 1.5 MB, now about 64 KiB. |
| 4 | `SealedRecordCodec.decode` | Records opened from views behind a read index (each was copied out, and the rest of the buffer after it); only the unparsed tail copied, once per read; a read on a record boundary parsed from the caller's bytes. | k records per read O(k² × record) to O(k × record): 250 records of 1 KiB in one read copied about 32 MB, now one tail copy at most. |
| 5 | `CipherState.decrypt` | Body and tag passed to `ChaChaPoly.SealedBox` as views (were copied to `[UInt8]`, then each into `Data`). | Three copies, two allocations fewer per open. |
| 6 | `CipherState.nonce` | Twelve bytes in an inline `Data` (was a 4-byte `[UInt8]` grown to 12). | Two allocations fewer per seal or open. |
| 7 | `SealedRecordCodec.encode`, `NoiseTransport.seal(_:appendingTo:)`, `SecureStreamSession.send` | Chunks sealed from views; ciphertext and tag appended straight into the session output, reserved once per send, the length prefix in front (were copied, rebuilt as `ciphertext + tag`, appended twice). | Payload copies outside swift-crypto four to one per record; three to four allocations fewer. |
| 8 | `BLEFragmenter.fragments` | Each fragment allocated once at its exact size, the array sized once. | One allocation per fragment instead of up to three. |
| 9 | `BLEFlowEndpoint` control envelopes | One `applicationEnvelope` helper at the final size (were three `Data([kind]) + message`). | One allocation fewer per control message, less code. |
| 10 | `BLEOutbox` message IDs, `BLEReassembler` partials | Two-slot arrays by channel (`BLEChannel.slotCount`) instead of dictionaries. | No hashing per fragment or message; expiry no longer sorts. |

Memory bounds are unchanged: #1 reserves a declared length already bounded by `maximumMessageLength` (4097 bytes by default), and `bufferedBytes` still reports bytes received. Unchanged too: the handshake (once per link) and the copy that gives each returned message or record its own storage at index 0. P2.1 has no measured "before" ([Comparing two commits](#comparing-two-commits-p26)); dfc89ae in [Results](#results-linux-ci) is after it.

### P2.2: where a sealed record's time goes (Linux)

From Topspot, swift-crypto 3.15.1 (`ChaChaPoly_boring.swift`, `BoringSSLAEAD.swift`) and swift-foundation `release/6.2` (`Data.swift`), checked against the CI numbers. On Apple platforms `Crypto` re-exports CryptoKit, so swift-crypto internals are Linux (CI) only; Topspot-side changes apply everywhere. On Linux `ChaChaPoly.seal` and `open` are not inlinable (unspecialised generics), and each call:

- builds an `AEADContext` (a class of about 580 bytes, zeroed, `EVP_AEAD_CTX_init` and `cleanup`), which the public API cannot keep and `CryptoBoringWrapper` is not a product we can depend on. It copies the 32-byte key and nothing else: ChaCha20 has no key schedule (BoringSSL `aead_chacha20_poly1305_init`; this corrects the first version of this analysis, found in the sixth pass);
- seal: `malloc`s the ciphertext and the 16-byte tag, wraps each in `Data(bytesNoCopy:)`, then builds `SealedBox.combined` as `Data(nonce) + ciphertext + tag` (new storage, a `realloc`, and a second whole copy when the temporary is not forwarded); open: the same concatenation in `SealedBox(nonce:ciphertext:tag:)`, then `malloc`s the plaintext;
- makes about ten dynamic `as? ContiguousBytes` casts.

**(a) A 64 B record costs about 5.6 µs.** The cipher over 64 bytes takes well under 0.5 µs. The rest is per record: 15 to 20 heap operations in swift-crypto per seal and open, the casts, two context set-ups and tear-downs, Topspot's framing (the codec's output, the decoder's result array) and the benchmark's clock read. Not key re-creation: keys are built once per direction in `SymmetricState.split()`. The `timer overhead`, `noise seal` and `noise seal+open` rows split this from framing.

**(b) One 65519-byte record is slower per byte than one 16 KiB record.** Less the fixed cost, dfc89ae gives about 1.0 ns per byte at 16 KiB (21.9 µs a pair) and 2.3 ns at 65519 B (157 µs). Topspot copies no more at 64 KiB. Likely cause, allocator page churn: each pair allocates and frees about five 64 to 80 KiB buffers in swift-crypto beside Topspot's 68 KiB output, and glibc's `free` of a chunk of 64 KiB or more (`FASTBIN_CONSOLIDATION_THRESHOLD`) consolidates and trims the heap top above `M_TRIM_THRESHOLD` (128 KiB), so the next large allocation faults zeroed pages back in; 16 KiB chunks never take that path. Secondary: about 400 to 500 KB touched per pair fills a CI core's L2, where the 16 KiB pair (about 110 KB) fits. Test: `GLIBC_TUNABLES=glibc.malloc.trim_threshold=268435456:glibc.malloc.top_pad=1048576` or `perf stat -e page-faults` on the 65519 B rows (since round 19 the A/B runs with such settings, [Comparing two commits](#comparing-two-commits-p26)). Topspot cannot remove these allocations through swift-crypto's public API. Sealing large sends as 16 KiB records (as TLS does) would avoid them with no wire change, but a record is an application message boundary here (the resume record, D11): an owner decision, not done.

**(c) 64 KiB in 1448-byte reads was about 35% slower than one read.** The partial-record buffer started as a copy of the first 1448 bytes and grew by `Data`'s policy (1.5x below 16 KiB, 1.25x above): nine regrowths for a 64 KiB record (about 4, 8, 15, 19, 26, 34, 42, 55 and 69 KiB), each a `realloc` that may move the bytes held (up to about 207 KB for one 65537-byte record), plus nine large frees as in (b). The 46 calls cost little beside that.

### P2.2 changes

| # | Where | Change | Effect |
|---|---|---|---|
| 11 | `SealedRecordCodec.decodeRecords` | A kept partial record's buffer reserved for the whole record from its checked declared length (at most 65537, never above `maximumBuffered`) instead of regrown. Capacity, not data: `bufferedBytes` still counts bytes received. | One allocation and one copy per byte. Measured dfc89ae to ceb1bd6: `65536/1448` +50%, `262144/16384` +56%. |
| 12 | `CipherState.encrypt` | The tail of `combined` after the 12-byte nonce (ciphertext then tag, by its documented layout) appended once, not as two computed slices. | One append, slice, retain and release fewer per seal. |
| 13 | `CipherState.nonce` | Three `UInt32` words on the stack, copied once (were 12 zero bytes and eight checked writes). | Tens of nanoseconds per seal and open. |
| 14 | `SealedRecordCodec.encode` | The length (chunk plus the 16-byte tag, always so for ChaCha20-Poly1305) written before sealing, not patched after. | Two checked writes fewer per record. |
| 15 | `SecureControlInitiator`/`Responder` | The incoming body is a view (was `Data(bytes.dropFirst())`); the sealed message is appended after the kind byte (`NoiseTransport.sealedEnvelope`, was `Data([kind]) + sealed`). | One copy and one allocation fewer per control message each way. |

### P2.1 second pass (2026-12-19, not compiled)

A second read of every per-record step in `Noise.swift`, `SecureDataLink.swift`, `SecureStreamSession.swift` and `SecureControl.swift` against swift-crypto 3.15.1 (`ChaChaPoly.swift`, `ChaChaPoly_boring.swift`, `BoringSSLAEAD.swift`, `Nonces.swift`) and swift-foundation 6.2. Little was left after #5 to #15.

| # | Change | Why identical | Measured |
|---|---|---|---|
| 16 | `SealedRecordCodec.encode`: the length prefix as one big-endian `UInt16` append, not two single-byte appends (each went `insert` → `replaceSubrange` with a `CollectionOfOne`). | Same two bytes, high then low; `UInt16(_:)` traps exactly where `UInt8(sealed >> 8)` did, which never happens (at most 65519 + 16); still written before sealing and removed with a failed send. | Round 12: no row beyond ±10%; kept. Replaced by #30. |
| 17 | `NoiseTransport.sealedEnvelope` (every control message and BLE credit grant): `Data(capacity:)` at the final size (kind, message, tag; capped at 1 + 65535, so a message `seal` refuses reserves no more than the largest valid one), then the kind and sealed bytes; was `Data([kind])` and an append (an array, a `malloc` and a `realloc`). | Same bytes from index 0; `seal` still refuses an oversized message before anything is sealed or the counter moves. | Round 12: within noise. |
| 18 | `CipherState.init(key:testingNonce:)`: an internal initializer that starts the counter away from zero, used only by tests to reach the exhaustion bound. | Production ciphers still start at zero through `init(key:)`. | None at run time. |

Looked at and kept: the nonce (one 12-byte inline `Data` per record is the floor, since `ChaChaPoly.Nonce` keeps a private `Data` with no in-place update); opening through `SealedBox(combined:)` (`Data(combined)` always copies, so with the combined bytes built first it costs two copies against one; #26 later builds them in place); swift-crypto's seal allocations and per-call `AEADContext` (behind its API); `[UInt8]` and `Data` conversions (none left per record; `readFirst`, `readSecond` and `frame` run once per handshake); repeated length checks (each guards its own entry point, nanoseconds); `send` copying the codec out of `phase` (only retained, never copied, and writing it back only on success keeps the send counter unchanged when a multi-record send fails, which #3's trick would lose); 16 KiB records ([P2.2 (b)](#p22-where-a-sealed-records-time-goes-linux), the owner's decision).

Tests: `DataPathAllocationTests` (12, `@testable`) pin the bytes with known answers: codec records at counters 0 to 2 both ways; a two-record send (prefixes `ffff` and `03f8`, SHA-256 of 66,555 bytes) and 512 records of 0 to 96 bytes (SHA-256 of 32,847 bytes) read back in pieces; a whole USB `SecureStreamSession` transcript with fixed identities and ephemerals; the control envelope (oversized refused without spending a counter); the nonce layout at nine counters; a fixed-key cipher up to 2^64 - 2, then `nonceExhausted`, the codec there leaving the caller's buffer untouched; tampering and truncation. Expected values come from an independent Python Noise KK on pyca `cryptography` 50.0.1, which first reproduced all six vectors of `NoiseTests.testMatchesIndependentImplementationVectors`.

New benchmark rows: `noise seal` and `noise seal+open` at 16384 B; `noise open` at 64, 16384 and 65519 B (one message, opened each round by a fresh copy of the receiving end, so nothing is sealed twice under one nonce); `control seal+receive` at 16 and 1024 B.

### P2.1 third pass: receive side (2026-12-19, not compiled)

A trace of `SecureStreamSession.receive` → `SealedRecordCodec.decode` for streams in pieces: the `65536/1448` and `262144/16384` rows, and `PeerWiFiLink`'s reads (the rest of the frame, at most 64 KiB, so a read often ends one record and starts the next). With a record held, each later read was appended whole to the buffer and every record in it opened from there; the buffer was reserved for the held record alone (#11), so a read that completed it and started the next regrew it and moved about 64 KiB; and the buffer was freed whenever a read ended on a boundary, so every split record paid a large `malloc`/`free` (P2.2 (b)). Already minimal: records inside one read open from a view (#4), the buffer has one owner (#3), one plaintext per record comes from swift-crypto and is never joined, and the handshake reader (`takeFrame`) copies once per link.

| # | Change | Measured |
|---|---|---|
| 19 | `decodeRecords`: a held record takes from the read only the bytes it lacks (the two-byte length first if only one byte was held) and is opened from the buffer; the rest of the read is parsed in place. The buffer never holds more than one record (was the held record plus a whole read, up to `maximumBuffered`). | Round 14: `262144/16384` +11.1%, every run; `65536/1448` +0.3% (fourth pass). Kept. |
| 20 | The buffer emptied with `removeAll(keepingCapacity: true)` and reused for the next tail. | Never took effect: `Data` frees on that call (fourth pass); replaced by #22. |
| 21 | `recordSize(_:at:)`, the length check shared by a held prefix and the loop. | Same check, same error. |

Why identical: receiving only. Checks in the same order: `buffer.count + bytes.count <= maximumBuffered` on the held bytes plus the whole read (a read that would complete records but breaks the bound still fails), each length below 16 once both its bytes are present, then each tag through `NoiseTransport.open` in stream order, with the same errors (`messageTooLarge`, `invalidMessage`, `decryptFailed`, then `wrongState` for good). A record is returned only after its tag verifies; a failing read's records are discarded with it; the unparsed tail (the same count) is still copied, so the caller's buffer is never retained.

Tests: `StreamReceivePathTests` (6): `ReferenceReader`, a reader written for clarity (append every read, parse from the front, same bound and checks), gets the same reads as the codec, and after each both must give the same records or error and hold the same bytes: read sizes from 1 to 131074 bytes and seeded splits over records of 0 to 65519 bytes (edges 15 to 17, 1430, 1431, 4096, 65518), also through `SecureStreamSession`; a flipped bit in every field; streams cut at every field and resumed; a forged largest record refused at its last byte; the bound.

### P2.1 fourth pass: small reads (2026-12-19, not compiled)

After round 14, `65536/1448` still ran at about 70% of `65536/all`. A 64 KiB send is two records (65519 and 17 bytes, 65572 on the wire, 46 reads of 1448): reads 1 to 45 complete nothing, read 46 completes the large record and carries the small one. Against one read that adds 45 calls, one 65537-byte copy and the buffer's cost; ceb1bd6 (`65536/all` 513.82, `65536/1448` 365.27 MB/s) puts it at about 52 µs a round (179 against 128 µs), 1.1 µs per extra read, so mostly per call or per allocation. Findings, against swift-foundation 6.2 and the standard library:

- **#20 never took effect.** `Data` has no `removeAll(keepingCapacity:)` of its own; the default, `replaceSubrange(startIndex..<endIndex, with: EmptyCollection())`, sets a `Data` that starts at index 0 and ends empty to `.empty` and frees it, whatever `keepingCapacity` says (`count = 0` and `removeSubrange` too). Each split record still did `malloc(69632)` (65537 page-rounded) and a free: the pair of [P2.2 (b)](#p22-where-a-sealed-records-time-goes-linux), plus faults on trimmed pages. #19 alone explains round 14.
- Per read the codec's fixed cost was tens of nanoseconds (bound check, re-parsing the held length, a slice, the non-inlinable `Data.append`), and a read completing nothing allocates no array. The session's was larger: copying the codec out of `Phase` and back (#3) took 8 to 16 atomic reference-count operations and an outlined enum copy, about 0.1 to 0.2 µs, 46 times a round.
- No `NSData` bridging (`Data` is the same swift-foundation source on Linux and Apple platforms); copies per byte were already minimal.

| # | Change | Measured |
|---|---|---|
| 22 | `SealedRecordCodec` receive buffer: scratch storage kept for the codec's life (grown, never shrunk), with `held` (= `bufferedBytes`) and `heldSize` (the checked size once both length bytes are in); bytes copied in by one `copyMemory` through `withUnsafeMutableBytes` and `withUnsafeBytes`; the record opened from `buffer[2..<size]`. | Round 15, every run: `65536/1448` +56.3% (287.67 to 449.74 MB/s), `262144/16384` +23.8% (294.21 to 364.14). Kept. |
| 23 | `SecureStreamSession`: `Phase` without payloads for `responderAwaitingConfirmation` and `established`; the codec in its own optional, set when the handshake ends and dropped on failure; a read decodes in place (`codec!.decode`); `send` still seals into a copy and writes it back on success. | Part of round 15 (estimated 5 to 9 µs a round at 1448-byte reads). Kept. |
| 24 | Benchmark row `codec encode+decode 65519/1448`: one largest record decoded in 1448-byte reads. | Round 15: +55.7% (302.87 to 471.56). |

Why identical: sending untouched; receive checks as in the third pass (`held` is the old `buffer.count`; with one length byte held, the length comes from it and the read's first byte). Each record opens from exactly its own bytes, so stale scratch bytes of a longer record are never read; copies of a codec or session stay independent because `withUnsafeMutableBytes` copies shared storage first. Session states and errors are unchanged (`notBound` exactly when not established, `wrongState` after failure, the confirmation rule, records arriving with the handshake). Memory: at most `min(65537, maximumBuffered)` kept per link (69,632 allocated with 4 KiB pages; up to about 25% more when `Data` grows it for a larger record), holding zeros and earlier ciphertext past `held`, never plaintext or keys; dropped on failure and with the session.

Tests: `SmallReadTests` (5): per-read agreement with the reference for 1447-, 1448- and 1449-byte reads, empty reads and seeded splits; records opened from scratch last filled by a longer one; the benchmark's shapes through `SecureStreamSession` (`65536/1448` gives 45 empty results, then both records); copies of a codec and a session that diverge; the bound after reuse.

### P2.1 fifth pass: one read (2026-12-19, not compiled)

Round 15 (run 50468557536) left the one-read rows behind the split ones: `codec 65519 B` 405.69 against `65519/1448` 471.56 MB/s, `stream 65536/all` 377.79 against `65536/1448` 449.74. Findings, from a per-call trace against swift-crypto 3.15.1 and swift-foundation 6.2:

- **The one-read path did less work.** Both paths opened from a `.slice` view (no copy) through the same unspecialised `SealedBox(nonce:ciphertext:tag:)` (inline nonce, `malloc(12)`, `realloc` to 81,913 bytes, copies of ciphertext and tag), then `malloc`ed the plaintext; Topspot's one-read work is a strict subset of the split path's.
- **The gap is in the record.** Round 15 head, per 65,519-byte record: `noise seal` 55.9 µs, `noise open` 74.6, `noise seal+open` 129.4; the split codec row 138.9 (9.5 µs over, about its 46 calls and one copy), the one-read row 161.5 (32 µs over). Per 64 KiB stream round: 173.5 µs one read, 145.7 split.
- **Likely cause: where large blocks sit in glibc's heap.** About five 64 to 80 KiB blocks are allocated and freed per round; whether glibc trims the heap top (`M_TRIM_THRESHOLD`, 128 KiB) and faults them back depends on what else is live. Faults are expensive on CI: dropping one 69,632-byte allocate, zero-fill and free per round (#22) saved 82 µs a round. Since #22 the split path keeps that block; the one-read path never had it. A C replay of one round's allocations and writes as read from the sources (not committed; glibc 2.39, the CI container's; minor faults from `getrusage`) over 80 seeded heap layouts faulted 22 pages a round one-read where split faulted 5 in 13 layouts, 5 against 0 in 9, 0 against 5 in 11, the same in 47; after a payload-sized block allocated first, as the benchmark does, 22 against 5 in 6 of 7. With the scratch allocated on the one-read path both faulted alike in all 80. The replay also reproduces round 15 (19 pages a round before #22, 5 after) only with the `SealedBox` temporary forwarded, so the optimiser forwards it. A model; #27 tests it.
- **The open over-allocates.** Growing a 12-byte `Data` takes about 1.25 times the record (81,913 bytes) after a small allocation. `SealedBox(combined:)` is `@inlinable` (specialised in Topspot) and copies once into storage of exactly 65,547 bytes. In the scratch the combined form can be built in place: a record whose length sits 10 bytes in has its sealed bytes at 12, so the nonce is written over the front. In the replay that cut the split round's faults from 4.0 to 0.8 a round, about 6 µs.

| # | Change | Measured |
|---|---|---|
| 25 | `decodeRecords`: every record opened from the scratch; a record inside one read has its sealed bytes (not its length) copied there first, in one copy; records sit after 10 bytes of headroom. | Round 16, every run: `codec 65519 B` +77.6% (333.07 to 591.52 MB/s), `stream 65536/all` +77.3% (319.73 to 566.99). Kept. |
| 26 | `CipherState.decrypt(associated:sealedAfterNonceIn:count:)` and `NoiseTransport.open(sealedAfterNonceIn:count:)` (internal): the nonce written into the 12 bytes in front, then `SealedBox(combined:)` over `scratch[0..<12 + count]`, one exact allocation; `nonce(_:)` and `writeNonce(_:into:)` share `nonceWords(_:)`. | Round 16: `codec 65519/1448` +140.7% (289.61 to 696.92), `stream 65536/1448` +123.8% (281.78 to 630.56), `262144/16384` +16.5%, `codec 1024 B` +20.9%, `codec 64 B` +18.2%, `stream 1024/all` +18.2%, beyond the +15 to +30% forecast, so the exact-size open likely did more than modelled (the `noise` rows, on the old open, did not move). Kept. |
| 27 | Benchmark row `codec encode+decode 65519/kept`: `65519 B` read whole by a decoder whose scratch exists before timing. | Round 16: +103.9%. |

Why identical: sending untouched. Each record opens with the same key, counter and 12 nonce bytes (both forms from `nonceWords`) over exactly its own ciphertext and tag; ChaChaPoly's combined form is nonce, ciphertext, tag on swift-crypto and CryptoKit. Checks as in the third pass, per record `messageTooLarge`, `nonceExhausted`, the tag length, then the tag (any swift-crypto error is `decryptFailed`); the counter advances and plaintext returns only after the tag verifies; the first failure latches and drops the scratch. The copy into the scratch comes after the length check and before the tag and is not observable (`bufferedBytes` still counts the partial record only). Memory: every link that has opened a record keeps 10 + `min(65537, maximumBuffered)` bytes (69,632 allocated for the largest), holding nonces, zeros and ciphertext, never plaintext or keys. On Apple platforms (CryptoKit has the same `SealedBox(combined:)`; libmalloc does not trim like glibc) this trades one in-cache 64 KiB copy per one-read record for a small allocation and about 16 KiB less; not measured.

Tests: `OneReadPathTests` (9, `@testable`): per-read agreement with a reference that opens each record from its own copy, for 1 to 14 records per read as slices, copies and slices of a padded buffer; held records finished mid-read, cut at every field; bit flips; the bound; the in-place open against `decrypt(associated:ciphertext:)` at counters 0, 1, 2^32 - 1, 2^32 and 2^64 - 2 from a scratch not at index 0 (only the nonce written), known answers, tampered and short records refused without spending the counter, exhaustion; the codec at 2^64 - 2; codec copies; several sends per read through `SecureStreamSession`.

### P2.1 sixth pass: sealing (2026-12-19, not compiled)

Rounds 14 to 16 left the seal side, the open used by control messages and the `noise` rows unchanged. A trace of one seal (`CipherState.encrypt` → `ChaChaPoly.seal` → `OpenSSLChaChaPolyImpl.encrypt` → `AEADContext.seal` → `SealedBox(nonce:ciphertext:tag:)` → Topspot's copy) from swift-crypto 3.15.1 at its tag (with the vendored BoringSSL `e_chacha20poly1305.cc`, `CCryptoBoringSSL_aead.h` and `Package.swift`) and swift-foundation 6.2; CryptoKit's source is not public, so there only the API (the same `seal` returning a `SealedBox`) was checked. One seal of n bytes on Linux:

| Step | Heap allocations | Payload bytes copied |
|---|---|---|
| Topspot: nonce (#13) → `ChaChaPoly.Nonce(data:)` | none (12 bytes inline) | - |
| `AEADContext` per call | one class of about 580 bytes (`EVP_AEAD_CTX`), zeroed, freed after the seal | 32-byte key |
| `EVP_AEAD_CTX_seal_scatter` | `malloc(n)` and `malloc(16)`, each wrapped in `Data(bytesNoCopy:)` (or copied inline and freed when n ≤ 14) | the encryption writes n |
| `SealedBox`: `Data(nonce) + ciphertext + tag` | the inline nonce moved to storage with `malloc(12)`, `realloc` to 1.5 × (12 + n) (1.25 × from 16 KiB: 81,913 bytes for the largest), a second `realloc` when n < 20 | n + 16 |
| Topspot: the tail of `combined` appended | none within a send (reserved once per send; `sealedEnvelope` once) | n + 16 |

About eight allocations and seven frees per seal, all in swift-crypto, beside Topspot's one output per send, and two whole copies after encryption. All but the `AEADContext` and one copy exist only because the public API returns a `SealedBox` it builds; `seal_scatter` could write into the output. Findings, none a change to make:

- No seal-side #26: swift-crypto builds the sealing `SealedBox`, always by concatenation. `BoringSSLAEAD`, which would take Topspot's buffer, is in `CryptoBoringWrapper`, not a product of 3.15.1 (only `Crypto` and `_CryptoExtras`); `_CryptoExtras` has ChaCha20 without Poly1305, and building the AEAD from parts would be new cryptographic code in Topspot, which the Noise layer deliberately has none of.
- Topspot's seal steps are at their floor (#7, #12, #13, #16, #17); the one overhead left was the slice that `combined.dropFirst(12)` builds, which #28 tried.
- Opening control messages in place loses: #26 needs 12 writable bytes in front. A scratch per message costs two storage objects, two allocations, a zero fill and two copies against one object, `malloc(12)` and a `realloc`; a scratch kept in the control struct is shared when written, because both apps copy the struct out of `secure` per message (`guard var link = secure … secure = link`), so `withUnsafeMutableBytes` copies it whole each time. At best about 1% of a control round.
- The `noise` rows keep the public open on purpose: `NoiseTransport.open(_:)` gets an immutable message with no room in front, as control does, so the rows measure the open every control message takes.
- Rejected: the public `NoiseTransport.seal(_:)` returning `combined` with its front removed in place. Only the benchmark and tests call it, and the result would keep about 1.25 times its size.
- Kept: `send` sealing into a copy of the codec, as in the second pass; setting the send counter back after a failed multi-record send would need a new `CipherState` call, not worth a few nanoseconds.

| # | Change | Measured |
|---|---|---|
| 28 | `CipherState.encrypt(associated:plaintext:appendingTo:)`: `combined.withUnsafeBytes` and its bytes from 12 on in one `append(contentsOf:)`, instead of `output.append(box.combined.dropFirst(12))`. Same bytes, same place, counter as before; expected 10 to 30 ns of about 1.7 µs per 64 B seal. | **Reverted** after round 17 (below). |
| 29 | Benchmark rows `codec encode 64 B` and `65519 B`: one record sealed and framed into a new buffer per round, nothing decoded; the seal path of every stream send. | New in round 17. |

Revert: round 17 (run 50473573513, d216bb8 against cb46f1f, 625 tests passed) dropped every large-record row in the median, with swings on the head side only: `stream 65536/all` −34.3%, `65536/1448` −30.6%, `codec 65519 B` −33.4%, `65519/1448` −33.2%, `65519/kept` −25.6%, `codec encode 65519 B` −10.2%, head spreads 47–56% against base 0–6%; none was flagged because some head runs matched the base, and rows of 16 KiB and less did not move. The revert run (50474287411, cb46f1f against f016b9f) had the erratic side on the base (31–37%), a steady head (1–3%) and large-record medians within −5%. For an expected 10 to 30 ns, #28 was reverted to `output.append(box.combined.dropFirst(12))`. The first guess, a generic element-wise append, was wrong ([Data copy forms](#data-copy-forms-2026-12-19-not-compiled), round 18); the head-only, bimodal swings fit the fifth pass's heap-layout sensitivity, which the round 19 allocator settings removed. `SealPathTests` stay: they pin the sealed bytes whichever append is used.

Tests: `SealPathTests` (12, `@testable`): every seal against swift-crypto's own `SealedBox` under an independently written nonce at seven counters up to 2^64 - 2, for 0 to 65519 bytes, appended after existing bytes and from slices; exhaustion at 2^64 - 1 appending nothing; `DataPathAllocationTests`' known answers through every seal entry point; multi-record sends equal to per-chunk seals at consecutive counters (a 65520-byte send: prefixes `ffff` and `0011`); oversized seals refused on every entry point without appending or spending a counter; control envelopes of 0 to 65519 bytes.

Further seal gains need swift-crypto to seal into a caller's buffer (an upstream API change, not proposed) or fewer, larger records ([P2.2 (b)](#p22-where-a-sealed-records-time-goes-linux), an application decision).

### Data copy forms (2026-12-19, not compiled)

The #28 revert first blamed `Data.append(contentsOf:)` with an `UnsafeRawBufferPointer`. This checks that against swift-foundation `release/6.2` (commit 7242fa9; `Data.swift`, `ContiguousBytes.swift`, `Platform.swift`), the `Data` of the CI image and, built as `FOUNDATION_FRAMEWORK`, of current Apple systems, then classifies every `Data` copy in `TopspotCore`, `TopspotSecurity` and `topspot-bench` and replaces the slow ones on per-record, per-fragment or per-message paths.

**Finding: the #28 form is a block copy.** `UnsafeRawBufferPointer` is `ContiguousBytes`, so `append<S: Sequence>(contentsOf:)` takes its first branch, `elements as? ContiguousBytes`, into the same `_Representation.append(contentsOf:)` and `__DataStorage.replaceBytes` (one `memmove`) as `append(_: Data)`, adding a cast and one existential call per call, not per byte. Round 18 confirmed it (#35).

| Form | Path in `Data.swift` (release/6.2) | Copy |
|---|---|---|
| `append(_: Data)`, a slice included | Not `@inlinable`: `other.withUnsafeBytes`, `_Representation.append(contentsOf:)` | Block; a retain and release for a slice |
| `append(_: UnsafePointer<UInt8>, count:)`, `append(_: UnsafeBufferPointer<T>)` | `@inlinable` `_append`, specialised in the caller | Block; no cast, no existential |
| `append(contentsOf: [UInt8])` | `@inlinable`: `withUnsafeBufferPointer`, `_append` | Block |
| `append(contentsOf:)` with raw or typed buffer pointers, `ArraySlice<UInt8>`, `ContiguousArray<UInt8>`, `Data`, `Slice` of these, `CollectionOfOne<UInt8>`, `EmptyCollection` | `@inlinable` generic: `as? ContiguousBytes`, existential `withUnsafeBytes` | Block, plus a cast and an existential call |
| `append(contentsOf:)` with a native string's `UTF8View` | `withContiguousStorageIfAvailable` | Block |
| `append(contentsOf:)` with anything else (`lazy.map`, `Range`, `reversed()`, `repeatElement`, `zip`, `AnySequence`, a bridged string's UTF-8) | Zero-fills `underestimatedCount`, `_copyContents(initializing:)` element by element, the rest a byte at a time through a 14-byte inline buffer | **Element by element** |
| `append(_: UInt8)`, `insert(_:at:)` | No `Data` overload: `insert`, then `replaceSubrange(i..<i, with: CollectionOfOne(x))`, a cast and the non-inlinable `_Representation.replaceSubrange` | One full replace **per byte** |
| `Data(_: some Sequence)` | As `append(contentsOf:)`; a `Data` argument is always copied | Block, or element by element |
| `Data([a, b])` | An array literal (an allocation unless promoted), then the `ContiguousBytes` branch | Block, after the array |
| `Data(bytes:count:)`, `Data(buffer:)` | Inline up to 14 bytes (64-bit), else one exact storage | Block |
| `replaceSubrange(_:with:)` with `Data`, a buffer pointer or `count:` | Non-inlinable `_Representation.replaceSubrange`: `memmove` of the tail, then the copy | Block |
| `replaceSubrange(_:with: some Collection)` | Contiguous as above; otherwise elements staged in a 32-byte stack or heap buffer, then one replace | Block, or element by element into staging |
| `copyBytes(to:…)` | `_copyBytesHelper`, `copyMemory` | Block |
| `withUnsafeMutableBytes` then `copyMemory(from:)` (#22, #25) | Unique first (a whole copy only if shared), then `memmove` | Block |
| `subdata(in:)` | Not inlinable: a slice, then exact new storage | Block, one allocation |
| Slicing (`[a..<b]`, `dropFirst`, `prefix`, `suffix`) | Shares storage (a retain); a result at index 0 of 14 bytes or fewer is copied inline; a slice of an inline `Data` not at 0 moves to new heap storage | None, or 14 bytes at most |
| `[UInt8](data)` | `Data._copyContents`, one `memcpy` | Block, one array allocation |
| `lhs + rhs` | `var copy = lhs`, then `append(contentsOf: rhs)`: a shared heap `lhs` is copied whole, then grown | Two block copies |
| `removeAll(keepingCapacity: true)`, `count = 0`, `removeSubrange` of everything from index 0 | `_Representation.replaceSubrange` sets `.empty` and frees the storage, whatever `keepingCapacity` says (#20, #22) | Frees |

So the only element-by-element forms are non-contiguous sequences, which no Topspot hot path uses (the benchmark's `pattern` builds an array once per case), and repeated `append(_: UInt8)`, which Topspot had per fragment and per control message. Hot-path uses (per record, fragment, message or grant; handshake-once, pairing, trace and test-only uses are left alone) that were already fast and are kept: the seal's `output.append(box.combined.dropFirst(12))` (`append(_: Data)`, the reverted #28); `SealedRecordCodec.copy` and `CipherState.writeNonce` (`withUnsafeMutableBytes` and `copyMemory`); the views into the scratch (slicing); `BLEFragmenter`'s payload and `BLEReassembler.accept`'s `Data(payload)` and `buffer.append(payload)`; `BLEFlowEndpoint`'s received control body `Data(message.dropFirst())`, `enqueueDataStream` chunks and `ControlMessage` encoding. `SecureStreamSession`'s handshake frames (`Data([..]) + message`, `Data(inbound[...])`) copy twice, once per link; kept. `BLECreditGrant.decode`'s `[UInt8](data)` was fixed in the follow-ups.

| # | Change (was) | Why identical | Measured |
|---|---|---|---|
| 30 | `SealedRecordCodec.encode`: the length prefix as a `(UInt8, UInt8)` tuple appended with `append(_:count:)` (a big-endian `UInt16` through `append(contentsOf:)`, #16). | Still `UInt16(chunk + 16)`, trapping where it did (never), high byte then low, written before sealing and removed with a failed send. | Round 18: within noise. |
| 31 | `BLEFragmenter.fragments`: the four header bytes in a stack tuple, its first `header` bytes appended once (two to four `append(_: UInt8)`). | Flags, message ID, then for a first fragment the length high then low; continuations take the first two only. | Round 18, every run: `ble fragment+reassemble` w=20 +37.2%, w=185 +43.2%, w=512 +42.9%; `ble flow send+receive` +26.2%, +29.6%, +30.9% (forecast 5 to 15%). Kept. |
| 32 | `BLEFlowEndpoint.enqueueApplicationControl`: the kind byte by `append(&kind, count: 1)` (`append(_: UInt8)`). | Same kind byte first, then the message. | With #33 and #34, control rows +4.7% and +5.5%, not flagged. |
| 33 | `NoiseTransport.sealedEnvelope`: the same, before sealing. | Same bytes; capacity unchanged. | As #32. |
| 34 | `BLECreditGrant.encoded`: `Data(count: 10)` (inline), kind and version written, the limit's big-endian bytes by `copyMemory` (an array literal, then eight `append(_: UInt8)`). | `0xC7`, version 1, the limit most significant byte first, as the shift loop from 56 to 0 wrote; a 10-byte `Data` at index 0. | As #32. |
| 35 | Benchmark rows `data append` (below). | - | Round 18 at 65519 B: `slice` 37,537, `rawseq` 37,955, `ptr` 38,559 MB/s, within 3%, so #28's form is a block copy; `lazy` (135) and `byte` (14) are the slow forms. |

`DataPathAllocationTests`, `SealPathTests` and the BLE framing and flow tests pin these bytes.

`data append` rows (size column `form/bytes`) append the `bytes` after the 12-byte front of a `12 + bytes` source (the shape of `combined`) to a new `Data` reserved for them, then check the count and last byte. `slice`: `append(source.dropFirst(12))`, the seal's form. `rawseq`: `append(contentsOf:)` with an `UnsafeRawBufferPointer`, #28's. `ptr`: `append(_:count:)`. `array`: `append(contentsOf:)` with an `ArraySlice<UInt8>`. `lazy`: a lazy map, element by element, for scale. `byte`: one `append(_: UInt8)` per byte. `copy`: `withUnsafeMutableBytes` and `copyMemory` into a kept scratch as #22 does, no allocation per round; against `ptr` it is the output's allocation and free.

**Data copy forms, follow-ups (2026-12-19, not compiled).** (1) `RecordByteStream.drainLocked` (Apple app, not compiled on CI) copied the rest of its buffer on every partial read (`pending = Data(pending.dropFirst(n))`), O(m²/r) per m-byte record read r at a time. The rest now stays a slice; the part read is still copied to fresh storage at index 0, so a later `deliver` never copies `pending` because a reader holds a slice of it. A whole-buffer read hands over `pending` itself, which may start past index 0 (as it already could with a sliced delivery); its only reader, PassthroughCore's `Mux`, appends to its own buffer and never indexes from 0. Once the bytes read since the last fresh storage reach 64 KiB and what is left, the rest is copied once, so the read part is freed and copying stays linear. `waiting.removeFirst()` stays: the mux keeps one read outstanding. (2) `BluetoothDataChannel.drain` took each chunk with `chunks.removeFirst()`, O(n²) for a full 1 MiB backlog of small chunks; it is now a moving head (a written slot cleared at once, written slots cut off when the queue empties or once they are half of it and at least 32), O(1) amortised. Order, the overflow check (in `queue`, after the append), a close or failure from inside `write` (the drain returns before touching the queue) and a send from inside `write` (appended behind the head) are unchanged; `BluetoothDataChannelQueueTests` drains 3,000- and 16,384-chunk backlogs in many steps and closes or overflows from inside `write` past a cut. (3) `BLECreditGrant.decode` reads `data[startIndex + i]` instead of an array per grant, with the same checks in the same order (size, then length and kind, then version) and the same errors. (4) `ControlCodec.encode` reserves `1 + json.count` and appends the version byte and the JSON (was `Data([version])` grown), the same bytes. `CopyFixTests` pins the grant's errors on slices and the encoded bytes of eleven control messages. These remove quadratic worst cases on long backlogs and partial reads; no effect expected on the existing rows.

### BLE path pass (worker CK, 2026-12-19, not compiled)

BLE is the mandatory control link and the fallback data link, so its CPU per fragment is paid on both devices whenever it carries data. `BLEFraming.swift` and `BLEFlow.swift` only; the wire format, fragment boundaries, credit accounting, errors and their order are unchanged.

**Findings.** Round 19's rows put the fixed cost at about 0.47 µs per fragment (`ble fragment+reassemble`: a 4 KiB message is 228 fragments at w=20 and 9 at w=512, and both rows work out to 0.47 to 0.50 µs a fragment), so allocation and `Data` call overhead dominate, not byte copies. Per fragment, before this pass:

- Send, `BLEFragmenter.fragments`: one `Data(capacity:)` (a storage object and a byte buffer: two allocations, and two frees once written); two appends through the non-inlinable `_Representation.append` (the header by pointer, the payload by `append(_: Data)` of a slice: a retain and release, `withUnsafeBytes`, `replaceBytes`, `setLength` with its zero fill, `memmove`); one result-array slot. `BLEOutbox.enqueue` then copied each fragment into its queue (a retain), released the array and summed the counts.
- Receive, `BLEReassembler.accept`: a payload slice and one `append(_: Data)` by the same path; `BLEFlowEndpoint.receive` ran the reassembler's expiry pass twice.
- Flow, `nextFragment()`: `peekFragment()`, then `commitFragment(_:)`, which peeked again, compared the fragment's bytes with themselves (`Data ==`: two `withUnsafeBytes` and a `memcmp` unless it short-cuts on equal addresses) and popped; `releaseData` copied the pending queue's head (a retain and release) on every offer while a message was already in the outbox.
- Credit is per message (one check and add at release and at receipt, one grant check per read), not per fragment; per-channel state has been two array slots since #10, with no hashing.

| # | Change (was) | Why identical |
|---|---|---|
| 36 | `BLEFragmenter.fragments` (internal `forEachFragment`): the whole message framed into one buffer of its exact wire length (`Data(capacity:)`, then `count`), headers written and payload copied in one pass (`withUnsafeMutableBytes`, `copyMemory`), each fragment a slice of it: one allocation per message (one `Data(capacity:)` and two appends per fragment). | Every fragment but the last fills the write (4 + (w − 4), then 2 + (w − 2)), so fragment k is bytes k·w ..< min((k + 1)·w, wire): the same bytes, count and order. Only the first starts at index 0; every reader in the repository reads from `startIndex` (`BLELinkCore.pump`, `commitHead`, the reassembler, the tests). A single-fragment message is the buffer itself. Writing a fragment copies that slice only. A fragment kept keeps its message's buffer (at most one message's wire bytes; the outbox held them all anyway). |
| 37 | `BLEOutbox.enqueue`: the two framing errors checked in `fragments`' order, the wire length computed before framing, fragments pushed straight into the queue (framed into an array first, counted, then copied in). `BLEFlowConfiguration.wireLength` calls the same formula. | The formula is the sum of the fragment sizes (pinned by the tests below), the bound compares the same number, a refused message is not framed and takes no message ID, as before. |
| 38 | `BLEQueue.pop` moves the element out with `swap` (a copy, then `nil`). `push(contentsOf:)`, used only by #37's old path, removed. | Same element, same head and compaction. |
| 39 | `BLEReassembler`: the declared length allocated once at exact size and each payload copied into place (`withUnsafeBytes`, `withUnsafeMutableBytes`, `copyMemory`), `Partial.received` counting what arrived (a slice and `append(_: Data)` per fragment); a one-fragment message copied by `Data(bytes:count:)` (`Data(_: Data)`). | The checks run in the same order with the same errors; the partial is still taken out of its slot before the write, so its buffer has one owner; `bufferedBytes` still reports bytes received; a returned message has its own storage from index 0. |
| 40 | `BLEFlowEndpoint.receive` calls the reassemblers' internal `acceptExpired`, without `accept`'s own expiry pass. | Both reassemblers were expired at the same `now` one line earlier; a second pass at the same `now` drops nothing. |
| 41 | `nextFragment()` commits the head it just peeked without peeking and comparing again; `releaseData` checks that the outbox holds no data before reading the pending head. `commitFragment(_:)` is unchanged (it still compares bytes: an equal copy commits, other bytes do not). | `commitFragment(peekFragment())` always found the head; the reordered guards return in the same cases with the same `stalled`. |
| 42 | Benchmark rows `ble fragment` and `ble reassemble` (w=20, 185, 512: the two halves of `ble fragment+reassemble`; `reassemble` feeds fragments made once) and `ble flow peek+commit` (w=185: the adapters' `peekFragment()` and `commitFragment(_:)` instead of `nextFragment()`). Existing names and columns unchanged. | None at run time. |

Memory bounds are unchanged: the send buffer is the message's wire bytes, which the outbox counted and held before; the reassembly buffer is the declared length, as reserved before. `BLEFastPathTests` compares the fragment bytes with a reference written in the test from the documented layout (7 write lengths, 22 sizes up to 65535 B, both channels, IDs 0, 0x7F and 0xFF, messages whole and as slices), the outbox's queue and byte counts with the same reference, the exact bound and the message ID a refused message does not take, reassembly of both channels interleaved at random with damaged, dropped, duplicated and aged-out fragments against a reference reassembler (every outcome and `bufferedBytes` after every step, 400 trials), and two flow pairs driven by `nextFragment()` and by `peekFragment()` and `commitFragment(_:)` (the same fragments and metrics, grants counted, credit left equal to the window).

What the next A/B run should show (HEAD's benchmark on both sides): `ble fragment+reassemble` faster at every write length, an estimated +40 to +100% at w=20 and w=185 (0.15 to 0.25 µs of the 0.47 µs per fragment removed, mostly on the send side) and +25 to +60% at w=512, where the 510-byte copies remain; `ble flow send+receive` +30 to +70% at w=20 and w=185 and +20 to +50% at w=512 (#36, #37, #40, #41). New rows, new on both sides: `ble fragment` should gain the most (an estimated 2 to 4 times at w=20), `ble reassemble` +5 to +25% (#39), `ble flow peek+commit` a little less than `ble flow send+receive`, since it still compares bytes. Noise, codec, stream, control and `data append` rows unchanged (not touched). A `slower` flag on `ble fragment`: revert #36 and #37; on `ble reassemble`: revert #39; on the flow rows only: revert #40 and #41.

## Wakeups

P2.2 logic in `TopspotCore`; the apps' side is `WakeTimer` and the samplers (P2.3). DESIGN D26.

**One wake per event.** `SessionMachine` and `GatewayMachine` compute `nextDeadline`: the earliest time a `tick` would act on something. Mac: heartbeat, end of the control-loss grace for live data, a recovery attempt, the authentication, setup and proposal answer deadlines (D24, D25), a data retry. iPhone: the armed path's setup deadline, the authentication deadline (unless pairing holds the link) and the grace window. After every event a machine emits at most one `.wake(at:)`, for `nextDeadline`, and only when it differs from the wake already requested (`WakePlan`). A deadline counts only while `tick` would act on it, so a wake never repeats without progress (a pending recovery while a connection attempt runs is not one). `tick` with nothing due returns nothing. Before, a scheduler that let a later request replace an earlier one (always allowed by `WakeScheduler`) could lose a deadline: a control loss with live data emitted the grace wake then the recovery wake, and keeping the latest lost the grace window. Now the latest request is the earliest deadline, so both kinds of scheduler are correct, and only one that keeps a single timer drops the stale wakeups of deadlines met early. `WakeTimer` (Topspot/Shared/SessionSupport.swift) is that timer in both apps: a new request cancels the pending one, with a 1 ms margin so the tick never runs before the deadline on the machine's clock.

**Idle sampling.** `DemandMeter.recommendedInterval`, `TransportCoordinator.recommendedSampleInterval(now:)`, `SessionDriver.recommendedSampleInterval`, `GatewayDemand.recommendedInterval` and `GatewayMachine.recommendedSampleInterval` say how long the app may wait for the next demand reading:

- 1 s (the meter's interval) until a baseline exists, and after any sample that is not quiet. Quiet: under 1,000 B/s offered (`quietRate`, far below the 30 KB/s promotion rate), nothing queued, no delay.
- 4 s (`idleInterval`) after 3 quiet samples (`quietSamplesBeforeIdle`), clamped to `maximumGap - interval` (4 s with the 5 s D16 gap), so a slow reading is still a sample and the first report after quiet still carries a span.
- Mac: 1 s while a BLE control ping waits for its answer or a proposal or candidate is in flight; in Auto, a demotion due sooner than 4 s sets the next reading for that time, so an idle peer Wi-Fi link still moves to BLE on time.
- iPhone: 4 s while no report can go out (stopped, no authenticated client, or a client that asked for none), else the gateway's rule (1 s while a download runs, data is queued or a series starts). With no client at all, 30 s since P2.5 ([Apps](#apps)).

App timers: the Mac's one-shot sampler re-arms at `driver.recommendedSampleInterval` with leeway at most 250 ms (100 ms for 1 s readings since P2.5) so a 4 s reading stays inside the meter's 5 s gap; `sampleInterval` stays 1 s as the first reading's delay. The iPhone's repeating timer is replaced when the interval changes, tolerance at most 0.5 s (0.25 s for 1 s readings). The Live Activity is unaffected: `ActivityThrottle` pushes throughput at most every 30 s.

**One ping per round trip.** The D18 latency probe pings only in Auto while BLE carries flowing data. The W2.3 heartbeat (off by default) sends no ping for an interval in which a pong from the authenticated peer arrived (`ControlHeartbeat.notePong`): a probe's answer since P2.2, its own ping's answer since the [idle pass](#idle-control-traffic-worker-bf-2026-12-19-not-compiled). Misses are counted as before; the loss bound `(3 + 1) × interval` is unchanged.

**Less code.** The per-deadline `.wake(at:)` code is gone from both machines, `retryIfNeeded` became `scheduleDataRetry` with no wake effect, and `DataSetupDeadlines` and `ControlDeadlines` share `Deadline.clamped(_:to:)`. `Deadline` and `WakePlan` live in `Backoff.swift` next to `RetryBackoff`.

Wakeups per minute, computed with default settings; the user's own traffic is not counted:

| Situation | Before | After |
|---|---|---|
| Mac, session up, idle (any mode, no heartbeat) | 60 sampler | 15 (1 s for 3 s, then every 4 s) |
| Mac, idle, 5 s heartbeat | 60 + 12 heartbeat | 15 + 12; 15 + 6 since the idle pass |
| Mac, traffic flowing | 60 | 60 |
| Mac, Auto on BLE, traffic, 5 s heartbeat: BLE pings | 12 probe + 12 heartbeat | 12 probe |
| Mac, Auto on BLE, idle, 5 s heartbeat: BLE pings | 12 heartbeat | 12 heartbeat (no probe without data); 6 since the idle pass |
| iPhone serving, idle | 60 | 15 |
| iPhone running, no client or client without reports | 60 | 15 (2 since P2.5 with no client) |
| iPhone, download running or data queued | 60 | 60 |

Machine wakes per scenario, checked in `PowerTests.swift` with a one-timer scheduler ("before" is what the earlier code emitted, one timer and one wakeup each):

| Scenario | Before | After |
|---|---|---|
| Mac: connect, authenticate, Auto proposal, peer Wi-Fi ready | 3 (all stale) | 1 stale |
| Mac: `RecoverySwitchMachineTests` Auto script (control lost at 10 with live data, back at 12) | 6 | 2 |
| Mac: control lost, three reconnections that never authenticate, grace closes at 40 | 10 | 8, each doing work |
| iPhone: link armed and bound, control lost, two unauthenticated reconnections, grace closes | 7 | 3 |

**Trade-offs.** A burst just after an idle reading is seen at most 4 s later instead of 1 s, then readings are 1 s apart. A sustained-demand promotion (D03: above 30 KB/s for 3 s) comes within 3 s + 4 s of the burst's start (`testABurstAfterIdlePromotesWithinTheD03WindowPlusTheIdleInterval`); a backlog or delay promotion at most 4 s after it builds (`testABacklogAfterIdlePromotesAtTheNextReading`). Demotion is not delayed. On the iPhone the first report of a download started while idle can come up to 4 s later, span intact. A gateway report received more than 3 s before the Mac's next idle reading is ignored as stale (D18), but the Mac's own counters show the traffic and the next reading, 1 s later, takes the next report. Displayed rates refresh every 4 s while idle. Nothing here changes which transport is used, how BLE control is authenticated or any deadline's length.

Tests: wake counts and on-time deadlines under a one-timer scheduler for both machines; `scheduledWake == nextDeadline` after every event; at most one wake per event; idempotent ticks; no wake for a deadline a tick cannot act on; the meter's and gateway's idle rules and bounds; a burst, a backlog and a demotion after idle; no idle interval while a path is negotiated; one ping serving heartbeat and probe. `SoakTests` checks after every step on both ends that the one requested wake equals the earliest deadline and that a tick is scheduled at or before it. Tests whose effect lists changed say why next to the assertion.

### Idle control traffic (worker BF, 2026-12-19, not compiled)

On an idle session BLE control is the one radio that stays on, so every control message costs energy on both devices: the Mac writes, the iPhone wakes to read and, under `.high` connection latency (R6), may not skip the connection events it otherwise could. `IdleTrafficTests` runs both ends in one world (the Mac's `TransportCoordinator`, the iPhone's `GatewayMachine`), connects at 0 with no application traffic, and counts per simulated hour what crosses BLE control each way, machine wakes (one timer per end, as `WakeTimer`), demand readings and BLE credit grants. Messages cross at once; the counts are computed from the logic, not measured.

What an idle hour costs, the second hour of the session (the first adds the setup and the Auto demotion, below):

| Configuration (Auto) | Mac → iPhone | iPhone → Mac | Demand reports | Credit grants | Mac machine wakes | iPhone machine wakes | Demand readings (each end) |
|---|---|---|---|---|---|---|---|
| Default (`control`), before and after | 0 | 0 | 0 | 0 | 0 | 0 | 900 |
| `hb5`, before → after | 720 pings → 360 | 720 pongs → 360 | 0 | 0 | 720 → 360 | 0 | 900 |
| `hb15` | 240 → 120 | 240 → 120 | 0 | 0 | 240 → 120 | 0 | 900 |
| `hb30` | 120 → 60 | 120 → 60 | 0 | 0 | 120 → 60 | 0 | 900 |
| `hb60` | 60 → 30 | 60 → 30 | 0 | 0 | 60 → 30 | 0 | 900 |

BLE-only and peer-Wi-Fi-only sessions match the default row. The first hour of an Auto session adds, in every configuration: capabilities, settings and two proposals from the Mac; capabilities, cellular status, two decisions and one baseline demand report from the iPhone (the peer Wi-Fi path at 0, then the demotion to BLE at 62 s, after 60 s of low demand); two stale machine wakes on each end for setup deadlines met early (20 s and 77 s; none on the Mac with a heartbeat, whose wake is then always the earliest); 903 Mac and 902 iPhone readings. Each BLE link sends its initial credit grant once each way after the adverts.

The one change, in the heartbeat variants only: **a pong covers the next interval and its wake.** A pong is a round trip over BLE control, which proves the link alive in both directions in that interval, so the due time that ends it sends no ping. That already held for the D18 probe's answer; now it holds for the answer to the heartbeat's own ping too, so on an idle link the heartbeat pings every other interval (ping, pong, one quiet interval, ping). Such a due time can neither ping nor declare loss (the pong reset the misses), so `nextDue` names the due time after it and the Mac does not wake for it; `poll` applies the skipped due time first, as it would have run (one miss, reset again by any message after it). Other messages (a demand report, a status) still reset the misses but do not replace the ping, as before: they prove only the iPhone-to-Mac direction.

Why the bounds hold: every due time still counts its miss exactly as a wake at every interval would, and loss is still declared at the first due time with 3 misses, so it comes at most `(3 + 1) × interval` after the last message from the peer (20, 60, 120 or 240 s), never later; the skipped due time is one at which loss was impossible. The heartbeat still cannot extend grace or reset the recovery budget (D19). What changes is the margin a live but slow gateway has: after a pong, the next ping goes out one interval later, so a live link must answer within two intervals (10 s at `hb5`) instead of three, with two pings instead of three. BLE control is reliable at the link layer and a lost sealed message fails the Noise session anyway (R4), so the extra pings only gave a slow gateway more time; RT trials should still watch `heartbeat` losses on links that stay up. `IdleHeartbeatTests` checks the skipped wake, a pong or a message after it, the loss time for miss budgets 1 to 4 against the every-interval schedule, a late wake, and 300 random scripts (a peer that answers within one interval is never declared lost, a silent one always within `lossBound` of its last message, an idle one gets at most one ping every other interval); `SoakTests`' silent-link bound and `RecoveryVariantSoakTests` run unchanged.

Looked at and left alone:

- **Demand reports.** `GatewayDemand` already sends nothing while the gateway is idle: the baseline report when a client authenticates, then only on a change, once when a download stops, or every 5 s while data is queued. No keep-fresh floor is needed: the Mac ignores a report older than 3 s and uses its own counters. Pinned at 0 an hour.
- **BLE credit grants.** Grants follow application reads, so an idle link sends none after the initial grant each way. Holding that initial grant until BLE carries data would save one sealed message per link and delay the first BLE data (a fallback) by a round trip, and it needs the adapters (`ControlCentral`, `ControlPeripheral`) to tell the endpoint when a BLE data path opens. Not worth it.
- **Messages sent in the same event.** Only at authentication (capabilities with settings on the Mac, capabilities with status on the iPhone): once per session, and merging them is a wire change. Not done.
- **Heartbeat pings while other traffic arrives.** Letting any message replace the ping would also silence the heartbeat while demand reports flow, but a report proves only one direction; the heartbeat's purpose (RECOVERY.md) is a two-way check. Kept as a ping per round trip.
- **Demand readings** (900 an hour on each end) are now the largest idle cost in this table, but they are app timer wakeups, not radio. The 4 s idle interval is bounded by the D16 5 s gap so the first report after quiet keeps its span, and by the promotion latency after a burst (3 s + 4 s, D03). A longer idle interval, or readings driven by data-plane activity instead of a timer, is a policy decision for the owner with device measurements (B2.2), not a safe logic change.

## Apps

P2.5, in `Topspot/`. DESIGN D28.

- **Publish only on change.** `assignIfChanged(_:_:)` (SessionSupport.swift) sets a `@Published` property only when the value differs; a setter otherwise announces a change even for the same value, re-evaluating every observing view. Used by the iPhone's `refreshPublished()` (after every effects pass: each control message, demand reading and cellular change; it assigned four properties every time), Bluetooth availability, the Mac's keep-awake and USB notes, and `DeviceConditions.refresh()` (a battery-level notification no longer republishes heat and charging).
- **Traffic observed on its own.** `LiveValue<Value>` holds one value and publishes only when it changes. The Mac's `TrafficSummary` is seen only by `TrafficView` (before, each sample made seven `@Published` writes, each re-evaluating the app body, menu bar label and `MenuView`). The iPhone's `GatewayTraffic` is seen only by `TrafficRows` (before, each sample re-evaluated the whole `GatewayView`, and with Diagnostics open re-encoded the whole trace as JSON for its share item).
- **iPhone sampler with no client.** No byte moves and no report goes out without an authenticated client, so the sampler runs every 30 s (`unattendedSampleInterval`, 3 s tolerance) only to keep the Live Activity's once-a-minute refresh (stale after 120 s; worst gap now 93 s). `followClient()` switches interval as soon as a client authenticates or goes; a new client gets a fresh meter baseline; with no client the rates read 0 at once. With a client, reports, the D16 5 s gap and the 1 s / 4 s rules are untouched.
- **Live Activity.** One `activity.update` per sample instead of two (one direct, one from the effects pass). `GatewayActivity.start()` records the requested content in `ActivityThrottle`, so the pass after Start, and a revoke's restart, no longer resend it. The 30 s throughput limit and the once-a-minute stale refresh (D06) are unchanged.
- **Cellular path updates** that leave cellular as it was return at once (the machine's `cellularChanged` guard and the trace already ignored them).
- **Pairing lockout countdown** shows whole minutes; the 1 s `TimelineView` became an explicit schedule (`GatewayView.lockoutRedraws`): now, 0.5 s after each whole minute left, and 0.5 s after the end, when Pair returns.
- **Battery and heat readings follow the scene.** `GatewayView` stops `DeviceConditions` in the background and restarts it with a fresh reading when active. Pocket Mode is foreground-only, ends on any scene change and enables battery monitoring itself, so its low-battery exit still works.
- **Mac keep-awake follows heat and power.** While the user has opted in and the session has Internet, `KeepAwake` observes `thermalStateDidChangeNotification` and an IOKit power-source run-loop source and re-evaluates `KeepAwakePolicy` on each, releasing the assertion at the safety stop (hot, or battery below 20 %) and retaking it when the Mac cools or is plugged in. Neither polls; both are removed when the policy has nothing to decide and in `deinit`.

| Situation | Before | After |
|---|---|---|
| iPhone running, no client: sampler wakeups | 15/min | 2/min |
| iPhone serving, idle: `GatewayView` evaluations from samples and their passes | ≥ 15/min (5 announcements each) | 0 (`TrafficRows` 0 while totals are steady) |
| iPhone serving, traffic: `GatewayView` evaluations | ≥ 60/min plus one per control message | only on real changes; `TrafficRows` ≤ 60/min |
| iPhone, Diagnostics open while serving: full trace JSON encodes | one per evaluation above | only on real changes |
| iPhone `activity.update` per sample / ActivityKit updates per Start | 2 / request + 1 identical | 1 / request only |
| iPhone pairing lockout on screen: redraws | 60/min (86,400 over 24 h) | 1/min (≤ 1,442) |
| iPhone in background: battery/heat notifications handled, re-evaluations | each notification | none |
| Mac session online, any sample: app body + `MenuView` evaluations | 1 per sample (7 announcements) | 0; `TrafficView` 1 per sample |
| Mac not yet online, idle: traffic announcements | 7 per sample | 0 |
| Mac keep-awake on, hot or battery < 20 % mid-session | held until the next status change | released on the notification |

SwiftUI batches announcements within one run-loop turn, so evaluations count turns, not setter calls.

Considered and left alone: `NWPathMonitor` stays on for the app's life (event-driven; the screen shows cellular while stopped). `WakeTimer` keeps default leeway (deadlines are protocol timeouts). USB's 3 s usbmuxd restart runs only while usbmuxd is unreachable. Gating the Mac's traffic publishing on the menu being open (`MenuBarExtra` `onAppear`/`onDisappear` timing not trusted without a device; a closed menu has at most `TrafficView` observing). A lazily built diagnostics share item (share-sheet threading needs a compiler). Releasing keep-awake while connected but idle (the toggle says "while connected"; a `TopspotCore` policy change needing a decision).

## Radio

P2.4, in `ControlCentral.swift`, `ControlPeripheral.swift` and `GATT.swift` against public CoreBluetooth (iOS 17.5, macOS 14.5). Every power statement is a reasoned expectation from Apple's documented behaviour. DESIGN D27.

| # | Decision | Where | Why | Power trade-off |
|---|---|---|---|---|
| R1 | The Mac scans only for the Topspot service UUID, without `AllowDuplicates`, and only between `startScanning()` and the next `stopScanning()`, `connect(_:)` or `disconnect()`. A scan asked for while Bluetooth is off starts when it comes on. | `ControlCentral` | Apple's guidance: filter by service, no duplicates, stop once a connection is pending. Before, a Disconnect or an ended pairing while the Mac was still looking left the scan running until quit. | Less Mac radio time after a session; a scan requested before power-on is no longer dropped silently. |
| R2 | The iPhone advertises only while the app wants it (Start or an open pairing window) **and** no client holds the link: it stops when one client has subscribed to both characteristics and resumes as soon as that client is dropped. | `ControlPeripheral.publishIfReady`, `dropClient` | One client per gateway in this phase (X1 adds isolated multi-client); a second central is never accepted during a session, so advertising then only costs airtime and draws refused connections. | No advertising airtime for the length of every session; see below. |
| R3 | State restoration restores the published service but never re-arms advertising; a restored advertisement stops once Bluetooth is on. | `ControlPeripheral.peripheralManager(_:willRestoreState:)` | A relaunched process is never serving (`GatewayController` starts stopped), so a restored advertisement drew a Mac that could not get a session, woke the iPhone for each recovery attempt and timed out on the 10 s authentication deadline (D25). | No such wakeups or Mac attempts; the Mac goes offline after its bounded recovery either way. |
| R4 | Both characteristics keep writes without response (Mac to iPhone) and notifications (iPhone to Mac); no acknowledged writes or indications. | `GATT.swift` (comment corrected; properties unchanged) | Each acknowledged write or indication costs an ATT round trip per fragment, at least one connection interval. The link layer acknowledges and retransmits every packet; the Mac writes only while `canSendWriteWithoutResponse` and resumes in `peripheralIsReady`; the iPhone resumes in `peripheralManagerIsReady`, so no fragment is dropped silently. Control's ordering and integrity come from the Noise session (a lost or reordered message fails it: control loss), the handshake is bounded by D25. The old comment ("acknowledged writes" for control) was wrong; the code already used writes without response. | Fewer radio events per message, no extra wait under `.high` latency (R6). |
| R5 | Fragments use the negotiated MTU: the Mac reads `maximumWriteValueLength(for: .withoutResponse)` once both notifications are on (was at characteristic discovery); the iPhone reads `central.maximumUpdateValueLength` at each subscription. | `ControlCentral` (`didUpdateNotificationStateFor`) | The MTU exchange may not be finished at discovery but is by the time both subscriptions are confirmed, and nothing is written before. | A 4096-byte message takes about 230 fragments at the 20-byte minimum and about 23 at a typical 182 (4 header bytes on the first fragment, 2 on each later one). |
| R6 | `ControlPeripheral.prefersLowLatency: Bool?`: true asks iOS for `.low` connection latency, false for `.high`, nil (default) leaves the Mac's choice; applied when the client has subscribed to both characteristics and on change. The iPhone sets it from `refreshPublished()`: `!controlProven \|\| gateway.armed == .bluetooth \|\| gateway.active == .bluetooth` (applied). | `ControlPeripheral` (`setDesiredConnectionLatency(_:for:)`), `GatewayController` | Only the peripheral can ask on Apple platforms. `.low` while the link is set up (handshake, pairing; `controlProven` is false until the Mac's first sealed message) and while BLE is armed or active for data; `.high` once control is proven and data rides peer Wi-Fi, USB or nothing. | `.high` lets both radios skip connection events while only control flows, most of a session; each control round trip (proposal, decision, ping, goodbye) takes longer. Apple documents no intervals, so both effects are measured (RT5). |
| R7 | Stop leaves no BLE radio work: the iPhone never scans; Stop stops advertising and removes the service one turn later (`GatewayMachine` `.stopAdvertising`, unchanged); after Stop a pairing window advertises only while open. Mac Disconnect also stops a scan (R1). | both | Advertising or scanning with nothing to serve is pure cost. | none |

API: `ControlCentral` keeps its signatures (`startScanning()` is remembered until `stopScanning()`, `connect(_:)` or `disconnect()`, and the last two stop a scan). `ControlPeripheral` adds `prefersLowLatency`; `startAdvertising()`, `stopAdvertising()` and `stop()` keep theirs, and advertising pauses by itself while a client holds the link.

**Advertising while connected (R2).** The gateway does not need to advertise during a session as long as it starts again when the client goes:

- Link drops (range, Mac Bluetooth off, Mac quits): iOS ends the subscriptions and calls `didUnsubscribeFrom`, already the gateway's only client-loss signal (`onClientGone`); `dropClient` advertises again in the same step, so the Mac's scan, or in the `rediscovery` variant its direct `connect` to the known identifier (which also needs a connectable advertisement), finds the iPhone as soon as the iPhone knows.
- The gateway drops the client (protocol failure, goodbye, revocation, missed authentication deadline): the app removes and re-adds the service and calls `startAdvertising()` (`resetBluetoothLink`, unchanged).
- The Mac drops the link quietly (`ControlCentral.disconnect()` after a declared loss): its stack disables the notifications, so the iPhone gets `didUnsubscribeFrom` and advertises again.

What stopping gives up, against keeping advertising on: a second Mac cannot see the gateway during a session (it could not use it either: `didSubscribeTo` ignores any central but the current client), so pairing a second Mac now finds no iPhone instead of one that never answers. If the iPhone notices a dropped link later than the Mac (longer supervision timeout), reconnection waits that difference, since the scan is not bounded. The one breaking case is an iPhone that never gets `didUnsubscribeFrom` for a client the Mac gave up, for example if macOS kept the physical link for another reason: the gateway would neither report the loss nor advertise (before P2.4 the stale client also stayed, but the gateway still advertised). RT2 decides it; the remedy is Apple's reconnection order on the Mac, `retrievePeripherals(withIdentifiers:)`, then `retrieveConnectedPeripherals(withServices: [TopspotGATT.service])`, then scanning. X1 must advertise while it has room for another client (`publishIfReady`'s `isLinkOpen` becomes "has room").

**Control airtime while idle.** With the defaults an idle session sends nothing over BLE control after setup, so under `.high` latency (R6) both radios only keep the connection events; the W2.3 heartbeat variants are the only idle senders (counts in [Idle control traffic](#idle-control-traffic-worker-bf-2026-12-19-not-compiled)). Whether they show in energy is for the RT trials.

Not changed, with the reason: advertisement content (the service UUID alone, no local name: smallest packet and nothing that names the device, PRIVACY-TOPSPOT.md; the interval is chosen by iOS, fast in the foreground and slow or in the overflow area in the background, with no public setter); connection options (none of the public ones affects power); background modes (the iPhone keeps exactly `bluetooth-peripheral`, the Mac needs none; `restoreIdentifier` stays so the published service survives a relaunch, APPSTORE.md); L2CAP channels (D04 asks to compare credit-based L2CAP, but it would replace the GATT data path and its tested flow control, so it stays a B2.2 measurement); scan length during recovery (closed in D1: `ControlDeadlines.connect`, 30 s by default, ends a connection attempt that finds no iPhone, stops the scan and spends one recovery attempt, so a Mac whose iPhone is gone goes offline instead of scanning until Disconnect).

Integration state: R6's app line, the privacy policy's advertising sentence and D27 are applied. Kept: `central.stopScanning()` before `central.connect(device)` in `ClientController.connectGateway(_:)`, because `ControlCentral.connect` returns early without stopping the scan when it cannot retrieve the peripheral. Open: a line on the iPhone pairing screen that another Mac can pair after the connected one disconnects (optional).

## Network adapters

Worker BC, 2026-12-19: `SecureConnection` in `PeerWiFiLink.swift` (peer Wi-Fi and USB data links), `Topspot/Shared/RecordByteStream.swift` (link to mux, every data link) and a review of the BLE adapters. In every item the bytes on the wire and their order are unchanged: the session seals and opens exactly the same bytes, and only the number of calls, wakes and copies that carry them changes. TCP segment boundaries may differ; they carry no meaning in the protocol.

| # | Change | Where | Expected effect | How a device check confirms it |
|---|---|---|---|---|
| N1 | Reads are sized to the frame. Every frame on the wire, handshake message or sealed record, is `[length:2][body]`; `receive(minimumIncompleteLength:)` now asks for the rest of the current frame (2 at a frame boundary, 1 after a split length prefix) instead of 1. `maximumLength` stays 64 KiB, so a read still takes several records when they are there. | `SecureConnection.receive`, `track` | One callback per record instead of one per arriving chunk. A 16 KiB mux record over 1,448-byte segments could take up to 12 callbacks, each a main-queue block, a `session.receive` and a reassembly append; now one. Worst case per MB received: about 724 callbacks before, about 64 after (fewer when records arrive together). A read that starts on a record boundary is opened straight from the read, so a record also skips the codec's tail buffer (one copy in and one out). Failure timing is the same: each length prefix reaches the session in the read that completes it, so an oversized handshake frame or a record shorter than 16 bytes fails at once; a ready deadline still fails a link whose handshake frame is incomplete. | Count `receive` callbacks per MB (a signpost or counter in a test build) during a 100 MB peer Wi-Fi download, before and after; Instruments Energy Log and Time Profiler on the Mac app's main thread (fewer wakes, less time in `receive`). Throughput equal or higher. |
| N2 | Writes coalesce while one is with the stack. A record sealed while a `connection.send` has not yet reported `.contentProcessed` waits in the session's output and goes out with any others in one write when that completes; at 64 KiB of held plaintext it goes at once anyway (`batchLimit`), so a bulk transfer keeps the stack fed and a write stays small. With nothing in flight a record goes at once, as before. `close()` hands held records over before the cancel, as each was before; only app sends are ever held, so a rejected path still never gets handshake message 1. | `SecureConnection.send`, `flush`, `close` | Under load, fewer `connection.send` calls and fewer `.contentProcessed` completions (each a main-queue block). Small records (mux window updates and acknowledgements, about 40 to 60 bytes sealed) share a segment instead of each going out alone under `noDelay`, so fewer packets and less airtime on AWDL. Cost: a record held behind a write waits until that write's completion runs on the main queue, normally well under a millisecond; a lone record (a ping, a keystroke) is never held. | Packets per MB on the Mac's `awdl0` (`tcpdump -i awdl0`) and sends per MB during a download with many parallel small streams, before and after; the round trip of a small request through the proxy (p50 and p99) must not grow. |
| N3 | No copies between the link and the mux. A record delivered into an empty buffer is kept as is, and a read that takes everything gets the buffer itself; only a partial read copies. Before, every received byte was copied twice on the main queue (appended to `pending`, then copied out by `prefix`) before the mux copied it into its own buffer. | `RecordByteStream.deliver`, `drainLocked` | Two fewer copies of every byte received over peer Wi-Fi, USB and BLE data, on both ends. | Time Profiler during a sustained download: memmove time under `RecordByteStream` drops to near zero. |

Looked at and left alone:

- **`.contentProcessed` per write.** `.idempotent` would drop the completion block, but a send error would then be seen only if the connection's state also failed. Kept, one per write (fewer writes since N2).
- **Queue hops.** Each link runs on its owner's queue (`.main` in both apps), and `RecordByteStream` moves each mux write to the main queue with its own `DispatchQueue.main.async`. Folding a burst of those into one block saves block allocations but not thread wakes (libdispatch wakes the main thread when its queue goes from empty to non-empty), and it would reorder a mux record against another main-queue sender on the same link (the Mac's resume reply has its own `main.async`). Running a link and its crypto on its own serial queue would take sealing off the main thread, but both controllers touch `dataLinks` and the streams on the main queue; that is an app restructuring to make only if a profile shows the main thread is the limit.
- **Timers that fire after being cancelled.** A `DispatchWorkItem` scheduled with `asyncAfter` still wakes its queue when cancelled: the ready deadline (10 s), a listener attempt's limit (6 s), the non-peer interface read (1 s) and the dialer's re-evaluations. That is three to five main-queue wakes per link set-up, a few an hour even when Auto opens and closes peer Wi-Fi. Not worth new timer code; if traces show frequent link churn, use a `DispatchSourceTimer` and cancel it.
- **BLE adapters.** Per fragment they already do the minimum: one `canSendWriteWithoutResponse` check and one write, at the negotiated MTU (R5), received values passed on without a copy, no timers or retries (readiness callbacks drive the pump). `updateValue(_:for:onSubscribedCentrals: [client])` builds a one-element array per fragment and stays: nil would send to every subscribed central, including refused ones. The adapters were compressed only (docs/SIMPLIFY.md).

## Measurements

### Benchmark

`topspot-bench` (`Packages/TopspotCore`, depends only on `TopspotCore` and `TopspotSecurity`) builds in every `swift test` but never runs there. Run it optimised; debug numbers mean nothing:

```sh
swift run -c release --package-path Packages/TopspotCore topspot-bench          # 0.25 s per case
swift run -c release --package-path Packages/TopspotCore topspot-bench 1         # 1 s per case
```

Payloads are a fixed byte pattern; keys are fresh per run, which does not change the work per record. Each case runs one untimed warm-up round, repeats until its time is spent, checks that every byte arrived (exit 1 if not) and prints `records` counted in the timed rounds, `records/s` and `MB/s` of payload (10^6 bytes per second). About seven seconds at the default.

| Case | Parameter | One round |
|---|---|---|
| `timer overhead` | - | An empty round: the harness cost (one clock read and the loop), to subtract from small-record rows. MB/s is 0. |
| `noise seal`, `noise seal+open` | 64 B, 16384 B, 65519 B | `NoiseTransport.seal`, or `seal` then `open`, without framing. |
| `noise open` | 64 B, 16384 B, 65519 B | `NoiseTransport.open` alone: one message sealed once, opened each round by a fresh copy of the receiving end. |
| `control seal+receive` | 16 B, 1024 B | `SecureControlInitiator.seal` then `SecureControlResponder.receive`: one `[kind][sealed]` message, the path of BLE control messages and credit grants. |
| `codec encode+decode` | 64 B, 1 KiB, 16 KiB, 65519 B; `65519/1448` (#24), `65519/kept` (#27) | `SealedRecordCodec.encode` on one end, `decode` on the other: one record. |
| `codec encode` | 64 B, 65519 B (#29) | One record sealed and framed, nothing decoded. |
| `stream send+receive` | bytes / read size | `SecureStreamSession.send`, `takeOutput`, then `receive` in reads of that size (`all`: one read): 1 KiB and 64 KiB in one read, 64 KiB in 1448-byte reads (a TCP segment), 256 KiB in 16 KiB reads. |
| `ble fragment+reassemble` | write length 20, 185, 512 | One 4 KiB data message through `BLEFragmenter` and `BLEReassembler`; records are fragments. |
| `ble flow send+receive` | write length 20, 185, 512 | Two `BLEFlowEndpoint`s, plaintext credit, default bounds: the sender fills its buffer with 4 KiB messages, the receiver reads at once and grants back; records are data fragments. |
| `data append` | `form/bytes`, 64 and 65519 B (#35) | One `Data` append form ([Data copy forms](#data-copy-forms-2026-12-19-not-compiled)). |

### Comparing two commits (P2.6)

Shared GitHub runners differ by about 30% between runs, so two CI runs cannot be compared. Compare on one machine in one go:

```sh
tools/bench-ab.sh [base-rev]     # base defaults to HEAD^; PAIRS=3 SECONDS_PER_CASE=0.5 THRESHOLD=10
                                 # BENCH_GLIBC_TUNABLES= (empty) runs both sides on glibc's malloc defaults
```

It builds `topspot-bench` in release for HEAD and the base (from `git archive` of `Packages/TopspotCore` into a temporary directory, with HEAD's benchmark source copied in so both sides time the same cases; if that does not compile, each side's own source, and the table says so), runs them interleaved, alternating which side goes first, and prints `tools/bench-compare.py`'s table. A base without `topspot-bench`, or one that does not build, is skipped with a message and HEAD runs alone; only a failing HEAD build or benchmark fails the script. CI runs it on every push to `claude/**` that touches the package, the workflow or these tools, against the push's previous tip (`HEAD^` for a new branch), and adds the table to the job summary; other events run the plain benchmark once as a smoke test.

**Allocator settings (from round 19).** Both sides' benchmark processes (not the builds) run with `GLIBC_TUNABLES=glibc.malloc.trim_threshold=268435456:glibc.malloc.top_pad=1048576:glibc.malloc.mmap_threshold=4194304`, printed in the A/B line and the summary title. With glibc's defaults, freeing a large block can trim the heap top back to the kernel and the next round faults those pages in again as zeroed memory; whether it does depends on what else is live above the block ([fifth pass](#p21-fifth-pass-one-read-2026-12-19-not-compiled)), and glibc's dynamic threshold (after the first free of an mmapped block it raises the mmap threshold to that block's size and the trim threshold to twice that) makes it depend on which cases ran before. Setting any tunable turns the dynamic threshold off; each removes one part:

| Tunable | Value | Effect here |
|---|---|---|
| `trim_threshold` | 256 MiB | `free` never shrinks the heap while the benchmark lives (it peaks at a few MiB): freed pages stay mapped. |
| `top_pad` | 1 MiB | Each heap extension takes 1 MiB more, so the heap grows during setup and warm-up, not in timed rounds. |
| `mmap_threshold` | 4 MiB | Every block the cases allocate (the largest about 260 KiB, in `262144/16384`) comes from the heap, never from an mmap unmapped on free and faulted in again. |

A ctypes probe under glibc 2.39 (the container's) showed it: rounds of two 100 KiB `malloc`, write and `free` faulted 18 pages a round with the defaults, 0 after one 260 KiB block had been freed earlier in the process (the dynamic threshold), and 0 with these settings. Still timed: every `malloc` and `free`, zero fills and copies, so a change that adds or removes allocations or copies still shows (one like #22, partly a gain from faults avoided, would show less). No longer shown: a change whose only effect is which blocks glibc trims, a cost specific to glibc's default policy (the apps run on Apple's libmalloc); to study it, run `BENCH_GLIBC_TUNABLES= tools/bench-ab.sh` or the plain benchmark. Other C libraries ignore the variable. If large-record spreads stay above about 10%, the cause is elsewhere (cache or TLB placement), and since it differs between processes rather than within one, the remedy is more pairs, not more time per case.

Reading the table: one row per case and size. `base MB/s` and `head MB/s` are medians over the runs; `change` is the head median over the base median of records/s, minus one. `spread` is (max - min) / median within one side, that side's noise on that runner. `flag` is `faster` or `slower` when the change is beyond the threshold (±10% by default) and every head run lies beyond every base run; `faster? k/n overlap` or `slower? k/n overlap` when the median moved beyond it but k of n head runs reach into the base's range (rerun or raise `PAIRS`; `1/3` is closer to a real change than `3/3`); blank within the threshold; `new` or `gone` for cases on one side only. `noisy base`, `noisy head` or `noisy both` marks a side whose spread is above 25% (`--noisy`): its median can move that far with no code change. The last line counts confirmed, median-only and noisy rows. `timer overhead` is the control: a large change there means the sides did not run under the same conditions. Compare separate runs only by their `change` column. Saved outputs: `tools/bench-compare.py --base base-*.txt --head head-*.txt [--threshold 10] [--noisy 25] [--markdown FILE]`.

The P2.1 "before" cannot be produced this way: `topspot-bench` came with the P2.1 changes (e66e75d), so its parent has no target. Add the target and `main.swift` to a checkout of that parent by hand and run both on one machine.

### Results (Linux CI)

GitHub-hosted ubuntu-latest, swift:6.2-noble container, release build, 0.5 s per case. dfc89ae is the first run (50454821600, after P2.1; no "before", see [Comparing two commits](#comparing-two-commits-p26)); ceb1bd6 is after the P2.2 crypto pass (run 50457306023). Separate runs, so only differences well beyond the runner's 30% count.

| Case | Parameter | dfc89ae MB/s | ceb1bd6 MB/s | Change |
|---|---|---|---|---|
| codec encode+decode | 64 B | 11.58 | 16.02 | +38% |
| codec encode+decode | 1 KiB | 155.31 | 204.59 | +32% |
| codec encode+decode | 16 KiB | 748.01 | 883.46 | +18% |
| codec encode+decode | 65519 B | 416.89 | 534.09 | +28% |
| stream send+receive | 1024/all | 150.80 | 198.22 | +31% |
| stream send+receive | 65536/all | 388.68 | 513.82 | +32% |
| stream send+receive | 65536/1448 | 242.73 | 365.27 | +50% |
| stream send+receive | 262144/16384 | 279.68 | 436.18 | +56% |
| ble fragment+reassemble | w=20 / 185 / 512 | 25.25 / 244.86 / 596.49 | 32.70 / 315.19 / 774.89 | +29% / +29% / +30% |
| ble flow send+receive | w=20 / 185 / 512 | 18.32 / 171.77 / 403.85 | 24.18 / 224.10 / 539.33 | +32% / +30% / +34% |

New rows at ceb1bd6: noise seal 64 B 36.95 MB/s (577k/s), 65519 B 1332.83; noise seal+open 64 B 18.33, 65519 B 669.61; timer overhead about 36 ns per round. Reading: the BLE rows rose about 30% with no Linux-compiled BLE change, so the second run had a faster runner; only the two multi-read stream rows (+50%, +56%) gained clearly beyond that, which fits #11. At dfc89ae one 65519-byte record (417 MB/s) was slower than one 16 KiB record (748 MB/s), see P2.2 (b). Seal alone is about twice as fast as seal+open at both sizes, so opening costs about as much as sealing, and most of the 64 B cost is inside swift-crypto.

Same-runner A/B rounds ([Comparing two commits](#comparing-two-commits-p26); HEAD's benchmark on both sides). "Confirmed" rows were flagged in every run; changes are in records/s, MB/s base to head.

| Round | Run | Base → head | What changed | Confirmed | Notes |
|---|---|---|---|---|---|
| tool check | 50459617645 | 59ba374 → 24be9b6 | CI workflow only | none | The tool's own noise: every case within ±6.4% (largest `ble fragment+reassemble` w=512 +6.4%, base spread 8%), timer +0.1%. Step about 3 min, job about 5. A flag means a real change above 10%. |
| 12 | 50460842294 | 24be9b6 → 242ac15 | #16, #17 | none | Largest codec 1024 B +7.0%, stream 1024/all +5.8%, codec 64 B +5.3%; stream 65536/all and 65536/1448 −4.6% with base spreads 52% and 35%. #16 kept. Runner about 30% slower (noise seal 64 B 28 against 42 MB/s). New rows (head): noise open 64 B 26.89, 16384 B 1441.77, 65519 B 1060.96; noise seal 16384 B 1330.73; control seal+receive 16 B 3.26, 1024 B 160.16 MB/s. |
| 13 | 50463224044 | 3eec113 → c214ac0 | No data-path code | none | Large stream rows −3.6 to −6.3%, codec 65519 B −3.7%, codec 1024 B +3.1%: noise. Fastest runner yet (noise seal 64 B 48.9 MB/s). |
| 14 | 50466743823 | a85d299 → a527234 | #19–#21, dead code | `stream 262144/16384` +11.1% (639.79 → 710.85; spreads 8%, 1%) | The first confirmed change. `65536/1448` +0.3%, so the forecast small-read gain did not show (fourth pass). Large noise rows +2.9 to +4.6%, the rest ±1.6%. #19, #20 kept. |
| 15 | 50468557536 | a8bd120 → 1ff674a | #22, #23, ledger fixes | `stream 65536/1448` +56.3% (287.67 → 449.74); `codec 65519/1448` +55.7% (302.87 → 471.56, new row); `stream 262144/16384` +23.8% (294.21 → 364.14) | The rest within ±4%. Confirms BN's finding: the freed and reallocated 69,632-byte buffer per split record was most of the small-read gap. Split reads now beat one read (449.74 against 377.79), leading to the fifth pass. Kept. |
| 16 | 50471583115 | df9a254 → 61245dd | #25, #26, driver run-to-completion | `codec 65519 B` +77.6% (333.07 → 591.52); `65519/1448` +140.7% (289.61 → 696.92); `65519/kept` +103.9%; `stream 65536/all` +77.3% (319.73 → 566.99); `65536/1448` +123.8% (281.78 → 630.56); `262144/16384` +16.5%; `codec 1024 B` +20.9%; `codec 64 B` +18.2%; `stream 1024/all` +18.2% | Noise, control and BLE within ±3.5%. Base spreads 53–61% on the 64 KiB rows, head 1–7%, as BQ's heap-layout explanation predicts. Beyond forecast (see #26). Kept. A 64 KiB stream in TCP-sized reads went from about 290 to 630 MB/s since round 14. |
| 17 | 50473573513 | d216bb8 → cb46f1f | #28, #29 | none | Large-record medians −10 to −34%, head-only spreads 47–56%: #28 reverted ([sixth pass](#p21-sixth-pass-sealing-2026-12-19-not-compiled)). |
| 17, revert | 50474287411 | cb46f1f → f016b9f | #28 reverted | none | Base erratic (31–37%), head steady (1–3%), large-record medians within −5%. |
| 18 | 50475238697 | f016b9f → c6c8b07 | #30–#35 | `ble fragment+reassemble` w=20/185/512 +37.2/+43.2/+42.9%; `ble flow send+receive` +26.2/+29.6/+30.9% (#31) | Control +4.7%, +5.5%, not flagged. `data append` settles #28 (#35). Large-record rows swung on one side again with their code unchanged (head spreads 29–50%, medians within −2%; `codec encode 65519 B` −7.4%, spread 32%; `array/65519` −19.2%, spread 43%; `copy/65519` base spread 1264%): allocator noise, hence the round 19 settings. |
| 19 | 50479133536 | 7b608a5 → d4149e7 | Test-only fix; first run with the allocator settings (BZ) | none | Every row within ±3.6%, 40 of 44 within ±1%; largest spreads 9% (base, `copy/65519`) and 7% (head, small noise and control rows); none median-only or noisy. Large-record spreads 0–2% (`stream 65536/all` 781.33 against 782.72). 7b608a5's own changes (copy follow-ups, `BluetoothDataChannel` head index, two driver fixes) never reached the benchmark (a failing test), so they sit uncompared inside this base. The ±10% threshold could now be lowered (owner's choice). |
| 20 | 50480652841 | 13d7ca2 → fc1abc3 | `GatewayMachine` reconnect fix; no data-path code | none | Six `noise` rows (16384 and 65519 B; seal, open, seal+open) +16.4 to +16.6% in the median only, 1 to 3 of 3 head runs overlapping, base spreads 15–17%: the runner's speed varied during the run, and the overlap marks kept it unflagged. |
| 21 | 50482431940 | 726164c → 2e7fc97 | Fast-path review fix, drivers compressed | none | 0 changed, 0 median-only, 0 noisy. |
| 22 | 50483728271 | 921b2e7 → 7fca59c | `ControlPeripheral` flow reset, test helpers | none | 0 changed, 0 median-only, 0 noisy. |
| 23 | 50486495946 | e88df5b → 405a3ff | Decoder fuzzing, RouteJournal fix, coverage step | none | 0 changed, 0 median-only, 0 noisy; coverage 98.2% of lines. |
| 24 | 50487871839 | 405a3ff → 2e4fa6b | BLE path pass #36–#42, TopspotSecurity compression | ble fragment+reassemble w=20 +179.1% (34.80→97.11), w=185 +138.6% (346.13→825.91), w=512 +98.2% (858.14→1700.68); ble flow send+receive w=20 +163.9% (23.41→61.78), w=185 +138.5% (226.01→538.96), w=512 +107.5% (549.43→1140.12); new rows ble fragment +956.8%/+511.8%/+299.5%, ble reassemble +35.1%/+29.8%/+19.2%, ble flow peek+commit w=185 +89.9% | 13 confirmed in every run, all above CK's forecast; `data append array/65519` +12.3% median only, noisy base, unchanged code. #36–#42 stay. |

**Noise lessons.** Runners differ by about 30% between runs (the BLE rows from dfc89ae to ceb1bd6; round 12's runner 30% slower, round 13's the fastest), so only a same-runner `change` counts, never MB/s across runs. Through round 18 the 64 KiB-record rows (`codec 65519 B`, `65519/1448`, `65519/kept`, `codec encode 65519 B`, `stream 65536/all`, `65536/1448`, `data append array/65519` and `copy/65519`) swung 30–60% on one side of a run with their code unchanged, because glibc's trimming and faulting depends on heap layout and case order; round 17's −33% medians could not be told from that. The round 19 [allocator settings](#comparing-two-commits-p26) brought those spreads to 0–2% and most rows to a ±1% floor; absolute MB/s from round 19 on (a heap that is never trimmed) are higher and steadier and not comparable with earlier rounds. A runner can still change speed within a run (round 20); require a flag in every run, not a median move.

To fill from real runs, with commit, machine and toolchain per column ("before" is the P2.1 parent with the same benchmark source, built by hand; Linux CI "after" is dfc89ae). Cases: timer overhead; noise seal and seal+open at 64 B and 65519 B; codec encode+decode at 64 B, 1 KiB, 16 KiB and 65519 B; stream send+receive at 1024/all, 65536/all, 65536/1448 and 262144/16384; ble fragment+reassemble and ble flow send+receive at w=20, 185 and 512. Columns: Mac before, Mac after, Linux CI before (MB/s). CPU time per byte is only an input to energy on device (B1.2, Q1.1).

### Device checks

Energy is recorded with the [trial protocol](../evidence/README.md) as energy per hour, before and after builds, Personal Hotspot off; BLE runs use the [B2.2 procedure](../evidence/B2.2-ble-procedure.md) setup. Nothing below has been run.

Wakeups (B2.2, B1.2, P1, Q1.1):

- Whether fewer timer wakeups lower the Mac's and the iPhone's energy impact measurably: session idle, Live Activity on and off, screen on and locked.
- Promotion latency after idle with a real application burst (B2.2 traffic set): the logic bound is 3 s + 4 s from the burst's start; check it against interactive use.
- Whether the iPhone's timer fires on schedule while backgrounded under `bluetooth-peripheral` (a timer that does not fire is no wakeup, but takes no reading either: D16 gaps).
- BLE control airtime with and without the heartbeat while BLE carries data (D03 asks to measure mandatory control overhead).
- Calibrate the idle thresholds (1,000 B/s, 3 samples, 4 s) in the same trials; like D03's, they are hypotheses.

Apps:

- SwiftUI body counts per minute (Instruments, SwiftUI template, View Body): Mac menu open and closed, iPhone serving idle and busy, before and after builds.
- iPhone timer wakeups running with no client (Time Profiler or a `sysdiagnose` power log); the Live Activity must never show "not current" while waiting for a Mac, screen on and locked.
- First rates and the first demand report after a Mac authenticates match a build without P2.5 within one sample.
- Mac `pmset -g assertions` with keep-awake on: drop below 20 % on battery or raise the thermal state; the Topspot assertion goes and returns.
- Pocket Mode low-battery exit after the app was backgrounded and reopened.
- Pairing lockout over minute boundaries: the text changes within 1 s of each boundary and the button returns within 1 s of the end; again after a manual clock change (a stale schedule is corrected at the next redraw).

Radio (compare a build with R6's app line against the same commit with `prefersLowLatency` left nil):

| ID | Check | Pass |
|---|---|---|
| RT1 | Mac: Connect with the iPhone out of range, then Disconnect; pair and cancel; fail a handshake. Watch scanning in the Bluetooth logging profile or PacketLogger. | No scan after Disconnect, an ended pairing, a refused handshake or a missed connection deadline (30 s), and none once the recovery budget is spent. |
| RT2 | iPhone: during a session, end the link each way (out of range, Mac Bluetooth off, quit the Mac app, gateway protocol reset, Mac Disconnect), Mac and iPhone on the same Apple Account (the system may hold its own BLE link). | The iPhone stops advertising once the client subscribes, advertises again within the supervision timeout of every loss, and the Mac reconnects without user action in each case (also `rediscovery`). Any failure: record it and add the `retrieveConnectedPeripherals` step ([Radio](#radio)). |
| RT3 | iPhone killed by the system while serving (memory pressure, debug build), then the Mac's recovery. | No relaunch loop; the Mac goes offline after its recovery budget. |
| RT4 | Log `maximumWriteValueLength(for: .withoutResponse)` at link ready and `maximumUpdateValueLength` at subscription on each device pair. | Both above 20 on current hardware; record the values. |
| RT5 | Idle session on peer Wi-Fi for 10 minutes with BLE control only, `.high` against nil; then B2.2 workloads 0, 1, 4 and 5 with BLE data, `.low` against nil. | Energy per hour on both devices; control round trip (D18 ping, proposal to decision) median and range; time from link loss to `onLinkLost`/`onClientGone`. Keep `.high` if it saves energy and a proposal round trip stays well inside the 10 s answer deadline and interactive use, else `.medium` with the reason. BLE data under `.low` must still meet H1-H5. |
| RT6 | iPhone serving one Mac for 10 minutes, foreground and locked, this build against the previous commit. | Energy per hour lower or equal; reconnection time as in RT2. |

### Next

- Record each `claude/**` push's A/B round in [Results](#results-linux-ci) (done through round 24); produce the Mac columns and the P2.1 Linux "before".
- Device checks above (B2.2, B1.2); decide `.high` or `.medium` for control-only links from RT5.
- X1: advertise while there is room for another client.
