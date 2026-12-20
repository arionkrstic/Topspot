import importlib.util
import json
from pathlib import Path
import unittest

spec = importlib.util.spec_from_file_location("mac_compare", Path(__file__).resolve().parents[1] / "compare-mac-network.py")
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)

ROUTE = """Routing tables

Internet:
Destination        Gateway            Flags               Netif Expire
default            192.0.2.1          UGScg                 en1
198.51.100/24      link#9             UCS                 utun7
192.0.2.102        a:b:c:d:e:f        UHLWIir               en1   1036
"""
DNS = """DNS configuration
resolver #1
 nameserver[0] : 192.0.2.1
 reach : 0x00000002 (Reachable)
DNS configuration (for scoped queries)
resolver #1
 domain : private.test
 nameserver[0] : 192.0.2.42
 if_index : 7 (utun7)
 order : 101000
 flags : Scoped, Request A records
"""
PROXY = """<dictionary> {
  HTTPEnable : 0
  ExceptionsList : <array> {
    0 : *.private.test
  }
}"""


def input_map():
    return dict(zip(m.COMMANDS, [ROUTE, ROUTE.replace("Internet:", "Internet6:"),
                                DNS, PROXY]))


def capture(key, entries):
    commands = {v: entries.get(k) for k, v in m.COMMANDS.items()}
    return m.snapshot(key, commands.get)


class CompareTests(unittest.TestCase):
    def test_no_io_or_cleartext_in_result(self):
        raw = input_map()
        a = capture(b"one", raw)
        self.assertTrue(all(isinstance(v, bytes) and len(v) == 32 for v in a.values()))
        self.assertNotEqual(a, capture(b"two", raw))
        results = m.compare(a, capture(b"one", raw))
        self.assertEqual(set(results.values()), {"unchanged"})
        for token in ("192.0.2", "private.test", "utun7", "link#9", "a:b:c"):
            self.assertNotIn(token, json.dumps(results))

    def test_routes_compare_ownership_relevant_evidence_not_cached_neighbors(self):
        base = m.normalize("ipv4_routes", ROUTE)
        self.assertEqual(base, m.normalize("ipv4_routes", ROUTE.replace("1036", "2").replace("a:b:c:d:e:f", "other")))
        for source, different in [("utun7", "utun8"), ("198.51.100/24","198.51.100/25"),
                                  ("192.0.2.1 ", "192.0.2.7 "), ("UGScg","UGScIg")]:
            self.assertNotEqual(base, m.normalize("ipv4_routes", ROUTE.replace(source, different)))

    def test_split_dns_and_proxy(self):
        base = capture(b"one", input_map())
        for field, old, new in [("resolver_policy","private.test","other.test"),
                                ("resolver_policy","0.2.42","0.2.43"),("resolver_policy","101000","201000"),
                                ("proxy_policy","HTTPEnable : 0","HTTPEnable : 1")]:
            raw = input_map(); raw[field] = raw[field].replace(old, new)
            result = m.compare(base, capture(b"one", raw))
            self.assertEqual(result[field], "changed")
            self.assertTrue(all(v == "unchanged" for k,v in result.items() if k != field))
        raw = input_map(); raw["resolver_policy"] = DNS.replace("0x00000002 (Reachable)", "0 (unreachable)")
        self.assertEqual(set(m.compare(base, capture(b"one", raw)).values()), {"unchanged"})

    def test_rollback_can_hide_transient_vpn_and_split_dns_loss(self):
        base = capture(b"one", input_map())
        running = input_map()
        running["ipv4_routes"] = ROUTE.replace("198.51.100/24      link#9             UCS                 utun7\n", "")
        running["resolver_policy"] = DNS.split("DNS configuration (for scoped queries)")[0]
        running["proxy_policy"] = None
        result = m.report(base, base, capture(b"one", running))
        self.assertEqual(result["during_observations"],
                         dict(ipv4_routes="changed", ipv6_routes="unchanged",
                              resolver_policy="changed", proxy_policy="unknown"))
        self.assertEqual(set(result["observations"].values()), {"unchanged"})
        self.assertFalse(result["restoration_proven"])
        self.assertNotIn("during_observations", m.report(base, base))
        for private in ("utun7", "private.test", "192.0.2.42"):
            self.assertNotIn(private, json.dumps(result))

    def test_failed_or_malformed_is_unknown_even_on_both_sides(self):
        for key, value in [("ipv4_routes",ROUTE.replace("Flags","Unknown")),
                           ("ipv4_routes",ROUTE+"bad row"),("ipv4_routes", None),
                           ("ipv6_routes",ROUTE),("resolver_policy","No DNS configuration available"),
                           ("resolver_policy", "DNS configuration\nresolver #1\nwrong"),
                           ("proxy_policy", "<dictionary> {\n bad"),("proxy_policy","<dictionary> {\n bad\n}"),
                           ("proxy_policy","<dictionary> {\n a : <array> {\n}"),
                           ("proxy_policy","x"*(m.LIMIT+1))]:
            raw = input_map(); raw[key]=value
            a = capture(b"one", raw)
            self.assertEqual(m.compare(a,a)[key],"unknown")


if __name__ == "__main__": unittest.main()
