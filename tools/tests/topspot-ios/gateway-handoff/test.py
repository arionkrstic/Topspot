#!/usr/bin/env python3
"""In-process transfer through real Mux, RecordByteStream and iPhone admission/resume.
Includes production SOCKS greeting code with an explicitly no-egress sentinel sink.
No network, SOCKS CONNECT, cellular, crypto, Apple SDK, or device result is inferred.
"""
import subprocess
import tempfile
from pathlib import Path

here = Path(__file__).resolve().parent
root = here.parents[3]
legacy = root / "Packages/PassthroughCore/Sources/PassthroughCore"
core = root / "Packages/TopspotCore/Sources/TopspotCore"
ios = (root / "Topspot/iOS/GatewayController.swift").read_text()


def between(s, start, end):
    return s[s.index(start):s.index(end, s.index(start))]


with tempfile.TemporaryDirectory(prefix="topspot-handoff-") as tmp:
    work = Path(tmp)
    # Use exact portable source, removing only unavailable module imports and Apple-only adapters.
    byte = (legacy / "ByteStream.swift").read_text()
    data = (root / "Topspot/Shared/RecordByteStream.swift").read_text()
    bridge = (root / "Topspot/Shared/ResumeBridge.swift").read_text()
    json_source = (core / "ControlMessage.swift").read_text()
    (work / "Adapter.swift").write_text(
        "import Foundation\n" + between(byte, "public protocol ByteStream:", "/// A TCP connection")
        + between(data, "final class RecordByteStream:", "extension RecordByteStream {")
        + bridge[bridge.index("extension StreamPosition {"):]
        + between(json_source, "enum TopspotJSON {", "public enum ControlCodecError:")
    )
    socks = (legacy / "SOCKS5.swift").read_text()
    production_greeting = between(socks, "    init(server: SOCKS5Server, stream: ByteStream)", "    private func readAuth()")
    (work / "Greeting.swift").write_text((here / "GreetingHarness.swift").read_text()
        .replace("// PRODUCTION GREETING CONSTANTS",
                 between(socks, "public enum SOCKS5 {", "    public enum Command") + "}\n")
        .replace("// PRODUCTION REGISTRATION",
                 between(socks, "    public var activeSessions:", "    fileprivate func authenticate"))
        .replace("// PRODUCTION START, READ, WRITE AND GREETING", production_greeting))
    # The production controller uses its own mux queue in these methods.
    (work / "main.swift").write_text((here / "Fixture.swift").read_text()
        .replace("// PRODUCTION MUX METHODS", between(ios, "    private func startMux(", "    private func close("))
        .replace("// PRODUCTION DELIVER", between(ios, "    private func deliver(", "    /// A data link failed")))
    exe = work / "check"
    subprocess.run(["swiftc", "-swift-version", "5", "-module-cache-path", str(work / "cache"),
                    str(core / "ResumeRecord.swift"), str(legacy / "Mux.swift"),
                    str(work / "Adapter.swift"), str(work / "Greeting.swift"), str(work / "main.swift"), "-o", str(exe)],
                   check=True, timeout=120)
    subprocess.run([str(exe)], check=True, timeout=15)
