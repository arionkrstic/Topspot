#!/usr/bin/env python3
"""Check effective Mac Xcode settings for the separate Passthrough distribution.

Supply JSON from xcodebuild -showBuildSettings -json for the host and helper
at the same revision/configuration. Inspects configuration only, not signing,
registration, execution, route ownership or real connectivity. Never invokes
Xcode, launches a helper or changes any system settings.
"""
import argparse
import json
import plistlib
from pathlib import Path


def validate(profile, host, helper, project):
    direct = profile == 'direct'
    if profile not in {'direct', 'sandboxed'}:
        raise ValueError('unknown distribution')
    def require(ok, reason):
        if not ok:
            raise ValueError(reason)
    def has(target, flag):
        return flag in target.get('SWIFT_ACTIVE_COMPILATION_CONDITIONS', '').split()
    for target in (host, helper):
        require(has(target, 'TOPSPOT_NATIVE_ROUTING') == direct,
                'native helper activation flag does not match distribution')
        require(target.get('ENABLE_HARDENED_RUNTIME') == 'YES', 'missing hardened runtime')
    require(has(helper, 'TOPSPOT_PASSTHROUGH_HELPER'), 'missing upstream helper source selection')
    require(not has(host, 'TOPSPOT_PASSTHROUGH_HELPER'), 'helper-source flag on host')
    require(helper.get('ENABLE_APP_SANDBOX') == 'NO', 'privileged service configured as sandboxed')
    base = host.get('TOPSPOT_ID')
    require(bool(base) and host.get('PRODUCT_BUNDLE_IDENTIFIER') == base + '.mac'
            and helper.get('PRODUCT_BUNDLE_IDENTIFIER') == base + '.routing', 'mismatched bundle identities')
    ent = 'Config/PassthroughDirect.entitlements' if direct else 'Topspot/macOS/TopspotMac.entitlements'
    require(host.get('CODE_SIGN_ENTITLEMENTS') == ent, 'wrong host entitlement file')
    with (project / ent).open('rb') as f:
        keys = plistlib.load(f)
    if direct:
        require(host.get('ENABLE_APP_SANDBOX') == 'NO', 'direct host must explicitly disable sandbox')
        require(set(keys) == {'keychain-access-groups'}, 'unexpected direct host entitlement')
    else:
        require(keys.get('com.apple.security.app-sandbox') is True, 'sandboxed host lost sandbox entitlement')
    require(keys.get('keychain-access-groups') == ['$(AppIdentifierPrefix)$(TOPSPOT_ID).mac'],
            'host Keychain group differs from the Topspot identity')


def read(path, target):
    rows = json.loads(path.read_text())
    matchs = [item['buildSettings'] for item in rows if item['target'] == target]
    if len(matchs) != 1:
        raise ValueError('expected precisely one settings record for ' + target)
    return matchs[0]


if __name__ == '__main__':
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('profile', choices=['direct', 'sandboxed'])
    p.add_argument('host', type=Path)
    p.add_argument('helper', type=Path)
    p.add_argument('--project', type=Path, default=Path(__file__).resolve().parents[1])
    a = p.parse_args()
    try:
        validate(a.profile, read(a.host, 'TopspotMac'), read(a.helper, 'TopspotRouting'), a.project)
    except (OSError, KeyError, ValueError, plistlib.InvalidFileException) as e:
        p.exit(1, 'Build profile failed: ' + str(e) + '\n')
    print(a.profile + ' build configuration passed (no runtime or signing claim).')
