#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -r "$tmp"' EXIT
# Supply names and a controllable launch state instead of UIKit; exercise the complete
# production observer + reporter against a real NotificationCenter on this process.
sed -e '/^import UIKit$/d' -e '/^import TopspotCore$/d' \
  "$root/Topspot/iOS/LifecycleTracer.swift" > "$tmp/LifecycleTracer.swift"
swiftc -swift-version 5 -module-cache-path "$tmp/cache" \
  "$tmp/LifecycleTracer.swift" "$here/Fixture.swift" -o "$tmp/check"
"$tmp/check"
