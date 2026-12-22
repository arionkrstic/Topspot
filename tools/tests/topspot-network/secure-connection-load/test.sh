#!/bin/sh
# Deterministic replay of SecureConnection's write scheduling under two-way load. No
# Network.framework, package downloads, signing, device access or sockets.
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../../../.." && pwd)
build=$(mktemp -d "${TMPDIR:-/tmp}/topspot-connection-load.XXXXXX")
trap 'rm -rf "$build"' EXIT
cd "$root"
base=Packages/TopspotCore/Sources
source=${1:-$base/TopspotNetwork/PeerWiFiLink.swift}
# Copy the exact failure mapping, event type and SecureConnection. Compilation fails if a
# definition is missing rather than silently falling back to a port.
{
    printf '%s\n' 'import Foundation'
    awk '/^extension PeerCandidateFailure \{/{copy=1} /^\/\/\/ Bound-handshake attempts in flight/{copy=0} copy' "$source"
} > "$build/Production.swift"
swiftc -j 2 -swift-version 5 -module-cache-path "$build/cache" \
    tools/tests/topspot-network/secure-connection-load/main.swift "$build/Production.swift" \
    "$base/TopspotCore/Transport.swift" "$base/TopspotCore/PathClassifier.swift" \
    "$base/TopspotCore/PeerCandidates.swift" -o "$build/replay"
"$build/replay"
