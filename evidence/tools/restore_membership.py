"""Read-only: verify the generated Debug helper compile list AND linked code.

Pass the exact same fresh build's TopspotRouting.SwiftFileList and embedded
TopspotRouting binary. No helper is executed. This is not runtime acceptance.
"""
from pathlib import Path
import argparse
import subprocess


def inspect_sources(lines):
    paths = [Path(x.strip().strip('"')) for x in lines if x.strip()]
    def selected(s): return sum(tuple(x.parts[-len(s):]) == s for x in paths)
    required = [('macOS','Helper','TunnelEngine.swift'),('macOS','Helper','EngineProcess.swift')]
    if any(selected(x) != 1 for x in required):
        return False, 'The helper target did not compile both single-sourced Passthrough inputs exactly once.'
    if selected(('Topspot','RoutingHelper','Tunnel.swift')):
        return False, 'The legacy fixture-only engine source remains in the helper target.'
    return True, 'Generated helper source membership verified.'


def inspect_symbols(symbols):
    # Mangled Swift method names from a non-stripped Debug helper. Presence alone
    # says nothing about whether a production Connect ever invoked a method.
    names = [s.strip() for s in symbols if s.strip()]
    if any('14TopspotRouting' in n and '11TrialTunnel' in n for n in names):
        return False, 'The superseded TrialTunnel implementation is still present in the helper.'
    wanted = ['TunnelEngineC5start','EngineChildC5spawn','EngineProcessO3run']
    if not all(any('14TopspotRouting' in n and t in n for n in names) for t in wanted):
        return False, 'Missing expected linked upstream helper methods; use the unstripped Debug helper.'
    if '_hev_socks5_tunnel_main_from_str' not in names:
        return False, 'Vendored Hev entry point was not found in the defined symbols.'
    return True, 'Upstream engine, child and Hev code are linked; execution remains a separate test.'


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('swift_file_list',type=Path)
    p.add_argument('helper',type=Path)
    args = p.parse_args()
    try:
        if (args.swift_file_list.name != 'TopspotRouting.SwiftFileList'
                or args.helper.name != 'TopspotRouting' or not args.helper.is_file()):
            raise ValueError
        ok, reason = inspect_sources(args.swift_file_list.read_text().splitlines()); print(reason)
        if not ok: return 1
        r = subprocess.run(['/usr/bin/nm','-arch','arm64','-U','-j',str(args.helper.resolve())],
                           stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,timeout=15,check=True)
        ok, reason = inspect_symbols(r.stdout.decode('utf-8').splitlines()); print(reason)
        return 0 if ok else 1
    except (ValueError,OSError,UnicodeError,subprocess.SubprocessError):
        print('The two build products could not be inspected.')
        return 2


if __name__ == '__main__':
    raise SystemExit(main())
