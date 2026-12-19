#!/bin/sh
# Compiles the production listener (not a fake) and exercises localhost only.
# No Mac app, iPhone, radio, signing, network settings or third-party packages required.
set -eu
if [ "$(uname -s)" != Darwin ]; then
  echo "SKIP: this check needs macOS Network.framework." >&2
  exit 77
fi
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/topspot-local-proxy.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
trap 'exit 1' HUP INT TERM
cat > "$tmp/main.swift" <<'SWIFT'
import Darwin
import Foundation
import Network

// Python reserved this ephemeral port on IPv4 loopback; this process inherited its fd.
guard CommandLine.arguments.count == 3, let port = UInt16(CommandLine.arguments[1]),
      let fd = Int32(CommandLine.arguments[2]), let networkPort = NWEndpoint.Port(rawValue: port)
else { exit(2) }
let endpoint = LoopbackProxyListener(port: port)
enum Phase { case occupied, retrying, accepting, stopping, cancelling, finished }
var phase = Phase.occupied
var socketClient: NWConnection?
func fail(_ why: String) -> Never { print("FAIL: " + why); exit(1) }
func assertClosed() {
    let probe = NWConnection(host: .ipv4(.loopback), port: networkPort, using: .tcp)
    socketClient = probe
    probe.stateUpdateHandler = { state in
        switch state {
        case .ready: fail("listener still accepted after stop")
        case .waiting(let error), .failed(let error):
            guard case .posix(.ECONNREFUSED) = error else { fail("unexpected refusal reason") }
            probe.stateUpdateHandler = nil
            probe.cancel()
            phase = .cancelling
            // Invalidate this generation before any ready/failure callback is processed.
            endpoint.start()
            endpoint.stop()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                guard phase == .cancelling, endpoint.availability == .stopped else {
                    fail("late callback changed a stopped generation")
                }
                phase = .finished
                print("PASS: occupied, explicit retry, real accept, refusal after stop, late callbacks.")
                exit(0)
            }
        default: break
        }
    }
    probe.start(queue: .main)
}
endpoint.onAvailability = { value in
    switch (phase, value) {
    case (.occupied, .portInUse):
        guard Darwin.close(fd) == 0 else { fail("could not release the occupied port") }
        endpoint.start()
        guard endpoint.availability == .portInUse else { fail("ordinary start retried a failed bind") }
        phase = .retrying
        endpoint.start(retrying: true)
    case (.retrying, .ready):
        phase = .accepting
        let client = NWConnection(host: .ipv4(.loopback), port: networkPort, using: .tcp)
        socketClient = client
        client.start(queue: .main)
    case (_, .starting), (.stopping, .stopped), (.cancelling, .stopped): break
    default: fail("unexpected listener state: \(value) during \(phase)")
    }
}
endpoint.onConnection = { connection in
    guard phase == .accepting else { fail("accepted outside the current listener") }
    connection.cancel()
    socketClient?.cancel()
    phase = .stopping
    endpoint.stop()
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { assertClosed() }
}
DispatchQueue.main.async { endpoint.start() }
dispatchMain()
SWIFT

# Bounded build and run. All generated files, including module caches, stay in the temp dir.
python3 - "$root" "$tmp" <<'PY'
import os, socket, subprocess, sys
from pathlib import Path
root, tmp = map(Path, sys.argv[1:])
prog = tmp / "proxy-smoke"
subprocess.run(["xcrun", "--sdk", "macosx", "swiftc", "-swift-version", "5",
                "-module-cache-path", str(tmp / "modules"),
                str(root / "Topspot/macOS/LoopbackProxyListener.swift"), str(tmp / "main.swift"),
                "-o", str(prog)], check=True, timeout=120)
with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as owner:
    owner.bind(("127.0.0.1", 0))
    owner.listen(1)
    proc = subprocess.Popen([str(prog), str(owner.getsockname()[1]), str(owner.fileno())],
                            pass_fds=(owner.fileno(),))
    owner.close()
    try:
        status = proc.wait(timeout=15)
    except BaseException:
        proc.kill()
        proc.wait()
        raise
    sys.exit(status)
PY
