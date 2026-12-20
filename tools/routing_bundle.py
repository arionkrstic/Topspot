"""Read-only build-product check; never start, install, sign or register the helper.

Checks packaging and identifiers, not code signatures, XPC authentication, the
compilation flag, crash cleanup or runtime behavior. Run the separate release-wiring and OS gates.
"""
import os
import plistlib
import re
import struct
from pathlib import Path
from xml.parsers.expat import ExpatError


# Topspot.yml promises the shipping Mac app can run on 14.5. The bundled tool
# cannot require a newer OS, even if both still link on the build machine.
_HOST_MACOS_MIN = (14 << 16) | (5 << 8)


class RoutingBundleError(ValueError):
    pass


def require(ok, message):
    if not ok:
        raise RoutingBundleError(message)


def checked_file(root, relative):
    path = root / relative
    require(path.is_file() and path.resolve().is_relative_to(root.resolve()),
            "missing or non-contained " + relative)
    return path


def plist(data):
    try:
        value = plistlib.loads(data)
    except (ValueError, ExpatError, OverflowError) as exc:
        raise RoutingBundleError("invalid routing payload plist") from exc
    require(isinstance(value, dict), "expected a routing payload dictionary")
    return value


def arm64_slice(data):
    arch = 0x0100000C
    fmt = {b"\xca\xfe\xba\xbe": ">iiIII", b"\xca\xfe\xba\xbf": ">iiQQII"}.get(data[:4])
    if fmt is None:
        return data
    require(len(data) >= 8, "truncated universal helper header")
    count = struct.unpack_from(">I", data, 4)[0]
    size = struct.calcsize(fmt)
    require(0 < count <= (len(data) - 8) // size, "invalid universal helper table")
    match = []
    for i in range(count):
        cpu, _, start, length, *_ = struct.unpack_from(fmt, data, 8 + i * size)
        if cpu == arch:
            require(start >= 8 + count * size and length <= len(data) - start, "invalid arm64 slice")
            match.append((start, length))
    require(len(match) == 1, "expected one arm64 slice")
    start, length = match[0]
    return memoryview(data)[start:start + length]


def embedded_info(data):
    """Read only the arm64 Mach-O load commands and __TEXT,__info_plist."""
    b = arm64_slice(data)
    require(len(b) >= 32, "missing helper executable header")
    magic, cpu, _, kind, cmds, cmdbytes, _, _ = struct.unpack_from("<8I", b)
    require((magic, cpu, kind) == (0xfeedfacf, 0x0100000c, 2), "expected an arm64 Mach-O executable")
    pos, end = 32, 32 + cmdbytes
    require(end <= len(b), "truncated load commands")
    found, min_macos = None, None
    for _ in range(cmds):
        require(pos + 8 <= end, "truncated load command")
        cmd, size = struct.unpack_from("<II", b, pos)
        require(size >= 8 and pos + size <= end, "invalid load command size")
        if cmd == 0x32:  # LC_BUILD_VERSION
            require(size >= 24 and min_macos is None, "invalid helper build-version command")
            platform, min_macos = struct.unpack_from("<II", b, pos + 8)
            require(platform == 1, "expected macOS helper build platform")
        if cmd == 0x19:  # LC_SEGMENT_64
            require(size >= 72, "short segment command")
            nsects = struct.unpack_from("<I", b, pos + 64)[0]
            require(nsects <= (size - 72) // 80, "short section table")
            for n in range(nsects):
                section, segment, _, length, offset = struct.unpack_from("<16s16sQQI", b, pos + 72 + 80*n)
                if (bytes(b[pos+8:pos+24]).rstrip(b"\0"), segment.rstrip(b"\0"),
                    section.rstrip(b"\0")) == (b"__TEXT", b"__TEXT", b"__info_plist"):
                    require(found is None and offset >= end and 0 < length <= len(b) - offset,
                            "invalid embedded helper Info.plist section")
                    raw = bytes(b[offset:offset + length])
                    found = plist(raw if raw.startswith(b"bplist") else raw.rstrip(b"\0"))
        pos += size
    require(pos == end and min_macos is not None and found is not None, "missing macOS helper build metadata")
    require(0 < min_macos <= _HOST_MACOS_MIN, "helper deployment minimum must not exceed macOS 14.5")
    return found


def check_routing_bundle(app: Path, source_root: Path) -> None:
    """Verify the built non-running Mac product, accepting the developer's bundle prefix."""
    try:
        host = plist(checked_file(app, "Contents/Info.plist").read_bytes())
        base = host.get("PassthroughID")
        require(isinstance(base, str) and re.fullmatch(r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+", base)
                and host.get("CFBundleIdentifier") == base + ".mac", "invalid host routing identity")
        label = base + ".routing"
        rel = "Contents/Library/LaunchDaemons/TopspotRouting.plist"
        path = checked_file(app, rel)
        require(sorted(p.name for p in path.parent.glob("*.plist")) == [path.name],
                "unexpected embedded daemon definition")
        daemon = plist(path.read_bytes())
        expected = {"Label": label, "BundleProgram": "Contents/MacOS/TopspotRouting",
                    "MachServices": {label: True}, "AssociatedBundleIdentifiers": [base + ".mac"],
                    "ProcessType": "Interactive"}
        # Compare typed plists: an integer 1 is not the plist boolean true.
        require(plistlib.dumps(daemon) == plistlib.dumps(expected),
                "routing daemon definition or activation policy mismatch")
        binary = checked_file(app, expected["BundleProgram"])
        require(os.access(binary, os.X_OK), "embedded routing helper not executable")
        info = embedded_info(binary.read_bytes())
        require(info.get("CFBundleIdentifier") == label and info.get("TopspotBase") == base
                and info.get("CFBundleName") == "TopspotRouting", "embedded helper identity mismatch")
        shipped = checked_file(app, "Contents/Resources/LICENSES.md")
        expected_notice = source_root / "Vendor/HevSocks5Tunnel/LICENSES.md"
        require(shipped.read_bytes() == expected_notice.read_bytes(), "changed routing engine notices")
    except OSError as exc:
        raise RoutingBundleError("unreadable routing build artifact or notice") from exc
