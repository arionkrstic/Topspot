#!/usr/bin/env python3
"""Run the real Mux/ResumeBridge continuity fixture without radios, Apple SDKs or network access.

Uses the checkout's Mux, core and app bridge verbatim. Copies only the ByteStream protocol
from the production network adapter, and discards log messages. No app or transport claims.
"""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
PASSTHROUGH = ROOT / "Packages/PassthroughCore/Sources/PassthroughCore"
MANIFEST = """// swift-tools-version:5.9
import PackageDescription
let package = Package(name: "PortableResumeCheck", platforms: [.macOS(.v14)], targets: [
    .target(name: "PassthroughCore"), .target(name: "TopspotCore"),
    .testTarget(name: "ResumeIntegrationTests", dependencies: ["PassthroughCore", "TopspotCore"])
])
"""
if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="topspot-mux-handoff-") as directory:
        base = Path(directory)
        (base / "Package.swift").write_text(MANIFEST)
        core = base / "Sources/PassthroughCore"
        core.mkdir(parents=True)
        shutil.copyfile(PASSTHROUGH / "Mux.swift", core / "Mux.swift")
        header = (PASSTHROUGH / "ByteStream.swift").read_text()
        # Extract only this top-level protocol; no hand-maintained second protocol.
        start = header.index("public protocol ByteStream:")
        end = header.index("\n}", start) + 2
        (core / "Platform.swift").write_text(
            "import Foundation\n" + header[start:end] + "\n"
            "enum FixtureLogLevel { case info }\n"
            "func ptLog(_ level: FixtureLogLevel, _ message: @autoclosure () -> String) {}\n"
        )
        (base / "Sources/TopspotCore").symlink_to(ROOT / "Packages/TopspotCore/Sources/TopspotCore")
        tests = base / "Tests/ResumeIntegrationTests"
        tests.mkdir(parents=True)
        shutil.copyfile(ROOT / "Topspot/Shared/ResumeBridge.swift", tests / "ResumeBridge.swift")
        shutil.copyfile(Path(__file__).with_name("OvernightL4RepeatedHandoffTests.swift"),
                        tests / "OvernightL4RepeatedHandoffTests.swift")
        env = dict(os.environ)
        subprocess.run(["swift", "test", "--package-path", str(base), "-j", "2",
                        "--filter", "OvernightL4RepeatedHandoffTests"], check=True, timeout=180, env=env)
