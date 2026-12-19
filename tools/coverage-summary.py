#!/usr/bin/env python3
"""Line and function coverage of Packages/TopspotCore/Sources after `swift test --enable-code-coverage`.

    python3 tools/coverage-summary.py [--package-path Packages/TopspotCore] [--json EXPORT.json]

Prints a per-target and a per-file table, lowest coverage first, and appends the same tables as
Markdown to $GITHUB_STEP_SUMMARY when that is set. See docs/COVERAGE.md.

Without --json it finds the data itself: the directory of `swift test --show-codecov-path` (falling
back to `swift build --show-bin-path`/codecov) holds the merged *.profdata; the test binary is the
*PackageTests.xctest next to it (a plain executable on Linux, a bundle on macOS). llvm-cov comes from
$LLVM_COV, PATH, or the toolchain that `swiftc -print-target-info` reports (no xcrun). It runs
`llvm-cov export -summary-only`; if that fails it reads the full export SwiftPM already wrote.
Only files under <package>/Sources count; Tests, .build and dependency checkouts are dropped.

Missing tooling or data is reported and exits 0: coverage is information, never a gate.
Standard library only.
"""
import argparse
import glob
import json
import os
import shutil
import subprocess
import sys

EXCLUDED_PARTS = ("/.build/", "/Tests/", "/checkouts/")


def note(msg):
    print(f"coverage: {msg}", flush=True)


def run(cmd, cwd=None, timeout=300):
    """Return stdout of cmd, or None (with a note) when it is missing, fails or times out."""
    try:
        done = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired) as error:
        note(f"`{' '.join(cmd)[:160]}` could not run ({error.__class__.__name__}: {error})")
        return None
    if done.returncode != 0:
        tail = (done.stderr or done.stdout).strip().splitlines()[-1:] or [""]
        note(f"`{' '.join(cmd)[:160]}` exited {done.returncode}: {tail[0][:200]}")
        return None
    return done.stdout


def last_line(text):
    lines = [line.strip() for line in (text or "").splitlines() if line.strip()]
    return lines[-1] if lines else None


def codecov_dir(package):
    """The directory SwiftPM writes profraw/profdata into, or None."""
    for flag in ("--show-codecov-path", "--show-coverage-path"):
        path = last_line(run(["swift", "test", "--package-path", package, "--enable-code-coverage", flag], timeout=180))
        if path and path.endswith(".json"):
            return os.path.dirname(path), path
    bin_path = last_line(run(["swift", "build", "--package-path", package, "--show-bin-path"], timeout=180))
    if bin_path:
        return os.path.join(bin_path, "codecov"), None
    return None, None


def find_profdata(directory):
    found = sorted(glob.glob(os.path.join(directory, "*.profdata")), key=os.path.getmtime)
    preferred = os.path.join(directory, "default.profdata")
    return preferred if preferred in found else (found[-1] if found else None)


def find_test_binary(bin_dir):
    for bundle in sorted(glob.glob(os.path.join(bin_dir, "*PackageTests.xctest"))):
        if os.path.isfile(bundle):  # Linux: the .xctest is the executable itself
            return bundle
        name = os.path.splitext(os.path.basename(bundle))[0]
        inner = os.path.join(bundle, "Contents", "MacOS", name)  # macOS bundle
        if os.path.isfile(inner):
            return inner
    return None


def find_llvm_cov():
    if os.environ.get("LLVM_COV"):
        return os.environ["LLVM_COV"]
    on_path = shutil.which("llvm-cov")
    if on_path:
        return on_path
    info = run(["swiftc", "-print-target-info"], timeout=60)
    try:
        resource = json.loads(info)["paths"]["runtimeResourcePath"] if info else None
    except (ValueError, KeyError):
        resource = None
    if resource:  # <toolchain>/usr/lib/swift -> <toolchain>/usr/bin/llvm-cov
        candidate = os.path.join(os.path.dirname(os.path.dirname(resource)), "bin", "llvm-cov")
        if os.path.isfile(candidate):
            return candidate
    swift = shutil.which("swift")
    if swift:
        candidate = os.path.join(os.path.dirname(os.path.realpath(swift)), "llvm-cov")
        if os.path.isfile(candidate):
            return candidate
    return None


def export(package):
    """Return a parsed llvm-cov export document, or None after saying why."""
    directory, swiftpm_json = codecov_dir(package)
    if not directory or not os.path.isdir(directory):
        note(f"no coverage directory ({directory or 'unknown'}); run `swift test --enable-code-coverage` first")
        return None
    profdata = find_profdata(directory)
    binary = find_test_binary(os.path.dirname(directory))
    llvm_cov = find_llvm_cov()
    if profdata and binary and llvm_cov:
        out = run([llvm_cov, "export", "-summary-only", f"-instr-profile={profdata}",
                   "-ignore-filename-regex=(/\\.build/|/Tests/)", binary], timeout=240)
        if out:
            try:
                return json.loads(out)
            except ValueError:
                note("llvm-cov export did not return JSON")
    else:
        missing = [name for name, value in (("profdata", profdata), ("test binary", binary), ("llvm-cov", llvm_cov)) if not value]
        note(f"missing {', '.join(missing)} (looked in {directory})")
    if swiftpm_json and os.path.isfile(swiftpm_json):
        note(f"using SwiftPM's export {swiftpm_json}")
        with open(swiftpm_json, encoding="utf-8") as handle:
            return json.load(handle)
    return None


def source_relative(filename, sources_root, package_dir_name):
    path = filename.replace("\\", "/")
    if any(part in path for part in EXCLUDED_PARTS):
        return None
    if path.startswith(sources_root + "/"):
        return path[len(sources_root) + 1:]
    marker = f"/{package_dir_name}/Sources/"  # an export made on another machine
    if marker in path:
        return path.split(marker, 1)[1]
    return None


def measure(doc, sources_root, package_dir_name):
    """{relative path: {"lines": (covered, count), "functions": (covered, count)}}"""
    files = {}
    for entry in (doc.get("data") or [{}])[0].get("files", []):
        rel = source_relative(entry.get("filename", ""), sources_root, package_dir_name)
        if rel is None or not rel.endswith(".swift"):
            continue
        summary = entry.get("summary", {})
        row = files.setdefault(rel, {"lines": [0, 0], "functions": [0, 0]})
        for kind in ("lines", "functions"):
            part = summary.get(kind, {})
            # An instantiated file can appear more than once; keep the best-covered copy.
            if part.get("count", 0) >= row[kind][1]:
                row[kind] = [int(part.get("covered", 0)), int(part.get("count", 0))]
    return files


def pct(covered, count):
    return covered * 100.0 / count if count else None


def fmt(covered, count):
    value = pct(covered, count)
    return "n/a" if value is None else f"{value:5.1f}% ({covered}/{count})"


def sort_key(lines, name):
    value = pct(*lines)
    return (value is None, value if value is not None else 0.0, -(lines[1] - lines[0]), name)


def tables(files):
    targets = {}
    for rel, row in files.items():
        target = rel.split("/", 1)[0]
        agg = targets.setdefault(target, {"files": 0, "lines": [0, 0], "functions": [0, 0]})
        agg["files"] += 1
        for kind in ("lines", "functions"):
            agg[kind][0] += row[kind][0]
            agg[kind][1] += row[kind][1]
    total_lines = [sum(t["lines"][i] for t in targets.values()) for i in (0, 1)]
    total_functions = [sum(t["functions"][i] for t in targets.values()) for i in (0, 1)]

    target_rows = [(name, str(t["files"]), fmt(*t["lines"]), fmt(*t["functions"]))
                   for name, t in sorted(targets.items(), key=lambda kv: sort_key(kv[1]["lines"], kv[0]))]
    target_rows.append(("All measured", str(len(files)), fmt(*total_lines), fmt(*total_functions)))
    file_rows = [(rel, fmt(*row["lines"]), fmt(*row["functions"]), str(row["lines"][1] - row["lines"][0]))
                 for rel, row in sorted(files.items(), key=lambda kv: sort_key(kv[1]["lines"], kv[0]))]
    return (("Target", "Files", "Lines", "Functions"), target_rows), \
           (("File (under Sources/)", "Lines", "Functions", "Uncovered lines"), file_rows)


def text_table(header, rows):
    widths = [max(len(str(cell)) for cell in column) for column in zip(header, *rows)]
    line = lambda cells: "  ".join(str(c).ljust(w) for c, w in zip(cells, widths)).rstrip()
    return "\n".join([line(header), line(["-" * w for w in widths])] + [line(r) for r in rows])


def markdown_table(header, rows):
    out = ["| " + " | ".join(header) + " |", "|" + "|".join([" --- "] * len(header)) + "|"]
    out += ["| " + " | ".join(str(c).replace("|", "\\|") for c in row) + " |" for row in rows]
    return "\n".join(out)


def unmeasured_files(sources_dir, measured):
    """Swift files under Sources that the test binary does not contain, grouped by target."""
    missing = {}
    if not os.path.isdir(sources_dir):
        return missing
    for root, _, names in os.walk(sources_dir):
        for name in sorted(names):
            if name.endswith(".swift"):
                rel = os.path.relpath(os.path.join(root, name), sources_dir).replace(os.sep, "/")
                if rel not in measured:
                    missing.setdefault(rel.split("/", 1)[0], []).append(rel.split("/", 1)[1])
    return missing


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--package-path", default="Packages/TopspotCore")
    parser.add_argument("--json", help="read this llvm-cov export instead of running llvm-cov")
    parser.add_argument("--summary", default=os.environ.get("GITHUB_STEP_SUMMARY"),
                        help="append Markdown here (default: $GITHUB_STEP_SUMMARY)")
    args = parser.parse_args()

    package = os.path.realpath(args.package_path)
    sources_root = os.path.join(package, "Sources").replace(os.sep, "/")
    try:
        if args.json:
            with open(args.json, encoding="utf-8") as handle:
                doc = json.load(handle)
        else:
            doc = export(args.package_path)
    except (OSError, ValueError) as error:
        note(f"could not read coverage data ({error}); skipped")
        return 0
    if not doc:
        note("skipped, no coverage data")
        return 0

    files = measure(doc, sources_root, os.path.basename(package))
    if not files:
        note(f"the export holds no files under {sources_root}; skipped")
        return 0
    (target_header, target_rows), (file_header, file_rows) = tables(files)
    missing = unmeasured_files(sources_root, files)
    missing_lines = [f"{target}: {len(names)} file(s) not in the test binary ({', '.join(names)})"
                     for target, names in sorted(missing.items())]

    print("\nCoverage of Sources/ by `swift test` (debug build, this platform), lowest first\n")
    print(text_table(target_header, target_rows))
    print()
    print(text_table(file_header, file_rows))
    if missing_lines:
        print("\nNot measured (not linked into the tests, or compiled empty on this platform):")
        print("\n".join(f"  {line}" for line in missing_lines))

    if args.summary:
        try:
            with open(args.summary, "a", encoding="utf-8") as out:
                out.write("## Coverage of `Packages/TopspotCore/Sources`\n\n")
                out.write("`swift test --enable-code-coverage`, debug build on this runner, lowest first. "
                          "See docs/COVERAGE.md.\n\n")
                out.write(markdown_table(target_header, target_rows) + "\n\n")
                out.write("<details><summary>Per file</summary>\n\n")
                out.write(markdown_table(file_header, file_rows) + "\n\n</details>\n\n")
                if missing_lines:
                    out.write("Not measured: " + "; ".join(missing_lines) + "\n\n")
        except OSError as error:
            note(f"could not write the step summary ({error})")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as error:  # never fail the job over a report
        note(f"internal error, skipped ({error.__class__.__name__}: {error})")
        sys.exit(0)
