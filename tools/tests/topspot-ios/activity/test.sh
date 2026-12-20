#!/bin/sh
# Production presentation logic and lifecycle fixtures with synthetic inputs. Portable;
# no ActivityKit runtime, radios, helper, package fetch, authorization or install.
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../../../.." && pwd)
build=$(mktemp -d "${TMPDIR:-/tmp}/topspot-activity.XXXXXX")
trap 'rm -rf "$build"' EXIT
cd "$root"
swiftc_bin=${SWIFTC:-swiftc}
compile() {
    "$swiftc_bin" -j 2 -swift-version 5 -module-cache-path "$build/cache" "$@"
}
run() {
    fixture=$1; shift
    compile "$@" "tools/tests/topspot-ios/$fixture/main.swift" -o "$build/$fixture"
    "$build/$fixture"
}
run overnight-l6 Topspot/Activity/GatewayActivityTicket.swift
run refresh-delivery Topspot/Activity/GatewayLatestDelivery.swift Topspot/Activity/GatewayRefreshRegistry.swift \
    Topspot/Activity/GatewayActivityTicket.swift
run widget-readout Topspot/Widgets/GatewayActivityReadout.swift
run relay-mark Topspot/Widgets/RelayGlyphGeometry.swift
run rate-provenance Topspot/Activity/GatewayRateObservation.swift Topspot/Widgets/GatewayActivityReadout.swift
compile -parse-as-library -whole-module-optimization -emit-module -module-name TopspotCore \
    -emit-module-path "$build/TopspotCore.swiftmodule" -emit-object Packages/TopspotCore/Sources/TopspotCore/*.swift -o "$build/TopspotCore.o"
run gateway-readout -I "$build" Topspot/iOS/GatewayReadout.swift "$build/TopspotCore.o"
run menu-evidence -I "$build" "$build/TopspotCore.o"

# Run the shipping publisher and the shipping attributes with only their Apple import
# and outer OS guard removed. The fixture supplies an isolated recording ActivityKit double.
sed '/^import ActivityKit$/d' Topspot/iOS/GatewayActivity.swift > "$build/GatewayActivity.swift"
sed -e '/^#if canImport(ActivityKit) \&\& os(iOS)$/d' -e '/^#endif$/d' -e '/^import ActivityKit$/d' \
    Topspot/Activity/GatewayActivityAttributes.swift > "$build/GatewayActivityAttributes.swift"
compile -I "$build" "$build"/GatewayActivity*.swift Topspot/Activity/GatewayActivityTicket.swift \
    Topspot/Activity/GatewayLatestDelivery.swift Topspot/Activity/GatewayRefreshRegistry.swift \
    Topspot/Activity/GatewayRateObservation.swift tools/tests/topspot-ios/activity-publish/Fixture.swift \
    "$build/TopspotCore.o" -o "$build/activity-publish"
"$build/activity-publish"
printf 'All eight activity/gateway/menu fixtures passed (no Apple SDK or device assertion).\n'
