"""Compile the shipping controller's AVKit transition methods, without an Apple SDK."""
import os
from pathlib import Path
import subprocess
import tempfile

here = Path(__file__).resolve().parent
ios = Path(os.environ.get('PIP_IOS_SOURCE', here.parents[3] / 'Topspot/iOS'))
source = (ios / 'TrafficPiP.swift').read_text()


def method(signature):
    start = source.index('    ' + signature)
    pos = start + source[start:].index('{')
    depth = 1
    end = pos + 1
    while depth:
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    return source[start:end] + '\n'


methods = ''.join(method(m) for m in [
    'private func tryStart()', 'func stop()', 'private func finish(',
    'func pictureInPictureControllerDidStartPictureInPicture(',
    'func pictureInPictureController(_ player: AVPictureInPictureController, failedToStartPictureInPictureWithError',
    'func pictureInPictureControllerDidStopPictureInPicture('])
fixture = (here / 'Adapter.swift').read_text()
if 'TrafficPiPLifetime()' in source:
    fixture = fixture.replace('// CONNECTION', method('private var currentConnection:'))
    fixture = fixture.replace('// STATE', 'private var lifetime = TrafficPiPLifetime()')
    fixture = fixture.replace('// BIND', 'lifetime.open()')
else:
    # The pinned parent used two flags. Compile its actual methods too.
    fixture = fixture.replace('// STATE', 'private var starting = false, stopping = false')
    fixture = fixture.replace('// BIND', 'starting = false; stopping = false')
with tempfile.TemporaryDirectory() as temp:
    swift = Path(temp) / 'Driver.swift'
    exe = Path(temp) / 'checks'
    swift.write_text(fixture.replace('// METHODS', methods))
    subprocess.run(['swiftc', '-parse-as-library', '-swift-version', '5', str(ios / 'TrafficMovie.swift'),
                    str(swift), '-o', str(exe)], check=True, timeout=40)
    subprocess.run([str(exe)], cwd=temp, check=True, timeout=15)
