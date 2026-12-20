"""Static release-wiring guards. These do not run the app, helper or OS networking."""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]


def config(source, *, enabled):
    """Select the routing compile condition, rejecting unexpected nested directives."""
    result, stack = [], [True]
    for line in source.splitlines():
        tag = line.strip()
        if tag.startswith("#if "):
            if tag != "#if TOPSPOT_ROUTING_TRIAL":
                raise ValueError(f"unrecognized conditional: {tag}")
            stack.append(stack[-1] and enabled)
        elif tag == "#else":
            stack[-1] = stack[-2] and not stack[-1]
        elif tag == "#endif":
            stack.pop()
        elif stack[-1]:
            result.append(line)
    assert stack == [True]
    return "\n".join(result)


class OvernightL5TrialGates(unittest.TestCase):
    def setUp(self):
        self.app = (ROOT / "Topspot/macOS/RouteTrial.swift").read_text()

    def test_normal_app_cannot_register_or_unregister_service(self):
        # This applies even when an internal caller invokes a method directly.
        normal = config(self.app, enabled=False)
        for member in ("register", "unregister"):
            self.assertIsNone(re.search(r"\." + member + r"\s*\(", normal), member)

    def test_register_is_not_in_unverified_start(self):
        trial = config(self.app, enabled=True)
        start = trial.split("func start()", 1)[1].split("private func ", 1)[0]
        self.assertIn("preflight: true", start)
        self.assertNotIn(".register()", start)

    def test_no_unverified_cleanup_success_after_helper_begin(self):
        trial = config(self.app, enabled=True)
        for presumed_success in ("Trial ended. System routing off.", "Health check failed. Routing stopped.",
                                 "Relay lost. Routing stopped."):
            self.assertNotIn(presumed_success, trial)
        self.assertLess(trial.index("footprint.beginMayReachHelper()"), trial.index("helper.begin(ack)"))

    def test_independent_watchdog_uses_same_ceiling_before_arming(self):
        helper = config((ROOT / "Topspot/RoutingHelper/main.swift").read_text(), enabled=True)
        self.assertIn("private let origin = ContinuousClock.now", helper)
        self.assertNotIn("systemUptime", helper)
        self.assertLess(helper.index("alarm(RoutingLease.hardLimitSeconds)"), helper.index("listener.resume()"))


if __name__ == "__main__":
    unittest.main()
