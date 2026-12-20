#!/bin/sh
set -eu
cd "$(dirname "$0")/../../.."
d=$(mktemp -d)
trap 'rm -f "$d/test"; rmdir "$d"' EXIT HUP INT TERM
swiftc -j 1 -swift-version 6 -parse-as-library \
    Packages/TopspotCore/Sources/TopspotCore/RelayDNSPolicy.swift \
    Spikes/MacLocalResolver/MacLocalDNS.swift tools/tests/mac-local-dns/main.swift -o "$d/test"
"$d/test"
