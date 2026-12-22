"""UI wiring contract + executable confirmation and display-lease replay; no device settings."""
from pathlib import Path
import argparse
import subprocess
import tempfile

here = Path(__file__).resolve().parent
ios = here.parents[3] / 'Topspot/iOS'


def check_wiring():
    view = (ios / 'GatewayView.swift').read_text()
    display = (ios / 'PocketModeView.swift').read_text()
    # Regression: the old warning's onDismiss read only a Boolean, running and scene,
    # so loss or substitution of its Mac between tap and dismissal could dim the phone.
    assert 'pocketRequested && gateway.running' not in view, 'deferred unscoped consent still drives the display'
    assert '.fullScreenCover(item: pocketPresentation)' in view
    assert 'running ? liveConnectionID : nil' in view
    assert '.onChange(of: gateway.pocketConnection)' in view
    assert 'pocket.invalidate(live:' in view
    assert 'pocket.confirm(request, live: gateway.pocketConnection' in view
    assert 'pocket.cancel(request)' in view
    assert 'let origin = monitorConnectionID' in view
    assert 'origin == gateway.pocketConnection' in view
    assert 'pocket.request(origin: origin, live: gateway.pocketConnection' in view
    assert 'PocketModeView(isCurrent:' in view
    entry = display[display.index('private func enter()'):display.index('private func leaveIfUnsafe()')]
    assert entry.index('guard isCurrent()') < entry.index('UIScreen.main.brightness = 0')
    assert '.onDisappear(perform: restore)' in display


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--wiring-only', action='store_true', help='inspect sources only; no runtime claim')
    args = parser.parse_args()
    check_wiring()
    print('Pocket confirmation: source wiring passed.', flush=True)
    if not args.wiring_only:
        with tempfile.TemporaryDirectory() as work:
            exe = Path(work) / 'pocket-consent'
            view = (ios / 'GatewayView.swift').read_text()
            start = view.index('    private func stopMonitor()')
            methods = view[start:view.index('    #endif', start)]
            fixture = Path(work) / 'PresentationFixture.swift'
            fixture.write_text((here / 'PresentationFixture.swift').read_text()
                               .replace('    // MONITOR HANDLERS', methods))
            subprocess.run(['swiftc', str(ios / 'PocketConsent.swift'), str(ios / 'PocketModeSession.swift'),
                            str(ios / 'TrafficMovie.swift'), str(fixture), str(here / 'main.swift'),
                            '-o', str(exe)], check=True, timeout=60)
            subprocess.run([str(exe)], check=True, timeout=10)
