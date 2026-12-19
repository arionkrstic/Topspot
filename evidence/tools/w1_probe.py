"""W1 payload check only; does not establish radio path or cellular egress."""
import hashlib
import ipaddress
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from urllib.parse import urlsplit

PROXY_PORT = 17890
MAX_BYTES = 8 * 1024 * 1024


def valid_object(url, digest):
    try:
        parts = urlsplit(url)
        name = parts.hostname
        port = parts.port  # rejects invalid or out-of-range ports
        if parts.scheme != "https" or not name or parts.username is not None or parts.fragment:
            return False
        if not name.isascii() or any(ord(c) <= 32 or ord(c) == 127 or c == "\\" for c in url):
            return False
        # The operator supplies an ordinary DNS name, not an address literal.
        # Require a dotted hostname ending with a nonnumeric DNS label.
        if not re.fullmatch(r"(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.?", name) or port == 0:
            return False
        try:
            ipaddress.ip_address(name.rstrip("."))
            return False
        except ValueError:
            pass
        return bool(re.fullmatch("[0-9a-fA-F]{64}", digest))
    except ValueError:
        return False


def probe(url, digest, *, proxy_port=PROXY_PORT, fixture_ca=None):
    if not valid_object(url, digest):
        return False, "Invalid input: use a controlled HTTPS hostname and known SHA-256."
    try:
        with tempfile.TemporaryDirectory(prefix="topspot-w1-") as directory:
            obj = Path(directory) / "object"
            # -q must be the first option: a local curlrc must not influence a trial.
            args = ["curl", "-q", "--silent", "--fail", "--globoff", "--noproxy", "",
                    "--socks5-hostname", f"127.0.0.1:{proxy_port}", "--proto", "=https",
                    "--connect-timeout", "8", "--max-time", "30", "--max-filesize",
                    str(MAX_BYTES), "--output", str(obj), "--write-out", "%{http_code}"]
            if fixture_ca is not None:
                args.extend(["--cacert", str(fixture_ca)])
            # Do not inherit proxy exclusions, custom CA roots, or TLS key logging.
            result = subprocess.run([*args, "--url", url], env={"PATH": os.defpath},
                                    stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                    stderr=subprocess.DEVNULL, timeout=35, check=False)
            if result.returncode or result.stdout != b"200":
                return False, f"No matching transfer (curl {result.returncode}, HTTP 200 required)."
            size = obj.stat().st_size
            if not 0 < size <= MAX_BYTES:
                return False, "Controlled object was empty or exceeded 8 MiB."
            if hashlib.sha256(obj.read_bytes()).hexdigest() != digest.lower():
                return False, "Downloaded object did not match the known SHA-256."
            return True, f"Matched {size} bytes via the loopback SOCKS5 proxy with remote DNS requested."
    except (OSError, subprocess.TimeoutExpired):
        return False, "Probe unavailable or timed out."


if __name__ == "__main__":
    if len(sys.argv) != 3:
        print("Usage: python3 evidence/tools/w1_probe.py CONTROLLED_HTTPS_URL KNOWN_SHA256", file=sys.stderr)
        sys.exit(2)
    ok, summary = probe(*sys.argv[1:])
    print(summary)
    sys.exit(0 if ok else 1)
