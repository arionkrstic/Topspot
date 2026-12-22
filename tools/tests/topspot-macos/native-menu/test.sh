#!/bin/sh
# Standalone: runs without resolving packages, starting a helper or changing network settings.
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../../../.." && pwd)
stage=$(mktemp -d "${TMPDIR:-/tmp}/topspot-native-menu.XXXXXX")
trap 'rm -rf "$stage"' EXIT
cd "$root"
cc=${SWIFTC:-swiftc}
"$cc" -j 2 -swift-version 5 -parse-as-library -whole-module-optimization -emit-module -module-name TopspotCore \
    -module-cache-path "$stage/cache" -emit-module-path "$stage/TopspotCore.swiftmodule" -emit-object \
    Packages/TopspotCore/Sources/TopspotCore/*.swift -o "$stage/core.o"
"$cc" -j 2 -swift-version 5 -I "$stage" -module-cache-path "$stage/cache" \
    tools/tests/topspot-macos/native-menu/main.swift "$stage/core.o" -o "$stage/native-menu"
"$stage/native-menu"
