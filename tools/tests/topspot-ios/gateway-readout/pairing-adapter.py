"""Replay the shipping iPhone pairing display transitions with inert time, radio and storage."""
from pathlib import Path
import os
import subprocess
import sys
import tempfile

here = Path(__file__).resolve().parent
ios = here.parents[3] / "Topspot" / "iOS"
controller = (ios / "GatewayController.swift").read_text()
view = (ios / "GatewayView.swift").read_text()


def method(source, name):
    start = source.index(name)
    return source[start:source.index("\n    }", start) + len("\n    }")]


methods = "\n".join(method(controller, name) for name in (
    "func openPairingWindow()", "func answerPairingCode(", "private func confirm(",
    "private func endPairing(", "private func pairingStorageUnavailable()"))
template = (here / "PairingAdapter.swift").read_text()
view_methods = "\n".join(method(view, name) for name in (
    "private func answerDisplayedCode(", "private func nextStep(at"))
source = template.replace("// SHIPPING CONTROLLER", methods).replace("// SHIPPING VIEW ACTION", view_methods)
with tempfile.TemporaryDirectory() as temp:
    build = Path(sys.argv[1])
    path = Path(temp) / "main.swift"
    path.write_text(source)
    executable = path.with_name("check")
    subprocess.run([os.environ.get("SWIFTC", "swiftc"), "-swift-version", "5", "-I", str(build),
                    str(ios / "GatewayReadout.swift"), str(path), str(build / "TopspotCore.o"),
                    "-o", str(executable)], check=True, timeout=60)
    subprocess.run([str(executable)], check=True, timeout=15)
