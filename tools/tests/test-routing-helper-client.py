#!/usr/bin/env python3
"""Run the real Mac helper client with *only* mock OS boundaries (no privileges).

This supplements, not replaces, an unsigned native build, a signed XPC check,
and tests on an approved Mac. No service registration, process signaling,
sockets, sudo, route commands, or persistent network settings.
"""
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
FIXTURE = Path(__file__).resolve().with_name("routing-helper-client")
SOURCE = ROOT / "Topspot/macOS/RoutingHelperClient.swift"
POLICY = ROOT / "Packages/TopspotCore/Sources/TopspotCore/RoutingHelperPolicy.swift"

with tempfile.TemporaryDirectory(prefix="topspot-routing-client-") as tmp:
    tmp = Path(tmp)
    # Build the complete checked-in app controller, not a copied method.
    # ServiceManagement, Foundation XPC classes and signing lookup are stand-ins.
    # TopspotCore policy is the actual code, compiled into this module.
    client = tmp / SOURCE.name
    client.write_text("\n".join(line for line in SOURCE.read_text().splitlines()
                                if line not in {"import ServiceManagement", "import TopspotCore"}) + "\n")
    for mode in [[], ["-D", "TOPSPOT_NATIVE_ROUTING"]]:
        cmd = ["swiftc", "-swift-version", "5", *mode, str(FIXTURE / "Doubles.swift"),
               str(FIXTURE / "Check.swift"), str(client), str(POLICY), "-o", str(tmp / "check")]
        subprocess.run(cmd, check=True, timeout=120)
        subprocess.run([str(tmp / "check")], check=True, timeout=30)
