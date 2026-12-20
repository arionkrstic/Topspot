#!/bin/sh
# Deterministic replay of pending callbacks and dialer wakeups. No Network.framework,
# Swift package downloads, signing, device access or sockets.
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../../../.." && pwd)
build=$(mktemp -d "${TMPDIR:-/tmp}/topspot-pending-links.XXXXXX")
trap 'rm -rf "$build"' EXIT
cd "$root"
base=Packages/TopspotCore/Sources
source=${1:-$base/TopspotNetwork/PeerWiFiLink.swift}
# Copy the exact dialer, pending adapter, and supporting event/error mapping into a
# target with a manual DispatchQueue and inert connection. Compilation will fail
# if a definition is missing rather than silently falling back to a port.
{
    printf '%s\n' 'import Foundation'
    awk '/^extension PeerCandidateFailure \{/{copy=1} /^\/\/\/ One authenticated, encrypted stream/{copy=0} copy' "$source"
    awk '/^public final class PeerWiFiDialer/{copy=1} /^#endif/{copy=0} copy' "$source"
    awk '/^final class PendingLinks</{copy=1} /^\/\/\/ The listeners. shared rule/{copy=0} copy' "$source"
} > "$build/Production.swift"
swiftc -swift-version 5 -module-cache-path "$build/cache" \
    tools/tests/topspot-network/pending-links/main.swift "$build/Production.swift" \
    "$base/TopspotCore/Transport.swift" "$base/TopspotCore/PathClassifier.swift" \
    "$base/TopspotCore/PeerCandidates.swift" -o "$build/replay"
"$build/replay"
