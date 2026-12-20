"""Exercise real loopback sockets against the production Mac proxy, mux and SOCKS server."""
import concurrent.futures
import contextlib
import hashlib
import http.server
import os
import random
import selectors
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

FIX = Path(__file__).resolve().parent
ROOT = FIX.parents[2]
BODY = bytes(range(256)) * 2048 + b'body-end'
DIGEST = hashlib.sha256(BODY).digest()


def exact(sock, n):
    data = bytearray()
    while len(data) < n:
        chunk = sock.recv(n - len(data))
        if not chunk:
            raise AssertionError(f"EOF after {len(data)} of {n} expected bytes")
        data += chunk
    return bytes(data)


class Origin(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        try:
            size = int(self.headers.get('Content-Length', ''))
        except ValueError:
            size = -1
        if self.path != '/echo' or not 0 <= size <= 768*1024 + 64:
            self.send_error(400); return
        payload = self.rfile.read(size)
        if len(payload) != size:
            self.send_error(400); return
        self.send_response(200); self.send_header('Content-Length', str(size)); self.end_headers()
        self.wfile.write(payload)

    def do_GET(self):
        self.send_response(200)
        self.send_header('Content-Length', str(len(BODY)))
        self.end_headers()
        self.wfile.write(BODY)


@contextlib.contextmanager
def fixture(exe, mode, origin_port=0):
    with socket.socket() as lease:
        lease.bind(('127.0.0.1', 0))
        port = lease.getsockname()[1]
    proc = subprocess.Popen([str(exe), str(port), mode, str(origin_port)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    try:
        with selectors.DefaultSelector() as selector:
            selector.register(proc.stdout, selectors.EVENT_READ)
            if not selector.select(8) or proc.stdout.readline().strip() != 'READY':
                raise RuntimeError(f'{mode} fixture did not report a ready bind')
        yield port, proc
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
        proc.stdout.close()
        proc.stdin.close()


def refuse_other_origin(port):
    # A second socket owned solely by this test; never use another local
    # service or external destination to evaluate the harness boundary.
    with socket.socket() as bait, socket.create_connection(('127.0.0.1', port), timeout=3) as client:
        bait.bind(('127.0.0.1', 0)); bait.listen(1)
        client.sendall(bytes([5, 1, 0]))
        assert exact(client, 2) == bytes([5, 0])
        target = b'\x05\x01\x00\x01\x7f\x00\x00\x01' + struct.pack('!H', bait.getsockname()[1])
        client.sendall(target)
        try:
            assert not client.recv(1), 'fixture allowed an unapproved target'
        except ConnectionResetError:
            pass
        bait.settimeout(.08)
        try:
            incoming, _ = bait.accept()
        except socket.timeout:
            return
        with incoming:
            raise AssertionError('test gateway reached a non-allowlisted origin')


def fetch(port, origin, *, split=False, idle=False):
    request = b'\x05\x01\x00\x01\x7f\x00\x00\x01' + struct.pack('!H', origin)
    with socket.create_connection(('127.0.0.1', port), timeout=5) as sock:
        if split:
            for b in b'\x05\x01\x00':
                sock.sendall(bytes([b]))
                time.sleep(.01)
            assert exact(sock, 2) == b'\x05\x00'
            sock.sendall(request)
        else:
            sock.sendall(b'\x05\x01\x00' + request)
            assert exact(sock, 2) == b'\x05\x00'
        reply = exact(sock, 4)
        assert reply[:3] == b'\x05\x00\x00', 'CONNECT rejected'
        n = {1: 4, 4: 16}.get(reply[3])
        if n is None:
            assert reply[3] == 3
            n = exact(sock, 1)[0]
        exact(sock, n + 2)
        if idle:
            # The initial-method watchdog must NOT kill established idle streams.
            time.sleep(1.2)
        sock.sendall(b'GET /fixture HTTP/1.0\r\nHost: localhost\r\n\r\n')
        with sock.makefile('rb') as response:
            assert response.readline().split()[1] == b'200'
            while True:
                line = response.readline()
                assert line, 'EOF in response headers'
                if line == b'\r\n':
                    break
            assert hashlib.sha256(response.read()).digest() == DIGEST


def echo(port, origin, seed):
    """Pipelined client: deterministic split points, bidirectional payload,
    backpressure and explicit TCP half-close before reading the echo."""
    r = random.Random(seed)
    payload = r.randbytes(768 * 1024 + seed % 61)
    header = (f'POST /echo HTTP/1.0\r\nHost: localhost\r\nContent-Length: {len(payload)}\r\n\r\n').encode()
    prelude = bytes([5, 1, 0, 5, 1, 0, 1, 127, 0, 0, 1]) + struct.pack('!H', origin)
    wire = memoryview(prelude + header + payload)
    with socket.create_connection(('127.0.0.1', port), timeout=8) as sock:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 32768)
        # Force small splits around both protocol boundaries; larger nonuniform
        # chunks afterwards cross mux frame and credit-window boundaries.
        n = 0
        while n < len(wire):
            size = r.randrange(1, 6) if n < len(prelude) + 3 else r.randrange(1, 24577)
            sock.sendall(wire[n:n+size]); n += size
        sock.shutdown(socket.SHUT_WR)
        assert exact(sock, 2) == bytes([5, 0])
        reply = exact(sock, 4)
        assert reply == bytes([5, 0, 0, 1]), f'unexpected CONNECT reply: {reply[:3]!r}'
        exact(sock, 6)
        time.sleep(.04)
        with sock.makefile('rb') as response:
            assert response.readline().split()[1] == b'200'
            while True:
                h = response.readline()
                assert h, 'incomplete echo headers'
                if h == b'\r\n': break
            digest = hashlib.sha256()
            received = 0
            while chunk := response.read(r.randrange(1024, 10241)):
                digest.update(chunk); received += len(chunk)
                if received < 65536: time.sleep(.001)
            assert received == len(payload) and digest.digest() == hashlib.sha256(payload).digest()


def negative(exe, mode):
    with fixture(exe, mode) as (port, _), socket.create_connection(('127.0.0.1', port), timeout=3) as sock:
        start = time.monotonic()
        seen = bytearray()
        try:
            sock.sendall(b'\x05\x01\x00')
            while chunk := sock.recv(2):
                seen += chunk
                if len(seen) >= 2:
                    raise AssertionError('received a fabricated complete method selection')
        except (ConnectionResetError, BrokenPipeError):
            pass  # EOF or reset is valid; timeout is NOT.
        assert bytes(seen) == (b'\x05' if mode == 'partial' else b''), (mode, len(seen))
        elapsed = time.monotonic() - start
        # Suspension must fail before even the ordinary (500 ms fixture) watchdog.
        # Scheduler jitter can exceed 500 ms, so don't confuse time with causality.
        assert elapsed < 2.5, f'{mode} took {elapsed:.2f}s to close'
        print(f'PASS {mode}: prompt close ({elapsed:.3f}s), no local success')


def build(dest):
    src = dest / 'Sources'
    probe = src / 'Probe'
    probe.mkdir(parents=True)
    shutil.copy2(FIX / 'Package.swift', dest)
    for source in ['CResolv', 'PassthroughCore']:
        shutil.copytree(ROOT / 'Packages/PassthroughCore/Sources' / source, src / source)
    shutil.copytree(ROOT / 'Packages/TopspotCore/Sources/TopspotCore', src / 'TopspotCore')
    for source in [FIX / 'main.swift', ROOT / 'Topspot/macOS/LocalProxy.swift',
                   ROOT / 'Topspot/macOS/LoopbackProxyListener.swift', ROOT / 'Topspot/Shared/ResumeBridge.swift']:
        shutil.copy2(source, probe)
    cmd = ['xcrun', 'swift', 'build', '--package-path', str(dest), '-j', '2']
    if os.environ.get('TOPSPOT_TEST_BASELINE') == '1':
        cmd += ['-Xswiftc', '-DFIXTURE_BASELINE']
    subprocess.run(cmd + ['--product', 'Probe'], check=True, timeout=300)
    path = subprocess.check_output(cmd + ['--show-bin-path'], text=True).strip()
    return Path(path) / 'Probe'


if __name__ == '__main__':
    if sys.platform != 'darwin':
        print('SKIP: macOS Network.framework required', file=sys.stderr)
        sys.exit(77)
    with tempfile.TemporaryDirectory(prefix='topspot-proxy-roundtrip-') as tmp:
        exe = build(Path(tmp))
        with http.server.ThreadingHTTPServer(('127.0.0.1', 0), Origin) as origin, fixture(exe, 'healthy', origin.server_port) as (port, process):
            threading.Thread(target=origin.serve_forever, daemon=True).start()
            try:
                origin_port = origin.server_port
                fetch(port, origin_port, split=True, idle=True)
                with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
                    list(pool.map(lambda _: fetch(port, origin_port), range(8)))
                    list(pool.map(lambda seed: echo(port, origin_port, seed), [31, 197, 4091]))
            finally:
                origin.shutdown()
            if os.environ.get('TOPSPOT_TEST_BASELINE') != '1':
                process.stdin.write('PHASES\n'); process.stdin.flush()
                with selectors.DefaultSelector() as selector:
                    selector.register(process.stdout, selectors.EVENT_READ)
                    assert selector.select(3), 'phase snapshot timed out'
                    assert process.stdout.readline().strip() == 'MATCHED 12', 'gateway/Mac stages failed to match'
                print('PASS 12 matched Mac admissions, gateway reads and gateway writes')
            refuse_other_origin(port)
            print('PASS fixture egress restricted to its single controlled origin')
            print(f'PASS nine local HTTP downloads of {len(BODY)} bytes; three seeded bidirectional 768 KiB echoes, half-close and EOF')
        for mode in ('suspended', 'stalled', 'partial'):
            negative(exe, mode)
