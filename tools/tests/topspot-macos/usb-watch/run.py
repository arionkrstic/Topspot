#!/usr/bin/env python3
"""Compile the production cable watcher with inert sockets, a manual main queue and a fake timer."""
from pathlib import Path
import subprocess
import tempfile

here = Path(__file__).resolve().parent
app = here.parents[3] / "Topspot/macOS/USBLink.swift"
with tempfile.TemporaryDirectory() as tmp:
    work = Path(tmp)
    source = work / "USBLink.swift"
    source.write_text("\n".join(s for s in app.read_text().splitlines()
                                if not s.startswith("import ") or s == "import Foundation") + "\n")
    exe = work / "test"
    subprocess.run(["swiftc", "-swift-version", "5", "-module-cache-path", str(work / "cache"),
                    str(source), str(here / "Doubles.swift"), str(here / "main.swift"), "-o", str(exe)],
                   check=True, timeout=60)
    subprocess.run([str(exe)], check=True, timeout=10)
