#!/usr/bin/env python3
"""Build a pinned, unmodified lwIP stack and existing Topspot SOCKS/Mux code offline."""
import argparse
import hashlib
import importlib.util
import io
import ipaddress
import struct
import shutil
import subprocess
import tarfile
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
GATEWAY = ROOT / "tools/tests/topspot-ios/gateway-handoff/test.py"
DEPENDENCY_SHA256 = "ce0b7461c0ad9602c376f0bf07c5eb7253b48c7bf66f011c6bf3e2a96731c539"
DEPENDENCY_DIR = "lwip-STABLE-2_2_1_RELEASE"


def section(source, start, end):
    pos = source.index(start)
    return source[pos:source.index(end, pos)]


def native_sources(archive, temp):
    # Pin the bytes before any extraction, never extract links or out-of-tree paths.
    with archive.open("rb") as data:
        pinned_bytes = data.read(2_000_001)
    if hashlib.sha256(pinned_bytes).hexdigest() != DEPENDENCY_SHA256:
        raise SystemExit("Refusing archive: lwIP 2.2.1 SHA256 does not match pinned archive")
    with tarfile.open(fileobj=io.BytesIO(pinned_bytes), mode="r:gz") as handle:
        for member in handle.getmembers():
            target = Path(member.name)
            if not member.isfile() or target.is_absolute() or ".." in target.parts:
                continue
            if target.parts[:2] != (DEPENDENCY_DIR, "src") and target.parts != (DEPENDENCY_DIR, "COPYING"):
                continue
            safe = temp / target
            safe.parent.mkdir(parents=True, exist_ok=True)
            with handle.extractfile(member) as infile, safe.open("wb") as outfile:
                shutil.copyfileobj(infile, outfile)
    source = temp / DEPENDENCY_DIR / "src"
    all_sources = [HERE / "fixture.c", HERE / "tcp_fixture.c", source / "netif/ethernet.c",
                   *sorted((source / "core").glob("*.c")),
                   *sorted((source / "core/ipv4").glob("*.c"))]
    objects = []
    for index, path in enumerate(all_sources):
        obj = temp / f"lwip-{index}.o"
        subprocess.run(["clang", "-std=c11", "-g", "-O1", "-I", str(HERE),
                        "-I", str(source / "include"), "-c", str(path), "-o", str(obj)],
                       check=True, timeout=30)
        objects.append(str(obj))
    return objects


# Test inputs and golden outputs use an independent byte-level reference, NOT a
# transport implementation or dependency in the actual C/Swift stack adapter.
def checksum(data):
    padded = data + bytes(len(data) % 2)
    total = sum(struct.unpack(f"!{len(padded) // 2}H", padded))
    while total > 65535:
        total = (total & 65535) + (total >> 16)
    return total ^ 65535


mac_host = bytes.fromhex("02 00 00 00 00 02")
mac_gateway = bytes.fromhex("02 00 00 00 00 01")
ip_host = ipaddress.IPv4Address("192.0.2.2").packed
ip_gateway = ipaddress.IPv4Address("192.0.2.1").packed
ip_other = ipaddress.IPv4Address("192.0.2.3").packed
request, response = b"mac request data!", b"relay response"


def ethernet_udp(data, src_ip, dst_ip, src_mac, dst_mac, src_port, dst_port):
    addresses = src_ip + dst_ip
    udp = struct.pack("!HHHH", src_port, dst_port, len(data) + 8, 0)
    udp_checksum = checksum(addresses + struct.pack("!BBH", 0, 17, len(data) + 8) + udp + data)
    ip = struct.pack("!BBHHHBBH", 0x45, 0, len(data) + 28, 0, 0, 64, 17, 0) + addresses
    return (dst_mac + src_mac + b"\x08\x00" + ip[:10] + struct.pack("!H", checksum(ip)) + ip[12:]
            + udp[:6] + struct.pack("!H", udp_checksum or 65535) + data)


def sample_frames():
    arp = b"\x08\x06" + struct.pack("!HHBB", 1, 0x0800, 6, 4)
    frames = {
        "request": request,
        "tcpRequest": b"Mac-local TCP app bytes",
        "tcpResponse": b"scripted TCP response",
        "response": response,
        "host": mac_host,
        "gateway": mac_gateway,
        "hostIP": ip_host,
        "gatewayIP": ip_gateway,
        "arpQuery": b"\xff" * 6 + mac_host + arp + b"\x00\x01" + mac_host + ip_host + b"\x00" * 6 + ip_gateway,
        "arpReply": mac_host + mac_gateway + arp + b"\x00\x02" + mac_gateway + ip_gateway + mac_host + ip_host,
        "query": ethernet_udp(request, ip_host, ip_gateway, mac_host, mac_gateway, 51234, 9000),
        "badDestination": ethernet_udp(request, ip_host, ip_other, mac_host, mac_gateway, 51234, 9000),
        "badPort": ethernet_udp(request, ip_host, ip_gateway, mac_host, mac_gateway, 51234, 9001),
        "tooLarge": ethernet_udp(bytes(513), ip_host, ip_gateway, mac_host, mac_gateway, 51234, 9000),
        "roundTrip": ethernet_udp(response, ip_gateway, ip_host, mac_gateway, mac_host, 9000, 51234),
    }
    return "\n".join(f"    static let {name}: [UInt8] = [{', '.join(map(str, val))}]"
                     for name, val in frames.items())


def compose_socks(production):
    # Keep production CONNECT/UDP command admission, header parsing and UDP
    # framing decoder. Replace outbound sockets with a scripted application sink.
    template = (GATEWAY.parent / "GreetingHarness.swift").read_text()
    append = (HERE / "ScriptedSOCKS.inc").read_text()
    registration = section(production, "    public var activeSessions:", "    fileprivate func authenticate")
    greeting = section(production, "    init(server: SOCKS5Server, stream: ByteStream)", "    private func readAuth()")
    wire = section(production, "public enum SOCKS5 {", "/// The network new outbound")
    request = section(production, "    private func readRequest()", "    // MARK: CONNECT")
    datagram = section(production, "    private func readDatagramFrame()", "    /// Human wording")
    return (template.replace("import Foundation", "import Foundation\nimport Network")
            .replace("// PRODUCTION GREETING CONSTANTS", wire)
            .replace("// PRODUCTION REGISTRATION", registration)
            .replace("// PRODUCTION START, READ, WRITE AND GREETING", greeting)
            .replace("let maxSessions: Int; let handshakeTimeout: TimeInterval",
                     "let maxSessions: Int; let handshakeTimeout: TimeInterval; "
                     "var allowUDP = true, refuseLocalDestinations = true, logsDestinations = false")
            .replace("    private var requestPrefixes:", "    let counter = Counter()\n    private var requestPrefixes:")
            .replace("    func consumed(_ bytes: Data)", "    func dnsRedirectTarget(for address: SOCKS5.Address) "
                     "-> NWEndpoint? { nil }\n    func consumed(_ bytes: Data)")
            .replace(section(template, "    // Stop at the request boundary.", "    // No Network objects"),
                     append.replace("// PRODUCTION REQUEST", request).replace("// PRODUCTION DATAGRAM", datagram))
            + "\nstruct Counter { func addTx(_ n: Int) {} }\n"
              "enum DNSRedirect { static func applies(to: SOCKS5.Address) -> Bool { false } }\n"
              "func ptPrivate<T>(_ value: T) -> T { value }\n"
              "struct FixtureUDPPeer { let send: (Data) -> Void }\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--lwip-archive", type=Path, required=True, help="verified, already downloaded upstream tar.gz")
    args = parser.parse_args()
    module = importlib.util.spec_from_file_location("gateway_handoff", GATEWAY)
    assert module and module.loader
    gateway = importlib.util.module_from_spec(module)
    module.loader.exec_module(gateway)
    fixture = (HERE / "Scenario.swift").read_text().replace("// GOLDEN FIXTURES", sample_frames())
    fixture = fixture.replace("// MAC-LOCAL TCP SCENARIO", (HERE / "TCPScenario.inc").read_text())
    with tempfile.TemporaryDirectory(prefix="topspot-lwip-offline-") as name:
        temp = Path(name)
        objects = native_sources(args.lwip_archive, temp)
        executable = gateway.build(temp, main_transform=lambda base: gateway.preamble(base) + "\n" + fixture,
                             socks_source=compose_socks, extra_sources=["-I", HERE, *objects,
                             ROOT / "tools/ethernet-frame-fixture/FrameBoundary.swift"])
        subprocess.run([executable], check=True, timeout=15)


if __name__ == "__main__":
    main()
