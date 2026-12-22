#!/bin/bash
set -eu
cd "$(dirname "$0")/../../.."
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
swiftc Topspot/iOS/TrafficMovie.swift tools/tests/relay-display/main.swift -o "$t/test"
"$t/test"
swiftc -parse-as-library Topspot/iOS/BackgroundTraffic.swift tools/tests/relay-display/background.swift -o "$t/background"
"$t/background"
python3 tools/tests/relay-display/gateway.py
