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

Every data link moves `[len:2][sealed record]` records through `SecureStreamSession` and `SealedRecordCodec` over Noise KK ChaChaPoly (`TopspotSecurity`); BLE data is fragmented by `BLEFraming` and paced by `BLEFlowEndpoint` (`TopspotCore`). The existing Noise vectors, key-confirmation, adversarial, fuzz and BLE flow tests are the regression gate.

Counts are per record or per fragment, from reading the code. "Copy" means the payload bytes are copied once more; "allocation" means a heap allocation. Copies and allocations inside swift-crypto (the `SealedBox` it builds and the plaintext it returns) are not counted as removable.

### P2.1 changes

| # | Where | Before | After | Why it is faster |
|---|---|---|---|---|
| 1 | `BLEReassembler.accept` | The partial message was copied out of its dictionary slot, so appending a fragment found the buffer shared and copied the whole partial message; the fragment was also copied into a `[UInt8]` first. | The partial is taken out of its slot before the append, the buffer is sized to the declared length when the first fragment arrives, and the fragment is read in place. | O(m²/w) to O(m) bytes copied for an m-byte message in w-byte fragment payloads. A 4 KiB message at the 20-byte minimum write (228 fragments) copied about 470 KB, a 64 KiB message about 119 MB; now each byte is copied once, with no allocation per continuation fragment. |
| 2 | `BLEOutbox.next()` | `Array.removeFirst()` on the control and data queues, O(queue length) per fragment. | A moving-head FIFO (`BLEQueue`, shared with `BLEFlowEndpoint`'s pending and inbox queues), O(1) amortised. | Draining q fragments goes from O(q²) element moves to O(q); q is up to about 228 per 4 KiB data message at a 20-byte write, and up to about 800 control fragments. |
| 3 | `SecureStreamSession.receive` | `case .established(var codec)` left a second reference to the receive buffer in `phase`, so every read that extended a partial record copied the whole buffer. | `phase` is `.failed` while the codec decodes, then restored, so the buffer has one owner (a throw fails the session in both versions). | A record split over r reads copied O(r × record) bytes, now O(record): a 64 KiB record in 1448-byte reads (46 reads) copied about 1.5 MB, now about 64 KiB. |
| 4 | `SealedRecordCodec.decode` | Each record was copied out of the buffer, and the rest of the buffer copied again after every record. | Records are opened from views behind a read index; only the unparsed tail (less than one record) is copied, once per read. A read that starts on a record boundary is parsed from the caller's bytes. | k records in one read copied O(k² × record), now O(k × record). 250 records of 1 KiB in one read (260 KB, inside the default 256 KiB + 4 bound) copied about 32 MB; now one tail copy at most. |
| 5 | `CipherState.decrypt` | Ciphertext copied into a `[UInt8]`, then body and tag each copied into new `Data`. | Body and tag passed to `ChaChaPoly.SealedBox` as views of the input. | Three copies (two allocations) fewer per record opened. |
| 6 | `CipherState.nonce` | A 4-byte `[UInt8]` grown to 12 bytes (two allocations), then copied into the nonce. | Twelve bytes in a `Data` small enough for inline storage. | Two allocations fewer per record, sealed or opened. |
| 7 | `SealedRecordCodec.encode`, `NoiseTransport.seal(_:appendingTo:)`, `SecureStreamSession.send` | Each chunk copied before sealing; sealed bytes rebuilt as `ciphertext + tag`, appended to the codec's output, then to the session's. | Chunks sealed from views of the caller's bytes; ciphertext and tag appended straight into the session output, reserved once per send; the length prefix written in front. | Payload copies outside swift-crypto from four to one per record, and three to four allocations fewer. If sealing throws, the output is left exactly as it was, as before. |
| 8 | `BLEFragmenter.fragments` | Each fragment started as `Data([flags, id])` and grew; the result array grew. | Each fragment allocated once at its exact size; the array sized once. | One allocation per fragment instead of up to three, no array regrowth. |
| 9 | `BLEFlowEndpoint` control envelopes | Three copies of `Data([kind]) + message`, each regrowing. | One `applicationEnvelope` helper allocating the final size once. | One allocation fewer per control message, less code. |
| 10 | `BLEOutbox` message IDs, `BLEReassembler` partials | Dictionaries keyed by channel. | Two-slot arrays indexed by channel raw value (`BLEChannel.slotCount`). | No hashing per fragment or message; expiry no longer sorts. |

Memory bounds are unchanged. Change 1 reserves a partial message's declared length when its first fragment arrives instead of growing to it; that length was already bounded by `maximumMessageLength` (4097 bytes by default in `BLEFlowEndpoint`), so the worst case per channel is the same, and `bufferedBytes` still reports bytes received. Unchanged as well: the Noise handshake (once per link) and the copy that gives every returned message or record its own storage starting at index 0.

### P2.2: where a sealed record's time goes (Linux)

Analysis from reading Topspot, swift-crypto 3.15.1 (`Sources/Crypto/AEADs/ChachaPoly/BoringSSL/ChaChaPoly_boring.swift`, `Sources/CryptoBoringWrapper/AEAD/BoringSSLAEAD.swift`) and swift-foundation `release/6.2` (`Data.swift`), checked against the CI numbers in [Measurements](#measurements). On Apple platforms `Crypto` re-exports CryptoKit, so the swift-crypto internals are Linux (and CI) only; the Topspot-side changes apply everywhere.

On Linux, `ChaChaPoly.seal` and `open` are not inlinable, so they run as unspecialised generics, and each call:

- builds a new `AEADContext` (a class instance, `EVP_AEAD_CTX_init`, and `EVP_AEAD_CTX_cleanup` when freed), so the key schedule is redone per message. Topspot keeps one `SymmetricKey` per `CipherState`; the public API cannot keep the context, and `CryptoBoringWrapper` is not a product we can depend on;
- seal: `malloc`s the ciphertext and the 16-byte tag, wraps each in `Data(bytesNoCopy:)` (two more storage objects), then builds `SealedBox.combined` as `Data(nonce) + ciphertext + tag`: a new storage, a `realloc` as it grows, and a second whole copy when the optimiser does not forward the temporary;
- open: `SealedBox(nonce:ciphertext:tag:)` does the same concatenation, then `malloc`s the plaintext;
- goes through roughly ten dynamic `as? ContiguousBytes` casts (`Nonce(data:)`, `Data(nonce)`, each `+`).

**(a) A 64 B record costs about 5.6 µs.** ChaCha20-Poly1305 over 64 bytes (one ChaCha block for the Poly1305 key, one for the data, a 16-byte tag) is well under 0.5 µs. The rest is per-record overhead: about 15 to 20 heap operations in swift-crypto per seal and open pair, the dynamic casts, two context set-ups and tear-downs, Topspot's framing (the codec's output `Data`, the decoder's result array) and the benchmark's clock read per round. Key re-creation is not a cause: the key is built once per direction in `SymmetricState.split()`. The `timer overhead`, `noise seal` and `noise seal+open` rows split this from framing.

**(b) One 65519-byte record is slower per byte than one 16 KiB record.** Less the 5.6 µs fixed cost, the dfc89ae numbers give about 1.0 ns per byte at 16 KiB (21.9 µs a pair) but about 2.3 ns at 65519 B (157 µs a pair). Topspot copies no more at 64 KiB, and `Data`'s growth policy changes at 16 KiB for both sizes alike. Likely cause: allocator page churn. Each 65519 B pair allocates and frees about five 64 to 80 KiB buffers in swift-crypto beside Topspot's 68 KiB output; glibc's `free` of a chunk of 64 KiB or more (`FASTBIN_CONSOLIDATION_THRESHOLD`) consolidates and trims the heap top above `M_TRIM_THRESHOLD` (128 KiB by default), so the next large allocation faults zeroed pages back in; 16 KiB chunks never take that path. Secondary: about 400 to 500 KB touched per pair is a CI core's L2, where the 16 KiB pair (about 110 KB) fits. Test without code changes by keeping the heap top and comparing the 65519 B rows (allocator if they approach the 16 KiB per-byte cost, cache if not; `perf stat -e page-faults` shows it directly):

```sh
GLIBC_TUNABLES=glibc.malloc.trim_threshold=268435456:glibc.malloc.top_pad=1048576 \
  swift run -c release --package-path Packages/TopspotCore topspot-bench 0.5
```

Topspot cannot remove these allocations within swift-crypto's public API. Sealing large sends as 16 KiB records (as TLS does) would avoid them with no wire change, but a record is an application message boundary here (the resume record, D11), so that needs an application-level decision and is not done.

**(c) 64 KiB in 1448-byte reads was about 35% slower than one read.** The codec's partial-record buffer started as a copy of the first 1448 bytes and grew by `Data`'s policy (1.5x below 16 KiB, 1.25x above): nine regrowths for a 64 KiB record (about 4, 8, 15, 19, 26, 34, 42, 55 and 69 KiB), each a `realloc` that may move the bytes held (up to about 207 KB for one 65537-byte record) plus nine large frees as in (b). The 46 calls instead of one cost little beside that.

### P2.2 changes

| # | Where | Before | After | Expected effect |
|---|---|---|---|---|
| 11 | `SealedRecordCodec.decodeRecords` | A kept partial record copied into a buffer of its own size, regrown as reads arrived. | The tail copied into a buffer reserved for the whole record from the declared length already read and checked (at most 65537 bytes, never above `maximumBuffered`). | One allocation and one copy per byte for a record split over reads. Mainly the `65536/1448` and `262144/16384` rows (confirmed: +50% and +56%). Capacity, not data: `bufferedBytes` still counts bytes received. |
| 12 | `CipherState.encrypt` | Ciphertext and tag appended separately through computed slices of `SealedBox.combined`. | The tail of `combined` after the 12-byte nonce (ciphertext then tag, by its documented layout) appended once. | One append, slice, retain and release fewer per seal. Small. |
| 13 | `CipherState.nonce` | 12 zero bytes in `Data`, eight checked subscript writes. | Three `UInt32` words on the stack, copied once. | A few tens of nanoseconds per seal and open. Small. |
| 14 | `SealedRecordCodec.encode` | Two placeholder bytes, length patched after sealing. | Length (chunk plus 16-byte tag, always so for ChaCha20-Poly1305) written before sealing. | Two checked writes fewer per record, less code. |
| 15 | `SecureControlInitiator`/`Responder` | `Data(bytes.dropFirst())` copied every incoming control message; `Data([kind]) + sealed` every outgoing one. | The body is a view; the sealed message is appended after the kind byte (`NoiseTransport.sealedEnvelope`). | One copy and one allocation fewer per control message each way. |

### P2.1 second pass (2026-12-19, not compiled)

A second read of every per-record step in `Noise.swift`, `SecureDataLink.swift`, `SecureStreamSession.swift` and `SecureControl.swift`, against swift-crypto 3.15.1 (`ChaChaPoly.swift`, `ChaChaPoly_boring.swift`, `BoringSSLAEAD.swift`, `Nonces.swift`) and swift-foundation `release/6.2` (`Data.swift`). Most of the usual suspects were already gone after #5 to #15; what was left is small:

| # | Where | Before | After | Expected effect |
|---|---|---|---|---|
| 16 | `SealedRecordCodec.encode` | The length prefix as two single-byte appends; `Data` has no single-byte append of its own, so each went `append` → `insert` → `replaceSubrange` with a `CollectionOfOne`. | The prefix as one `UInt16`, big-endian, appended from its bytes in one call. | One generic replace path fewer per record: tens of nanoseconds against about 5.6 µs for a 64 B record. Within runner noise. |
| 17 | `NoiseTransport.sealedEnvelope` (every control message and BLE credit grant, both apps) | `Data([kind])` (an array literal, then a one-byte inline `Data`), then the sealed bytes appended: the inline value moved to a heap storage sized for one byte, which then grew with headroom (a `malloc` and a `realloc`). | `Data(capacity:)` at the final size (kind, message, tag; capped at 1 + 65535, so an oversized message that `seal` refuses reserves no more than the largest valid one), then the kind byte and the sealed bytes. | One exact allocation instead of the array, a small `malloc` and a `realloc`. A few percent on `control seal+receive 16 B` at most. |
| 18 | `CipherState.init(key:testingNonce:)` | - | An internal initializer that starts the counter elsewhere than zero, used only by `DataPathAllocationTests` to reach the exhaustion bound. Production ciphers still start at zero through `init(key:)`. | None at run time. |

Why the output is identical: #16 writes the same two bytes (high then low of the same value, which is at most 65535: a chunk of at most 65519 bytes plus the 16-byte tag), and `UInt16(_:)` traps on exactly the values on which the old `UInt8(sealed >> 8)` did, which never occur; the prefix is still written before sealing and removed with the rest of the send if sealing throws. #17 produces the same bytes starting at index 0; capacity is not observable. Neither touches a key, nonce, associated data or the order of the checks, and `seal` still refuses an oversized message before anything is sealed or the counter moves. `DataPathAllocationTests` pins the bytes (below).

Looked at and kept, with the reason:

- **Nonce.** Already three `UInt32` words on the stack and one copy (#13). swift-crypto's `ChaChaPoly.Nonce` keeps a private `Data` and has no way to update it in place, so one 12-byte inline nonce per record is the floor.
- **Opening through `SealedBox(combined:)`.** That initializer is `@inlinable` and does `Data(combined)`, which always copies (swift-foundation's `Data.init<S: Sequence>` has no fast path for a `Data` argument): two whole-record copies and two allocations. The current `SealedBox(nonce:ciphertext:tag:)` copies the record once into a buffer that starts as the 12-byte inline nonce and grows once with headroom that also takes the tag. Kept.
- **Sealing.** Ciphertext and tag are already appended in one copy (#12). swift-crypto's own `malloc`s, its `Data(nonce) + ciphertext + tag` and the per-call `AEADContext` (the key schedule) sit behind its public API; `SymmetricKey` is built once per direction.
- **`[UInt8]` and `Data` conversions.** None left per record; the remaining ones (`readFirst`, `readSecond`, `frame`) run once per handshake.
- **Repeated length checks.** The codec's `length >= 16`, `NoiseTransport`'s bound, `CipherState`'s `count >= 16` and the counter guard each guard a separate entry point and cost nanoseconds. Kept.
- **`SecureStreamSession.send` copying the codec out of `phase`.** No buffer is written while both references exist, so nothing is copied, only retained. Writing the codec back only on success is what leaves the send counter unchanged when a multi-record send fails; the `phase = .failed` trick of #3 would lose that. Kept.
- **16 KiB records.** Still the owner's decision ([P2.2 (b)](#p22-where-a-sealed-records-time-goes-linux)); not done.

Tests (`Tests/TopspotSecurityTests/DataPathAllocationTests.swift`, 12 tests, `@testable`): known answers for codec records at counters 0 to 2 and the reverse direction, appending after existing bytes, a two-record send (prefixes `ffff` and `03f8`, SHA-256 of all 66,555 bytes) read back in 1448-byte reads, 512 records of 0 to 96 bytes (SHA-256 of the 32,847-byte stream) read back in 1001-byte reads, a whole `SecureStreamSession` transcript over USB with fixed identities and ephemerals (both handshake messages, the key confirmation, one record each way), the control envelope (handshake bytes, two sealed messages, an oversized one refused without spending a counter, the largest one that fits), the nonce layout at nine counter values up to 2^64 - 1, a fixed-key cipher at counters 0, 1 and 2^64 - 2 with `nonceExhausted` after it on both ends, and the codec at that bound leaving the caller's buffer untouched. Also round trips with tampering and truncation for control and data, and the codec failing closed. Expected values come from an independent Python reference of Noise KK on pyca `cryptography` 50.0.1, which first reproduced all six vectors of `NoiseTests.testMatchesIndependentImplementationVectors`; the `pong` record equals that test's vector, since handshake payloads change the hash but not the transport keys.

New benchmark rows (`topspot-bench`; existing names and columns unchanged): `noise seal` and `noise seal+open` at 16384 B, `noise open` at 64, 16384 and 65519 B, and `control seal+receive` at 16 and 1024 B. `noise open` opens one sealed message per round with a fresh copy of the receiving end (a few reference-count operations), so nothing is ever sealed twice under one nonce.

What A/B runs should show: no `faster` or `slower` flag on the existing rows (#16 is far below the 10% threshold; round 12 agreed, [Measurements](#measurements)); `control seal+receive` new on both sides (bench-ab copies HEAD's benchmark into the base build) and, if anything, a few percent faster at 16 B; `noise open` close to `noise seal+open` minus `noise seal` at each size, and the 16384 B rows placing the per-byte jump of (b) between 16 KiB and 64 KiB without the codec in the way. A codec or stream row flagged slower on a later run would mean #16 cost more than it saved: revert it.

### P2.1 third pass: receive side (2026-12-19, not compiled)

A trace of the receive path for a stream delivered in pieces (`SecureStreamSession.receive` → `SealedRecordCodec.decode`), in TCP-sized reads as the benchmark's `65536/1448` and `262144/16384` rows and in the reads `PeerWiFiLink` makes (at least the rest of the current frame, at most 64 KiB, so a read often ends one record and starts the next). Before this pass, with a record held from earlier reads:

- every byte of each later read was appended to the codec's buffer, including the bytes after the end of the held record, and every record in that read was then opened from the buffer;
- the buffer was reserved for the held record alone (#11), so the read that completed a record and also started the next one overran the reservation: `Data` regrew and moved the whole record (about 64 KiB) to a larger allocation, once per record that ended mid-read (every round of `65536/1448`, every record of `262144/16384`);
- the unparsed tail was then copied into a new buffer, and the buffer was freed whenever a read ended on a record boundary, so the next split record allocated up to 65537 bytes again and freed them later: the large `malloc`/`free` pairs that P2.2 (b) blames for page churn on glibc.

Unchanged and already minimal: a record that starts and ends within one read is opened from a view of the read (#4); the session hands each read straight to the codec with one owner of the buffer (#3); one plaintext `Data` per record comes from swift-crypto, and neither the codec nor the session joins plaintexts (the adapters pass each record on as it is). The handshake reader (`takeFrame`) copies the message and the rest of its read once per link; kept.

| # | Where | Before | After | Expected effect |
|---|---|---|---|---|
| 19 | `SealedRecordCodec.decodeRecords` | With a record held, the whole read was appended to the buffer and every record in it opened from there. | The held record takes from the front of the read only the bytes it still lacks (the two-byte length first, if only one byte was held), is opened from the buffer, and the rest of the read is parsed in place as for a read that starts on a boundary. | No regrowth and no 64 KiB move at the end of a split record; records that follow a split one in the same read are no longer copied. The buffer never holds more than one record (it used to reach held plus one whole read, up to `maximumBuffered`). |
| 20 | Same | The buffer was released whenever a read ended on a record boundary and a new one allocated for the next tail. | Once a held record is opened the buffer is emptied with `removeAll(keepingCapacity: true)` and reused for the next tail; a tail reserves its record's size only if the kept storage is smaller. | No allocation and no free per split record once the link has seen one: removes the large `malloc`/`free` pair per record (P2.2 (b)). |
| 21 | Same | The length read and checked inline. | `recordSize(_:at:)`, used for a held prefix and in the loop. | None; same check, same error. |

Memory: the codec now keeps, for the life of the link, storage of up to about one record (65537 bytes, at most `maximumBuffered`; more only if `Data` rounds a regrowth up when a larger record follows a smaller one) instead of releasing it after each split record. It is dropped when the codec fails and with the session. What it holds (`bufferedBytes`) is unchanged after every read.

Why the output is identical: this pass changes receiving only; no byte is sealed, framed or sent differently, so the bytes `DataPathAllocationTests` pins are untouched. The checks are the same and in the same order: first `buffer.count + bytes.count <= maximumBuffered` on the bytes held before the read plus the whole read (so a read that would complete records but breaks the bound still fails, as before), then each length below 16 as soon as its two bytes are present, then each record's tag through `NoiseTransport.open` in stream order, with the same errors (`messageTooLarge`, `invalidMessage`, `decryptFailed`, then `wrongState` for good). A record is still returned only after its tag verifies, and records from a read that fails are still discarded with it. The bytes held after each read are the same count (the unparsed tail), still copied so the caller's buffer is never retained.

Tests (`Tests/TopspotSecurityTests/StreamReceivePathTests.swift`, 6 tests): a reference reader written for clarity (append every read, parse from the front, the same bound and checks) is fed the same reads as the codec, and after every read both must return the same records or the same error and hold the same number of bytes, with reads passed alternately as copies and as slices of the stream. Over it: read sizes 1, 2, 3, 1447, 1448, 16384, 65537 and 131074 bytes and three seeded random splits across records of 0, 1, 2, 15, 16, 17, 1430, 1431, 4096, 65518 and 65519 bytes; the same through `SecureStreamSession` with sends of 0 to 131039 bytes (one to three records each) and a tampered tag; one flipped bit in each record's length (both bytes, a length below the tag), body (first, middle, last) and tag (first, last) under five or six read schedules; a stream cut after one length byte, after the length, mid-body, at the tag and one byte short, then resumed; a genuine and a forged largest record dribbled after their length (never a whole record held; the forged one refused at its last byte), a small bound refused at the first byte past it, and the bound counting a whole read that would complete records.

What the next A/B run should show: `stream send+receive 65536/1448` and `262144/16384` faster, by an estimated 5 to 20% (the 64 KiB move and the large allocation and free per split record removed; the decrypt and the one copy into the buffer remain), likely flagged `faster` or `faster?`. No change beyond noise on `65536/all`, `1024/all` and the codec rows (a read that starts on a boundary takes the same path, with the length check now in a private helper that the optimiser inlines), nor on the noise, control and BLE rows, which do not use this code. A `slower` flag on either multi-read row means the kept buffer or the partial append cost more than they saved: revert #19 and #20 together.

### P2.1 fourth pass: small reads (2026-12-19, not compiled)

Round 14 confirmed #19 (`262144/16384` +11%) but `65536/1448` moved +0.3% and still runs at about 70% of `65536/all`. A per-call trace of both rows, against swift-foundation `release/6.2` (`Sources/FoundationEssentials/Data/Data.swift`) and the Swift standard library's default `RangeReplaceableCollection.removeAll(keepingCapacity:)`.

What a round does. A 64 KiB send is two records, 65519 and 17 bytes: 65572 bytes on the wire, 46 reads of 1448 bytes. Reads 1 to 45 complete nothing; read 46 completes the large record (its last 377 bytes) and carries the whole small one. Against one read of the same bytes, the round adds 45 calls, one copy of 65537 bytes into the codec's buffer, and whatever the buffer costs to obtain. Sealing, opening (swift-crypto's copy into `SealedBox` and its plaintext allocation) and the copy that gives each record its own storage are the same in both rows. From the ceb1bd6 run (`65536/all` 513.82 MB/s, `65536/1448` 365.27 MB/s) a round is about 128 µs against 179 µs: about 52 µs more, or 1.1 µs per extra read. A 64 KiB `memcpy` is a few microseconds, so most of the gap is per call or per allocation.

Findings:

- **#20 never took effect.** Data has no `removeAll(keepingCapacity:)` of its own, so the standard library's default runs: `replaceSubrange(startIndex..<endIndex, with: EmptyCollection())`, which ends in `_Representation.replaceSubrange`. For a `Data` that starts at index 0 (the codec's buffer always does) and would be empty afterwards, that sets the representation to `.empty` and releases the storage, whatever `keepingCapacity` says; `count = 0` and `removeSubrange` take the same path. So every split record still allocated its buffer on the read that started it (`reserveCapacity` of 65537 bytes on an empty `Data`: `malloc` of 69632 bytes, page-rounded above 16 KiB) and freed it on the read that completed it. That is the large `malloc`/`free` pair of [P2.2 (b)](#p22-where-a-sealed-records-time-goes-linux), plus the 64 KiB copy landing on pages that glibc may have trimmed and must fault back in. #19 alone explains round 14's +11% on `262144/16384`; `65536/1448`, with one split record per round and no regrowth to remove, had nothing else to gain.
- **No array is allocated for a read that completes nothing.** `var records: [Data] = []` is the standard library's shared empty-array storage; returning it costs nothing. Kept.
- **The codec's fixed cost per read** was small: the bound check (two `Data.count` switches), re-parsing the held record's length from the buffer (two checked subscripts), a `Data` slice of the read (a retain and a release), then `Data.append(_:)` (not inlinable) through `withUnsafeBytes`, `_Representation.append`, a uniqueness check and `__DataStorage.replaceBytes` (not inlinable), which also calls `memmove` for zero trailing bytes before the copy. Tens of nanoseconds.
- **The session's fixed cost per read** was larger: `case .established(var codec)` copied the codec out of `Phase` (retaining both cipher keys, the handshake hash and the receive buffer), `phase = .failed` destroyed the payload (releasing them) so the buffer had one owner (#3), and the codec was written back. About 8 to 16 atomic reference-count operations and an outlined enum copy and destroy: an estimated 0.1 to 0.2 µs, 46 times a round.
- **No bridging.** `Data` is native Swift on Linux and on Apple platforms here (the same swift-foundation source builds Foundation's `Data` there, its `FOUNDATION_FRAMEWORK` branches); nothing goes through `NSData`. The benchmark's own slice per read is one retain and release, in both builds.
- **Copies per byte** are already minimal: once into the buffer (needed, so the caller's bytes are never retained), then swift-crypto's copy into `SealedBox` and the decryption, as for a record read whole.

| # | Where | Before | After | Expected effect |
|---|---|---|---|---|
| 22 | `SealedRecordCodec` receive buffer | A `Data` holding exactly the partial record, "emptied but kept" after each record, which in fact freed it (above). | Scratch storage that keeps its size for the codec's life, with `held` (the bytes of the partial record at its front, `bufferedBytes`) and `heldSize` (its checked size once both length bytes are in) beside it. Bytes are copied in with one `copyMemory` through `withUnsafeMutableBytes` and `withUnsafeBytes`, without a `Data` slice or `append`; the record is opened from `buffer[2..<size]`. Grown (never shrunk) only when a record needs more than it has. | No allocation, free or page fault per split record once the link has held one of that size; less work per read. `65536/1448` and `262144/16384`. |
| 23 | `SecureStreamSession` | The codec in `Phase`'s payload, copied out and written back on every read. | `Phase` without payloads for `responderAwaitingConfirmation` and `established`; the codec in its own optional property, set when the handshake ends and dropped on failure; a read decodes in place (`codec!.decode`). `send` still seals into a copy and writes it back only on success. | No reference counting per read: an estimated 5 to 9 µs a round at 1448-byte reads; a few percent on `1024/all`, nothing measurable on one-read 64 KiB rounds. |
| 24 | `topspot-bench` | - | New row `codec encode+decode 65519/1448`: one largest record encoded per round, decoded in 1448-byte reads. Against `codec encode+decode 65519 B` it is the cost of holding a split record; against `stream send+receive 65536/1448` it leaves out the session. Existing names and columns unchanged. | None at run time. |

Memory: the codec now really keeps, for the life of the link, storage of at most `min(65537, maximumBuffered)` bytes (69632 with 4 KiB pages when the first held record is the largest; up to about 25% more when `Data` grows it for a larger record than any before), which is what #20 meant to do. It is dropped when the codec fails and with the session. Past `held` it holds zeros and ciphertext of earlier records, which crossed the wire anyway; never plaintext or keys. `bufferedBytes` is unchanged after every read.

Why the output is identical: sending is untouched (`encode` and the session's write-back on success are as before), so the bytes `DataPathAllocationTests` pins do not change. The receive checks are the same values in the same order: first `held + bytes.count <= maximumBuffered` (`held` is the old `buffer.count`), then each length below 16 as soon as its two bytes are present (with one byte held, from that byte and the first of the read, which is still copied with the rest), then each record's tag through `NoiseTransport.open` in stream order, with the same errors and the same latch. A record is opened from exactly its own bytes, so plaintext is returned only after its tag verifies, and bytes left in the scratch from a longer record are never read. A copy of a codec or session shares the scratch until one writes, and the write goes through `withUnsafeMutableBytes`, which copies shared storage first, so copies stay independent as before. The session's states and errors are unchanged: `notBound` exactly when not established, `wrongState` after failure, the confirmation rule, records arriving with the handshake.

Tests (`Tests/TopspotSecurityTests/SmallReadTests.swift`, 5 tests, its own reference reader and helpers): per-read agreement with the reference (records, error and read, bytes held) for records of 0 to 65519 bytes in 1447-, 1448- and 1449-byte reads, schedules with empty reads, and four seeded random splits; every record split (1-, 7- and 1448-byte reads) with records shorter and longer than the one before, then each record cut one byte short after the scratch has held a largest record, so each opens from storage last filled by a longer one; the benchmark's shapes through `SecureStreamSession` (64 KiB in 1448- and 1447-byte reads, 256 KiB in 16384-byte reads, several rounds), where each read returns exactly the records whose last byte it carries and `65536/1448` gives 45 empty results and then both records; copies of a codec and of a session holding a partial record, one finishing it and starting the next, one fed a forged ending, the other still delivering; and with a bound of 300 after reuse, a declared length above the bound, a length below the tag split at either byte, and a read that would complete a record but breaks the bound, each failing at the same read as the reference. `DataPathAllocationTests` and `StreamReceivePathTests` are unchanged.

What the next A/B run should show: `stream send+receive 65536/1448` faster, an estimated +15 to +35% if the freed buffer and its page faults are most of the gap (it would then approach 85 to 95% of `65536/all`), or +3 to +6% (not flagged) from #23 and the leaner copy alone if they are not; `262144/16384` faster by an estimated 5 to 15% (four split records a round, each without an allocation and free); the new `codec encode+decode 65519/1448` row is new on both sides and should move like `65536/1448` against the base's codec code. `1024/all` within noise or a few percent faster (#23); `65536/all`, the one-read codec rows and the noise, control and BLE rows unchanged. If `65536/1448` is still flat, the allocator is not the cause: check page faults and cache misses directly (`perf stat -e page-faults,cache-misses` on both rows) before changing more. A `slower` flag on a multi-read row: revert #22; on `1024/all` or `65536/all`: revert #23. They are independent.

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

Payloads are a fixed byte pattern; keys are fresh per run, which does not change the work per record. Each case runs one untimed warm-up round, repeats until its time is spent, checks that every byte arrived (exit 1 if not) and prints one row: `records` counted in the timed rounds, `records/s`, and `MB/s` of payload (10^6 bytes per second). About seven seconds at the default.

| Case | Parameter | One round |
|---|---|---|
| `timer overhead` | - | An empty round: the harness cost (one clock read and the loop), to subtract from small-record rows. MB/s is 0. |
| `noise seal`, `noise seal+open` | 64 B, 16384 B, 65519 B | `NoiseTransport.seal`, or `seal` then `open`, without framing. |
| `noise open` | 64 B, 16384 B, 65519 B | `NoiseTransport.open` alone: one message sealed once, opened each round by a fresh copy of the receiving end (same counter, nothing sealed twice). |
| `control seal+receive` | 16 B, 1024 B | `SecureControlInitiator.seal` then `SecureControlResponder.receive`: one `[kind][sealed]` control message, the path of BLE control messages and credit grants. |
| `codec encode+decode` | 64 B, 1 KiB, 16 KiB, 65519 B (largest record) | `SealedRecordCodec.encode` on one link end, `decode` on the other: one record. |
| `stream send+receive` | bytes / read size | `SecureStreamSession.send`, `takeOutput`, then `receive` in reads of that size (`all`: one read): 1 KiB and 64 KiB in one read, 64 KiB in 1448-byte reads (a TCP segment), 256 KiB in 16 KiB reads. |
| `ble fragment+reassemble` | write length 20, 185, 512 | One 4 KiB data message through `BLEFragmenter` and `BLEReassembler`; records are fragments. |
| `ble flow send+receive` | write length 20, 185, 512 | Two `BLEFlowEndpoint`s, plaintext credit, default bounds: the sender fills its buffer with 4 KiB messages, the receiver reads at once and grants flow back; records are data fragments. |

### Comparing two commits (P2.6)

Shared GitHub runners differ by about 30% between runs (below: unchanged BLE code rose 30% from one run to the next), so two CI runs cannot be compared. Compare on one machine in one go instead:

```sh
tools/bench-ab.sh [base-rev]     # base defaults to HEAD^; PAIRS=3 SECONDS_PER_CASE=0.5 THRESHOLD=10
```

It builds `topspot-bench` in release for HEAD and for the base (from `git archive` of `Packages/TopspotCore` into a temporary directory, with HEAD's benchmark source copied in so both sides time the same cases; if that does not compile, each side's own source, and the table says so), then runs them interleaved, alternating which side goes first (head, base; base, head; ...), and prints `tools/bench-compare.py`'s table. A base without `topspot-bench`, or one that does not build, is skipped with a message and HEAD runs alone. Only a failing HEAD build or benchmark fails the script. CI runs it on every push to `claude/**` that touches the package, the workflow or these tools, against the push's previous tip (`HEAD^` for a new branch), and adds the table to the job summary; other events run the plain benchmark once as a smoke test.

Reading the table: one row per case and size. `base MB/s` and `head MB/s` are medians over the runs; `change` is the head median over the base median of records/s, minus one. `spread` is (max - min) / median within one side: the noise of that side on that runner. `flag` is `faster` or `slower` when the change is beyond the threshold (±10% by default) and every head run lies beyond every base run, `faster?` or `slower?` when beyond the threshold but the runs overlap (rerun, or raise `PAIRS`), blank within the threshold, and `new` or `gone` for cases on one side only. The `timer overhead` row is the control: its change should be near zero, and a large one means the two sides did not run under the same conditions. Compare separate runs only by their `change` column, never by their MB/s. To compare saved outputs: `tools/bench-compare.py --base base-*.txt --head head-*.txt [--threshold 10] [--markdown FILE]`.

The P2.1 "before" cannot be produced this way: `topspot-bench` was added with the P2.1 changes (e66e75d), so its parent has no target. Add the target and `main.swift` to a checkout of that parent by hand and run both on one machine.

### Results (Linux CI)

GitHub-hosted ubuntu-latest, swift:6.2-noble container, release build, 0.5 s per case. dfc89ae is the first run (50454821600, after P2.1; for the missing before run see [Comparing two commits](#comparing-two-commits-p26)); ceb1bd6 is after the P2.2 crypto pass (run 50457306023).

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

New rows at ceb1bd6: noise seal 64 B 36.95 MB/s (577k/s), 65519 B 1332.83 MB/s; noise seal+open 64 B 18.33 MB/s, 65519 B 669.61 MB/s; timer overhead about 36 ns per round.

Reading: the BLE rows rose about 30% with no Linux-compiled BLE change between these commits, so the second run landed on a faster runner. Only the two multi-read stream rows (+50%, +56%) gained clearly beyond that, which fits the partial-record reservation (#11); the codec and single-read stream rows show no clear gain beyond runner variance. At dfc89ae one 65519-byte record (417 MB/s) was slower than one 16 KiB record (748 MB/s), see (b). Seal alone is about twice as fast as seal+open at both sizes, so opening costs about as much as sealing, and most of the 64 B cost is inside swift-crypto.

First same-runner comparison (P2.6), run 50459617645: base 59ba374 against HEAD 24be9b6, a commit that changed only the CI workflow, so it measures the tool's own noise. Every case stayed within ±6.4% (largest: ble fragment+reassemble w=512 +6.4%, spread 8% on the base side), the timer-overhead control moved +0.1%, and no case was flagged. The step took about 3 minutes (two release builds of about 60 s each plus the runs), and the whole job about 5 minutes. A flag on a later commit therefore means a real change of more than 10% on that runner.

Round 12, run 50460842294: base 24be9b6 against HEAD 242ac15 (core pass four, data-path pass two with #16 and #17). No case changed beyond ±10%; the largest moves were codec 1024 B +7.0%, codec 64 B +5.3% and stream 1024/all +5.8%, with stream 65536/all and 65536/1448 at −4.6% where the base side's spread was 52% and 35%. #16 stays: no codec or stream row was flagged slower. This runner was about 30% slower in absolute MB/s than the previous one (noise seal 64 B 28 against 42 MB/s), which the same-runner comparison cancels. New rows (HEAD): noise open 64 B 26.89, 16384 B 1441.77, 65519 B 1060.96 MB/s; noise seal 16384 B 1330.73; control seal+receive 16 B 3.26, 1024 B 160.16 MB/s.

Round 13, run 50463224044: base 3eec113 against HEAD c214ac0 (trace third pass and heartbeat change; no data-path code changed). No case beyond ±10%; the large stream rows read −3.6% to −6.3% and codec 65519 B −3.7% while codec 1024 B was +3.1%, which is within the noise seen on the no-change run above. This runner was the fastest so far (noise seal 64 B 48.9 MB/s).

Round 14, run 50466743823: base a85d299 against HEAD a527234 (receive path third pass #19–#21, dead-code sweep). `stream send+receive 262144/16384` +11.1%, flagged faster in every run (639.79 to 710.85 MB/s, spreads 8% and 1%): the first change the tool confirms. `65536/1448` moved +0.3%, so the forecast gain for small reads did not show; per-read overhead there is dominated by other work. Large noise rows +2.9% to +4.6%, everything else within ±1.6%. #19 and #20 stay.

Round 15, run 50468557536: base a8bd120 against HEAD 1ff674a (#22 receive storage kept for the link, #23 codec outside `Phase`, ledger fixes). Flagged faster in every run: `stream send+receive 65536/1448` +56.3% (287.67 to 449.74 MB/s), `codec encode+decode 65519/1448` +55.7% (302.87 to 471.56; new row, HEAD's source on both sides), `stream send+receive 262144/16384` +23.8% (294.21 to 364.14). Every other row within ±4%. This confirms BN's finding that the freed and reallocated 69,632-byte buffer per split record was most of the small-read gap; reads in TCP-sized pieces are now faster than one 64 KiB read (449.74 against 377.79 MB/s), so the one-read path is the next one to examine. #22 and #23 stay.

To fill from real runs, with commit, machine and toolchain per column. "Before" is the P2.1 parent with the same benchmark source (built by hand, above); Linux CI "after" is the dfc89ae column.

| Case | Parameter | Mac before MB/s | Mac after MB/s | Linux CI before MB/s |
|---|---|---|---|---|
| timer overhead | - | | | |
| noise seal, seal+open | 64 B, 65519 B | | | |
| codec encode+decode | 64 B, 1 KiB, 16 KiB, 65519 B | | | |
| stream send+receive | 1024/all, 65536/all, 65536/1448, 262144/16384 | | | |
| ble fragment+reassemble | w=20, 185, 512 | | | |
| ble flow send+receive | w=20, 185, 512 | | | |

CPU time per byte is only an input to energy on device (B1.2, Q1.1).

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

- Record each `claude/**` push's A/B table here (done through round 13); produce the Mac columns and the P2.1 Linux "before".
- Device checks above (B2.2, B1.2); decide `.high` or `.medium` for control-only links from RT5.
- X1: advertise while there is room for another client.
