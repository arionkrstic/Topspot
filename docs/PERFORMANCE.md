# Topspot · data-path performance (P2.1)

Every data link moves `[len:2][sealed record]` records through `SecureStreamSession` and `SealedRecordCodec` over Noise KK ChaChaPoly (`TopspotSecurity`), and BLE data is fragmented by `BLEFraming` and paced by `BLEFlowEndpoint` (`TopspotCore`). This page lists the speed and energy changes made to that path, why each one is faster, and how to measure them.

Status 2026-12-19: the changes below were made by reading the code. Nothing has been compiled, run or measured yet, so the result table is empty. Wire formats, bounds, nonce checks and failure paths are unchanged; the existing Noise vectors, key-confirmation, adversarial, fuzz and BLE flow tests are the regression gate.

## Changes

Counts are per record or per fragment, from reading the code. "Copy" means the payload bytes are copied once more; "allocation" means a heap allocation. Copies and allocations that swift-crypto makes internally (the `SealedBox` it builds and the plaintext it returns) remain and are not counted as removable.

| # | Where | Before | After | Why it is faster |
|---|---|---|---|---|
| 1 | `BLEReassembler.accept` | The partial message was copied out of its dictionary slot, so appending a fragment found the buffer shared and copied the whole partial message. The fragment was also copied into a `[UInt8]` first. | The partial is taken out of its slot before the append, the buffer is sized to the declared length when the first fragment arrives, and the fragment is read in place. | Reassembly drops from O(m²/w) to O(m) bytes copied for an m-byte message in w-byte fragment payloads. A 4 KiB message at the 20-byte minimum write (228 fragments) copied about 470 KB; a 64 KiB message about 119 MB. Now each payload byte is copied once, with no allocation per continuation fragment. |
| 2 | `BLEOutbox.next()` | `Array.removeFirst()` on the control and data fragment queues, O(queue length) per fragment. | A moving-head FIFO (`BLEQueue`, shared with `BLEFlowEndpoint`'s pending and inbox queues), O(1) amortised. | Draining q queued fragments goes from O(q²) element moves to O(q). q is up to about 228 fragments per 4 KiB data message at a 20-byte write, and up to about 800 control fragments. |
| 3 | `SecureStreamSession.receive` | `case .established(var codec)` left a second reference to the codec's receive buffer in `phase`, so every read that appended to a partly received record copied the whole buffer. | `phase` is set to `.failed` while the codec decodes, then restored, so the buffer has one owner (a throw fails the session in both versions). | A record split over r reads copied O(r × record) bytes; now O(record). A 64 KiB record in 1448-byte reads (46 reads) copied about 1.5 MB; now about 64 KiB. |
| 4 | `SealedRecordCodec.decode` | Each record was copied out of the buffer, and the rest of the buffer was copied again after every record. | Records are opened from views of the input behind a read index; only the unparsed tail (less than one record) is copied, once per read. A read that starts on a record boundary is parsed straight from the caller's bytes. | k records in one read copied O(k² × record); now O(k × record) with no per-record buffer copy. 250 records of 1 KiB in one read (260 KB, inside the default 256 KiB + 4 bound) copied about 32 MB; now one tail copy at most. |
| 5 | `CipherState.decrypt` | Ciphertext copied into a `[UInt8]`, then body and tag each copied into new `Data`. | Body and tag are passed to `ChaChaPoly.SealedBox` as views of the input. | Three copies (two allocations) fewer per record opened. |
| 6 | `CipherState.nonce` | A 4-byte `[UInt8]` grown to 12 bytes (two allocations), then copied into the nonce. | Twelve bytes built in a `Data` small enough for its inline storage. | Two heap allocations fewer per record, sealed or opened. |
| 7 | `SealedRecordCodec.encode`, `NoiseTransport.seal(_:appendingTo:)`, `SecureStreamSession.send` | Each chunk was copied into new `Data` before sealing; the sealed bytes were rebuilt as `ciphertext + tag`, appended to the codec's output, which was then appended to the session's output. | Chunks are sealed from views of the caller's bytes, and ciphertext and tag are appended straight into the session's output buffer, which is reserved once per send. The length prefix is written in front of the sealed bytes. | Payload copies outside swift-crypto drop from four to one per record (the append of ciphertext and tag), and three to four allocations go (chunk copy, concatenation, codec buffer, and regrowth of the session buffer). If sealing throws, the output is left exactly as it was, as before. |
| 8 | `BLEFragmenter.fragments` | Each fragment started as `Data([flags, id])` and grew as the header and payload were appended; the result array grew as fragments were added. | Each fragment is allocated once at its exact size; the result array is sized once from the fragment count. | One allocation per fragment instead of up to three, and no array regrowth. |
| 9 | `BLEFlowEndpoint` control envelopes | Three copies of `Data([kind]) + message` code, each regrowing the buffer. | One `applicationEnvelope` helper that allocates the final size once. | One allocation fewer per control message, and less code. |
| 10 | `BLEOutbox` message IDs, `BLEReassembler` partials | Dictionaries keyed by channel. | Two-slot arrays indexed by channel raw value (`BLEChannel.slotCount`). | No hashing per fragment or message; expiry no longer sorts. |

Memory bounds are unchanged. One note on change 1: a partial message now reserves its declared length when its first fragment arrives rather than growing to it. The declared length was already bounded by `maximumMessageLength` (4097 bytes by default in `BLEFlowEndpoint`), so the worst case per channel is the same as before; `bufferedBytes` still reports bytes received.

What did not change: the Noise handshake (run once per link), the wire layout of fragments and records, every bound, length, nonce and age check, the failure latching in `SealedRecordCodec`, `SecureStreamSession` and `BLEFlowEndpoint`, and the copy that gives every returned message or record its own storage starting at index 0.

## P2.2: where a sealed record's time goes (Linux CI)

Status 2026-12-19: analysis from reading Topspot, swift-crypto 3.15.1 (`Sources/Crypto/AEADs/ChachaPoly/BoringSSL/ChaChaPoly_boring.swift`, `Sources/CryptoBoringWrapper/AEAD/BoringSSLAEAD.swift`) and swift-foundation `release/6.2` (`Data.swift`), plus the CI numbers above. Nothing here has been compiled or measured yet; the effects are expectations, and the new benchmark rows exist to confirm or refute them. On Apple platforms `Crypto` re-exports CryptoKit, so the swift-crypto internals below are Linux (and CI) only; the Topspot-side changes apply everywhere.

### What one seal and one open cost

On Linux, `ChaChaPoly.seal` and `ChaChaPoly.open` are not inlinable, so they run as unspecialised generics, and each call:

- builds a new `AEADContext` (a class instance, `EVP_AEAD_CTX_init`, and `EVP_AEAD_CTX_cleanup` when it is freed). The key schedule is redone per message inside swift-crypto. Topspot already keeps one `SymmetricKey` per `CipherState`; the public API offers no way to keep the context, and the wrapper module (`CryptoBoringWrapper`) is not a product we can depend on.
- seal: `malloc`s the ciphertext and the 16-byte tag, wraps each in `Data(bytesNoCopy:)` (two more storage objects), then builds `SealedBox.combined` as `Data(nonce) + ciphertext + tag`: a new storage, a `realloc` as it grows, and a second whole copy whenever the optimiser does not forward the temporary.
- open: `SealedBox(nonce:ciphertext:tag:)` does the same concatenation, then `malloc`s the plaintext.
- goes through roughly ten dynamic `as? ContiguousBytes` casts (`Nonce(data:)`, `Data(nonce)`, each `+`), because the generic `Data` initialisers and appends are called from unspecialised code.

### (a) Why a 64 B record costs about 5.6 µs (seal, open, framing)

The bytes are negligible: ChaCha20-Poly1305 over 64 bytes is one ChaCha block for the Poly1305 key, one for the data and a 16-byte tag, well under 0.5 µs together. The rest is per-record overhead: about 15 to 20 heap operations inside swift-crypto per seal and open pair (above), the dynamic casts, two context set-ups and tear-downs, plus Topspot's own framing (the codec's output `Data`, the decoder's result array) and the benchmark's clock read per round (`ProcessInfo.systemUptime`). SymmetricKey re-creation is not one of the causes: the key is built once per direction in `SymmetricState.split()`. The new rows split this: `timer overhead` is the harness alone, `noise seal` and `noise seal+open` are swift-crypto plus `NoiseTransport` with no framing, and the codec rows add framing.

### (b) Why one 65519-byte record is slower per byte than one 16 KiB record

Subtracting the 5.6 µs fixed cost, the CI numbers give about 1.0 ns per byte at 16 KiB (21.9 µs a pair) but about 2.3 ns per byte at 65519 B (157 µs a pair). Topspot copies the record no more at 64 KiB than at 16 KiB (the codec output is reserved once and opened from a view), and swift-foundation's `Data` growth policy changes at 16 KiB (page rounding, 1.25x growth) so it applies to both sizes alike. The likely cause is allocator page churn: each 65519 B pair allocates and frees about five 64 to 80 KiB buffers in swift-crypto (ciphertext, `combined` on both sides, maybe a second `combined`, the plaintext) beside Topspot's 68 KiB output. glibc's `free` of a chunk of 64 KiB or more (`FASTBIN_CONSOLIDATION_THRESHOLD`) consolidates and trims the heap top above `M_TRIM_THRESHOLD` (128 KiB by default) back to the kernel, so the next large allocation faults zeroed pages back in; 16 KiB chunks never take that path. A secondary cause is cache: about 400 to 500 KB touched per pair is the size of a CI core's L2, where the 16 KiB pair (about 110 KB) fits.

To test this without code changes, run the benchmark a second time with the heap top kept, and compare the 65519 B rows:

```sh
GLIBC_TUNABLES=glibc.malloc.trim_threshold=268435456:glibc.malloc.top_pad=1048576 \
  swift run -c release --package-path Packages/TopspotCore topspot-bench 0.5
```

If the 65519 B rows approach the 16 KiB per-byte cost, the cause is the allocator; if not, it is cache. `perf stat -e page-faults` on both runs would show the same thing directly. Topspot cannot remove these allocations without leaving swift-crypto's public API. Sealing large sends as 16 KiB records (as TLS does) would avoid them with no wire change, but a record is an application message boundary here (the resume record, D11), so that needs an application-level decision and is not done.

### (c) Why 64 KiB in 1448-byte reads was about 35% slower than one read

A record split over reads is kept in the codec's buffer. That buffer started as an exact copy of the first 1448 bytes and grew by `Data`'s policy (1.5x below 16 KiB, 1.25x above), so a 64 KiB record regrew it nine times (to capacities of about 4, 8, 15, 19, 26, 34, 42, 55 and 69 KiB), each a `realloc` that may move up to the bytes held: up to about 207 KB moved for one 65537-byte record, plus nine more large frees on the path described in (b). The other cost is 46 calls instead of one (session dispatch, the codec copy into and out of the phase enum, the bound check), which is small beside the copies.

### Changes (P2.2)

| # | Where | Before | After | Expected effect |
|---|---|---|---|---|
| 11 | `SealedRecordCodec.decodeRecords` | A kept partial record was copied into a buffer of its own size, which then regrew as reads arrived. | The tail is copied into a buffer reserved for the whole record, using the declared length already read and checked (at most 65537 bytes, never more than `maximumBuffered`). | A record split over r reads costs one allocation and one copy of each byte, not about log(record/read) regrowths. Mainly the `65536/1448` and `262144/16384` stream rows; nothing changes for a record that arrives whole. |
| 12 | `CipherState.encrypt` | Ciphertext and tag appended separately, each through a computed slice of `SealedBox.combined`. | The tail of `combined` after the 12-byte nonce (ciphertext then tag, by its documented layout) appended in one call. | One append, one slice and its retain and release fewer per sealed record. Small. |
| 13 | `CipherState.nonce` | A `Data` of 12 zero bytes written one byte at a time (eight checked subscript writes). | Three `UInt32` words on the stack, copied once into the nonce. | A few tens of nanoseconds per seal and per open. Small. |
| 14 | `SealedRecordCodec.encode` | Two placeholder bytes, then the length patched in after sealing. | The length (chunk plus tag) written before sealing; the sealed size of ChaCha20-Poly1305 is always plaintext plus 16. | Two checked subscript writes fewer per record, and less code. |
| 15 | `SecureControlInitiator`/`Responder` | `Data(bytes.dropFirst())` copied every control message before opening, and `Data([kind]) + sealed` copied every outgoing one. | The body is a view of the received message; the sealed message is appended straight after the kind byte (`NoiseTransport.sealedEnvelope`). | One copy and one allocation fewer per control message each way; one shared helper instead of two concatenations. |

Bounds, nonce checks, failure latching and wire bytes are unchanged: the reservation in change 11 is capacity, not data, and is capped by `maximumBuffered`; `bufferedBytes` still counts bytes received.

## Benchmark

`topspot-bench` is an executable target in `Packages/TopspotCore` that depends only on `TopspotCore` and `TopspotSecurity`. It builds with `swift test` (CI builds every target) but never runs there. Run it optimised; debug numbers mean nothing:

```sh
swift run -c release --package-path Packages/TopspotCore topspot-bench          # 0.25 s per case
swift run -c release --package-path Packages/TopspotCore topspot-bench 1         # 1 s per case
```

Payloads are a fixed byte pattern, so every run moves the same bytes; keys are fresh per run, which does not change the work per record. Each case runs one untimed warm-up round, then repeats until its time is spent, checks that every byte arrived (exit status 1 if not) and prints one row. The whole run takes about five seconds at the default.

| Case | Parameter | What one round does |
|---|---|---|
| `timer overhead` | - | An empty round: the cost of `run` itself (one clock read and the loop), to subtract from small-record rows. MB/s is 0. |
| `noise seal`, `noise seal+open` | 64 B, 65519 B | `NoiseTransport.seal` alone, or `seal` then `open`, with no record framing. Against the codec rows these split a record into sealing, opening and framing (P2.2). |
| `codec encode+decode` | 64 B, 1 KiB, 16 KiB, 65519 B (largest record) | `SealedRecordCodec.encode` on one link end, `decode` on the other: one record. |
| `stream send+receive` | bytes / read size | `SecureStreamSession.send`, `takeOutput`, then `receive` in reads of the given size (`all`: one read). 1 KiB and 64 KiB in one read, 64 KiB in 1448-byte reads (a TCP segment), 256 KiB in 16 KiB reads. |
| `ble fragment+reassemble` | write length 20, 185, 512 | One 4 KiB data message through `BLEFragmenter` and `BLEReassembler`. Records are fragments. |
| `ble flow send+receive` | write length 20, 185, 512 | Two `BLEFlowEndpoint`s with plaintext credit and default bounds: the sender fills its send buffer with 4 KiB messages, fragments go across, the receiver reads at once and grants flow back. Records are data fragments. |

Columns: `records` counted in the timed rounds, `records/s`, and `MB/s` of payload (10^6 bytes per second). The CI workflow only runs `swift test`; to record Linux numbers, run the command above in the `swift:6.2-noble` container on the same runner class, and note the CPU.

## Results

Linux CI "after" figures: run 50454821600 on dfc89ae (GitHub-hosted ubuntu-latest, swift:6.2-noble container, release build, 0.5 s per case). There is no "before" run, because the benchmark was added with the P2.1 changes. Shared runners vary, so compare only runs of the same runner type. Mac columns are for the owner to fill.

Observation from these numbers: one 65519-byte record (417 MB/s) is slower than one 16 KiB record (748 MB/s), so the largest-record path is a candidate for the next pass.

### Linux CI after the P2.2 crypto pass (ceb1bd6, run 50457306023)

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

Read with care: the BLE rows rose about 30% although no Linux-compiled BLE code changed between these commits, so this run landed on a faster runner. Only gains well beyond that drift count: the two multi-read stream rows (+50% and +56%) fit the partial-record reservation (#11). The codec and single-read stream rows rose about as much as the unchanged BLE rows, so they show no clear gain beyond runner variance. Seal alone is about twice as fast as seal+open at both sizes, so opening costs about as much as sealing; most of the 64 B cost is inside swift-crypto, as the analysis above says.

To be filled from real runs. Record the commit, the machine and the toolchain with every column. Before means the parent commit of the P2.1 change, run with the same benchmark source.

| Case | Parameter | Mac before MB/s | Mac after MB/s | Linux CI before MB/s | Linux CI after MB/s |
|---|---|---|---|---|---|
| timer overhead | - | | | | |
| noise seal | 64 B | | | | |
| noise seal+open | 64 B | | | | |
| noise seal | 65519 B | | | | |
| noise seal+open | 65519 B | | | | |
| codec encode+decode | 64 B | | | | 11.58 |
| codec encode+decode | 1 KiB | | | | 155.31 |
| codec encode+decode | 16 KiB | | | | 748.01 |
| codec encode+decode | 65519 B | | | | 416.89 |
| stream send+receive | 1024/all | | | | 150.80 |
| stream send+receive | 65536/all | | | | 388.68 |
| stream send+receive | 65536/1448 | | | | 242.73 |
| stream send+receive | 262144/16384 | | | | 279.68 |
| ble fragment+reassemble | w=20 | | | | 25.25 |
| ble fragment+reassemble | w=185 | | | | 244.86 |
| ble fragment+reassemble | w=512 | | | | 596.49 |
| ble flow send+receive | w=20 | | | | 18.32 |
| ble flow send+receive | w=185 | | | | 171.77 |
| ble flow send+receive | w=512 | | | | 403.85 |

Energy on device (B1.2, Q1.1) is a separate measurement; CPU time per byte from this table is only an input to it.
