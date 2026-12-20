#!/usr/bin/env python3
"""Replay late adapter callbacks through the actual GatewayController methods.
The adapters stand in for Network.framework, Mux and SOCKS; no radios or sockets.
"""
from pathlib import Path
import subprocess, tempfile

here = Path(__file__).resolve().parent
root = here.parents[3]
source = (root / "Topspot/iOS/GatewayController.swift").read_text()
def method(start, end):
    return source[source.index("    private func " + start):source.index("    private func " + end)]
with tempfile.TemporaryDirectory(prefix="topspot-gateway-mux-") as temp:
    main = Path(temp, "main.swift")
    main.write_text((here / "Fixture.swift").read_text()
                    .replace("// EXTRACT ADOPT", method("adopt(", "linkReady("))
                    .replace("// EXTRACT STARTMUX", method("startMux(", "resume("))
                    .replace("// EXTRACT RESUME", method("resume(", "endMux("))
                    .replace("// EXTRACT REFRESH", source[source.index("    private func refreshPublished("):
                                                        source.index("    var readout: GatewayReadout")]))
    exe = Path(temp, "check")
    subprocess.run(["swiftc", "-swift-version", "5", "-module-cache-path", temp + "/cache",
                    str(main), "-o", str(exe)], check=True, timeout=90)
    subprocess.run([str(exe)], check=True, timeout=8)
