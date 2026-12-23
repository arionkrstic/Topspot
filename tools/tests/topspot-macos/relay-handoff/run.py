#!/usr/bin/env python3
"""Exercise Mac adapter callback order without radios, routes, IOKit or a real mux."""
from pathlib import Path
import subprocess
import tempfile

here = Path(__file__).resolve().parent
root = here.parents[3]
source = (root / 'Topspot/macOS/ClientController.swift').read_text()

def member(signature, text=source):
    first = text.index('    ' + signature)
    last = text.index('\n    }', first) + len('\n    }')
    return text[first:last]

members = ('var proxyIsUsable:', 'private func updateRoutingReadiness()', 'private func detach(',
           'private func attachMux(', 'private func resume(', 'private func retireMux()',
           'private func dataEvent(', 'private func deliver(')
with tempfile.TemporaryDirectory() as tmp:
    tmp = Path(tmp)
    fixture = tmp / 'Fixture.swift'
    radio_getter = next(line for line in source.splitlines() if line.strip().startswith('var pairingBluetooth:'))
    radio = source[source.index('        central.onAvailability ='):source.index('        central.onDiscovered =')]
    fixture.write_text((here / 'Fixture.swift').read_text().replace(
        '    // PRODUCTION PAIRING RADIO GETTER', radio_getter).replace(
        '        // PRODUCTION RADIO SUBSCRIPTION', radio).replace(
        '    // PRODUCTION ADAPTER METHODS', '\n'.join(map(member, members))))
    route = (root / 'Topspot/macOS/RouteTrial.swift').read_text()
    recovery = tmp / 'Recovery.swift'
    methods = [member(signature, route) for signature in (
        'private func sync()', 'var canCheckRestoration:', 'func checkRestoration()', 'func remove()', 'func connect()')]
    recovery.write_text((here / 'Recovery.swift').read_text()
                        .replace('    // PRODUCTION RECOVERY METHODS', '\n'.join(methods))
                        .replace('    // PRODUCTION CONNECT METHOD', member('func connect()')))
    subprocess.run(['swiftc', '-swift-version', '5', '-whole-module-optimization', '-j', '2',
                    '-module-cache-path', str(tmp / 'cache'), '-parse-as-library',
                    *sorted((root / 'Packages/TopspotCore/Sources/TopspotCore').glob('*.swift')),
                    str(fixture), str(recovery), '-o', str(tmp / 'check')], check=True, timeout=180)
    subprocess.run([str(tmp / 'check')], check=True, timeout=30)
