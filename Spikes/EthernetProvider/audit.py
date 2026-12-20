#!/usr/bin/env python3
"""Read-only, redacted preflight for an already-built Developer ID probe bundle (Darwin).
Not a provisioning, trust/notarization or approval check. Never installs or starts anything.
"""
import pathlib
import plistlib
import subprocess
import sys

NE = "com.apple.developer.networking.networkextension"
INSTALL = "com.apple.developer.system-extension.install"
MODE = "packet-tunnel-provider-systemextension"


def command(*args):
    return subprocess.run(args, capture_output=True, check=False)


def inspect(path):
    # Do not display the raw signature, group, team, application ID or profile.
    signed = command("/usr/bin/codesign", "--verify", "--strict", str(path)).returncode == 0
    raw = command("/usr/bin/codesign", "-d", "--entitlements", ":-", str(path))
    try:
        ent = plistlib.loads(raw.stdout)
    except (ValueError, plistlib.InvalidFileException):
        ent = {}
    desc = command("/usr/bin/codesign", "-d", "--verbose=4", str(path)).stderr.decode(errors="replace")
    team = next((s[15:] for s in desc.splitlines() if s.startswith("TeamIdentifier=")), "")
    team = "" if team == "not set" else team
    return signed, ent, team, any(s.startswith("Authority=Developer ID Application:") for s in desc.splitlines())


def audit(app):
    if not app.is_dir() or not (app / "Contents/Info.plist").is_file():
        print("Not a macOS application bundle.")
        return 2
    sig, host, hostteam, devid = inspect(app)
    contained = list((app/"Contents/Library/SystemExtensions").glob("*.systemextension"))
    checks = {"host signature valid": sig, "host has signing team": bool(hostteam),
              "host uses Developer ID distribution signature": devid,
              "host is sandboxed": host.get("com.apple.security.app-sandbox") is True,
              "host has system-extension install entitlement": host.get(INSTALL) is True,
              "host has Developer ID packet tunnel entitlement": MODE in host.get(NE, []),
              "exactly one embedded system extension": len(contained) == 1}
    if len(contained) == 1:
        sig, ext, extteam, devid = inspect(contained[0])
        checks.update({"provider signature valid": sig, "provider uses Developer ID": devid,
                       "provider team matches signed host": bool(extteam) and extteam == hostteam,
                       "provider is sandboxed": ext.get("com.apple.security.app-sandbox") is True,
                       "provider has Developer ID packet tunnel entitlement": MODE in ext.get(NE, [])})
    for title, result in checks.items():
        print(("present: " if result else "missing or unverified: ") + title)
    print("No registration, profile validation, OS approval, interface or connectivity was tested.")
    return 0 if all(checks.values()) else 1


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("Usage: python3 audit.py /path/to/candidate.app")
    sys.exit(audit(pathlib.Path(sys.argv[1])))
