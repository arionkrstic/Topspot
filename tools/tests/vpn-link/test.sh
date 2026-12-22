#!/bin/bash
set -eu
cd "$(dirname "$0")/../../.."
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
src=Topspot/RoutingHelper/VPNLinkLease.swift
swiftc "$src" tools/tests/vpn-link/main.swift -o "$t/ownership"
"$t/ownership"
swiftc -D TOPSPOT_VPN_LINK_FIXTURE -parse-as-library "$src" tools/tests/vpn-link/pipe.swift -o "$t/pipe"
"$t/pipe"
