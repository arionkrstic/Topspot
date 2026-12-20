#!/usr/bin/env python3
"""Compile the real Mac Hev child; run it unprivileged on a socketpair instead of utun."""
import os, pathlib, signal, socket, subprocess, sys, tempfile, time, selectors
root = pathlib.Path(__file__).resolve().parents[3]
if sys.platform != "darwin" or os.getuid() == 0: sys.exit(77)
with tempfile.TemporaryDirectory(prefix="topspot-child-") as tmp:
    exe = tmp + "/engine-check"
    sources = ["macOS/Helper/" + f + ".swift" for f in ("TunnelEngine", "EngineProcess", "StagedEngines")]
    sources += ["Topspot/RoutingHelper/" + f + ".swift" for f in
                ("PassthroughDNSPublication", "PassthroughRouteEngineAdapter", "NativeRouteInventory", "NativeRouteCoexistence", "NativeDNSVerification")]
    sources += ["Topspot/RoutingIPC/RouteIPC.swift","Packages/PassthroughCore/Sources/HelperLogic/Routes.swift",
                "tools/tests/passthrough-child/main.swift"]
    subprocess.run(["xcrun", "swiftc", "-D", "TOPSPOT_PASSTHROUGH_HELPER", "-I", "Vendor/HevSocks5Tunnel/include",
                    "-L", "Vendor/HevSocks5Tunnel/lib", "-lhev-socks5-tunnel", "-module-cache-path", tmp + "/cache",
                    *sources, "-o", exe], cwd=root, check=True)
    subprocess.run([exe, "--check-staging"], check=True)
    subprocess.run([exe, "--check-startup"], check=True)
    conf = subprocess.check_output([exe, "--config-only"])
    assert all(x in conf for x in [b"mtu: 8500", b"address: 127.0.0.1", b"port: 17890", b"udp: 'tcp'"])
    assert b"password" not in conf
    for _ in range(2):
        kernel, childfd = socket.socketpair(socket.AF_UNIX, socket.SOCK_DGRAM)
        rc, wc = os.pipe()
        rd, wr = os.pipe()
        # Source fds must not overlap the posix_spawn dup targets.
        import fcntl
        src = [fcntl.fcntl(fd, fcntl.F_DUPFD_CLOEXEC, 12) for fd in (rc,wr,childfd.fileno())]
        actions = [(os.POSIX_SPAWN_DUP2, fd, out) for fd,out in zip(src,(0,1,3))]
        actions += [(os.POSIX_SPAWN_OPEN, 2, "/dev/null", os.O_WRONLY, 0)]
        pid = os.posix_spawn(exe, [exe,"--tun2socks"], {}, file_actions=actions)
        for fd in src+[rc,wr]: os.close(fd)
        childfd.close()
        try:
            os.write(wc,conf); os.close(wc)
            with selectors.DefaultSelector() as sel:
                sel.register(rd,selectors.EVENT_READ)
                assert sel.select(4), "no child heartbeat"
                line=os.read(rd,128); assert line.startswith(b"stats "),line
            os.kill(pid, signal.SIGTERM)
            deadline=time.monotonic()+2
            while time.monotonic()<deadline:
                got,status=os.waitpid(pid,os.WNOHANG)
                if got:
                    pid=None; assert os.waitstatus_to_exitcode(status)==0; break
                time.sleep(.02)
            assert pid is None, "child did not exit on SIGTERM"
        finally:
            if pid: os.kill(pid,signal.SIGKILL); os.waitpid(pid,0)
            os.close(rd); kernel.close()
    print("PASS: generated config and two actual unprivileged Hev child startups, stats and clean SIGTERM exits; no utun or routes.")
