#!/usr/bin/env python3
"""In-process transfer through real Mux, RecordByteStream and iPhone admission/resume.
Includes production SOCKS greeting code with an explicitly no-egress sentinel sink.
No network, SOCKS CONNECT, cellular, crypto, Apple SDK, or device result is inferred.
"""
import subprocess
import tempfile
from pathlib import Path

here = Path(__file__).resolve().parent
DEFAULT_REPOSITORY = here.parents[3]


def between(s, start, end):
    return s[s.index(start):s.index(end, s.index(start))]


def preamble(main):
    """Reusable phone, real admission, bounded receipt and paired-wire helpers (no scenario)."""
    helper, marker, _ = main.partition("// FIXTURE SCENARIOS")
    if not marker:
        raise ValueError("gateway fixture missing scenario boundary")
    return helper


def build(work, *, main_transform=None, extra_sources=(), repository=None,
          socks_source=None, swift_defines=()):
    """Compile the same source into an isolated directory; return the executable, don't run it.

    A cross-fixture supplies main_transform(assembled_main) and optional additional Swift
    files. It can use preamble(assembled_main) for the exact gateway, without copied code.
    socks_source(production_source) may replace only the greeting fixture translation
    unit for a confined forwarding check. Defaults still do not open any sockets.
    The caller owns its temporary directory and must give each concurrent build its own.
    """
    work = Path(work)
    root = DEFAULT_REPOSITORY if repository is None else Path(repository)
    legacy = root / "Packages/PassthroughCore/Sources/PassthroughCore"
    core = root / "Packages/TopspotCore/Sources/TopspotCore"
    ios = (root / "Topspot/iOS/GatewayController.swift").read_text()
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
    greeting = ((here / "GreetingHarness.swift").read_text()
        .replace("// PRODUCTION GREETING CONSTANTS",
                 between(socks, "public enum SOCKS5 {", "    public enum Command") + "}\n")
        .replace("// PRODUCTION REGISTRATION",
                 between(socks, "    public var activeSessions:", "    fileprivate func authenticate"))
        .replace("// PRODUCTION START, READ, WRITE AND GREETING", production_greeting))
    (work / "Greeting.swift").write_text(greeting if socks_source is None else socks_source(socks))
    # The production controller uses its own mux queue in these methods.
    main = ((here / "Fixture.swift").read_text()
        .replace("// PRODUCTION MUX METHODS", between(ios, "    private func startMux(", "    private func close("))
        .replace("// PRODUCTION DELIVER", between(ios, "    private func deliver(", "    /// A data link failed")))
    (work / "main.swift").write_text(main if main_transform is None else main_transform(main))
    exe = work / "check"
    subprocess.run(["swiftc", "-swift-version", "5", *[f"-D{flag}" for flag in swift_defines], "-module-cache-path", str(work / "cache"),
                    str(core / "ResumeRecord.swift"), str(legacy / "Mux.swift"),
                    str(work / "Adapter.swift"), str(work / "Greeting.swift"), str(work / "main.swift"),
                    *map(str, extra_sources), "-o", str(exe)],
                   check=True, timeout=120)
    return exe


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="topspot-handoff-") as tmp:
        subprocess.run([str(build(Path(tmp)))], check=True, timeout=15)
