"""Hermetic loopback fixtures for the W1 probe. No Apple app or radio is used."""
import hashlib
import os
from pathlib import Path
import shutil
import socket
import ssl
import struct
import subprocess
import tempfile
import threading
import unittest
from unittest.mock import patch

from w1_probe import probe

OBJECT = b"Topspot W1 test fixture\n"
HASH = hashlib.sha256(OBJECT).hexdigest()
HOST = "w1-fixture.invalid"


def read_n(sock, n):
    data = b""
    while len(data) < n:
        fragment = sock.recv(n - len(data))
        if not fragment:
            raise EOFError()
        data += fragment
    return data


@unittest.skipUnless(shutil.which("curl") and shutil.which("openssl"), "requires curl and openssl")
class WireProbeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.temp.cleanup)
        p = Path(cls.temp.name)
        key, cert = p / "fixture.key", p / "fixture.pem"
        conf = p / "fixture.cnf"
        conf.write_text("[req]\nprompt=no\ndistinguished_name=dn\nx509_extensions=ext\n"
                        f"[dn]\nCN={HOST}\n[ext]\nsubjectAltName=DNS:{HOST}\n")
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                        "-days", "1", "-keyout", str(key), "-out", str(cert), "-config", str(conf)],
                       check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        cls.ca = cert
        cls.tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        cls.tls.load_cert_chain(cert, key)

    def through_fixture(self, digest=HASH, status=200):
        observations = []
        errors = []
        with socket.socket() as server:
            server.bind(("127.0.0.1", 0))
            server.listen(1)
            server.settimeout(4)
            def serve():
                try:
                    with server.accept()[0] as channel:
                        channel.settimeout(4)
                        ver, n = read_n(channel, 2)
                        self.assertEqual(ver, 5)
                        self.assertIn(0, read_n(channel, n))
                        channel.sendall(b"\x05\x00")
                        self.assertEqual(read_n(channel, 4), b"\x05\x01\x00\x03")  # SOCKS hostname
                        host = read_n(channel, read_n(channel, 1)[0]).decode("ascii")
                        port, = struct.unpack(">H", read_n(channel, 2))
                        observations.append((host, port))
                        channel.sendall(b"\x05\x00\x00\x01" + bytes(6))
                        with self.tls.wrap_socket(channel, server_side=True) as https:
                            request = b""
                            while b"\r\n\r\n" not in request:
                                chunk = https.recv(8192)
                                if not chunk or len(request) > 16384:
                                    raise AssertionError("missing request")
                                request += chunk
                            self.assertTrue(request.startswith(b"GET /object HTTP/1."))
                            header = f"HTTP/1.1 {status} Test\r\nContent-Length: {len(OBJECT)}\r\nConnection: close\r\n\r\n"
                            https.sendall(header.encode("ascii") + OBJECT)
                except Exception as error:
                    errors.append(error)
            worker = threading.Thread(target=serve, daemon=True)
            worker.start()
            with patch.dict(os.environ, {"NO_PROXY": "*", "no_proxy": "*"}):
                result = probe(f"https://{HOST}/object", digest,
                               proxy_port=server.getsockname()[1], fixture_ca=self.ca)
            worker.join(6)
            self.assertFalse(worker.is_alive())
            self.assertFalse(errors, repr(errors))
            self.assertEqual(observations, [(HOST, 443)])
            self.assertNotIn(HOST, result[1])
            return result

    def test_matching_object_uses_socks_domain_even_if_no_proxy_star(self):
        self.assertTrue(self.through_fixture()[0])

    def test_wrong_digest_and_redirect_do_not_pass(self):
        self.assertFalse(self.through_fixture("0" * 64)[0])
        self.assertFalse(self.through_fixture(status=302)[0])

    def test_stopped_proxy_does_not_pass(self):
        with socket.socket() as reserved:
            reserved.bind(("127.0.0.1", 0))  # bound but deliberately not listening
            ok, msg = probe(f"https://{HOST}/object", HASH, proxy_port=reserved.getsockname()[1])
        self.assertFalse(ok)
        self.assertNotIn(HOST, msg)


class ValidationTests(unittest.TestCase):
    def test_invalid_or_literal_targets_do_not_run_curl(self):
        with patch("w1_probe.subprocess.run") as run:
            for url in ("http://w1-fixture.invalid/a", "https://127.0.0.1/a",
                        "https://[::1]/", "https://user@w1-fixture.invalid/", "file:///a",
                        "https://w1-fixture.invalid:65536/a", "https://w1-fixture.invalid/\n"):
                self.assertFalse(probe(url, HASH)[0])
            self.assertFalse(probe(f"https://{HOST}", "typo")[0])
            run.assert_not_called()


if __name__ == "__main__":
    unittest.main()
