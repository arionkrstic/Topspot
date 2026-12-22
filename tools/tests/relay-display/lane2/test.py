"""Check the production adapters; run the real portable policy when swiftc is installed."""
from pathlib import Path
import shutil
import sys
import subprocess
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
PIP = (ROOT / "Topspot/iOS/TrafficPiP.swift").read_text()


class TrafficMonitor(unittest.TestCase):
    def test_notifications_belong_to_one_player(self):
        self.assertNotIn("#selector(interrupted)", PIP)
        self.assertIn("interruptionNotification", PIP)
        self.assertIn("mediaServicesWereResetNotification", PIP)
        self.assertIn("removeObserver", PIP)
        self.assertIn("weak player", PIP)

    def test_late_start_can_be_stopped_even_if_not_current(self):
        callback = PIP.split("func pictureInPictureControllerDidStartPictureInPicture", 1)[1].split("\n    func ", 1)[0]
        self.assertIn("player.stopPictureInPicture()", callback)
        self.assertIn("lifetime.didStart()", callback)

    def test_graph_uses_fresh_snapshots_not_a_cached_rate(self):
        self.assertNotIn("gateway.traffic.value", PIP)
        self.assertIn("gateway.trafficMovieTotals()", PIP)

    def test_audio_restores_the_previous_configuration(self):
        self.assertIn("routeSharingPolicy", PIP)
        self.assertIn("audio.categoryOptions", PIP)
        self.assertIn("before.restore", PIP)

    @unittest.skipUnless(shutil.which("swiftc"), "swiftc not installed")
    def test_production_adapter_callbacks(self):
        subprocess.run([sys.executable, str(HERE / "adapter.py")], check=True)

    @unittest.skipUnless(shutil.which("swiftc"), "swiftc not installed")
    def test_production_policy(self):
        with tempfile.TemporaryDirectory() as temp:
            exe = str(Path(temp) / "checks")
            subprocess.run(["swiftc", str(ROOT / "Topspot/iOS/TrafficMovie.swift"), str(HERE / "main.swift"), "-o", exe], check=True)
            subprocess.run([exe], check=True)

if __name__ == "__main__":
    unittest.main()
