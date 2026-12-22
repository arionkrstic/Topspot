"""Independent R1.1 regression fixtures; no simulator, radio, audio or helper activation."""
import argparse
import importlib.util
import json
import re
import subprocess
import tempfile
from pathlib import Path
import sys
import unittest

HERE = Path(__file__).resolve().parent
# Allow identical tests against a pinned base checkout and the candidate without
# copying implementation files between trees.
parser = argparse.ArgumentParser(add_help=False)
parser.add_argument("--checkout", type=Path, default=HERE.parents[2])
args, sys.argv[1:] = parser.parse_known_args()
ROOT = args.checkout.resolve()
sys.path.insert(0, str(ROOT / "tools"))
spec = importlib.util.spec_from_file_location("r11_apple_smoke", ROOT / "tools/apple-smoke.py")
smoke = importlib.util.module_from_spec(spec)
spec.loader.exec_module(smoke)
FLAG = "TOPSPOT_EXPERIMENTAL_VPN_LINK"


def member(source, declaration):
    # Matching an entire indent-delimited type member avoids compiling a
    # second implementation of the code under test.
    match = re.search(r"^    " + declaration + r"[^\n]*\{.*?^    \}$",
                      source, re.MULTILINE | re.DOTALL)
    if not match:
        raise AssertionError("Cannot find production member: " + declaration)
    return match.group()


def run_swift(sources, fixture):
    with tempfile.TemporaryDirectory() as temp:
        main = Path(temp) / "Fixture.swift"
        main.write_text(fixture)
        exe = Path(temp) / "checks"
        subprocess.run(["swiftc", "-parse-as-library", "-swift-version", "5", *sources,
                        str(main), "-o", str(exe)], check=True, timeout=60)
        subprocess.run([str(exe)], check=True, timeout=15)


class MonitorBoundary(unittest.TestCase):
    def test_monitor_restart_does_not_replay_rates_or_credit_a_callback_gap(self):
        run_swift([ROOT / "Topspot/iOS/TrafficMovie.swift", ROOT / "Topspot/iOS/BackgroundTraffic.swift"],
                  (HERE / "Interleavings.swift").read_text())

    def test_audio_ownership_and_interruption_delivery(self):
        source = (ROOT / "Topspot/iOS/TrafficPiP.swift").read_text()
        self.assertNotIn("selector: #selector(interrupted),", source,
                         "NotificationCenter must deliver a notification argument, scoped to the originating player")
        fixture = (HERE / "AudioFixture.swift").read_text()
        members = [member(source, declaration) for declaration in
                   ("private struct AudioConfiguration", "private func acquireAudio", "private func releaseAudio")]
        observe = member(source, "private func observeAudio")
        # Include the caller's actual admission/catch block, not a model of
        # what the caller ought to do when acquisition fails.
        start = member(source, r"func start\(")
        self.assertRegex(start, r"\bobserveAudio\(for:\s*player\)")
        self.assertIn("removeObserver", member(source, r"private func finish\("))
        prefix = start[:start.index("        self.gateway = gateway")] + "    }"
        run_swift([ROOT / "Topspot/iOS/TrafficMovie.swift"],
                  fixture.replace("// PRODUCTION_START_PREFIX", prefix)
                  .replace("// PRODUCTION_AUDIO", "\n".join(members))
                  .replace("// PRODUCTION_OBSERVERS", observe))


class NormalProducts(unittest.TestCase):
    def test_normal_settings_accept_expected_routing_without_the_experiment(self):
        self.cases()

    def test_resolved_settings_refuse_experimental_vpn_in_either_profile(self):
        for field, injected in [
            ("SWIFT_ACTIVE_COMPILATION_CONDITIONS", FLAG),
            ("OTHER_SWIFT_FLAGS", "-D " + FLAG),
            ("OTHER_SWIFT_FLAGS", ["-D" + FLAG]),
            ("OTHER_SWIFT_FLAGS[sdk=macosx*]", "-D" + FLAG),
        ]:
            with self.subTest(field=field, injected=injected):
                self.cases(field, injected)

    def cases(self, field=None, injected=None):
        for target in ("TopspotMac", "TopspotRouting"):
            for native in (False, True):
                with self.subTest(target=target, native=native):
                    settings = {
                        "CODE_SIGNING_ALLOWED": "NO",
                        "SWIFT_ACTIVE_COMPILATION_CONDITIONS": "TOPSPOT_NATIVE_ROUTING" if native else "",
                    }
                    if field == "SWIFT_ACTIVE_COMPILATION_CONDITIONS":
                        settings[field] += " " + injected
                    elif field:
                        settings[field] = injected
                    raw = json.dumps([{"target": target, "buildSettings": settings}])
                    if field:
                        with self.assertRaises(smoke.CheckFailed):
                            smoke.check_routing_settings(raw, target, native=native)
                    else:
                        smoke.check_routing_settings(raw, target, native=native)


if __name__ == "__main__":
    unittest.main()
