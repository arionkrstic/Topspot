"""Synthetic bytes and plists only. These fixtures are never executed or signed."""
import plistlib
import struct
import tempfile
import unittest
from pathlib import Path
import sys

TOOLS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(TOOLS))
from routing_bundle import RoutingBundleError, check_routing_bundle, embedded_info


def mach_fixture(base, *, host_id=None, platform=1, sections=1, min_macos=0x0e0500):
    info = plistlib.dumps({"CFBundleIdentifier": host_id or base + ".routing",
                           "CFBundleName": "TopspotRouting", "TopspotBase": base})
    size = 72 + sections * 80
    offset = 32 + size + 24
    header = struct.pack("<8I", 0xfeedfacf, 0x0100000c, 0, 2, 2, size+24, 0, 0)
    segment = struct.pack("<II16sQQQQiiII", 0x19, size, b"__TEXT", 0, offset+len(info),
                          0, offset+len(info), 5, 5, sections, 0)
    section = struct.pack("<16s16sQQ8I", b"__info_plist", b"__TEXT", offset, len(info), offset,
                          0, 0, 0, 0, 0, 0, 0)
    build = struct.pack("<6I", 0x32, 24, platform, min_macos, 0x1b0000, 0)
    return header + segment + section*sections + build + info


def add_fixture(app, source_root, base="org.example.topspot"):
    """Returns a synthetic, structurally reviewable payload, not a working helper."""
    label = base + ".routing"
    files = {"Contents/MacOS/TopspotRouting": mach_fixture(base),
             "Contents/Library/LaunchDaemons/TopspotRouting.plist": plistlib.dumps({
                 "Label": label, "BundleProgram": "Contents/MacOS/TopspotRouting",
                 "MachServices": {label: True}, "AssociatedBundleIdentifiers": [base + ".mac"],
                 "ProcessType": "Interactive"}),
             "Contents/Resources/LICENSES.md": (source_root / "Vendor/HevSocks5Tunnel/LICENSES.md").read_bytes()}
    for name, content in files.items():
        p = app / name
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(content)
    binary = app/"Contents/MacOS/TopspotRouting"
    binary.chmod(0o755)
    return binary


class RoutingBundleFixtures(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.app = self.root/"Topspot.app"
        self.base = "dev.example.lab"
        host = self.app/"Contents/Info.plist"
        host.parent.mkdir(parents=True)
        host.write_bytes(plistlib.dumps({"CFBundleIdentifier": self.base+".mac", "PassthroughID": self.base}))
        notice = self.root / "Vendor/HevSocks5Tunnel/LICENSES.md"
        notice.parent.mkdir(parents=True)
        notice.write_bytes(b"synthetic notices\n")
        self.binary = add_fixture(self.app, self.root, self.base)
        self.daemon = self.app/"Contents/Library/LaunchDaemons/TopspotRouting.plist"

    def check(self):
        check_routing_bundle(self.app, self.root)

    def test_thin_and_universal_arm64_nondefault_identifier(self):
        self.check()
        thin = self.binary.read_bytes()
        self.binary.write_bytes(struct.pack(">IIiiIII", 0xcafebabe, 1, 0x0100000c, 0, 28,
                                             len(thin), 2) + thin)
        self.check()

    def test_missing_helper_wrong_permissions_and_missing_notice(self):
        self.binary.chmod(0o644)
        with self.assertRaisesRegex(RoutingBundleError, "not executable"): self.check()
        self.binary.unlink()
        with self.assertRaisesRegex(RoutingBundleError, "TopspotRouting"): self.check()
        add_fixture(self.app, self.root, self.base)
        (self.app/"Contents/Resources/LICENSES.md").write_bytes(b"unrelated")
        with self.assertRaisesRegex(RoutingBundleError, "notices"): self.check()

    def test_extra_daemon_and_implicit_enablement_fail(self):
        extra = self.daemon.with_name("NotInBuildPlan.plist")
        extra.write_bytes(self.daemon.read_bytes())
        with self.assertRaisesRegex(RoutingBundleError, "unexpected embedded"): self.check()
        extra.unlink()
        original = plistlib.loads(self.daemon.read_bytes())
        for change in [{"KeepAlive": True}, {"RunAtLoad": True}, {"MachServices": {self.base+".routing": 1}},
                       {"Label": "$(TOPSPOT_ID).routing"}, {"BundleProgram": "OtherProgram"}]:
            with self.subTest(change=change):
                self.daemon.write_bytes(plistlib.dumps({**original, **change}))
                with self.assertRaisesRegex(RoutingBundleError, "activation policy"): self.check()

    def test_truncated_plist_and_external_file_do_not_pass(self):
        original = self.daemon.read_bytes()
        self.daemon.write_bytes(b'<?xml version="1.0"?><plist><dict>')
        with self.assertRaisesRegex(RoutingBundleError, "invalid routing"): self.check()
        self.daemon.write_bytes(original)
        outsider = self.root / "not-in-app"
        self.binary.rename(outsider)
        self.binary.symlink_to(outsider)
        with self.assertRaisesRegex(RoutingBundleError, "non-contained"): self.check()

    def test_helper_deployment_floor_supports_the_mac_app_minimum(self):
        for version in (0x0e0000, 0x0e0500):  # macOS 14.0 and 14.5
            with self.subTest(version=version):
                self.binary.write_bytes(mach_fixture(self.base, min_macos=version))
                self.check()
        for version in (0, 0x0e0501, 0x0f0000):  # unset, 14.5.1 and 15.0
            with self.subTest(version=version):
                self.binary.write_bytes(mach_fixture(self.base, min_macos=version))
                with self.assertRaisesRegex(RoutingBundleError, "deployment minimum"):
                    self.check()

    def test_wrong_binary_identity_platform_and_malformed_headers(self):
        self.binary.write_bytes(mach_fixture(self.base, host_id="dev.example.wrong"))
        with self.assertRaisesRegex(RoutingBundleError, "identity mismatch"): self.check()
        for binary in [mach_fixture(self.base, platform=2), mach_fixture(self.base, sections=2),
                       self.binary.read_bytes()[:80], b"plain text"]:
            with self.subTest(length=len(binary)):
                with self.assertRaises(RoutingBundleError): embedded_info(binary)


if __name__ == "__main__":
    unittest.main()
