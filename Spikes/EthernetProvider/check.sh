#!/bin/sh
# Offline: commands build a disposable project, inspect it, and run direct in-process
# constructor/callback checks. No app launch, signing, install or macOS networking edits.
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/topspot-eth-check.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
cp -R "$here" "$tmp/source"
cd "$tmp/source"
"${XCODEGEN:-xcodegen}" generate --spec project.yml
xcodebuild -project EthernetProbe.xcodeproj -scheme EthernetProbe -configuration Debug -sdk macosx -destination 'generic/platform=macOS' -derivedDataPath "$tmp/build" -jobs 1 CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY='' build
app="$tmp/build/Build/Products/Debug/EthernetProbe.app"
provider="$app/Contents/Library/SystemExtensions/org.topspot.probe.ethernet.provider.systemextension"
test -x "$provider/Contents/MacOS/org.topspot.probe.ethernet.provider"
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundlePackageType' "$provider/Contents/Info.plist")" = SYSX
test "$(/usr/libexec/PlistBuddy -c 'Print :NetworkExtension:NEProviderClasses:com.apple.networkextension.packet-tunnel' "$provider/Contents/Info.plist")" = TopspotEthernetProvider
xcrun swiftc -module-cache-path "$tmp/module-cache" -framework NetworkExtension \
    Extension/ProbeSettings.swift Extension/Provider.swift Checks/main.swift -o "$tmp/offline-check"
"$tmp/offline-check"
printf '%s\n' "PASS: standalone host embeds SYSX at Contents/Library/SystemExtensions using the packet-tunnel registration class."
