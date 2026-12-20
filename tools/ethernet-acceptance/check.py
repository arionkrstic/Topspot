#!/usr/bin/env python3
"""Offline completeness checker for the native Ethernet attended checklist.

Reads one small JSON object from stdin. No network, subprocess, logging, live
settings reads, or output files. A structurally complete record is not proof.
"""
import json
import sys

LIMIT = 32768
PHASES = ("pair", "service", "dns", "relay", "fetch", "stop", "restored")
TRANSPORTS = ("ble", "peer-wifi", "usb")
TOPOLOGY = dict(owner_routes="absent", owner_dns="absent", split_dns="baseline",
                other_vpn="baseline", default_route="baseline", proxy="baseline")


class Missing(Exception):
    """Fixed gate/reason only; never echo input keys, values, or destinations."""


def require(ok, gate, reason):
    if not ok:
        raise Missing(gate + ": " + reason)


def shape(d, keys, gate):
    require(type(d) is dict and set(d) == set(keys), gate, "incorrect or missing fields")


def integer(x, lo=0):
    return type(x) is int and lo <= x <= 2**53-1


def expect(d, pairs, gate):
    for k, value in pairs.items():
        require(type(d.get(k)) is type(value) and d[k] == value, gate, k)


def assess(d):
    require(type(d) is dict and {"schema","run","conditions","pre"} <= set(d)
            <= {"schema","run","conditions","pre",*PHASES}, "record", "unexpected or missing fields")
    expect(d, {"schema": 2}, "record")
    require(d["run"] in ("fixture", "attended"), "record", "unknown evidence kind")
    c = d["conditions"]
    shape(c, ("wifi_radio_on", "associated_ap", "personal_hotspot", "system_proxy",
              "test_transport", "tailscale"), "conditions")
    expect(c, dict(wifi_radio_on=True, associated_ap=False, personal_hotspot=False,
                   system_proxy=False), "conditions")
    require(c["test_transport"] in TRANSPORTS, "conditions", "transport")
    require(c["tailscale"] in ("off","on-split","on-exit"), "conditions", "Tailscale state")
    shape(d["pre"], TOPOLOGY, "pre"); expect(d["pre"],TOPOLOGY,"pre")
    last = -1
    epoch = None
    flow_ordinal = None
    for gate in PHASES:
        require(gate in d, gate, "no observation")
        phase = d[gate]
        fields = {
            "pair": ("authenticated", "protocol", "underlay"),
            "service": ("owner_receipt", "provider", "kernel_link", "settings_presentation",
                        "frame_input", "frame_output", "stack_termination", "scoped_settings"),
            "dns": ("system_api", "fresh_name", "controlled_answer", "resolver_policy",
                    "attributed", "resolver_location", "split_dns_preserved",
                    "private_names_sent_to_unapproved_resolver"),
            "relay": ("flow_ordinal", "underlay", "protocol", "same_owned_session",
                      "phone_admission_observed", "boundary_observed", "raw_frames_on_wire",
                      "frame_to_flow_correlated", "flow_to_frame_correlated"),
            "fetch": ("flow_ordinal", "app", "proxy_override", "attributed", "expected_bytes",
                      "received_bytes", "digest_matches", "fresh_challenge", "cache_bypassed",
                      "phone_correlated", "phone_path", "cellular_evidence_independent",
                      "ordinary_mac_egress_excluded"),
            "stop": ("owner_stopped", "stack_stopped", "flows_retired"),
            "restored": ("owner_receipt_retired", "topology"),
        }[gate]
        shape(phase, ("ms", "epoch", *fields), gate)
        require(integer(phase["ms"]) and phase["ms"] >= last, gate, "event order")
        last = phase["ms"]
        require(integer(phase["epoch"], 1), gate, "session identity")
        if epoch is None:
            epoch = phase["epoch"]
        require(phase["epoch"] == epoch, gate, "session changed")
        if gate == "pair":
            expect(phase, dict(authenticated=True, protocol="existing-authenticated",
                               underlay=c["test_transport"]), gate)
        elif gate == "service":
            expect(phase, dict(owner_receipt=True, provider="ethernet", kernel_link="ethernet",
                               stack_termination="mac", scoped_settings=True), gate)
            require(phase["settings_presentation"] in ("network-service", "vpn", "both", "not-listed"),
                    gate, "settings not observed")
            require(integer(phase["frame_input"], 1) and integer(phase["frame_output"], 1),
                    gate, "bidirectional frames")
        elif gate == "dns":
            expect(phase, dict(system_api=True, fresh_name=True, controlled_answer=True,
                               attributed=True, resolver_location="mac", split_dns_preserved=True,
                               private_names_sent_to_unapproved_resolver=False), gate)
            require(phase["resolver_policy"] in ("public-approved", "device-only"), gate, "resolver policy")
        elif gate == "relay":
            expect(phase, dict(underlay=c["test_transport"], protocol="socks-connect",
                               same_owned_session=True, phone_admission_observed=True,
                               boundary_observed=True, raw_frames_on_wire=0,
                               frame_to_flow_correlated=True, flow_to_frame_correlated=True), gate)
            require(integer(phase["flow_ordinal"], 1), gate, "flow identity")
            flow_ordinal = phase["flow_ordinal"]
        elif gate == "fetch":
            expect(phase, dict(flow_ordinal=flow_ordinal, app="ordinary", proxy_override=False,
                               attributed=True, digest_matches=True, fresh_challenge=True,
                               cache_bypassed=True, phone_correlated=True, phone_path="cellular",
                               cellular_evidence_independent=True, ordinary_mac_egress_excluded=True), gate)
            require(integer(phase["expected_bytes"], 1) and integer(phase["received_bytes"], 1)
                    and phase["received_bytes"] == phase["expected_bytes"], gate, "object length")
        elif gate == "stop":
            expect(phase, dict(owner_stopped=True, stack_stopped=True, flows_retired=True), gate)
        else:
            expect(phase, dict(owner_receipt_retired=True), gate)
            shape(phase["topology"], TOPOLOGY, gate)
            expect(phase["topology"], TOPOLOGY, gate)
    return ("synthetic checklist complete; no physical result" if d["run"]=="fixture" else
            "attended checklist complete for manual review; observations not independently authenticated")


def unique(pairs):
    out={}
    for k,v in pairs:
        if k in out: raise ValueError()
        out[k]=v
    return out


def invalid_constant(_):
    raise ValueError()


def main():
    data=sys.stdin.buffer.read(LIMIT+1)
    if len(data)>LIMIT:
        print("record: exceeds size bound")
        return 2
    try:
        doc=json.loads(data,object_pairs_hook=unique, parse_constant=invalid_constant)
        print(assess(doc))
    except Missing as e:
        print(str(e)); return 1
    except (ValueError,TypeError,RecursionError,UnicodeError):
        print("record: invalid JSON"); return 2
    return 0


if __name__=="__main__":
    raise SystemExit(main())
