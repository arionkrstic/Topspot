#!/usr/bin/env python3
"""Real production policy, fixture-only route tables, DNS socket bound strictly to loopback."""
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import threading

ROOT = Path(__file__).resolve().parent.parent
S = ROOT/'Topspot/RoutingHelper'
with tempfile.TemporaryDirectory() as tmp, socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp:
    binary = Path(tmp)/'coexistence'
    subprocess.run(['swiftc',str(ROOT/'Packages/PassthroughCore/Sources/HelperLogic/Routes.swift'),
                    *(str(S/x) for x in ('NativeRouteCoexistence.swift','NativeRouteInventory.swift','NativeDNSVerification.swift','VPNLinkLease.swift')),
                    str(ROOT/'Topspot/macOS/NativeRouteRemoval.swift'), str(ROOT/'tools/native-coexistence-fixtures/main.swift'),'-o',str(binary)],check=True)
    udp.bind(('127.0.0.1',0))
    udp.settimeout(7)
    received = []
    def answer():
        for ok in (True,False):
            q, peer = udp.recvfrom(512)
            assert peer[0] == '127.0.0.1' and q[2:] == bytes.fromhex('010000010000000000000000060001')
            received.append(len(q))
            rdata = b'\x01a\x00\x01b\x00' + bytes(20)
            a = (q[:2] + bytes.fromhex('81800001000100000000') + q[12:] +
                 bytes.fromhex('c00c0006000100000001') + len(rdata).to_bytes(2,'big') + rdata
                 if ok else q[:2] + bytes.fromhex('81850001000000000000') + q[12:])
            udp.sendto(a,peer)
    t = threading.Thread(target=answer,daemon=True)
    t.start()
    env = {**os.environ,'TOPSPOT_FIXTURE_PORT':str(udp.getsockname()[1])}
    subprocess.run([str(binary)],env=env,check=True,timeout=10)
    t.join(2)
    assert received == [17,17]
