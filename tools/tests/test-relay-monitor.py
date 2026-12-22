"""Build-contract tests. No radios, audio or interfaces are activated."""
from pathlib import Path
import unittest
root = Path(__file__).resolve().parents[2]
class Relay(unittest.TestCase):
    def test_direct_only(self):
        regular = (root/'Topspot.yml').read_text()
        direct = (root/'TopspotDirect.yml').read_text()
        self.assertTrue('UIBackgroundModes: [bluetooth-peripheral]' in regular)
        self.assertTrue('TOPSPOT_TRAFFIC_PIP' in direct and 'audio' in direct)
    def test_video_and_music(self):
        code = ''.join(p.read_text() for p in (root/'Topspot/iOS').glob('*.swift'))
        self.assertTrue('AVSampleBufferDisplayLayer' in code and '.mixWithOthers' in code)
        self.assertFalse(any(x in code for x in ['AVAudioPlayer(', '.duckOthers', 'AVAudioEngine(', '.playAndRecord']))
        self.assertTrue('restoreUserInterfaceForPictureInPictureStopWithCompletionHandler' in code)
    def test_avkit_callbacks_and_timing(self):
        code = (root/'Topspot/iOS/TrafficPiP.swift').read_text()
        self.assertIn('completion completionHandler: @escaping @Sendable () -> Void', code)
        self.assertIn('completion: @escaping @Sendable (Bool) -> Void', code)
        self.assertIn('canStartPictureInPictureAutomaticallyFromInline = false', code)
        self.assertIn('mixWithOthers', code[:code.index('audio.setActive(true)')])
        self.assertIn('try? audio.setActive(false)', code)
    def test_no_privileged_link_in_normal_builds(self):
        flag = 'TOPSPOT_EXPERIMENTAL_VPN_LINK'
        for spec in ['Topspot.yml','TopspotDirect.yml']:
            self.assertNotIn(flag, (root/spec).read_text())
        for file, token in [('main.swift', 'VPNLinkLease.flag'),
                            ('VPNLinkLease.swift', 'final class VPNLinkLease'),
                            ('PassthroughRouteEngineAdapter.swift','VPNLinkLease.start(overlay: overlay, index: index)')]:
            code = (root/'Topspot/RoutingHelper'/file).read_text().split(token)[0]
            self.assertIn(flag, code.split('#if')[-1].splitlines()[0], file)
            self.assertNotIn('#endif',code.split('#if')[-1],file)
    def test_background_measurement_is_passive(self):
        ios = root/'Topspot/iOS'
        code = (ios/'GatewayController.swift').read_text()
        view = (ios/'GatewayView.swift').read_text()
        self.assertIn('gateway.lastBackgroundTraffic', view)
        returned = code.split('func returnedToForeground()',1)[1].split('// MARK:',1)[0]
        self.assertLess(returned.index('backgroundTraffic = nil'), returned.index('sample()'))
        sample = code.split('private func sample()',1)[1].split('meter.record(snapshot)',1)[0]
        self.assertIn('applicationState == .background', sample)
        self.assertIn('isProtectedDataAvailable', sample)
        self.assertIn('finishing: finishing != nil',sample)
        self.assertNotIn('Timer', (ios/'BackgroundTraffic.swift').read_text())
        self.assertIn('isPictureInPictureSuspended', (ios/'TrafficPiP.swift').read_text())
    def test_pip_teardown(self):
        ios = root/'Topspot/iOS'
        code = (ios/'TrafficPiP.swift').read_text()
        stop = code.split('func stop()',1)[1].split('private func releaseAudio()',1)[0]
        self.assertLess(stop.index('releaseAudio()'), stop.index('player.stopPictureInPicture()'))
        self.assertIn('self.pip === player', stop)
        view = (ios/'GatewayView.swift').read_text()
        turnover = view.split('.onChange(of: gateway.pocketConnection)', 1)[1].split('.onOpenURL', 1)[0]
        self.assertIn('origin != live { stopMonitor() }', turnover)
        self.assertIn('running ? liveConnectionID : nil', view)
        self.assertIn('audio.category == .playback',code)
    def test_vpn_wiring(self):
        code = (root/'Topspot/RoutingHelper/PassthroughRouteEngineAdapter.swift').read_text()
        self.assertTrue('VPNLinkLease' in code and 'vpnLink?.stop()' in code)
        self.assertLess(code.index('VPNLinkLease.start'),code.index('try PassthroughStartupChecks.run'))
if __name__ == '__main__': unittest.main()
