#!/usr/bin/env python3
"""Passive, operator-run before/after comparison. No topology changes or probes.

On the test Mac, run python3 tools/compare-mac-network.py in a terminal.
Capture the baseline BEFORE Connect. With --during, take one extra observation
while the approved session is active, then Disconnect and press Return. This
can flag temporary changes hidden by a later rollback. Only category results
are printed. No files are written.
Run the two snapshots in the same invocation: randomized fingerprints are never
exported. The tool cannot establish who owns a route, what another VPN did, the
wireless association, or where applications sent their traffic.
"""
import hashlib
import hmac
import json
import os
import secrets
import selectors
import subprocess
import sys
import time

COMMANDS = {
    "ipv4_routes": ("/usr/sbin/netstat", "-rn", "-f", "inet"),
    "ipv6_routes": ("/usr/sbin/netstat", "-rn", "-f", "inet6"),
    "resolver_policy": ("/usr/sbin/scutil", "--dns"),
    "proxy_policy": ("/usr/sbin/scutil", "--proxy"),
}
LIMIT = 2 * 1024 * 1024


def local_output(argv):
    """Never interpolate user input or emit stderr, partial output or identifiers."""
    try:
        with subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL, env={"LC_ALL": "C", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"}) as p:
            try:
                end = time.monotonic() + 6
                data = bytearray()
                with selectors.DefaultSelector() as sel:
                    sel.register(p.stdout, selectors.EVENT_READ)
                    while True:
                        left = end - time.monotonic()
                        if left <= 0 or not sel.select(left):
                            return None
                        block = os.read(p.stdout.fileno(), 65536)
                        if not block:
                            break
                        data.extend(block)
                        if len(data) > LIMIT:
                            return None
                if p.wait(timeout=max(0.01, end-time.monotonic())) != 0:
                    return None
                return data.decode("utf-8", errors="strict")
            finally:
                if p.poll() is None:
                    p.kill()
                p.stdout.close()
    except (OSError, ValueError, subprocess.SubprocessError):
        return None


def normalize(category, output):
    if not output or len(output) > LIMIT:
        return None
    lines = [line.strip() for line in output.splitlines() if line.strip()]
    if category in ("ipv4_routes", "ipv6_routes"):
        family = "Internet:" if category == "ipv4_routes" else "Internet6:"
        if family not in lines:
            return None
        tail = lines[lines.index(family) + 1:]
        if not tail:
            return None
        header = tail[0].split()
        if header not in (["Destination", "Gateway", "Flags", "Netif"],
                          ["Destination", "Gateway", "Flags", "Netif", "Expire"]):
            return None
        rows = []
        for line in tail[1:]:
            cols = line.split()
            if len(cols) < 4 or len(cols) > len(header):
                return None
            # Skip neighbor cache / was-cloned rows (NDP/ARP). An explicit host
            # route without those flags is retained, including split VPN routes.
            if not ({"L", "W"} & set(cols[2])):
                rows.append(cols[:4])
        return sorted(rows) if rows else None
    if category == "resolver_policy":
        if not lines or lines[0] != "DNS configuration" or not any(s.startswith("resolver #") for s in lines):
            return None
        # Preserve resolver, scope and preference order; reachability is
        # short-lived, not resolver policy. Unknown syntax is indeterminate.
        result = []
        for line in lines:
            if line == "DNS configuration" or (line.startswith("DNS configuration (") and line.endswith(")")):
                result.append(line)
            elif line.startswith("resolver #") and line[10:].isdigit():
                result.append(line)
            elif ":" in line:
                key, value = (v.strip() for v in line.split(":", 1))
                if not key or not value:
                    return None
                if key != "reach":
                    result.append([key, value])
            else:
                return None
        return result if any(isinstance(item, list) for item in result) else None
    if category == "proxy_policy":
        if len(lines) < 2 or lines[0] != "<dictionary> {" or lines[-1] != "}":
            return None
        depth = 1
        for index, line in enumerate(lines[1:], start=1):
            if line == "}":
                depth -= 1
                if depth < 0 or (depth == 0 and index != len(lines) - 1):
                    return None
            else:
                key, sep, value = line.partition(" : ")
                if not sep or not key or not value:
                    return None
                if value in ("<array> {", "<dictionary> {"):
                    depth += 1
        return lines if depth == 0 else None
    return None


def snapshot(secret, reader=local_output):
    out = {}
    for category, argv in COMMANDS.items():
        values = normalize(category, reader(argv))
        out[category] = None if values is None else hmac.digest(
            secret, json.dumps(values, separators=(",", ":")).encode(), hashlib.sha256)
    return out


def compare(before, after):
    return {name: ("unknown" if before.get(name) is None or after.get(name) is None else
                   "unchanged" if hmac.compare_digest(before[name], after[name]) else "changed")
            for name in COMMANDS}


def report(before, after, during=None):
    result = {"schema": 1, "observations": compare(before, after), "restoration_proven": False}
    if during is not None:
        result["during_observations"] = compare(before, during)
    return result


def main():
    options = sys.argv[1:]
    if sys.platform != "darwin" or not sys.stdin.isatty() or options not in ([], ["--during"]):
        print("Run on the test Mac in a terminal, with optional --during.", file=sys.stderr)
        return 2
    print("Read-only comparison. No lookups, configuration changes, or saved snapshots.", file=sys.stderr)
    print("Before Connect, press Return to observe your baseline.", file=sys.stderr)
    try:
        input()
        key = secrets.token_bytes(32)
        before = snapshot(key)
        during = None
        if options:
            print("Baseline observed. During an already approved active test, press Return.", file=sys.stderr)
            input()
            during = snapshot(key)
        print("After you finish the test and disconnect, press Return.", file=sys.stderr)
        input()
    except (EOFError, KeyboardInterrupt):
        print("Cancelled; no comparison made.", file=sys.stderr)
        return 2
    result = report(before, snapshot(key), during)
    print(json.dumps(result, sort_keys=True))
    print("Unchanged compares observed settings, not reachability or ownership. A change may be unrelated to Topspot. "
          "An active virtual interface is expected to change some settings; distinguish owned from foreign settings "
          "locally. Verify provider removal, private VPN reachability and app traffic separately.", file=sys.stderr)
    # The exit status describes the post-stop comparison, not whether the active
    # observation changed (the authorized candidate may legitimately add a route).
    return 0 if all(v == "unchanged" for v in result["observations"].values()) else 1


if __name__ == "__main__":
    sys.exit(main())
