#!/usr/bin/env python3
"""Offline macOS test: real helper lifecycle, XPC protocol, lease and identity;
fake route-engine and child entry boundaries. No service, signing, routes or signals
to system processes. Refuses to run as root. No remote strings or machine IDs."""
import os
from pathlib import Path
import platform
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
assert platform.system() == "Darwin" and os.geteuid() != 0, "ordinary macOS account only"
main = ROOT / "Topspot/RoutingHelper/main.swift"
ipc = ROOT / "Topspot/RoutingIPC/RouteIPC.swift"
lease = ROOT / "Packages/TopspotCore/Sources/TopspotCore/RoutingHelperPolicy.swift"
flag = "#if TOPSPOT_NATIVE_ROUTING && TOPSPOT_PASSTHROUGH_HELPER"
stubs = """
import Darwin
import Foundation
enum PassthroughRouteEngineAdapter {
    static let serviceID = UUID()
    static let sourceMarker = "fixture-fake-engine"
    static var createdInterface: (String, UInt32)? = nil
    static func failureLabel(_ error: Error) -> String { "fixture-only failure" }
    static func start(useCloudflareIPv6: Bool = false) throws -> String { fatalError("unexpected route start") }
    static func checkCoexistence() throws { fatalError("unexpected route renewal") }
    static func stop() {
        FileHandle.standardOutput.write(Data("owned-stop\\n".utf8))
        if ProcessInfo.processInfo.environment["BLOCK_FAKE_STOP"] == "1" { sleep(30) }
    }
}
enum EngineProcess {
    static let flag = "--tun2socks"
    static func run() -> Never {
        guard getuid() != 0 && geteuid() != 0 else { exit(90) }
        print("fake-engine-child"); exit(0)
    }
}
"""
probe = """
let serviceUnderTest = RouteService()
let retireGroup = DispatchGroup()
for _ in 0..<128 {
    DispatchQueue.global().async(group: retireGroup) { serviceUnderTest.stopNativeSession() }
}
retireGroup.wait()
RunLoop.main.run()
"""
with tempfile.TemporaryDirectory(prefix="topspot-owned-stop-") as tmp:
    td = Path(tmp)
    fake = td / "EngineDouble.swift"
    fake.write_text(stubs)
    def compile_main(path, name):
        exe = td / name
        subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-D", "TOPSPOT_NATIVE_ROUTING",
            "-D", "TOPSPOT_PASSTHROUGH_HELPER", str(path), str(fake), str(ipc), str(lease),
            "-o", str(exe)], check=True, timeout=120)
        return exe
    def run(exe, *args, block=False):
        return subprocess.run([str(exe), *args], env={**os.environ, "BLOCK_FAKE_STOP": str(int(block))},
                              capture_output=True, text=True, timeout=18)
    # Entire production entry point with an inert engine boundary.
    exe = compile_main(main, "entry")
    for arg, rc, out in [("--topspot-engine-identity", 0, "fixture-fake-engine"),
                         ("--tun2socks", 0, "fake-engine-child"),
                         ("--topspot-overlay-link", 1, ""),
                         ("--unexpected", 1, ""), ("", 1, "")]:
        rr = run(exe, *([arg] if arg else []))
        assert (rr.returncode, rr.stdout.strip()) == (rc, out), rr
    # No real daemon startup or listener: replace TOP-LEVEL launch only,
    # retaining the complete production RouteService class and callbacks.
    source = main.read_text()
    assert source.count(flag) == 2
    testmain = td / "main.swift"
    testmain.write_text(source.rsplit(flag, 1)[0] + probe)
    exe = compile_main(testmain, "teardown")
    for blocked, code in [(False, 0), (True, 1)]:
        start = time.monotonic()
        rr = run(exe, block=blocked)
        elapsed = time.monotonic() - start
        assert (rr.returncode, rr.stdout.strip()) == (code, "owned-stop"), rr
        assert 4 <= elapsed < 16 if blocked else elapsed < 5, elapsed
print("PASS: five entry modes; 128 concurrent stops retire once; blocked fake cleanup exits on its independent deadline.")
