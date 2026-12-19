# S1 · Noise KK cross-implementation vectors · 2026-12-19

**Category:** unit test against an independent implementation. Not hardware evidence.

The expected bytes in `Packages/TopspotCore/Tests/TopspotSecurityTests/NoiseTests.swift` were generated with the Python package `noiseprotocol` 0.3.1 (PyPI, MIT), installed in an isolated directory in the agent workspace, not in the repository. Inputs, all fixed for testing only:

- Pattern `Noise_KK_25519_ChaChaPoly_SHA256`, prologue `topspot-v1`.
- Initiator static, responder static, initiator ephemeral, responder ephemeral private keys: 32 bytes of `01`, `02`, `03`, `04` respectively.
- Message 1 payload `hello`, message 2 payload `world`; transport messages `ping` (initiator), `pong` (responder), `ping2` (initiator).

Generator outline: create initiator and responder `NoiseConnection`s from the pattern name, set the prologue and the keys above with `set_keypair_from_private_bytes` and `set_keypair_from_public_bytes`, run `write_message`/`read_message` for both handshake messages, then `encrypt` and `decrypt`, printing hex. Output: handshake hash `09567a1d…d08fae`, message 1 of 53 bytes, message 2 of 53 bytes, and 20-, 20- and 21-byte transport messages (full hex in the test).

Matching these vectors shows the Swift implementation agrees with an independent one on key schedule, nonce encoding and transcript hashing. It does not replace a security review.
