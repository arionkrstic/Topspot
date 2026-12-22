"""Compile production iOS transition methods with inert OS and transport boundaries."""
from pathlib import Path
import subprocess, tempfile

here = Path(__file__).resolve().parent
ios = here.parents[2] / 'Topspot/iOS'
source = (ios/'GatewayController.swift').read_text()
transitions = source[source.index('    private final class TransferFinish'):source.index('    // MARK: User actions')]
a = source.index('    private func sample()')
b = source.index('        let attended =', a)
methods = transitions + source[a:b] + '    }\n'
with tempfile.TemporaryDirectory() as work:
    fixture = Path(work)/'Gateway.swift'
    exe = Path(work)/'gateway'
    fixture.write_text((here/'GatewayFixture.swift').read_text().replace('// METHODS',methods))
    subprocess.run(['swiftc','-parse-as-library','-swift-version','5','-D','TOPSPOT_TRAFFIC_PIP',
                    str(ios/'BackgroundTraffic.swift'),str(fixture),'-o',str(exe)],check=True,timeout=30)
    subprocess.run([str(exe)],check=True,timeout=10)
