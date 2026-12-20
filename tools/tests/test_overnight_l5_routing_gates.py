"""Static release-wiring guards. Execute the separate fixtures for behavior."""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]


def text(relative):
    return (ROOT / relative).read_text()


class NativeRoutingWiring(unittest.TestCase):
    def test_default_leaves_native_routing_inert_and_app_sandbox_intact(self):
        project = text("Topspot.yml")
        config = text("Config/Topspot.xcconfig")
        self.assertRegex(project, r"com\.apple\.security\.app-sandbox:\s+true")
        self.assertIn("$(TOPSPOT_ROUTING_PROFILE)", project)
        self.assertNotRegex(config, r"(?m)^\s*TOPSPOT_ROUTING_PROFILE\s*=\s*TOPSPOT_NATIVE_ROUTING\s*$")
        self.assertNotRegex(project, r"SWIFT_ACTIVE_COMPILATION_CONDITIONS:.*\bTOPSPOT_NATIVE_ROUTING\b")
        daemon = text("Topspot/RoutingHelper/main.swift")
        self.assertRegex(daemon, r"(?s)#if TOPSPOT_NATIVE_ROUTING.*listener\.resume\(\).*#else\s+exit\(1\)")

    def test_service_registration_cannot_run_in_inert_build(self):
        client = text("Topspot/macOS/RoutingHelperClient.swift")
        prepare = client.split("func prepare()", 1)[1].split("static func openSettings", 1)[0]
        self.assertRegex(prepare, r"(?s)#if TOPSPOT_NATIVE_ROUTING.*try identity\(\).*\.register\(\).*#else\s+throw Failure\.unsupported")
        lifecycle = text("Packages/TopspotCore/Sources/TopspotCore/NativeRouteSession.swift")
        preflight = lifecycle.index("greeting")
        registration = lifecycle.index("Checking macOS helper registration.")
        self.assertLess(preflight, registration)

    def test_cleanup_is_independently_confirmed(self):
        app = text("Topspot/macOS/RouteTrial.swift")
        self.assertLess(app.index("NativeRouteRemoval.confirmed("), app.index("session.observedRestoration("))
        removal = text("Topspot/macOS/NativeRouteRemoval.swift")
        self.assertIn("if_nameindex()", removal)
        self.assertIn("SCDynamicStoreCopyKeyList", removal)

    def test_owner_watchdog_is_renewable_not_a_fixed_session_ceiling(self):
        daemon = text("Topspot/RoutingHelper/main.swift")
        self.assertIn("private let origin = ContinuousClock.now", daemon)
        self.assertNotIn("RoutingLease.hardLimitSeconds", daemon)
        self.assertIn("alarm(25)", daemon)
        self.assertGreaterEqual(len(re.findall(r"alarm\(RoutingOwnerLease\.timeout\)", daemon)), 2)


if __name__ == "__main__":
    unittest.main()
