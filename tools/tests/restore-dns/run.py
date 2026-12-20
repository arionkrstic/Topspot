"""Compare actual original and restored SOCKS DNS framing with ephemeral loopback origins.
No public requests, system DNS changes, carrier access, or external dependencies.
"""
import argparse
import contextlib
import io
import ipaddress
from pathlib import Path
import secrets
import selectors
import shutil
import socket
import struct
import subprocess
import sys
import tarfile
import tempfile
import threading
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
BASE = "c5096aef10e6503a26e3ed9f977a47b51f412022"
SOURCES = "Packages/PassthroughCore/Sources/"
MANIFEST = """// swift-tools-version: 5.10
import PackageDescription
let package = Package(name: "DNSCompare", platforms: [.macOS("14.5")], targets: [
  .target(name: "CResolv", linkerSettings: [.linkedLibrary("resolv")]),
  .target(name: "PassthroughCore", dependencies: ["CResolv"]),
  .executableTarget(name: "Probe", dependencies: ["PassthroughCore"])
])
"""
def build(d, original):
    src = d / "Sources"
    (src / "Probe").mkdir(parents=True)
    (d / "Package.swift").write_text(MANIFEST)
    shutil.copyfile(HERE / "main.swift", src / "Probe/main.swift")
    parts = ["CResolv", "PassthroughCore"]
    if original:
        a = subprocess.check_output(["git", "-C", str(ROOT), "archive", BASE] + [SOURCES+p for p in parts])
        with tarfile.open(fileobj=io.BytesIO(a)) as archive:
            for entry in archive:
                if not entry.isfile(): continue
                rel = Path(entry.name).relative_to(SOURCES)
                if ".." in rel.parts or rel.parts[0] not in parts: raise RuntimeError("unexpected entry")
                f = src / rel
                f.parent.mkdir(parents=True, exist_ok=True)
                f.write_bytes(archive.extractfile(entry).read())
    else:
        for p in parts: shutil.copytree(ROOT / SOURCES / p, src / p)
    cmd = ["xcrun", "swift", "build", "--package-path", str(d), "-j", "2"]
    if original: cmd += ["-Xswiftc", "-DORIGINAL"]
    build = subprocess.run(cmd + ["--product", "Probe"], timeout=240, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if build.returncode:
        raise RuntimeError("\n".join(row for row in build.stdout.splitlines() if "error:" in row)[-4000:] or "fixture build failed")
    return Path(subprocess.check_output(cmd + ["--show-bin-path"], text=True).strip()) / "Probe"

def exact(sock, n, deadline):
    data = bytearray()
    while len(data) < n:
        left = deadline - time.monotonic()
        if left <= 0: raise TimeoutError("deadline")
        sock.settimeout(left)
        chunk = sock.recv(n - len(data))
        if not chunk: raise EOFError("closed before expected bytes")
        data.extend(chunk)
    return bytes(data)

def u16(n): return struct.pack("!H", n)
SOA = b"\x00\x00\x06\x00\x01"
A = b"\x07example\x03org\x00\x00\x01\x00\x01"
def query(q, tx): return u16(tx) + bytes.fromhex("0100 0001 0000 0000 0000") + q
def answer(request, q, refused=False):
    # Controlled DNS root names for SOA MNAME/RNAME; documentation-only IPv4 for A.
    rd = (b"\x00\x00" + struct.pack("!IIIII", 1, 2, 3, 4, 5)) if q == SOA else ipaddress.ip_address("192.0.2.1").packed
    hdr = bytes.fromhex("8185 0001 0000 0000 0000") if refused else bytes.fromhex("8180 0001 0001 0000 0000")
    rr = bytes.fromhex("c00c") + q[-4:] + bytes(4) + u16(len(rd)) + rd
    return request[:2] + hdr + q + (b"" if refused else rr)

@contextlib.contextmanager
def relay(exe):
    with socket.socket() as lease:
        lease.bind(("127.0.0.1", 0)); port = lease.getsockname()[1]
    token = secrets.token_hex(32).encode()
    with subprocess.Popen([str(exe), str(port)], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as proc:
        try:
            proc.stdin.write(token+b"\n"); proc.stdin.flush()
            with selectors.DefaultSelector() as s:
                s.register(proc.stdout, selectors.EVENT_READ)
                if not s.select(8) or proc.stdout.readline().strip()!=b"READY": raise RuntimeError("fixture not ready")
            yield port, token
        finally:
            try: proc.stdin.write(b"stop\n"); proc.stdin.flush(); proc.wait(timeout=3)
            except (BrokenPipeError, subprocess.TimeoutExpired): proc.kill()

def greeting(conn, token, dl):
    conn.sendall(b"\x05\x01\x02")
    assert exact(conn, 2, dl) == b"\x05\x02"
    conn.sendall(bytes([1,7])+b"fixture"+bytes([len(token)])+token)
    assert exact(conn, 2, dl) == bytes([1,0])

def reply(conn, dl):
    v,r,res,atyp = exact(conn,4,dl)
    assert (v,res)==(5,0)
    n = {1:4,4:16}.get(atyp)
    if n is None:
        assert atyp==3
        n=exact(conn,1,dl)[0]
    exact(conn,n+2,dl)
    return r

def exercise(server_port, token, mode, q, *, refuse=False, silent=False, raw=False):
    is_udp = mode == 5
    kind = socket.SOCK_DGRAM if is_udp else socket.SOCK_STREAM
    with socket.socket(type=kind) as origin:
        origin.bind(("127.0.0.1", 0)); origin.settimeout(2)
        if not is_udp: origin.listen(1)
        addr = b"\x01\x7f\x00\x00\x01"+u16(origin.getsockname()[1])
        req = b"ordinary-udp" if raw else query(q, 0x2731)
        ans = b"ordinary-udp-reply" if raw else answer(req, q, refused=refuse)
        errors = []; reached = threading.Event()
        def serve():
            try:
                if is_udp:
                    data, peer = origin.recvfrom(4096); assert data == req
                    reached.set()
                    if not silent: origin.sendto(ans, peer)
                else:
                    with origin.accept()[0] as peer:
                        dl = time.monotonic()+2
                        assert exact(peer,2,dl)==u16(len(req)) and exact(peer,len(req),dl)==req
                        reached.set()
                        peer.sendall(u16(len(ans))+ans)
            except Exception as e: errors.append(e)
        worker=threading.Thread(target=serve,daemon=True); worker.start()
        try:
            dl=time.monotonic()+3
            with socket.create_connection(("127.0.0.1", server_port),timeout=2) as client:
                greeting(client,token,dl)
                client.sendall(bytes([5,mode,0])+(b"\x01"+bytes(6) if is_udp else addr))
                assert reply(client,dl)==0
                outgoing = u16(len(req)) + bytes([3+len(addr)]) + addr + req if is_udp else u16(len(req))+req
                for i in range(0,len(outgoing),3): client.sendall(outgoing[i:i+3])
                if silent:
                    assert reached.wait(2), "probe did not reach the fixture destination"
                    try: exact(client, 1, time.monotonic()+.2)
                    except (TimeoutError, socket.timeout): pass
                    else: raise AssertionError("unexpected data from silent origin")
                else:
                    if is_udp:
                        ln,hn=struct.unpack("!HB",exact(client,3,dl))
                        assert hn==3+len(addr) and exact(client,hn-3,dl)==addr
                    else: ln=struct.unpack("!H",exact(client,2,dl))[0]
                    assert ln==len(ans) and exact(client,ln,dl)==ans, "incorrect answer"
        finally: worker.join(timeout=2.2)
        assert not worker.is_alive() and not errors and reached.is_set(), errors

def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("--revision", choices=["both","original","candidate"], default="both")
    args=p.parse_args()
    if sys.platform!="darwin": sys.exit("macOS Network.framework required")
    if not __debug__: sys.exit("Do not run with assertions disabled")
    with tempfile.TemporaryDirectory(prefix="topspot-restore-dns-") as tmp:
        for revision in ("original","candidate"):
            if args.revision not in ("both",revision): continue
            exe=build(Path(tmp)/revision,revision=="original")
            with relay(exe) as (port,token):
                for mode in (1,5):
                    for q in (SOA,A): exercise(port,token,mode,q)
                    exercise(port,token,mode,A,refuse=True)
                exercise(port,token,5,A,silent=True)
                exercise(port,token,5,A,raw=True)
            print(f"{revision}: 8 local paths passed: TCP and command-5 root SOA/A, explicit REFUSED over each, unanswered UDP, non-DNS UDP.")
if __name__=="__main__": main()
