import unittest
from restore_membership import inspect_sources, inspect_symbols


class Membership(unittest.TestCase):
    original = ['/a/macOS/Helper/TunnelEngine.swift','/a/macOS/Helper/EngineProcess.swift']
    symbols = ['_$s14TopspotRouting12TunnelEngineC5start',
               '_$s14TopspotRouting11EngineChildC5spawn',
               '_$s14TopspotRouting13EngineProcessO3run',
               '_hev_socks5_tunnel_main_from_str']

    def test_positive(self):
        self.assertTrue(inspect_sources(self.original)[0])
        self.assertTrue(inspect_symbols(self.symbols)[0])
    def test_reference_only_and_duplicate(self):
        for lines in ([], self.original[:1], self.original+self.original[:1]):
            self.assertFalse(inspect_sources(lines)[0])
    def test_fixture_only_original_file_excluded(self):
        self.assertFalse(inspect_sources(self.original+['/a/Topspot/RoutingHelper/Tunnel.swift'])[0])
    def test_old_engine_cannot_remain_linked(self):
        self.assertFalse(inspect_symbols(self.symbols+['_$s14TopspotRouting11TrialTunnelO5start'])[0])
    def test_basename_only_not_enough(self):
        self.assertFalse(inspect_sources([x.split('/')[-1] for x in self.original])[0])
    def test_absent_link(self):
        for i in range(len(self.symbols)):
            self.assertFalse(inspect_symbols(self.symbols[:i]+self.symbols[i+1:])[0])
    def test_other_module_not_topspot(self):
        self.assertFalse(inspect_symbols([x.replace('TopspotRouting','UnrelatedModule') for x in self.symbols])[0])


if __name__ == '__main__':
    unittest.main()
