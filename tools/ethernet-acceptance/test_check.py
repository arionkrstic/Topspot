import copy
import json
from pathlib import Path
import subprocess
import sys
import unittest

# This is an invented trace exercising the checker; it is never device evidence.
HERE = Path(__file__).resolve().parent
CHECK = HERE / "check.py"


def fixture(transport="ble"):
    env = dict(wifi_radio_on=True, associated_ap=False, personal_hotspot=False,
               system_proxy=False, test_transport=transport, tailscale="off")
    pre = dict(owner_routes="absent", owner_dns="absent", split_dns="baseline",
               other_vpn="baseline", default_route="baseline", proxy="baseline")

    def event(ms, **payload):
        return dict(ms=ms, epoch=1, **payload)

    return dict(schema=2, run="fixture", conditions=env,
        pre=pre, pair=event(100, authenticated=True, protocol="existing-authenticated",
                            underlay=transport),
        service=event(120, owner_receipt=True, provider="ethernet",
                      kernel_link="ethernet", settings_presentation="vpn",
                      frame_input=1, frame_output=1, stack_termination="mac",
                      scoped_settings=True),
        dns=event(125, system_api=True, fresh_name=True, controlled_answer=True,
                  resolver_policy="public-approved", attributed=True,
                  resolver_location="mac", split_dns_preserved=True,
                  private_names_sent_to_unapproved_resolver=False),
        relay=event(135, flow_ordinal=2, underlay=transport, protocol="socks-connect",
                    same_owned_session=True, phone_admission_observed=True,
                    boundary_observed=True, raw_frames_on_wire=0,
                    frame_to_flow_correlated=True, flow_to_frame_correlated=True),
        fetch=event(140, flow_ordinal=2, app="ordinary", proxy_override=False,
                    attributed=True, expected_bytes=577, received_bytes=577,
                    digest_matches=True, fresh_challenge=True, cache_bypassed=True,
                    phone_correlated=True, phone_path="cellular",
                    cellular_evidence_independent=True, ordinary_mac_egress_excluded=True),
        stop=event(145, owner_stopped=True, stack_stopped=True, flows_retired=True),
        restored=event(150, owner_receipt_retired=True, topology=copy.deepcopy(pre)))

def cli(doc, raw=False):
    return subprocess.run([sys.executable, "-B", str(CHECK)],
                          input=doc if raw else json.dumps(doc),
                          text=True, capture_output=True)


class Checks(unittest.TestCase):
    def test_fixture_never_prints_device_pass(self):
        r = cli(fixture())
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("synthetic", r.stdout)
        self.assertNotIn("device pass", r.stdout.lower())

    def test_unrun_future_phases_dont_hide_initial_failure(self):
        d=fixture(); del d["relay"],d["fetch"],d["stop"],d["restored"]
        d["dns"]["attributed"]=False
        self.assertIn("dns:",cli(d).stdout)
        d["dns"]["attributed"]=True
        self.assertIn("relay: no observation",cli(d).stdout)

    def test_reports_first_boundary(self):
        for group,key,bad,gate in [
            ("conditions","system_proxy",True,"conditions"),
            ("pair","protocol","custom-frame-mux","pair"),
            ("pair","underlay","usb","pair"),
            ("service","owner_receipt",False,"service"),
            ("service","stack_termination","phone","service"),
            ("service","scoped_settings",False,"service"),
            ("service","kernel_link","utun","service"),
            ("service","frame_output",0,"service"),
            ("service","settings_presentation","unknown","service"),
            ("dns","resolver_policy","unknown","dns"),
            ("dns","system_api",False,"dns"),
            ("dns","attributed",False,"dns"),
            ("dns","resolver_location","phone","dns"),
            ("dns","split_dns_preserved",False,"dns"),
            ("dns","private_names_sent_to_unapproved_resolver",True,"dns"),
            ("relay","phone_admission_observed",False,"relay"),
            ("relay","protocol","raw-ethernet","relay"),
            ("relay","underlay","usb","relay"),
            ("relay","same_owned_session",False,"relay"),
            ("relay","boundary_observed",False,"relay"),
            ("relay","raw_frames_on_wire",1,"relay"),
            ("relay","raw_frames_on_wire",False,"relay"),
            ("relay","frame_to_flow_correlated",False,"relay"),
            ("relay","flow_to_frame_correlated",False,"relay"),
            ("fetch","app","socks-script","fetch"),
            ("fetch","proxy_override",True,"fetch"),
            ("fetch","phone_path","unknown","fetch"),
            ("fetch","cellular_evidence_independent",False,"fetch"),
            ("fetch","phone_correlated",False,"fetch"),
            ("fetch","received_bytes",576,"fetch"),
            ("fetch","fresh_challenge",False,"fetch"),
            ("fetch","ordinary_mac_egress_excluded",False,"fetch"),
            ("stop","owner_stopped",False,"stop"),
            ("stop","stack_stopped",False,"stop"),
            ("stop","flows_retired",False,"stop"),
            ("restored","owner_receipt_retired",False,"restored")]:
            with self.subTest(group=group,key=key):
                d=fixture(); d[group][key]=bad
                r=cli(d); self.assertEqual(r.returncode, 1)
                self.assertIn(gate, r.stdout)

    def test_wrong_epoch_out_of_order_and_reuse(self):
        for key,value in [("epoch",2),("ms",134),("epoch",True),("flow_ordinal",1),("flow_ordinal",True)]:
            d=fixture(); d["fetch"][key]=value
            r=cli(d); self.assertEqual(r.returncode,1)
            self.assertIn("fetch",r.stdout)

    def test_unknown_or_changed_cleanup_never_passes(self):
        for key,value in [("other_vpn","changed"),("default_route","unknown"),
                          ("split_dns","changed"),("owner_routes","present"),("owner_dns","present")]:
            d=fixture(); d["restored"]["topology"][key]=value
            self.assertEqual(cli(d).returncode,1)

    def test_diagnostic_only_and_invalid_inputs(self):
        for v in [False,[],{},None,"topspot"]:
            self.assertNotEqual(cli(v).returncode,0)
        for text in ["{", '{"schema":2,"schema":2}', '{"schema":NaN}'," " * 40000]:
            r=cli(text,True); self.assertNotEqual(r.returncode,0)
            self.assertNotIn("Traceback",r.stderr)
        d=fixture(); d["fetch"]["raw_destination"]="SECRET-MARKER"
        r=cli(d); self.assertNotEqual(r.returncode,0)
        self.assertNotIn("SECRET-MARKER", r.stdout+r.stderr)

    def test_each_positive_transport_case_and_observed_vpn_settings(self):
        for t in ["ble","peer-wifi","usb"]:
            d=fixture(t); d["run"]="attended"
            r = cli(d)
            self.assertEqual(r.returncode, 0)
            self.assertIn("manual review", r.stdout)
            self.assertIn("not independently authenticated", r.stdout)
        d=fixture(); d["service"]["provider"]="packet-tunnel"
        self.assertEqual(cli(d).returncode,1)

    def test_legacy_or_unattributed_boundary_cannot_pass(self):
        d = fixture(); d["schema"] = 1
        self.assertEqual((cli(d).returncode, cli(d).stdout.strip()), (1, "record: schema"))
        d = fixture(); del d["relay"]["boundary_observed"]
        self.assertIn("relay: incorrect or missing fields", cli(d).stdout)
        d = fixture(); d["relay"]["epoch"] = 9
        self.assertIn("relay: session changed", cli(d).stdout)
        d = fixture(); d["relay"]["wire_capture"] = "SECRET-FRAME-FIXTURE"
        r = cli(d)
        self.assertEqual(r.returncode, 1)
        self.assertNotIn("SECRET-FRAME-FIXTURE", r.stdout + r.stderr)


if __name__ == "__main__": unittest.main()
