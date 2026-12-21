"""Run with python3 tools/tests/dns-startup/run.py after integrating verify()."""
from pathlib import Path
import shutil
import socket
import struct
import subprocess
import tempfile
import time

HERE = Path(__file__).resolve().parent
SOURCE = HERE.parents[2] / 'Topspot/RoutingHelper/NativeDNSVerification.swift'
SOA = b'\0\0\x06\0\x01'
A = b'\x07example\x03org\0\0\x01\0\x01'
RECORDS = {
    SOA: b'\x02ns\x04test\0\x04host\x04test\0' + struct.pack('!5I', 1, 600, 60, 3600, 60),
    A: bytes((93, 184, 216, 34))  # wire data only; no connection to this address,
}


def respond(query, mode, seen):
    question = query[12:]
    if query[4:12] != struct.pack('!4H', 1, 0, 0, 0) or question not in RECORDS:
        raise ValueError('expected a single root SOA or example.org A question')
    seen.append('SOA' if question == SOA else 'A')
    if mode == 'silent' or (mode == 'loss' and len(seen) == 1):
        return None
    # REFUSED for every question, or NOTIMP for SOA only.
    code = 5 if mode == 'refused' else 4 if mode == 'fallback' and question == SOA else 0
    if mode == 'servfail' or (mode == 'recover' and len(seen) <= 4):
        code = 2
    header = query[:2] + struct.pack('!5H', 0x8180 | code, 1, int(not code), 0, 0)
    if code:
        return header + question
    data = RECORDS[question]
    return header + question + b'\xc0\x0c' + question[-4:] + struct.pack('!IH', 60, len(data)) + data


def run(binary, mode, server='127.0.0.1'):
    if server not in ('127.0.0.1', '::1'):
        raise ValueError('fixture only allows loopback addresses')
    label = mode if server == '127.0.0.1' else f'{mode} [{server}]'
    family = socket.AF_INET6 if server == '::1' else socket.AF_INET
    seen = []
    expected = 'yes' if mode in ('loss', 'fallback', 'delayed', 'healthy', 'recover') else 'no'
    with socket.socket(family, socket.SOCK_DGRAM) as sock:
        if family == socket.AF_INET6:
            sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
        sock.bind((server, 0))
        sock.settimeout(0.05)
        port = sock.getsockname()[1]
        with subprocess.Popen([binary, str(port), expected, server]) as child:
            stop = time.monotonic() + 5
            try:
                while child.poll() is None:
                    if time.monotonic() >= stop:
                        raise SystemExit(f'{label}: verification hung')
                    try:
                        query, peer = sock.recvfrom(65535)
                    except socket.timeout:
                        continue
                    reply = respond(query, mode, seen)
                    if mode == 'delayed' and len(seen) == 1:
                        time.sleep(1.1)  # original single-resolver budget was one second
                    if reply is not None:
                        sock.sendto(reply, peer)
            finally:
                if child.poll() is None:
                    child.kill()
    if child.returncode or not seen or (mode == 'healthy' and seen != ['SOA']) or (mode == 'loss' and len(seen) < 2) or (
            mode == 'fallback' and not (seen[0] == 'SOA' and 'A' in seen)):
        raise SystemExit(f'{label}: FAIL (exit {child.returncode}, questions {seen[:10]})')
    print(f'{label}: PASS ({len(seen)} queries)', flush=True)


def main():
    if not shutil.which('swiftc'):
        raise SystemExit('dns-startup: swiftc required on PATH; no Swift tests ran')
    with tempfile.TemporaryDirectory() as tmp:
        portable = Path(tmp) / SOURCE.name
        binary = Path(tmp) / 'probe'
        # Omit only the trailing adapter that depends on the rest of the Mac helper.
        portable.write_text(SOURCE.read_text().split('\n#if os(macOS)\nextension NativeRouteCoexistence', 1)[0])
        subprocess.run(['swiftc', portable, HERE / 'main.swift', '-o', binary], check=True)
        for mode in ('recover', 'healthy', 'loss', 'fallback', 'delayed', 'refused', 'silent', 'servfail'):
            run(binary, mode)
        for mode in ('healthy', 'fallback', 'servfail'):
            run(binary, mode, '::1')


if __name__ == '__main__':
    main()
