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

# Compile the actual app-target factory under each project's condition.
for profile in standard direct; do
    set --
    if [ "$profile" = direct ]; then set -- -D TOPSPOT_NATIVE_ROUTING; fi
    "$cc" -j 2 -swift-version 5 "$@" -I "$stage" -module-cache-path "$stage/cache" \
        Topspot/macOS/MacMenuProfile.swift tools/tests/topspot-macos/menu-profiles/main.swift \
        "$stage/core.o" -o "$stage/menu-$profile"
    "$stage/menu-$profile"
done

python3 tools/tests/topspot-macos/menu-profiles/pairing-panel.py
