#!/bin/sh
set -eu
cd "$(dirname "$0")/../../.."
d=$(mktemp -d)
trap 'rm -f "$d/test"; rmdir "$d"' EXIT HUP INT TERM
swiftc -j 1 Packages/TopspotCore/Sources/TopspotCore/RelayDNSPolicy.swift \
    Packages/TopspotCore/Sources/TopspotNetwork/RelayDNSOverHTTPS.swift \
    tools/tests/ethernet-dns/main.swift -o "$d/test"
"$d/test"
