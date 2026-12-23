"""Compile production iOS transition methods with inert OS and transport boundaries."""
from pathlib import Path
import subprocess, tempfile

here = Path(__file__).resolve().parent
root = here.parents[2]
ios = root / 'Topspot/iOS'
source = (ios/'GatewayController.swift').read_text()
pip = (ios/'TrafficPiP.swift').read_text()
stats = (root/'Packages/PassthroughCore/Sources/PassthroughCore/Stats.swift').read_text()
summary = (root/'Packages/TopspotCore/Sources/TopspotCore/ActivityThrottle.swift').read_text()

def between(text, first, last):
    start = text.index(first)
    return text[start:text.index(last, start)]

transitions = between(source, '    private final class TransferFinish', '    // MARK: User actions')
actions = between(source, '    func start()', '    @discardableResult\n    private func saveLedger()')
# Use the shipping connection reconciliation and its order relative to publishing
# the new peer rather than reimplementing that ordering in the event adapter.
a = source.index('        if muxOwner != nil, gateway.client != muxOwner')
effect_tail = source[source.index('\n', a):source.index('        if !controlConnected', a)]
totals = between(source, '    func trafficMovieTotals(', '    private var backgroundTraffic:')
settings = between(source, '    private struct TrafficScope:', '    private var sampler:')
sample = between(source, '    private func syncTrafficScope()', '    // MARK: Data links')
readout = between(source, '    var readout: GatewayReadout', '    // MARK: Traffic')
methods = totals + transitions + actions + settings + sample + readout
cellular_end = 'self.driver.post(.cellularChanged(available))'
cellular = source[source.index('                let available = path.status'):source.index(cellular_end) + len(cellular_end)]
models = (between(stats, 'public struct ThroughputSample', 'public enum ByteFormat')
          + source[source.index('struct GatewayTraffic:'):]
          + between(summary, 'public struct GatewaySummary', '/// Decides when to push')
          + (ios/'GatewayReadout.swift').read_text().removeprefix('import TopspotCore\n'))
monitor = between(pip, '    func resetTrafficMeasurement()', '    private func frame(')
with tempfile.TemporaryDirectory() as work:
    fixture = Path(work)/'Gateway.swift'
    exe = Path(work)/'gateway'
    fixture.write_text((here/'GatewayFixture.swift').read_text().replace('// METHODS',methods)
                       .replace('// PUBLISH CONNECTION',effect_tail)
                       .replace('// CELLULAR CALLBACK',cellular)
                       .replace('// COUNTER MODELS',models)
                       .replace('// MONITOR METHODS',monitor))
    subprocess.run(['swiftc','-parse-as-library','-swift-version','5','-D','TOPSPOT_TRAFFIC_PIP',
                    '-module-cache-path',str(Path(work)/'cache'),str(ios/'BackgroundTraffic.swift'),str(ios/'TrafficMovie.swift'),
                    str(here/'lane4-diagnostics.swift'),str(here/'rate-scope.swift'),str(fixture),'-o',str(exe)],check=True,timeout=60)
    subprocess.run([str(exe)],check=True,timeout=10)
