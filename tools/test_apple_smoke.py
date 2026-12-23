"""Platform-independent test fixtures for apple-smoke.py (not an Apple build)."""
import contextlib
import importlib.util
import io
import json
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE / "tests"))
from test_overnight_l5_routing_bundle import add_fixture
spec = importlib.util.spec_from_file_location("apple_smoke", HERE / "apple-smoke.py")
smoke = importlib.util.module_from_spec(spec)
spec.loader.exec_module(smoke)


def write(path, obj, fmt=plistlib.FMT_XML):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(plistlib.dumps(obj, fmt=fmt))


class Fixtures(unittest.TestCase):
    def setUp(self):
        # Model a clean build shell regardless of the developer's host configuration.
        env = patch.dict(smoke.os.environ, {"XCODE_XCCONFIG_FILE": ""})
        env.start()
        self.addCleanup(env.stop)
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.work = Path(temp.name)
        self.source = self.work / "source" / "Topspot"
        self.source.mkdir(parents=True)
        for name in smoke.NOTICES:
            dest = self.source.parent / name
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(smoke.ROOT / name, dest)
        engine = self.source.parent / "Vendor/HevSocks5Tunnel/LICENSES.md"
        engine.parent.mkdir(parents=True)
        shutil.copyfile(smoke.ROOT / "Vendor/HevSocks5Tunnel/LICENSES.md", engine)
        for platform in ("macOS", "iOS", "Widgets"):
            dest = self.source / platform
            dest.mkdir(parents=True)
            for name in ("PrivacyInfo.xcprivacy", "Info.plist"):
                shutil.copyfile(smoke.ROOT / "Topspot" / platform / name, dest / name)

    def bundle(self, root, platform):
        widget = platform == "Widgets"
        mac = platform == "macOS"
        name = "TopspotWidgets" if widget else "Topspot"
        contents = root / "Contents" if mac else root
        manifest_dir = contents / "Resources" if mac else contents
        info = {"CFBundleExecutable": name, "CFBundlePackageType": "XPC!" if widget else "APPL",
                "CFBundleVersion": "1", "CFBundleShortVersionString": "0.1.0",
                "CFBundleIdentifier": "org.example.topspot." +
                {"macOS": "mac", "iOS": "ios", "Widgets": "ios.widgets"}[platform],
                "CFBundleSupportedPlatforms": ["MacOSX" if mac else "iPhoneSimulator"]}
        if mac:
            info.update({"LSUIElement": True, "LSMinimumSystemVersion": "14.5.0"})
        elif widget:
            info["NSExtension"] = {"NSExtensionPointIdentifier": "com.apple.widgetkit-extension"}
        else:
            info.update({"NSSupportsLiveActivities": True, "UIBackgroundModes": ["bluetooth-peripheral"],
                         "CFBundleURLTypes": [{"CFBundleURLName": "org.example.topspot.session",
                                              "CFBundleURLSchemes": ["topspot"]}]})
        if not mac:
            info.update({"MinimumOSVersion": "17.5", "UIDeviceFamily": [1]})
        if not widget:
            declared = smoke.plist(self.source / platform / "Info.plist")
            info["PassthroughID"] = "org.example.topspot"
            for key in ("NSBonjourServices", "NSBluetoothAlwaysUsageDescription", "NSLocalNetworkUsageDescription"):
                info[key] = declared[key]
        write(contents / "Info.plist", info, plistlib.FMT_BINARY)
        exe = (contents / "MacOS" if mac else contents) / name
        exe.parent.mkdir(exist_ok=True)
        exe.write_bytes(b"fixture, not an app")
        exe.chmod(0o755)
        manifest_dir.mkdir(exist_ok=True)
        if platform != "Widgets":
            for notice in smoke.NOTICES:
                shutil.copyfile(self.source.parent / notice, manifest_dir / Path(notice).name)
        write(manifest_dir / "PrivacyInfo.xcprivacy",
              smoke.plist(self.source / platform / "PrivacyInfo.xcprivacy"), plistlib.FMT_BINARY)

    def products(self):
        apps = {}
        for scheme, (_, products, platform) in smoke.TARGETS.items():
            app = self.work / scheme / "Build" / "Products" / products / "Topspot.app"
            self.bundle(app, platform)
            if platform == "iOS":
                self.bundle(app / "PlugIns" / "TopspotWidgets.appex", "Widgets")
            else:
                add_fixture(app, self.source.parent)
            apps[platform] = app
        return apps

    def test_phone_profile_outputs_match_each_spec_without_aliasing(self):
        # Read the two shipping phone targets, not identically named schemes or other targets.
        records = {}
        for name in ("Topspot", "TopspotDirect"):
            spec = (smoke.ROOT / (name + ".yml")).read_text().split("  TopspotPhone:\n", 1)[1]
            target = re.split(r"^  [^ #]", spec, maxsplit=1, flags=re.M)[0]
            target = re.sub(r"^\s*#[^\n]*\n", "", target, flags=re.M)
            path = re.search(r"^    info:\n      path: (.+)$", target, re.M)[1]
            modes = re.search(r"^        UIBackgroundModes(?::REPLACE)?: \[(.+)\]$", target, re.M)[1]
            records[name] = (smoke.ROOT / path, [m.strip() for m in modes.split(",")])
        self.assertNotEqual(records["Topspot"][0].resolve(), records["TopspotDirect"][0].resolve(),
                            "second generator overwrites the first project's phone metadata")
        common = []
        for name, (path, modes) in records.items():
            info = smoke.plist(path)
            self.assertEqual(info.pop("UIBackgroundModes"), modes)
            self.assertEqual(modes, ["bluetooth-peripheral"] + (["audio"] if name == "TopspotDirect" else []))
            common.append(info)
        self.assertEqual(*common, "the Direct overlay must inherit the rest of the phone metadata")

    def test_generated_phone_target_contract(self):
        for profile, path in smoke.PHONE_PLISTS.items():
            with self.subTest(profile=profile):
                objects = {
                    "phone": {"isa": "PBXNativeTarget", "name": "TopspotPhone",
                              "buildConfigurationList": "configs", "buildPhases": ["sources", "resources"]},
                    "widget": {"isa": "PBXNativeTarget", "name": "TopspotWidgets", "buildPhases": []},
                    "configs": {"buildConfigurations": ["debug"]},
                    "debug": {"isa": "XCBuildConfiguration", "buildSettings": {"INFOPLIST_FILE": path,
                              "SWIFT_ACTIVE_COMPILATION_CONDITIONS": ("$(inherited) TOPSPOT_TRAFFIC_PIP"
                                                                      if profile == "TopspotDirect" else "")}},
                    "sources": {"isa": "PBXSourcesBuildPhase", "files": ["monitor"]},
                    "resources": {"isa": "PBXResourcesBuildPhase", "files": []},
                    "monitor": {"fileRef": "monitorRef"}, "monitorRef": {"path": "TrafficPiP.swift"},
                    "raw": {"fileRef": "rawRef"}, "rawRef": {"path": "Info.plist"},
                }
                self.assertEqual(smoke.phone_membership(objects, profile), (["TrafficPiP.swift"], []))
                for obj, key, bad_value, error in [
                        ("debug", "buildSettings", {"INFOPLIST_FILE": "wrong"}, "metadata input"),
                        ("debug", "buildSettings", {"INFOPLIST_FILE": path, "SWIFT_ACTIVE_COMPILATION_CONDITIONS":
                            "" if profile == "TopspotDirect" else "TOPSPOT_TRAFFIC_PIP"}, "compiler condition"),
                        ("debug", "buildSettings", {"OTHER_SWIFT_FLAGS[sdk=macosx*]":
                              ["-D", "TOPSPOT_EXPERIMENTAL_VPN_LINK"]}, "experimental VPN link"),
                        ("sources", "files", [], "target membership"),
                        ("widget", "buildPhases", ["sources"], "target membership"),
                        ("resources", "files", ["raw"], "Copy Bundle Resources")]:
                    with self.subTest(obj=obj, key=key), patch.dict(objects[obj], {key: bad_value}):
                        with self.assertRaisesRegex(smoke.CheckFailed, error):
                            smoke.phone_membership(objects, profile)

    def test_generation_rechecks_the_previous_project_in_either_order(self):
        # Simulate only generator side effects, not a native XcodeGen run.
        for overwrite in (None, ("TopspotDirect", 1), ("Topspot", 2)):
            with self.subTest(overwrite=overwrite):
                calls = []
                source = self.source.parent
                def generate(cmd, *, check, cwd):
                    current = Path(cmd[-1]).stem
                    self.assertEqual(cwd, source)
                    calls.append(current)
                    modes = ["bluetooth-peripheral"] + (["audio"] if current == "TopspotDirect" else [])
                    write(source / smoke.PHONE_PLISTS[current], {"UIBackgroundModes": modes})
                    if overwrite == (current, calls.count(current)):
                        other = next(p for p in smoke.PHONE_PLISTS if p != current)
                        write(source / smoke.PHONE_PLISTS[other], {"UIBackgroundModes": modes})
                with patch.object(smoke.subprocess, "run", side_effect=generate), \
                        patch.object(smoke.subprocess, "check_output", return_value=plistlib.dumps({"objects": {}})), \
                        patch.object(smoke, "phone_membership", return_value=([], [])):
                    if overwrite:
                        with self.assertRaisesRegex(smoke.CheckFailed, "background modes changed"):
                            smoke.generate_profiles(source)
                    else:
                        smoke.generate_profiles(source)
                        self.assertEqual(calls, ["Topspot", "TopspotDirect", "Topspot"])

    def test_products_and_cross_format_plists(self):
        for platform, app in self.products().items():
            smoke.check_product(app, self.source, platform)

    def test_missing_helper_and_wrong_session_scheme_are_visible(self):
        apps = self.products()
        (apps["macOS"] / "Contents/MacOS/TopspotRouting").unlink()
        with self.assertRaisesRegex(smoke.CheckFailed, "TopspotRouting"):
            smoke.check_product(apps["macOS"], self.source, "macOS")
        phone = apps["iOS"] / "Info.plist"
        write(phone, {**smoke.plist(phone), "CFBundleURLTypes": [{"CFBundleURLSchemes": ["wrong"]}]})
        with self.assertRaisesRegex(smoke.CheckFailed, "session URL registration"):
            smoke.check_product(apps["iOS"], self.source, "iOS")

    def test_bad_deployment_and_platform_metadata(self):
        apps = self.products()
        mac = apps["macOS"] / "Contents" / "Info.plist"
        phone = apps["iOS"] / "Info.plist"
        widget = apps["iOS"] / "PlugIns" / "TopspotWidgets.appex" / "Info.plist"
        for platform, path, key, value in [
            ("macOS", mac, "LSMinimumSystemVersion", "14.4"),
            ("macOS", mac, "CFBundleSupportedPlatforms", ["iPhoneSimulator"]),
            ("iOS", phone, "MinimumOSVersion", "18.0"),
            ("iOS", phone, "CFBundleSupportedPlatforms", ["iPhoneOS"]),
            ("iOS", phone, "UIDeviceFamily", [1, 2]),
            ("iOS", widget, "UIDeviceFamily", [True]),
            ("iOS", widget, "MinimumOSVersion", "17.5.1"),
            ("iOS", widget, "CFBundleSupportedPlatforms", ["MacOSX"]),
        ]:
            with self.subTest(path=path, key=key):
                info = smoke.plist(path)
                write(path, {**info, key: value})
                try:
                    with self.assertRaisesRegex(smoke.CheckFailed, key):
                        smoke.check_product(apps[platform], self.source, platform)
                finally:
                    write(path, info)

    def test_generic_iphoneos_metadata_requires_matching_widget_sdk(self):
        app = self.products()["iOS"]
        phone = app / "Info.plist"
        widget = app / "PlugIns" / "TopspotWidgets.appex" / "Info.plist"
        write(phone, {**smoke.plist(phone), "CFBundleSupportedPlatforms": ["iPhoneOS"]})
        with self.assertRaisesRegex(smoke.CheckFailed, "Widgets:.*iPhoneOS"):
            smoke.check_product(app, self.source, "iOS", ios_sdk="iPhoneOS")
        write(widget, {**smoke.plist(widget), "CFBundleSupportedPlatforms": ["iPhoneOS"]})
        smoke.check_product(app, self.source, "iOS", ios_sdk="iPhoneOS")

    def test_missing_or_changed_app_permissions(self):
        app = self.products()["macOS"]
        path = app / "Contents" / "Info.plist"
        info = smoke.plist(path)
        for key in ("PassthroughID", "NSBonjourServices", "NSBluetoothAlwaysUsageDescription",
                    "NSLocalNetworkUsageDescription"):
            with self.subTest(key=key):
                write(path, {**info, key: " "})
                with self.assertRaisesRegex(smoke.CheckFailed, "Bonjour services" if key ==
                                            "NSBonjourServices" else key):
                    smoke.check_product(app, self.source, "macOS")

    def test_original_notices_required_from_both_app_bundles(self):
        apps = self.products()
        (apps["macOS"] / "Contents" / "Resources" / "NOTICE").unlink()
        (apps["iOS"] / "THIRD_PARTY_NOTICES.md").write_bytes(b"changed")
        for platform, app in apps.items():
            with self.assertRaisesRegex(smoke.CheckFailed, "missing or changed notice"):
                smoke.check_product(app, self.source, platform)

    def test_widget_missing_duplicate_and_version(self):
        app = self.products()["iOS"]
        ext = app / "PlugIns" / "TopspotWidgets.appex"
        info = smoke.plist(ext / "Info.plist")
        info["CFBundleVersion"] = "2"
        write(ext / "Info.plist", info)
        with self.assertRaisesRegex(smoke.CheckFailed, "CFBundleVersion"):
            smoke.check_product(app, self.source, "iOS")
        another = ext.with_name("Unintended.appex")
        another.mkdir()
        with self.assertRaisesRegex(smoke.CheckFailed, "exactly one"):
            smoke.check_product(app, self.source, "iOS")
        another.rmdir()
        shutil.rmtree(ext)
        with self.assertRaisesRegex(smoke.CheckFailed, "exactly one"):
            smoke.check_product(app, self.source, "iOS")

    def test_privacy_type_drift_and_missing_executable(self):
        app = self.products()["macOS"]
        manifest = app / "Contents" / "Resources" / "PrivacyInfo.xcprivacy"
        modified = smoke.plist(manifest)
        modified["NSPrivacyTracking"] = 0  # Numerically equal to False, but the wrong plist type.
        write(manifest, modified)
        with self.assertRaisesRegex(smoke.CheckFailed, "manifest"):
            smoke.check_product(app, self.source, "macOS")
        (app / "Contents" / "MacOS" / "Topspot").unlink()
        with self.assertRaisesRegex(smoke.CheckFailed, "executable"):
            smoke.check_product(app, self.source, "macOS")

    def test_unsigned_commands_still_attempt_second_scheme_after_failure(self):
        self.products()
        calls = []
        def mock_run(cmd, *args, **kwargs):
            calls.append(cmd)
            if "TopspotMac" in cmd:
                raise subprocess.CalledProcessError(65, cmd)
        with patch.object(smoke.subprocess, "run", side_effect=mock_run), \
                patch.object(smoke, "verify_mac_inert"), \
                patch.object(smoke, "compile_command", side_effect=mock_run), \
                contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            failed = smoke.run_builds(self.work, self.source.parent)
        self.assertEqual(failed, ["TopspotMac"])
        calls = [cmd for cmd in calls if cmd[0] == "xcodebuild"]
        self.assertEqual(len(calls), 2)
        for cmd in calls:
            self.assertIn("CODE_SIGNING_ALLOWED=NO", cmd)
            self.assertNotIn("-allowProvisioningUpdates", cmd)
            self.assertEqual(cmd[cmd.index("-jobs") + 1], "2")
            self.assertEqual(cmd[cmd.index("-clonedSourcePackagesDirPath") + 1], str(self.work / "packages"))
            self.assertEqual(cmd[-1], "build")
        for scheme in smoke.TARGETS:
            self.assertFalse((self.work / scheme).exists())

    def test_device_sdk_checks_both_actual_profiles_without_flag_overrides(self):
        # Command selection is portable to test; it is not an Apple compilation.
        with patch.object(smoke.subprocess, "run"), patch.object(smoke, "verify_mac_inert") as verify, \
                patch.object(smoke, "compile_command") as compile, patch.object(smoke, "check_product") as inspect, \
                contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(smoke.run_builds(self.work, self.source.parent, include_device_sdk=True), [])
        matrix = set()
        derived_paths = set()
        for compile_call, check_call in zip(compile.call_args_list, inspect.call_args_list):
            cmd = compile_call.args[0]
            project = Path(cmd[cmd.index("-project") + 1]).stem
            dest = cmd[cmd.index("-destination") + 1]
            derived = Path(cmd[cmd.index("-derivedDataPath") + 1])
            matrix.add((project, dest))
            derived_paths.add(derived)
            self.assertIn(derived, check_call.args[0].parents)
            self.assertEqual(check_call.kwargs.get("profile"), project)
            self.assertFalse(any(x.startswith("TOPSPOT_ROUTING_PROFILE=") for x in cmd))
            self.assertIn("CODE_SIGNING_ALLOWED=NO", cmd)
            self.assertIn("CODE_SIGNING_REQUIRED=NO", cmd)
            self.assertNotIn("-allowProvisioningUpdates", cmd)
            self.assertEqual(cmd[-1], "build")
        self.assertEqual(matrix, {(p, dest) for p in ("Topspot", "TopspotDirect")
                                 for dest in ("platform=macOS", "generic/platform=iOS Simulator",
                                              "generic/platform=iOS")})
        self.assertEqual(len(derived_paths), 6)
        self.assertEqual([c.kwargs.get("native", False) for c in verify.call_args_list], [False, True])

    def test_built_phone_background_modes_belong_to_its_selected_profile(self):
        app = self.products()["iOS"]
        path = app / "Info.plist"
        info = smoke.plist(path)
        for profile, modes in [("Topspot", ["bluetooth-peripheral"]),
                               ("TopspotDirect", ["bluetooth-peripheral", "audio"])]:
            with self.subTest(profile=profile):
                write(path, {**info, "UIBackgroundModes": modes})
                smoke.check_product(app, self.source, "iOS", profile=profile)
                other = "Topspot" if profile == "TopspotDirect" else "TopspotDirect"
                with self.assertRaisesRegex(smoke.CheckFailed, "background declarations"):
                    smoke.check_product(app, self.source, "iOS", profile=other)

    def test_generic_device_sdk_uses_separate_unsigned_product(self):
        with patch.object(smoke.subprocess, "run") as run, \
                patch.object(smoke, "verify_mac_inert"), \
                patch.object(smoke, "compile_command") as compile, \
                patch.object(smoke, "check_product") as product, \
                contextlib.redirect_stdout(io.StringIO()):
            failed = smoke.run_builds(self.work, self.source.parent, include_device_sdk=True)
        self.assertEqual(failed, [])
        self.assertEqual(run.call_args_list[-1].args[0], ["xcrun", "--sdk", "iphoneos", "--show-sdk-version"])
        cmd = compile.call_args_list[-1].args[0]
        self.assertEqual(cmd[cmd.index("-destination") + 1], "generic/platform=iOS")
        self.assertNotIn("-allowProvisioningUpdates", cmd)
        self.assertIn("CODE_SIGNING_REQUIRED=NO", cmd)
        self.assertIn("CODE_SIGNING_ALLOWED=NO", cmd)
        self.assertEqual(product.call_args_list[-1].kwargs, {"ios_sdk": "iPhoneOS", "profile": "TopspotDirect"})
        self.assertEqual(product.call_args_list[-1].args[0].parent.name, "Debug-iphoneos")
        self.assertNotEqual(compile.call_args_list[-1].args[0], compile.call_args_list[-2].args[0])

    def test_truncated_product_plist_reports_target_and_attempts_next_sdk(self):
        apps = self.products()
        (apps["macOS"] / "Contents" / "Info.plist").write_bytes(b'<?xml version="1.0"?><plist><dict>')
        errors = io.StringIO()
        with patch.object(smoke.subprocess, "run"), patch.object(smoke, "verify_mac_inert"), \
                patch.object(smoke, "compile_command") as compile, \
                contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(errors):
            self.assertEqual(smoke.run_builds(self.work, self.source.parent), ["TopspotMac"])
        self.assertIn("TopspotMac: missing or unreadable Info.plist", errors.getvalue())
        self.assertEqual(compile.call_count, 2)

    def test_global_xcconfig_stops_all_targets_before_sdk_or_build_commands(self):
        with patch.dict(smoke.os.environ, {"XCODE_XCCONFIG_FILE": "/global/user.xcconfig"}), \
                patch.object(smoke.subprocess, "run") as sdk_or_xcode, \
                patch.object(smoke, "compile_command") as compile, \
                patch.object(smoke, "check_product"):
            with self.assertRaisesRegex(smoke.CheckFailed, "unset XCODE_XCCONFIG_FILE"):
                smoke.run_builds(self.work, self.source.parent, include_device_sdk=True)
            sdk_or_xcode.assert_not_called()
            compile.assert_not_called()

    def test_inert_check_fails_if_resolved_build_enables_trial_or_signing(self):
        def raw(settings, target="TopspotRouting"):
            return json.dumps([{"target": target, "buildSettings": settings}])
        safe = {"CODE_SIGNING_ALLOWED": "NO", "SWIFT_ACTIVE_COMPILATION_CONDITIONS": "DEBUG"}
        smoke.check_inert_settings(raw(safe), "TopspotRouting")
        with self.assertRaisesRegex(smoke.CheckFailed, "missing resolved"):
            smoke.check_inert_settings(raw(safe, "TopspotMac"), "TopspotRouting")
        with self.assertRaisesRegex(smoke.CheckFailed, "invalid resolved"):
            smoke.check_inert_settings("not JSON", "TopspotRouting")
        with self.assertRaisesRegex(smoke.CheckFailed, "disable signing"):
            smoke.check_inert_settings(raw({**safe, "CODE_SIGNING_ALLOWED": "YES"}), "TopspotRouting")
        for key in ("SWIFT_ACTIVE_COMPILATION_CONDITIONS", "OTHER_SWIFT_FLAGS"):
            for form in ("TOPSPOT_ROUTING_TRIAL", "-DTOPSPOT_ROUTING_TRIAL", "-D TOPSPOT_ROUTING_TRIAL"):
                with self.subTest(key=key, form=form):
                    with self.assertRaisesRegex(smoke.CheckFailed, "routing trial flag"):
                        smoke.check_inert_settings(raw({**safe, key: "DEBUG " + form}), "TopspotRouting")

    def test_native_profile_requires_both_targets_and_rejects_legacy_trial(self):
        def raw(target, conditions):
            return json.dumps([{"target": target, "buildSettings": {
                "CODE_SIGNING_ALLOWED": "NO", "SWIFT_ACTIVE_COMPILATION_CONDITIONS": conditions}}])
        for target in ("TopspotMac", "TopspotRouting"):
            smoke.check_routing_settings(raw(target, "DEBUG TOPSPOT_NATIVE_ROUTING"), target, native=True)
            with self.assertRaisesRegex(smoke.CheckFailed, "requested profile"):
                smoke.check_routing_settings(raw(target, "DEBUG"), target, native=True)
            with self.assertRaisesRegex(smoke.CheckFailed, "requested profile"):
                smoke.check_routing_settings(raw(target, "DEBUG TOPSPOT_NATIVE_ROUTING"), target)
            with self.assertRaisesRegex(smoke.CheckFailed, "routing trial flag"):
                smoke.check_routing_settings(raw(target, "TOPSPOT_NATIVE_ROUTING TOPSPOT_ROUTING_TRIAL"),
                                             target, native=True)

    def test_native_smoke_does_not_enable_routing_conditions_on_iphone(self):
        with patch.object(smoke.subprocess, "run"), patch.object(smoke, "verify_mac_inert") as verify, \
                patch.object(smoke, "compile_command") as compile, patch.object(smoke, "check_product"), \
                contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(smoke.run_builds(self.work, self.source.parent, native_routing=True), [])
        (mac,), (phone,) = [call.args[:1] for call in compile.call_args_list]
        for cmd in (mac, phone):
            self.assertEqual(cmd[cmd.index("-project") + 1], "TopspotDirect.xcodeproj")
            self.assertNotIn("TOPSPOT_ROUTING_PROFILE=TOPSPOT_NATIVE_ROUTING", cmd)
        self.assertEqual(verify.call_args.kwargs, {"native": True})

    def test_diagnostics_preserve_first_errors_and_bound_noise(self):
        diag = smoke.Diagnostics([("/private/tmp/test", "<checkout>")])
        for i in range(200):
            diag.observe("/private/tmp/test/first.swift:1: error: failure " + str(i))
        for i in range(100):
            diag.observe("more compiler output " + str(i) + "x" * 900)
        result = diag.report()
        self.assertEqual(len(result), 17)
        self.assertEqual(result[0], "<checkout>/first.swift:1: error: failure 0")
        self.assertTrue(all(len(line) <= 650 for line in result))
        self.assertNotIn("/private/tmp/test", " ".join(result))

    def test_disk_guard_refuses_without_starting_build(self):
        from collections import namedtuple
        Usage = namedtuple("Usage", ["total", "used", "free"])
        with patch.object(smoke.shutil, "disk_usage", return_value=Usage(99, 98, 1)), \
                patch.object(smoke.subprocess, "Popen") as popen:
            with self.assertRaisesRegex(smoke.LowDisk, "2 GiB"):
                smoke.compile_command(["not-a-command"], self.work, self.work)
            popen.assert_not_called()

    def test_failed_subprocess_keeps_first_compiler_diagnostic(self):
        output = io.StringIO()
        cmd = [sys.executable, "-c", "print('Gateway.swift:42: error: test fixture');"
               "print('trailing noise\\n'*200);raise SystemExit(65)"]
        with patch.object(smoke, "disk_guard"), contextlib.redirect_stderr(output):
            with self.assertRaises(subprocess.CalledProcessError) as failure:
                smoke.compile_command(cmd, self.work, self.work)
        self.assertEqual(failure.exception.returncode, 65)
        self.assertIn("Gateway.swift:42: error: test fixture", output.getvalue())
        self.assertLess(len(output.getvalue()), 650)

    def test_guard_terminates_silent_build_when_disk_falls(self):
        with patch.object(smoke, "disk_guard", side_effect=[None, smoke.LowDisk("low")]):
            with self.assertRaisesRegex(smoke.LowDisk, "stopped unsigned build"):
                smoke.compile_command([sys.executable, "-c", "import time; time.sleep(30)"],
                                      self.work, self.work)


if __name__ == "__main__":
    unittest.main()
