#!/bin/sh
set -eu

# Pass the debug output directory of a SwiftPM build of topspot-bench, e.g.:
# swift build --package-path Packages/TopspotCore --product topspot-bench
# sh tools/tests/topspot-ios/identity/test.sh \
#   "$(swift build --package-path Packages/TopspotCore --show-bin-path)"
root=$(CDPATH= cd -- "$(dirname -- "$0")/../../../.." && pwd)
bin=${1:?Pass the TopspotCore SwiftPM debug bin path}
work=$(mktemp -d)
trap 'rm -r "$work"' EXIT HUP INT TERM
grep -v '/topspot_bench.build/' "$bin/topspot-bench.product/Objects.LinkFileList" > "$work/inputs"
case "$(uname -s)" in
    Linux) set -- -lstdc++ ;;
    *) set -- ;;
esac
swiftc -swift-version 5 -I "$bin/Modules" "$@" @"$work/inputs" \
    "$root/Topspot/iOS/GatewayStoredCredentials.swift" "$root/Topspot/iOS/GatewayPairingStart.swift" \
    "$root/Topspot/iOS/GatewayPairingConsent.swift" "$(dirname -- "$0")/main.swift" -o "$work/check"
"$work/check"
