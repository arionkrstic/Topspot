"""Reproduce admission/timeout behavior on Linux: actual LocalProxy, Mux and Splice;
real client-side TCP; synthetic listener, Apple connection adapter and downstream. --case gateway
adds the production phone SOCKS greeting, and --case connect adds production
TCP forwarding to one real loopback origin through a Linux-only socket adapter.
Neither is a test of Network.framework or device egress.
"""
import argparse
import contextlib
import concurrent.futures
import runpy
import pathlib
import random
import selectors
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import time

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parents[2]


def build(tmp, baseline):
    core = ROOT / 'Packages/PassthroughCore/Sources/PassthroughCore'
    proxy = pathlib.Path(baseline) if baseline else ROOT / 'Topspot/macOS/LocalProxy.swift'
    parts = [(core / 'ByteStream.swift').read_text().split('/// A TCP connection as a')[0],
             (core / 'Mux.swift').read_text(), (core / 'Splice.swift').read_text(),
             proxy.read_text(), (HERE / 'LoopbackSocket.swift').read_text(), (HERE / 'LinuxFixture.swift').read_text()]
    source = '\n'.join(line for p in parts for line in p.splitlines()
                       if line not in ('import Network', 'import PassthroughCore'))
    (tmp / 'main.swift').write_text(source)
    exe = tmp / 'fixture'
    subprocess.run(['swiftc', '-module-cache-path', str(tmp / 'modulecache'), '-swift-version', '5', *(['-DFIXTURE_BASELINE'] if baseline else []),
                    str(tmp / 'main.swift'), '-o', str(exe)], timeout=90, check=True)
    return exe


def line(p):
    with selectors.DefaultSelector() as selector:
        selector.register(p.stdout, selectors.EVENT_READ)
        if not selector.select(3):
            raise TimeoutError('fixture control read timed out')
    return p.stdout.readline().strip()


@contextlib.contextmanager
def open_fixtures(exe, mode, count, *, extra_fds=()):
    with contextlib.ExitStack() as stack, socket.socket() as listener:
        listener.bind(('127.0.0.1', 0)); listener.listen(count)
        clients, servers = [], []
        for _ in range(count):
            clients.append(stack.enter_context(socket.create_connection(listener.getsockname(), timeout=2)))
            server, _ = listener.accept()
            servers.append(stack.enter_context(server))
        fds = tuple(s.fileno() for s in servers)
        p = subprocess.Popen([str(exe), mode, *map(str, fds)], pass_fds=fds + tuple(extra_fds),
                             stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        for s in servers: s.close()
        listener.close()
        try:
            assert line(p) == 'READY'
            yield p, clients
        finally:
            p.stdin.close()
            try:
                p.wait(timeout=2)
            except subprocess.TimeoutExpired:
                p.kill()
                p.wait()
            p.stdout.close()


@contextlib.contextmanager
def open_fixture(exe, mode, **kwargs):
    with open_fixtures(exe, mode, 1, **kwargs) as (p, clients):
        yield p, clients[0]


def phases(p, mode, reply_won):
    p.stdin.write('PHASE\n'); p.stdin.flush()
    found = line(p).split()
    expected = (['accepted', 'unavailable'] if mode == 'suspended' else
                ['accepted', 'streamAllocated', 'firstClientBytesRead',
                 'methodBytesRead' if reply_won else 'expired', 'closed'])
    assert found[0] == 'accepted' and sorted(found) == sorted(expected), (mode, found)


def check(exe, mode, observe):
    with open_fixture(exe, mode) as (p, client):
        observed = bytearray()
        try:
            client.sendall(bytes([5, 1, 0]))
            if mode == 'healthy':
                while len(observed) < 2:
                    part = client.recv(2 - len(observed))
                    assert part, 'early EOF'
                    observed.extend(part)
                assert observed == bytes([5, 0])
                time.sleep(.35)
                client.sendall(b'?')
                assert client.recv(1) == b'!'
                p.stdin.write('STOP\n')
                p.stdin.flush()
            else:
                while data := client.recv(2):
                    observed.extend(data)
                    assert len(observed) < 2
        except (BrokenPipeError, ConnectionResetError):
            if mode == 'healthy':
                raise
        if mode == 'one':
            assert observed == bytes([5])
        elif mode != 'healthy':
            assert not observed
        until = time.monotonic() + .8
        while True:
            p.stdin.write('STATS\n')
            p.stdin.flush()
            tag, opened, active, up, down, cancellations, streams = line(p).split()
            assert tag == 'STATS'
            if active == streams == '0':
                break
            assert time.monotonic() < until, 'admission did not release'
            time.sleep(.01)
        assert cancellations == '1', f'local socket cancelled {cancellations} times'
        assert int(opened) == (0 if mode == 'suspended' else 1)
        if observe:
            phases(p, mode, mode == 'healthy')
        print(f'PASS {mode}: {opened} mux opens, {active} active splices remain')


def failed_final_write(exe):
    from run import exact
    with open_fixture(exe, 'final-write') as (p, client):
        client.sendall(bytes([5, 1, 0]))
        assert exact(client, 2) == bytes([5, 0]), 'application was not fully negotiated'
        # Keep the real client write side open. A failed delivery of the peer's
        # FIN cannot complete legitimately by waiting for another client byte.
        until = time.monotonic() + 1
        while True:
            p.stdin.write('STATS\n'); p.stdin.flush()
            tag, opened, active, up, down, cancels, streams = line(p).split()
            assert tag == 'STATS' and (opened, up, down) == ('1', '3', '2')
            if (active, cancels, streams) == ('0', '1', '0'):
                break
            assert time.monotonic() < until, 'failed FIN delivery left the negotiated splice active'
            time.sleep(.01)
        assert client.recv(1) == b'', 'peer FIN error did not reach the client'
        print('PASS failed final write: greeting delivered; open client and mux released once without client EOF')


def raced(exe, delay_ms):
    with open_fixture(exe, f'delay:{delay_ms}') as (p, client):
        client.sendall(bytes([5, 1, 0]))
        assert client.recv(1) == bytes([5])
        response_won = client.recv(1) == bytes([0])
        if delay_ms == 35:
            assert response_won, 'on-time method selection was dropped'
        elif delay_ms == 240:
            assert not response_won, 'late method selection resurrected the stream'
        if response_won:
            time.sleep(.18)
            client.sendall(b'?')
            assert client.recv(1) == b'!', 'completed greeting still expired'
        # stop() must be harmless both after timeout and for an established peer,
        # including multiple stop requests near an already queued close.
        p.stdin.write('STOP\nSTOP\n'); p.stdin.flush()
        # Allow any delayed selection to hit the already removed stream.
        time.sleep(.16)
        until = time.monotonic() + .6
        while True:
            p.stdin.write('STATS\n'); p.stdin.flush()
            tag, opened, active, up, down, cancellations, streams = line(p).split()
            assert tag == 'STATS' and opened == '1'
            if active == streams == '0':
                assert cancellations == '1', f'socket cancelled {cancellations} times'
                break
            assert time.monotonic() < until, 'stale local or remote admission'
            time.sleep(.01)
        phases(p, 'race', response_won)
        return int(response_won)


def race_suite(exe):
    # Fixed ordering checks at the ends, and iterations straddling the same
    # deadline. Near the boundary either ordering is valid, never both.
    delays = [35, 240] + [145, 148, 149, 150, 151, 152, 155] * 2
    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        won = sum(pool.map(lambda d: raced(exe, d), delays))
    print(f'PASS {len(delays)} deadline interleavings: {won} replies won, '
          f'{len(delays)-won} deadlines won; all sockets cancelled exactly once and both sides drained')


def handoff(exe):
    with open_fixture(exe, 'handoff') as (p, client):
        def command(msg):
            p.stdin.write(msg + '\n'); p.stdin.flush()
            return line(p)
        client.sendall(bytes([5, 1, 0]))
        deadline = time.monotonic() + .8
        while True:
            _, opened, active, up, *_ = command('STATS').split()
            if (opened, active, up) == ('1', '1', '3'):
                break
            assert time.monotonic() < deadline
            time.sleep(.01)
        assert command('DROP') == 'SUSPENDED'
        assert command('LATE') == 'DISPATCHED'
        client.settimeout(.06)
        try:
            data = client.recv(2)
        except TimeoutError:
            pass  # No reply from the retired transport is allowed in the gap.
        else:
            raise AssertionError(f'retired transport advanced greeting by {len(data)} bytes')
        assert command('RESUME') == 'RESUMED'
        client.settimeout(1)
        reply = client.recv(2)
        if len(reply) == 1:
            reply += client.recv(1)
        assert reply == bytes([5, 0]), 'replacement did not complete greeting'
        client.sendall(b'?'); assert client.recv(1) == b'!'
        p.stdin.write('STOP\n'); p.stdin.flush()
        until = time.monotonic() + .6
        while True:
            _, opened, active, up, down, cancellations, streams = command('STATS').split()
            if active == streams == '0':
                assert cancellations == '1' and down == '3'  # two method + one payload byte
                break
            assert time.monotonic() < until
            time.sleep(.01)
        print('PASS handoff: late callback ignored during suspension; same client resumes and drains')


def drop_at_open(exe):
    with open_fixture(exe, 'drop-at-open') as (p, client):
        client.sendall(bytes([5, 1, 0]))
        p.stdin.write('RELEASE\n'); p.stdin.flush()
        assert line(p) == 'RELEASED'
        # Allocation is no longer viable. Do NOT spend the 1.5 s method budget.
        client.settimeout(.5)
        try:
            assert client.recv(2) == b'', 'method fabricated on refused allocation'
        except ConnectionResetError:
            pass
        until = time.monotonic() + .4
        while True:
            p.stdin.write('STATS\n'); p.stdin.flush()
            _, opened, active, up, down, cancellations, streams = line(p).split()
            if active == streams == '0':
                assert opened == down == '0' and cancellations == '1'
                break
            assert time.monotonic() < until
            time.sleep(.01)
        print('PASS drop-at-open: local admission raced loss; no stranded stream or method wait')


def capacity_recovery(exe):
    with open_fixtures(exe, 'budget', 6) as (p, sockets):
        def command(msg):
            p.stdin.write(msg + '\n'); p.stdin.flush()
            return line(p)
        def admit(n):
            if n:
                assert command(f'ACCEPT {n}') == 'SCHEDULED'
            try:
                sockets[n].sendall(bytes([5, 1, 0]))
            except (BrokenPipeError, ConnectionResetError):
                if n != 4:
                    raise
        def method(n):
            data = bytearray()
            while len(data) < 2:
                chunk = sockets[n].recv(2-len(data))
                assert chunk, 'healthy slot closed before selection'
                data.extend(chunk)
            assert data == bytes([5, 0])
        def eof(n):
            try:
                assert not sockets[n].recv(1), 'silent/over-budget client got a reply'
            except ConnectionResetError:
                pass
        def stats(opened, active):
            end = time.monotonic() + .4
            while True:
                v = command('STATS').split()
                if (v[1], v[2], v[6]) == (str(opened), str(active), str(active)):
                    return
                assert time.monotonic() < end, f'slot counts did not settle: {v}'
                time.sleep(.005)
        admit(0); method(0)
        for n in (1, 2, 3): admit(n)
        stats(4, 4)  # the healthy peer does not count toward three pending admissions
        admit(4); eof(4); stats(4, 4)
        for n in (1, 2, 3): eof(n)
        stats(4, 1)
        admit(5); method(5); stats(5, 2)
        for n in (0, 5):
            sockets[n].sendall(b'?'); assert sockets[n].recv(1) == b'!'
        p.stdin.write('STOP\nSTOP\n'); p.stdin.flush()
        stats(5, 0)
        assert command('CANCELS') == '1 1 1 1 1 1'
        print('PASS same proxy: 3 stalled + 1 healthy, excess refused; released slots reused, both healthy clients usable')


def phase_limits(exe, mode):
    with open_fixture(exe, mode) as (p, client):
        if mode == 'preconnect':
            # An ordinary local browser may preconnect before it has a request.
            time.sleep(.3)  # twice this fixture's 150ms method-response budget
            client.sendall(bytes([5, 1, 0]))
            data = bytearray()
            while len(data) < 2:
                chunk = client.recv(2-len(data))
                assert chunk, 'idle preconnect expired on the wrong (method) deadline'
                data += chunk
            assert data == bytes([5, 0])
            print('PASS browser preconnect: 300 ms before first byte, then a correct reply with a 150 ms method budget')
        elif mode == 'idle':
            started = time.monotonic()
            assert not client.recv(1)
            elapsed = time.monotonic() - started
            assert .29 < elapsed < 1.5, f'wrong preconnect idle budget: {elapsed:.3f}s'
            p.stdin.write('PHASE\n'); p.stdin.flush(); assert 'idleExpired' in line(p).split()
            print(f'PASS idle local first-byte wait closed at {elapsed:.3f}s')
        else:
            client.sendall(bytes([5, 1, 0]))
            start = time.monotonic()
            assert not client.recv(2), 'method bytes invented while local allocation was blocked'
            elapsed = time.monotonic() - start
            p.stdin.write('UNBLOCK\n'); p.stdin.flush()
            assert line(p) == 'UNBLOCKED'
            p.stdin.write('STATS\n'); p.stdin.flush()
            v = line(p).split()
            assert v[1] == '0', 'disposed local client still emitted an OPEN after unblocking'
            assert v[2] == v[6] == '0' and v[5] == '1', v
            p.stdin.write('PHASE\n'); p.stdin.flush(); assert 'registrationExpired' in line(p).split()
            print(f'PASS registration ended at {elapsed:.3f}s; no delayed OPEN when mux recovered')


def build_gateway(work, connect=False):
    # Use the gateway's existing source assembler. Its controller/parser methods
    # stay identical, with the optional confined TCP test replacing the sentinel.
    gateway_path = HERE.parent / 'topspot-ios/gateway-handoff/test.py'
    gateway = runpy.run_path(str(gateway_path))
    proxy = (ROOT / 'Topspot/macOS/LocalProxy.swift').read_text()
    portable_proxy = work / 'CrossLocalProxy.swift'
    portable_proxy.write_text('\n'.join(line for line in proxy.splitlines()
            if line not in ('import Network', 'import PassthroughCore')))
    splice = ROOT / 'Packages/PassthroughCore/Sources/PassthroughCore/Splice.swift'
    entry = (HERE / 'OvernightL1GatewayEntry.swift').read_text()
    extras = [portable_proxy, splice, HERE / 'LoopbackSocket.swift']

    def tcp_socks(source):
        between = gateway['between']
        return ((HERE / 'ConnectHarness.swift').read_text()
            .replace('// PRODUCTION SOCKS WIRE TYPES',
                between(source, 'public enum SOCKS5 {', '/// The network new outbound'))
            .replace('// PRODUCTION REGISTRATION',
                between(source, '    public var activeSessions:', '    fileprivate func authenticate'))
            .replace('// PRODUCTION SESSION FIELDS',
                between(source, '    private let server: SOCKS5Server', '    /// A connection the listener accepted'))
            .replace('// PRODUCTION TCP METHODS',
                between(source, '    init(server: SOCKS5Server, stream: ByteStream)', '    // MARK: Cellular-scoped DNS-over-TCP'))
            .replace('// PRODUCTION DESCRIBE AND CLOSE',
                between(source, '    static func describe(', '    private func peer(')
                + between(source, '    func close(reason:', '\n}\n')))

    if connect:
        extras.append(HERE / 'ConnectSocket.swift')
    return gateway['build'](work, main_transform=lambda main: gateway['preamble'](main) + '\n' + entry,
                            extra_sources=extras, repository=ROOT,
                            socks_source=tcp_socks if connect else None,
                            swift_defines=('FIXTURE_CONNECT',) if connect else ())


def gateway_connect(exe):
    from run import exact  # same independent socket reader as the Apple fixture
    def reply(sock, code):
        assert exact(sock, 10) == bytes([5, code, 0, 1, 0, 0, 0, 0, 0, 0]), 'unexpected CONNECT result'

    def eof(sock):
        assert sock.recv(1) == b'', 'unexpected trailing data'

    def settle(p, expected):
        until = time.monotonic() + 1
        while True:
            p.stdin.write('STATE\n'); p.stdin.flush()
            if line(p) == expected:
                return
            assert time.monotonic() < until, 'unexpected dial count or unclosed SOCKS/proxy session'
            time.sleep(.005)

    # The test creates the only dialable origin and owns both lifetime and bytes.
    with socket.socket() as origin, concurrent.futures.ThreadPoolExecutor(max_workers=1) as thread:
        origin.bind(('127.0.0.1', 0)); origin.listen(2); origin.settimeout(6)
        port = origin.getsockname()[1]
        request = bytes([5, 1, 0, 1, 127, 0, 0, 1]) + struct.pack('!H', port)

        def echo(payload):
            conn, _ = origin.accept()
            with conn:
                conn.settimeout(6)
                assert exact(conn, len(payload)) == payload, 'origin upload differs'
                assert conn.recv(1) == b'', 'origin did not get clean EOF'
                conn.sendall(payload)
                conn.shutdown(socket.SHUT_WR)

        with open_fixtures(exe, f'connect-fd:{origin.fileno()}', 7, extra_fds=(origin.fileno(),)) as (p, c):
            for client in c:
                client.settimeout(6)
            for i, client in enumerate(c[:2]):
                payload = random.Random(1093 + i).randbytes(190 * 1024 + i)
                done = thread.submit(echo, payload)
                if i == 0:
                    client.sendall(bytes([5, 1, 0]))
                    assert exact(client, 2) == bytes([5, 0])
                    for chunk in (request[:3], request[3:7], request[7:]):
                        client.sendall(chunk); time.sleep(.005)
                    reply(client, 0)
                    client.sendall(payload)
                else:
                    client.sendall(bytes([5, 1, 0]) + request + payload)  # pipeline data
                client.shutdown(socket.SHUT_WR)
                if i == 1:
                    assert exact(client, 2) == bytes([5, 0])
                    reply(client, 0)
                assert exact(client, len(payload)) == payload, 'client download differs'
                eof(client)
                done.result(timeout=6)

            # All synthetic requests remain on fixture clients. A wrong port,
            # valid other command, unknown address type and truncated request
            # never result in an origin socket.
            port_other = port - 1 if port == 65535 else port + 1
            cases = [(request[:-2] + struct.pack('!H', port_other), 3),
                     (request[:7] + bytes([2]) + request[8:], 3),  # another address, same port
                     (request[:1] + bytes([2]) + request[2:], 7),
                     (bytes([5, 1, 0, 255]), 8),
                     (request[:-1], None)]
            for client, (fragment, code) in zip(c[2:], cases):
                client.sendall(bytes([5, 1, 0]))
                assert exact(client, 2) == bytes([5, 0])
                client.sendall(fragment)
                if code is None:
                    client.shutdown(socket.SHUT_WR)
                else:
                    reply(client, code)
                eof(client)

            settle(p, 'STATE 2 0 0 7')

        origin.setblocking(False)
        try:
            extra, _ = origin.accept()
        except BlockingIOError:
            pass
        else:
            extra.close()
            raise AssertionError('unexpected extra origin socket')
    # A separately owned, bound but not listening origin exercises the real
    # ECONNREFUSED path. There is no retry to any alternative address.
    with socket.socket() as refused:
        refused.bind(('127.0.0.1', 0))
        port = refused.getsockname()[1]
        with open_fixture(exe, f'connect-fd:{refused.fileno()}', extra_fds=(refused.fileno(),)) as (p, client):
            client.sendall(bytes([5, 1, 0]))
            assert exact(client, 2) == bytes([5, 0])
            client.sendall(bytes([5, 1, 0, 1, 127, 0, 0, 1]) + struct.pack('!H', port))
            reply(client, 5)
            eof(client)
            settle(p, 'STATE 1 0 0 1')

    print('PASS confined CONNECT: two real TCP echoes (389121 bytes each direction in total), '
          'five request negative cases, one real refused port and cleanup. '
          'Linux socket adapter; no Apple or network-route claim.')

def gateway_hello(exe):
    from run import exact  # same real TCP reader the Apple fixture uses

    with open_fixtures(exe, 'gateway', 4) as (p, c):
        def command(word):
            p.stdin.write(word + '\n'); p.stdin.flush()
            return line(p)
        def state(expected):
            until = time.monotonic() + 1
            while command('STATE') != expected:
                assert time.monotonic() < until, f'gateway did not settle at {expected}'
                time.sleep(.005)
        def closed(sock):
            try:
                assert not sock.recv(1), 'unexpected trailing byte'
            except ConnectionResetError:
                pass
        # Read the selected method over real client TCP, not a stream/timer flag.
        for part in (bytes([5]), bytes([1]), bytes([0, 0xa9, 0x37])):
            c[0].sendall(part); time.sleep(.005)
        assert exact(c[0], 2) == bytes([5, 0])
        c[1].sendall(bytes([5, 1, 0, 0xa9, 0x37]))
        assert exact(c[1], 2) == bytes([5, 0])
        c[2].sendall(bytes([5, 1, 2]))
        assert exact(c[2], 2) == bytes([5, 0xff]); closed(c[2])
        c[3].sendall(bytes([5])); c[3].shutdown(socket.SHUT_WR); closed(c[3])
        state('STATE 2 2 2 4')  # sentinel prefixes / active SOCKS / active proxy / admissions
        assert command('STOP') == 'STOPPED'
        state('STATE 2 0 0 4')
        print('PASS integrated real TCP -> LocalProxy/Splice -> both Mux/RecordByteStreams -> '
              'production iPhone admission/SOCKS greeting: fragmented/coalesced, exact trailing bytes, '
              'refusal, EOF and cleanup. No CONNECT, external egress or device.')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--baseline-source', help='exact old LocalProxy.swift for a genuine red run')
    parser.add_argument('--case', choices=['suspended', 'stalled', 'one', 'healthy', 'race', 'handoff', 'drop-at-open', 'budget', 'preconnect', 'idle', 'registration', 'final-write', 'gateway', 'connect'])
    args = parser.parse_args()
    if sys.platform != 'linux' or not shutil.which('swiftc'):
        sys.exit(77)
    with tempfile.TemporaryDirectory(prefix='topspot-linux-admission-') as t:
        if args.case in ('gateway', 'connect'):
            if args.baseline_source:
                parser.error('--baseline-source applies only to local-admission cases')
            connect = args.case == 'connect'
            (gateway_connect if connect else gateway_hello)(build_gateway(pathlib.Path(t), connect))
            sys.exit(0)
        exe = build(pathlib.Path(t), args.baseline_source)
        for name in ([args.case] if args.case else ['suspended', 'stalled', 'one', 'healthy', 'race', 'handoff', 'drop-at-open', 'budget', 'preconnect', 'idle', 'registration', 'final-write']):
            if name == 'final-write':
                failed_final_write(exe)
            elif name == 'race':
                race_suite(exe)
            elif name == 'handoff':
                handoff(exe)
            elif name == 'drop-at-open':
                drop_at_open(exe)
            elif name == 'budget':
                capacity_recovery(exe)
            elif name in ('preconnect', 'idle', 'registration'):
                phase_limits(exe, name)
            else:
                check(exe, name, not args.baseline_source)
