# Test coverage (Q1)

Coverage shows which lines of `Packages/TopspotCore/Sources` the `swift test` suite runs. It tells you
where the tests are thin. It does not say the code is right, and it is never a pass or fail gate.

## In CI

`.github/workflows/topspot-core.yml` runs the one test run as
`swift test --enable-code-coverage`. That flag only adds profile counters to the debug build. The
same tests run in the same order with the same filters, and a failing test still fails the step.
The suite uses simulated clocks, not wall time, so the small slowdown from the counters cannot
change a result. There is no second test run.

The next step, **Coverage**, runs `tools/coverage-summary.py`. It prints two tables in the log and
adds them to the run's summary page (the per-file table is folded under "Per file"):

- **Per target**: TopspotCore, TopspotSecurity and so on, with covered and total lines and functions.
- **Per file**: path under `Sources/`, lines, functions and the count of lines never run.

Both are sorted lowest coverage first, so the top rows are where new tests help most. A line under
the tables lists Swift files the test binary does not contain: TopspotBluetooth, TopspotNetwork and
the two command-line tools are not linked into any test target, and on Linux the Apple-only files
compile empty. Those files are not measured, not 0% covered.

The step has `continue-on-error` and the script exits 0 when tooling or data is missing, after a
`coverage:` line that says what was missing. A coverage problem never fails the job.

## Reading the numbers

- **Lines** are lines that hold code, as llvm-cov counts them. Comments and blank lines are not
  counted.
- **Functions** include closures, accessors and code the compiler writes for you (for example
  `Equatable` conformances), so function coverage is usually lower than line coverage.
- **n/a** means the file has no counted code on this platform.
- The figures are for the debug build on Linux. On a Mac, files behind `#if canImport(...)` for
  Apple frameworks compile in and change the totals.
- Low coverage in a file is a prompt to read it, not proof of a gap: a file can be well tested
  through another file's tests, or hold code that only a device can reach.

## Running it yourself

From the repository root, on a Mac with Xcode or on Linux with a Swift 6 toolchain:

```sh
swift test --enable-code-coverage --package-path Packages/TopspotCore
python3 tools/coverage-summary.py --package-path Packages/TopspotCore
```

The script asks SwiftPM where the coverage data is (`swift test --show-codecov-path`, or
`swift build --show-bin-path` if that flag is not known). It reads the merged `default.profdata`
there and the `*PackageTests.xctest` test binary next to it. It finds `llvm-cov` from `$LLVM_COV`,
then `PATH`, then the toolchain that `swiftc -print-target-info` reports. On a Mac the last one
finds Xcode's copy. If it still cannot find it, set it by hand:

```sh
LLVM_COV="$(xcrun --find llvm-cov)" python3 tools/coverage-summary.py
```

It runs `llvm-cov export -summary-only` and keeps only files under `Packages/TopspotCore/Sources`
(tests, `.build` and dependency checkouts are dropped). If that export fails, it reads the full
export SwiftPM already wrote next to the profile.

Options:

- `--json FILE` reads an `llvm-cov export` JSON file instead of running anything, for example one
  made on another machine. Paths are matched on `TopspotCore/Sources/`, so a CI path works on a Mac.
- `--summary FILE` appends the Markdown tables to `FILE` (default `$GITHUB_STEP_SUMMARY`).

To see which lines in one file were missed, use llvm-cov directly. On Linux:

```sh
llvm-cov show -instr-profile=Packages/TopspotCore/.build/debug/codecov/default.profdata \
  Packages/TopspotCore/.build/debug/TopspotCorePackageTests.xctest \
  Packages/TopspotCore/Sources/TopspotCore/SessionMachine.swift
```

On a Mac, use `xcrun llvm-cov` and the binary inside the bundle,
`.build/debug/TopspotCorePackageTests.xctest/Contents/MacOS/TopspotCorePackageTests`.
