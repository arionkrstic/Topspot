"""Upload backpressure, isolation, byte order and EOF on Linux loopback.

Reuses the confined CONNECT build from test-linux.py: production LocalProxy,
Splice, both Muxes, RecordByteStream and the SOCKS5 CONNECT parser and pumps.
The socket adapter is a Linux stand-in, so this says nothing about when Apple's
Network.framework reports contentProcessed, cellular, latency or throughput.
"""
import concurrent.futures
import hashlib
import pathlib
import random
import runpy
import select
import shutil
import socket
import struct
import sys
import tempfile
import time

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
# User-space allowance for one stream: Splice chunk, mux window and queued
# remainder, phone receive buffer and pump chunk. Generous, but not unbounded.
RELAY_ALLOWANCE = 1024 * 1024


def kernel_max(name):
    return int(pathlib.Path(f'/proc/sys/net/ipv4/{name}').read_text().split()[2])


def fill(sock, payload, *, quiet=1.0, limit=90):
    """Send until no byte is accepted for `quiet` seconds; return the count."""
    view, sent = memoryview(payload), 0
    sock.setblocking(False)
    started = last = time.monotonic()
    while time.monotonic() - last < quiet:
        assert time.monotonic() - started < limit, 'upload never settled'
        if not select.select([], [sock], [], .1)[1]:
            continue
        try:
            sent += sock.send(view[sent:sent + 65536])
        except BlockingIOError:
            continue
        last = time.monotonic()
        assert sent < len(view), 'relay took the whole upload while the origin read nothing'
    return sent


def finish(sock, rest):
    sock.settimeout(90)
    sock.sendall(rest)
    sock.shutdown(socket.SHUT_WR)


def drain(conn):
    """Read to EOF. Returns (length, digest), so early EOF or reordering shows."""
    digest, count = hashlib.sha256(), 0
    while chunk := conn.recv(65536):
        digest.update(chunk)
        count += len(chunk)
    return count, digest.digest()


def expected(payload):
    return len(payload), hashlib.sha256(payload).digest()


def uploads(exe, open_fixtures, line):
    from run import exact
    with socket.socket() as origin, concurrent.futures.ThreadPoolExecutor(max_workers=1) as pool:
        origin.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 65536)  # inherited by accept
        origin.bind(('127.0.0.1', 0))
        origin.listen(3)
        origin.settimeout(6)
        request = bytes([5, 1, 0, 1, 127, 0, 0, 1]) + struct.pack('!H', origin.getsockname()[1])

        with open_fixtures(exe, f'connect-fd:{origin.fileno()}', 3, extra_fds=(origin.fileno(),)) as (p, clients):
            servers = []
            try:
                for client in clients:  # one at a time, so accept order matches
                    client.settimeout(6)
                    client.sendall(bytes([5, 1, 0]))
                    assert exact(client, 2) == bytes([5, 0])
                    client.sendall(request)
                    assert exact(client, 10)[:2] == bytes([5, 0]), 'CONNECT refused'
                    conn, _ = origin.accept()
                    conn.settimeout(90)
                    servers.append(conn)
                bulk, small, early = clients
                bulk_origin, small_origin, early_origin = servers

                # 1. An origin that reads nothing must stop the sender.
                bulk.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 65536)
                bound = (bulk.getsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF)
                         + kernel_max('tcp_rmem') + kernel_max('tcp_wmem')
                         + bulk_origin.getsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF) + RELAY_ALLOWANCE)
                payload = random.Random(2101).randbytes(bound + 2 * 1024 * 1024)
                held = fill(bulk, payload)
                assert held <= bound, f'{held} bytes buffered; bound is {bound}'
                print(f'PASS backpressure: sender stopped after {held} bytes (bound {bound}, mostly kernel buffers)')

                # 2. While that stream is stuck, another one completes.
                message = random.Random(2102).randbytes(1024)
                small_origin.settimeout(5)
                finish(small, message)
                assert drain(small_origin) == expected(message), 'small upload differs'
                small_origin.sendall(b'ok')
                small_origin.shutdown(socket.SHUT_WR)
                small.settimeout(5)
                assert exact(small, 2) == b'ok' and small.recv(1) == b''
                print('PASS isolation: a small upload finished while the bulk stream was stalled')

                # 3. The stalled stream resumes: every byte in order, then EOF.
                sender = pool.submit(finish, bulk, memoryview(payload)[held:])
                assert drain(bulk_origin) == expected(payload), 'resumed upload differs'
                sender.result(timeout=5)
                bulk_origin.shutdown(socket.SHUT_WR)
                assert bulk.recv(1) == b''
                print('PASS resume: exact bytes in order, EOF after the last byte')

                # 4. A download that ends first must not cut off the upload.
                early_origin.sendall(b'ok')
                early_origin.shutdown(socket.SHUT_WR)
                assert exact(early, 2) == b'ok' and early.recv(1) == b''
                late = random.Random(2103).randbytes(600 * 1024 + 7)
                sender = pool.submit(finish, early, late)
                assert drain(early_origin) == expected(late), 'upload cut off after download EOF'
                sender.result(timeout=5)
                print('PASS half-close: upload stayed exact after the download ended')

                until = time.monotonic() + 3
                while True:  # dials, SOCKS sessions, proxy connections, admissions
                    p.stdin.write('STATE\n')
                    p.stdin.flush()
                    if (state := line(p)) == 'STATE 3 0 0 3':
                        break
                    assert time.monotonic() < until, f'sessions left open: {state}'
                    time.sleep(.01)
                print('PASS cleanup: no SOCKS session or proxy connection remains')
            finally:
                for conn in servers:
                    conn.close()


if __name__ == '__main__':
    if sys.platform != 'linux' or not shutil.which('swiftc'):
        print('SKIP: Linux with swiftc required', file=sys.stderr)
        sys.exit(77)
    shared = runpy.run_path(str(HERE / 'test-linux.py'))
    with tempfile.TemporaryDirectory(prefix='topspot-upload-') as work:
        exe = shared['build_gateway'](pathlib.Path(work), connect=True)
        uploads(exe, shared['open_fixtures'], shared['line'])
