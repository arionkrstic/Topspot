#!/usr/bin/env python3
"""Compile committed HEAD on macOS, unsigned, in scratch. No installs or device tests.

Run from a clean, authorized checkout: python3 tools/apple-smoke.py
Requires Git, XcodeGen, full Xcode, macOS and iOS Simulator SDKs. SwiftPM may
download the project's declared dependencies. Build output is local; do not
publish raw compiler logs or personal paths. No signing settings are needed.
--device-sdk checks both actual distribution projects, including Direct-only
phone code. Without it, the smaller smoke selects Standard (or Direct with
--native-routing). Project settings, not CLI overrides, select the profile.
Each scheme uses two build jobs and its own short-lived DerivedData. Dependencies
are shared between schemes. A best-effort guard stops the build group below
2 GiB free; this is not a disk quota. A bounded diagnostic summary is printed
before scratch cleanup even when compilation fails.
"""
import argparse
from collections import deque
import json
import os
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
from pathlib import Path
from xml.parsers.expat import ExpatError
from routing_bundle import RoutingBundleError, check_routing_bundle

ROOT = Path(__file__).resolve().parents[1]
TARGETS = {
    "TopspotMac": ("platform=macOS", "Debug", "macOS"),
    "TopspotPhone": ("generic/platform=iOS Simulator", "Debug-iphonesimulator", "iOS"),
}
NOTICES = ("LICENSE", "NOTICE", "THIRD_PARTY_NOTICES.md",
           "Config/Notices/SwiftCrypto-NOTICE.txt", "Config/Notices/SwiftASN1-NOTICE.txt")
PHONE_PLISTS = {"Topspot": "Topspot/iOS/Info.plist",
               "TopspotDirect": "Config/TopspotPhoneDirect-Info.plist"}
METADATA = (
    "Topspot/macOS/Info.plist", *PHONE_PLISTS.values(), "Topspot/Widgets/Info.plist",
    "Topspot/macOS/TopspotMac.entitlements", "Config/PassthroughDirect.entitlements",
)


class CheckFailed(Exception):
    pass


def check(ok, message):
    if not ok:
        raise CheckFailed(message)


def plist(path):
    try:
        with path.open("rb") as stream:
            return plistlib.load(stream)
    except (OSError, ValueError, plistlib.InvalidFileException, ExpatError) as exc:
        raise CheckFailed("missing or unreadable " + path.name) from exc


def canonical(path):
    # Preserve plist value types (Python's == alone would equate True with 1).
    return plistlib.dumps(plist(path), sort_keys=True)


SWIFT_SETTING_KEYS = ("SWIFT_ACTIVE_COMPILATION_CONDITIONS", "OTHER_SWIFT_FLAGS",
                      "SWIFT_FLAGS", "SWIFT_DRIVER_SWIFT_FRONTEND_EXEC")


def check_no_experimental_link(settings, label):
    for key, value in settings.items():
        if key.partition("[")[0] in SWIFT_SETTING_KEYS:
            check("TOPSPOT_EXPERIMENTAL_VPN_LINK" not in str(value),
                  label + ": experimental VPN link flag set in " + key)


def phone_background_modes(profile):
    return ["bluetooth-peripheral", "audio"] if profile == "TopspotDirect" else ["bluetooth-peripheral"]


def phone_membership(objects, profile):
    """Inspect generated project objects, not text matches in the unmerged YAML."""
    targets = {obj["name"]: obj for obj in objects.values() if obj.get("isa") == "PBXNativeTarget"}
    for obj in objects.values():
        if obj.get("isa") == "XCBuildConfiguration":
            check_no_experimental_link(obj["buildSettings"], profile)
    phone = targets["TopspotPhone"]
    path = PHONE_PLISTS[profile]
    configs = objects[phone["buildConfigurationList"]]["buildConfigurations"]
    check(bool(configs), profile + ": missing phone configurations")
    for config in configs:
        settings = objects[config]["buildSettings"]
        check(settings.get("INFOPLIST_FILE") == path, profile + ": wrong phone metadata input")
        flags = settings.get("SWIFT_ACTIVE_COMPILATION_CONDITIONS", "")
        flags = flags.split() if isinstance(flags, str) else flags
        check(("TOPSPOT_TRAFFIC_PIP" in flags) == (profile == "TopspotDirect"),
              profile + ": wrong phone PiP compiler condition")

    def members(target, phase_type):
        paths = []
        for phase_id in target["buildPhases"]:
            phase = objects[phase_id]
            if phase["isa"] == phase_type:
                for file_id in phase["files"]:
                    ref = objects[objects[file_id]["fileRef"]]
                    paths.append(ref.get("path") or ref["name"])
        return sorted(paths)

    sources = members(phone, "PBXSourcesBuildPhase")
    resources = members(phone, "PBXResourcesBuildPhase")
    # Both projects compile the same source list. Only Direct enables its #if.
    for target_name, target in targets.items():
        has_monitor = any(Path(p).name == "TrafficPiP.swift" for p in members(target, "PBXSourcesBuildPhase"))
        check(has_monitor == (target_name == "TopspotPhone"), profile + ": wrong PiP target membership")
    metadata_names = {Path(p).name for p in PHONE_PLISTS.values()}
    check(not any(Path(p).name in metadata_names for p in resources),
          profile + ": raw phone metadata in Copy Bundle Resources")
    return sources, resources


def generate_profiles(source):
    """Scratch only. Verify both existing project/input pairs after each generation."""
    generated = set()
    for current in ("Topspot", "TopspotDirect", "Topspot"):
        subprocess.run(["xcodegen", "generate", "--spec", current + ".yml"], check=True, cwd=source)
        generated.add(current)
        memberships = []
        for profile in sorted(generated):
            modes = phone_background_modes(profile)
            check(plist(source / PHONE_PLISTS[profile]).get("UIBackgroundModes") == modes,
                  profile + ": generated phone background modes changed")
            project = source / (profile + ".xcodeproj") / "project.pbxproj"
            data = subprocess.check_output(["plutil", "-convert", "xml1", "-o", "-", str(project)])
            memberships.append(phone_membership(plistlib.loads(data)["objects"], profile))
        check(all(m == memberships[0] for m in memberships),
              "Direct and Standard phone source/resource membership differs")


def check_bundle(bundle, source, platform):
    prefix = bundle / "Contents" if platform == "macOS" else bundle
    resources = prefix / "Resources" if platform == "macOS" else prefix
    info = plist(prefix / "Info.plist")
    check(isinstance(info, dict), platform + ": Info.plist root is not a dictionary")
    binary = info.get("CFBundleExecutable")
    check(isinstance(binary, str) and binary and Path(binary).name == binary,
          platform + ": invalid bundle executable name")
    binary_dir = prefix / "MacOS" if platform == "macOS" else prefix
    check((binary_dir / binary).is_file() and os.access(binary_dir / binary, os.X_OK),
          platform + ": missing bundle executable")
    check(canonical(resources / "PrivacyInfo.xcprivacy") ==
          canonical(source / platform / "PrivacyInfo.xcprivacy"),
          platform + ": bundled privacy manifest differs from source")
    return info


def check_platform(info, platform, ios_sdk):
    mac = platform == "macOS"
    sdk = "MacOSX" if mac else ios_sdk
    check(info.get("CFBundleSupportedPlatforms") == [sdk],
          platform + ": expected CFBundleSupportedPlatforms = [" + sdk + "]")
    # Match the documented floor, allowing Xcode to omit a trailing zero patch.
    key, floor = ("LSMinimumSystemVersion", "14.5") if mac else ("MinimumOSVersion", "17.5")
    check(info.get(key) in (floor, floor + ".0"), platform + ": expected " + key + " = " + floor)
    if not mac:
        family = info.get("UIDeviceFamily")
        check(family == [1] and type(family[0]) is int, platform + ": expected iPhone-only UIDeviceFamily")


def check_app_permissions(info, source, platform):
    check(info.get("PassthroughID") == "org.example.topspot", platform + ": unexpected PassthroughID")
    check(info.get("NSBonjourServices") == ["_topspot._tcp"], platform + ": unexpected Bonjour services")
    declared = plist(source / platform / "Info.plist")
    for key in ("NSBluetoothAlwaysUsageDescription", "NSLocalNetworkUsageDescription"):
        text = info.get(key)
        check(isinstance(text, str) and text.strip() and text == declared.get(key),
              platform + ": missing or changed " + key)


def check_product(app, source, platform, *, ios_sdk="iPhoneSimulator", profile="Topspot"):
    info = check_bundle(app, source, platform)
    resources = app / "Contents" / "Resources" if platform == "macOS" else app
    for name in NOTICES:
        bundled = resources / Path(name).name
        check(bundled.is_file() and bundled.read_bytes() == (source.parent / name).read_bytes(),
              platform + ": missing or changed notice: " + name)
    check(info.get("CFBundlePackageType") == "APPL", platform + ": not an app")
    check(info.get("CFBundleIdentifier") == "org.example.topspot." +
          ("mac" if platform == "macOS" else "ios"), platform + ": unexpected app ID")
    check_platform(info, platform, ios_sdk)
    check_app_permissions(info, source, platform)
    if platform == "macOS":
        check(info.get("LSUIElement") is True, "macOS: missing menu-bar app declaration")
        try:
            check_routing_bundle(app, source.parent)
        except RoutingBundleError as exc:
            raise CheckFailed("macOS: " + str(exc)) from exc
        return
    check(info.get("NSSupportsLiveActivities") is True and
          info.get("UIBackgroundModes") == phone_background_modes(profile),
          profile + " iOS: unexpected activity/background declarations")
    check(info.get("CFBundleURLTypes") == [{
        "CFBundleURLName": info["PassthroughID"] + ".session", "CFBundleURLSchemes": ["topspot"]
    }], "iOS: unexpected Topspot session URL registration")
    plugins = sorted((app / "PlugIns").glob("*.appex"))
    check(len(plugins) == 1 and plugins[0].name == "TopspotWidgets.appex",
          "iOS: expected exactly one embedded Topspot widget")
    widget = check_bundle(plugins[0], source, "Widgets")
    check_platform(widget, "Widgets", ios_sdk)
    extension = widget.get("NSExtension")
    check(widget.get("CFBundlePackageType") == "XPC!" and isinstance(extension, dict) and
          extension.get("NSExtensionPointIdentifier") == "com.apple.widgetkit-extension",
          "unexpected extension type")
    check(widget.get("CFBundleIdentifier") == info["CFBundleIdentifier"] + ".widgets",
          "widget/host identifiers do not match")
    for key in ("CFBundleVersion", "CFBundleShortVersionString"):
        version = info.get(key)
        check(isinstance(version, str) and version and widget.get(key) == version,
              "widget/host mismatch: " + key)


MIN_FREE = 2 * 1024 ** 3


class LowDisk(CheckFailed):
    pass


def disk_guard(path):
    if shutil.disk_usage(path).free < MIN_FREE:
        raise LowDisk("less than 2 GiB free on the scratch volume")


class Diagnostics:
    """Bound compiler output, keeping the first distinct errors even on long failures."""
    def __init__(self, scrub):
        self.scrub = scrub
        self.errors = []
        self.tail = deque(maxlen=5)

    def observe(self, text):
        line = text.strip()
        if not line:
            return
        for path, substitute in self.scrub:
            line = line.replace(path, substitute)
        line = line[:650]
        self.tail.append(line)
        if "error:" in line.lower() and len(self.errors) < 12 and line not in self.errors:
            self.errors.append(line)

    def report(self):
        return self.errors + [line for line in self.tail if line not in self.errors]


def stop_group(process):
    """Signal only this build's own process group; never touch shared Xcode services."""
    if process.poll() is not None:
        return
    try:
        os.killpg(process.pid, signal.SIGTERM)
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGKILL)
            process.wait()
    except ProcessLookupError:
        pass


def compile_command(cmd, source, work):
    disk_guard(work)
    diagnostics = Diagnostics([(str(source), "<checkout>"), (str(work), "<scratch>"),
                               (str(Path.home()), "<home>")])
    done, low_space = threading.Event(), threading.Event()
    with subprocess.Popen(cmd, cwd=source, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          text=True, errors="replace", start_new_session=True) as proc:
        def watch_disk():
            while not done.wait(1):
                try:
                    disk_guard(work)
                except LowDisk:
                    low_space.set()
                    stop_group(proc)
                    return
        guard = threading.Thread(target=watch_disk, daemon=True)
        guard.start()
        try:
            for line in iter(lambda: proc.stdout.readline(8192), ""):
                diagnostics.observe(line)
            code = proc.wait()
        finally:
            done.set()
            stop_group(proc)
            guard.join()
        if code or low_space.is_set():
            for line in diagnostics.report():
                print(line, file=sys.stderr, flush=True)
            if low_space.is_set():
                raise LowDisk("stopped unsigned build: less than 2 GiB free")
            raise subprocess.CalledProcessError(code, cmd)


def check_routing_settings(raw, target, *, native=False):
    try:
        parsed = json.loads(raw)
        matches = [row["buildSettings"] for row in parsed if row["target"] == target]
        check(len(matches) == 1 and isinstance(matches[0], dict),
              target + ": missing resolved build settings")
    except (ValueError, KeyError, TypeError) as exc:
        raise CheckFailed(target + ": invalid resolved build settings") from exc
    settings = matches[0]
    check_no_experimental_link(settings, target)
    condition = "TOPSPOT_NATIVE_ROUTING"
    resolved = str(settings.get("SWIFT_ACTIVE_COMPILATION_CONDITIONS", "")).split()
    for key in SWIFT_SETTING_KEYS:
        value = str(settings.get(key, ""))
        check("TOPSPOT_ROUTING_TRIAL" not in value, target + ": routing trial flag set in resolved " + key)
        if key != "SWIFT_ACTIVE_COMPILATION_CONDITIONS":
            check(condition not in value, target + ": native routing must use the declared compiler condition")
    check(resolved.count(condition) == int(native),
          target + ": resolved native routing does not match the requested profile")
    check(settings.get("CODE_SIGNING_ALLOWED") == "NO",
          target + ": resolved settings do not disable signing")


def check_inert_settings(raw, target):
    check_routing_settings(raw, target)


def verify_mac_inert(cmd, source, *, native=False):
    for target in ("TopspotMac", "TopspotRouting"):
        settings = cmd[:-1] + ["-showBuildSettings", "-json"]
        settings[settings.index("-scheme") + 1] = target
        try:
            result = subprocess.run(settings, cwd=source, stdout=subprocess.PIPE,
                                    stderr=subprocess.DEVNULL, timeout=90, check=True)
        except subprocess.TimeoutExpired as exc:
            raise CheckFailed(target + ": timed out reading unsigned build settings") from exc
        check_routing_settings(result.stdout, target, native=native)
    profile = "native routing" if native else "inert routing"
    print("Mac app and helper both resolve the unsigned " + profile + " profile.", flush=True)


def check_build_environment():
    # This override applies to every Xcode scheme, not just the macOS helper.
    check(not os.environ.get("XCODE_XCCONFIG_FILE"),
          "unset XCODE_XCCONFIG_FILE before the isolated unsigned smoke")


def run_builds(work, source, *, include_device_sdk=False, native_routing=False):
    check_build_environment()
    failed = []
    targets = [(scheme, scheme, destination, products, platform, "iPhoneSimulator")
               for scheme, (destination, products, platform) in TARGETS.items()]
    if include_device_sdk:
        targets.append(("TopspotPhone / iPhoneOS", "TopspotPhone", "generic/platform=iOS",
                        "Debug-iphoneos", "iOS", "iPhoneOS"))
    profiles = ("Topspot", "TopspotDirect") if include_device_sdk else (
        ("TopspotDirect",) if native_routing else ("Topspot",))
    matrix = ((profile, *target) for profile in profiles for target in targets)
    for profile, label, scheme, destination, products, platform, ios_sdk in matrix:
        if profile == "TopspotDirect":
            label = "Direct / " + label
        derived = work / label.replace(" / ", "-")
        try:
            sdk = ("macosx" if platform == "macOS" else
                   "iphoneos" if ios_sdk == "iPhoneOS" else "iphonesimulator")
            subprocess.run(["xcrun", "--sdk", sdk, "--show-sdk-version"], check=True)
            command = ["xcodebuild", "-quiet", "-jobs", "2", "-project", profile + ".xcodeproj",
                       "-scheme", scheme, "-configuration", "Debug", "-destination",
                       destination, "-derivedDataPath", str(derived),
                       "-clonedSourcePackagesDirPath", str(work / "packages"),
                       "CODE_SIGNING_ALLOWED=NO", "CODE_SIGNING_REQUIRED=NO", "build"]
            if platform == "macOS":
                verify_mac_inert(command, source, native=profile == "TopspotDirect")
            compile_command(command, source, work)
            check_product(derived / "Build" / "Products" / products / "Topspot.app",
                          source / "Topspot", platform, ios_sdk=ios_sdk, profile=profile)
            print(label + ": unsigned build and bundle checks passed", flush=True)
        except (CheckFailed, subprocess.CalledProcessError) as exc:
            # Still attempt the other platform and show both outcomes in a single run.
            failed.append(label)
            print(label + ": " + (str(exc) if isinstance(exc, CheckFailed) else
                  exc.cmd[0] + " exited " + str(exc.returncode)), file=sys.stderr, flush=True)
            if isinstance(exc, LowDisk):
                print("Remaining builds skipped to preserve disk space.", file=sys.stderr)
                break
        finally:
            if derived.exists():
                shutil.rmtree(derived)
    return failed


def main():
    parser = argparse.ArgumentParser(description="Compile and inspect committed Topspot products unsigned.")
    parser.add_argument("--device-sdk", action="store_true",
                        help="build both actual projects for Mac, simulator and generic iPhoneOS; never install")
    parser.add_argument("--native-routing", action="store_true",
                        help="select the actual Direct project for the shorter smoke (--device-sdk always checks both)")
    args = parser.parse_args()
    check(sys.platform == "darwin", "requires macOS with Xcode and an iOS Simulator SDK")
    check_build_environment()
    for name in ("git", "tar", "plutil", "xcodegen", "xcodebuild", "xcrun"):
        check(shutil.which(name), "missing required tool: " + name)
    def git(*args):
        return subprocess.check_output(["git", "-C", str(ROOT), *args]).decode().strip()
    check(not git("status", "--porcelain", "--untracked-files=normal"),
          "checkout is not clean; this check intentionally builds only committed HEAD")
    sha = git("rev-parse", "HEAD")
    print("Topspot unsigned build, revision " + sha, flush=True)
    for cmd in (["xcodegen", "--version"], ["xcodebuild", "-version"]):
        subprocess.run(cmd, check=True)
    with tempfile.TemporaryDirectory(prefix="topspot-unsigned-") as tmp:
        work = Path(tmp)
        disk_guard(work)
        source = work / "source"
        source.mkdir()
        # Only tracked files, excluding ignored signing overrides, in a disposable copy.
        archive = work / "source.tar"
        subprocess.run(["git", "-C", str(ROOT), "archive", "--format=tar",
                        "--output=" + str(archive), sha], check=True)
        subprocess.run(["tar", "-xf", str(archive), "-C", str(source)], check=True)
        archive.unlink()
        before = {p: canonical(source / p) for p in METADATA}
        generate_profiles(source)
        drift = [p for p in METADATA if canonical(source / p) != before[p]]
        if drift:
            print("Generated metadata differs semantically: " + ", ".join(drift),
                  file=sys.stderr, flush=True)
        failed = run_builds(work, source, include_device_sdk=args.device_sdk, native_routing=args.native_routing)
        check(not (failed or drift), "unsigned smoke check failed")
    print("Selected products passed. Signing, launch, radio and device behavior were not tested.")


if __name__ == "__main__":
    try:
        main()
    except (CheckFailed, subprocess.CalledProcessError, OSError) as error:
        sys.exit("apple-smoke: " + str(error))
