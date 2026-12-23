#!/bin/sh
# Portable focused check; no SDK, package downloads or signing required.
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../../../.." && pwd)
build=$(mktemp -d "${TMPDIR:-/tmp}/topspot-readout.XXXXXX")
trap 'rm -rf "$build"' EXIT
cd "$root"
swiftc -swift-version 5 -parse-as-library -whole-module-optimization \
    -emit-module -module-name TopspotCore -emit-module-path "$build/TopspotCore.swiftmodule" \
    -emit-object Packages/TopspotCore/Sources/TopspotCore/*.swift -o "$build/TopspotCore.o"
swiftc -swift-version 5 -I "$build" Topspot/iOS/GatewayReadout.swift \
    tools/tests/topspot-ios/gateway-readout/main.swift "$build/TopspotCore.o" -o "$build/test"
"$build/test"
python3 tools/tests/topspot-ios/gateway-readout/traffic-rows.py
python3 tools/tests/topspot-ios/gateway-readout/pairing-adapter.py "$build"
