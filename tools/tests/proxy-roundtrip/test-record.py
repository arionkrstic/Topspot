"""Check RecordByteStream terminal semantics, not the Apple transport adapters."""
import argparse
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source', type=Path, default=ROOT / 'Topspot/Shared/RecordByteStream.swift')
    args = parser.parse_args()
    if not shutil.which('swiftc'):
        return 77
    with tempfile.TemporaryDirectory(prefix='topspot-record-terminal-') as name:
        tmp = Path(name)
        protocol = ROOT / 'Packages/PassthroughCore/Sources/PassthroughCore/ByteStream.swift'
        parts = [protocol.read_text().split('/// A TCP connection as a')[0],
                 args.source.read_text().split('extension RecordByteStream {')[0],
                 (HERE / 'OvernightL1RecordTerminal.swift').read_text()]
        # Linux has neither the Apple adapter modules nor the SDK. The class,
        # protocol, buffer, locks and callbacks under test are the actual sources.
        (tmp / 'main.swift').write_text('\n'.join(line for p in parts for line in p.splitlines()
                    if line not in ('import Network', 'import PassthroughCore', 'import TopspotNetwork')))
        exe = tmp / 'terminal'
        subprocess.run(['swiftc', '-swift-version', '5', '-module-cache-path', str(tmp/'cache'),
                        str(tmp/'main.swift'), '-o', str(exe)], timeout=90, check=True)
        attempts = [subprocess.run([str(exe), case], timeout=5).returncode for case in ('local', 'remote')]
        return int(any(attempts))


if __name__ == '__main__':
    sys.exit(main())
