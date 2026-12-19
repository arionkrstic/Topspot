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

## Benchmark

`topspot-bench` is an executable target in `Packages/TopspotCore` that depends only on `TopspotCore` and `TopspotSecurity`. It builds with `swift test` (CI builds every target) but never runs there. Run it optimised; debug numbers mean nothing:

```sh
swift run -c release --package-path Packages/TopspotCore topspot-bench          # 0.25 s per case
swift run -c release --package-path Packages/TopspotCore topspot-bench 1         # 1 s per case
```

Payloads are a fixed byte pattern, so every run moves the same bytes; keys are fresh per run, which does not change the work per record. Each case runs one untimed warm-up round, then repeats until its time is spent, checks that every byte arrived (exit status 1 if not) and prints one row. The whole run takes about four seconds at the default.

| Case | Parameter | What one round does |
|---|---|---|
| `codec encode+decode` | 64 B, 1 KiB, 16 KiB, 65519 B (largest record) | `SealedRecordCodec.encode` on one link end, `decode` on the other: one record. |
| `stream send+receive` | bytes / read size | `SecureStreamSession.send`, `takeOutput`, then `receive` in reads of the given size (`all`: one read). 1 KiB and 64 KiB in one read, 64 KiB in 1448-byte reads (a TCP segment), 256 KiB in 16 KiB reads. |
| `ble fragment+reassemble` | write length 20, 185, 512 | One 4 KiB data message through `BLEFragmenter` and `BLEReassembler`. Records are fragments. |
| `ble flow send+receive` | write length 20, 185, 512 | Two `BLEFlowEndpoint`s with plaintext credit and default bounds: the sender fills its send buffer with 4 KiB messages, fragments go across, the receiver reads at once and grants flow back. Records are data fragments. |

Columns: `records` counted in the timed rounds, `records/s`, and `MB/s` of payload (10^6 bytes per second). The CI workflow only runs `swift test`; to record Linux numbers, run the command above in the `swift:6.2-noble` container on the same runner class, and note the CPU.

## Results

Linux CI "after" figures: run 50454821600 on dfc89ae (GitHub-hosted ubuntu-latest, swift:6.2-noble container, release build, 0.5 s per case). There is no "before" run, because the benchmark was added with the P2.1 changes. Shared runners vary, so compare only runs of the same runner type. Mac columns are for the owner to fill.

Observation from these numbers: one 65519-byte record (417 MB/s) is slower than one 16 KiB record (748 MB/s), so the largest-record path is a candidate for the next pass.

To be filled from real runs. Record the commit, the machine and the toolchain with every column. Before means the parent commit of the P2.1 change, run with the same benchmark source.

| Case | Parameter | Mac before MB/s | Mac after MB/s | Linux CI before MB/s | Linux CI after MB/s |
|---|---|---|---|---|---|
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
