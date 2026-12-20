"""Owner-attended Mac DNS + direct HTTPS diagnostic, never a carrier verdict.

No privileged operations, settings writes, default network destination or logs.
Normal system resolution, normal TLS trust, no proxy/forced resolution/interface.
Use only a pre-authorized, fresh, public test name on an operator-controlled origin.
"""
import argparse
import hashlib
import ipaddress
import os
from pathlib import Path
import re
import socket
import subprocess
import sys
import tempfile
from urllib.parse import urlsplit

from w1_probe import MAX_BYTES, valid_object


def checked(url, digest, iface):
    if not valid_object(url, digest) or not re.fullmatch(r'utun[0-9]{1,5}', iface):
        return False
    parts = urlsplit(url)
    host = parts.hostname.lower().rstrip('.')
    # Public operator domain only. Reject query strings/user information, which
    # can contain signed credentials, and common local and special-use zones.
    return (parts.port in (None, 443) and not parts.query and not parts.password
            and len(host) <= 253 and bool(parts.path)
            and not any(host == s or host.endswith('.' + s) for s in
                        ('localhost','local','internal','invalid','test','onion',
                         'arpa','example','example.org','example.com','example.net')))


def addresses(text):
    result = set()
    for line in text.splitlines():
        fields = line.split()
        if len(fields) >= 2 and fields[0] in ('inet', 'inet6'):
            try:
                addr = ipaddress.ip_address(fields[1].split('%')[0])
            except ValueError:
                continue
            if not (addr.is_loopback or addr.is_link_local or addr.is_unspecified or addr.is_multicast):
                result.add(addr)
    return result


def system_lookup(name):
    # getaddrinfo goes through the OS resolver, including scoped DNS on macOS.
    result = {ipaddress.ip_address(x[4][0]) for x in
              socket.getaddrinfo(name, 443, type=socket.SOCK_STREAM)}
    return bool(result) and all(x.is_global and not x.is_multicast for x in result)


def no_effective_proxy(raw):
    # The dynamic store can contain global and per-interface dictionaries.
    # Inspect every enable switch, including auto discovery/PAC, not just HTTP.
    text = raw.decode('utf-8','strict').strip()
    if not text.startswith('<dictionary> {') or not text.endswith('}'):
        return False
    for line in text.splitlines():
        if re.search(r'^\s*[A-Za-z][A-Za-z0-9_]*Enable\s*:', line):
            if not re.fullmatch(r'\s*[A-Za-z][A-Za-z0-9_]*Enable\s*:\s*0\s*', line):
                return False
    return True


def run_command(args, timeout):
    return subprocess.run(args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, timeout=timeout,
                          env={'PATH':os.defpath, 'LC_ALL':'C'}, check=False)


def system_probe(url, digest, iface, *, execute=run_command, ifindex=socket.if_nametoindex):
    if not checked(url, digest, iface):
        return False, 'Invalid input: use a fresh public controlled HTTPS file, known digest and current Topspot utun.'
    stage = 'interface receipt'
    try:
        stage = 'Mac proxy policy'
        proxies = execute(['/usr/sbin/scutil','--proxy'],3)
        if proxies.returncode or not no_effective_proxy(proxies.stdout):
            return False, 'Effective system proxy or PAC is enabled or unreadable; no request sent.'
        stage = 'interface receipt'
        index = ifindex(iface)
        before = execute(['/sbin/ifconfig', iface], 3)
        assigned = addresses(before.stdout.decode('ascii', 'replace'))
        if before.returncode or index <= 0 or not assigned:
            return False, 'No usable addresses on the expected interface.'
        stage = 'system DNS'
        # Bound a potentially stalled system resolver without changing the
        # resolver or passing an IP override to the subsequent ordinary client.
        lookup = execute([sys.executable, str(Path(__file__).resolve()), '--lookup',
                          urlsplit(url).hostname], 8)
        if lookup.returncode:
            return False, 'System DNS did not return usable public addresses.'
        stage = 'ordinary HTTPS'
        with tempfile.TemporaryDirectory(prefix='topspot-system-check-') as d:
            out = Path(d) / 'payload'
            args = ['/usr/bin/curl','-q','--silent','--globoff','--fail',
                    '--proto','=https',
                    '--max-time','18','--connect-timeout','6',
                    '--max-filesize',str(MAX_BYTES),'--output',str(out),
                    '--write-out','%{http_code} %{local_ip}', '--url',url]
            result = execute(args, 21)
            if result.returncode:
                return False, 'System DNS passed; the ordinary HTTPS request failed.'
            fields = result.stdout.decode('ascii','strict').split()
            if len(fields) != 2 or fields[0] != '200':
                return False, 'Controlled origin did not return a single HTTP 200.'
            source = ipaddress.ip_address(fields[1])
            if source not in assigned:
                return False, 'Response used a source outside the reported Topspot interface.'
            stage = 'payload digest'
            n = out.stat().st_size
            if not 0 < n <= MAX_BYTES or hashlib.sha256(out.read_bytes()).hexdigest() != digest.lower():
                return False, 'Controlled file length or digest did not match.'
            stage = 'interface continuity'
            after = execute(['/sbin/ifconfig', iface], 3)
            if after.returncode or ifindex(iface) != index or source not in addresses(after.stdout.decode('ascii','replace')):
                return False, 'The expected interface changed before the check finished.'
            stage = 'Mac proxy policy'
            proxies = execute(['/usr/sbin/scutil','--proxy'],3)
            if proxies.returncode or not no_effective_proxy(proxies.stdout):
                return False, 'Proxy policy changed during trial; discard result.'
            return True, f'System DNS returned public addresses; ordinary HTTPS matched {n} bytes with the expected interface source. Cellular and restoration evidence must be checked separately.'
    except (OSError, UnicodeError, ValueError, subprocess.TimeoutExpired):
        return False, 'Check stopped at ' + stage + '; no complete route proof.'


def main(argv):
    if len(argv) == 2 and argv[0] == '--lookup':
        try:
            return 0 if system_lookup(argv[1]) else 1
        except (ValueError, OSError):
            return 1
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--attended', action='store_true',required=True,help='operator has approved this one bounded diagnostic')
    parser.add_argument('url')
    parser.add_argument('sha256')
    parser.add_argument('owned_utun',help='exact current interface from the app’s activation receipt, not an arbitrary utun')
    p = parser.parse_args(argv)
    if sys.platform != 'darwin':
        print('Use a Mac for the attended test.')
        return 2
    ok, summary = system_probe(p.url,p.sha256,p.owned_utun)
    print(summary)
    return 0 if ok else 1


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
