# Noise KK reference for known-answer tests

An independent Python implementation of `Noise_KK_25519_ChaChaPoly_SHA256` with Topspot's record framing, used to compute the expected bytes in `Packages/TopspotCore/Tests/TopspotSecurityTests/DataPathAllocationTests.swift`. It uses only fixed test keys.

- `check_vectors.py` reproduces the existing `NoiseTests` vectors (every line should print `True`).
- `gen.py` prints the values the data-path tests pin.

Needs Python 3 and the `cryptography` package (Apache-2.0 / BSD); it is development tooling only and is not part of either app. Run with `python3 -I tools/noise-ref/gen.py`.
