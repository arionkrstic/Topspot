#!/usr/bin/env bash
# A/B benchmark in one place (P2.6, docs/EFFICIENCY.md#measurements). Builds topspot-bench in
# release for HEAD and for a base commit, runs them interleaved on the same machine, and prints
# tools/bench-compare.py's table. Comparing two CI runs is unreliable (shared runners differ by
# about 30%); interleaving on one runner cancels most of that drift.
#
#   tools/bench-ab.sh [base-rev]      base defaults to HEAD^; an all-zero or unknown rev means HEAD^
#
# Environment: PAIRS (3), SECONDS_PER_CASE (0.5), THRESHOLD (10, percent), BENCH_OUT (a temp dir),
# BENCH_GLIBC_TUNABLES (the allocator settings below; set it empty for glibc's defaults).
# The base is built from `git archive` of Packages/TopspotCore with HEAD's benchmark source copied
# in, so both sides time the same cases; if that does not compile, the base's own benchmark source
# is used and the table says so. A base without topspot-bench, or one that does not build, is
# skipped with a message and HEAD is benchmarked alone. Exit status is non-zero only when HEAD's
# build or benchmark fails (a lost byte); speed changes never fail.
#
# Allocator (docs/EFFICIENCY.md#comparing-two-commits-p26): both sides run with the same fixed glibc
# malloc settings, set only for the benchmark processes, never for the builds. With glibc's defaults
# the 64 KiB-record rows swung 30-60% between runs of unchanged code: freeing a large block can trim
# the heap top back to the kernel, and the next round faults those pages in again as zeroed memory,
# but whether a trim happens depends on what else is live above the block, which differs per process.
#   trim_threshold=256 MiB  free never shrinks the heap with brk while the benchmark lives (it peaks
#                           at a few MiB), so freed pages stay mapped and are not faulted back in.
#   top_pad=1 MiB           each heap extension takes 1 MiB more than asked: the heap grows in a few
#                           steps during setup and warm-up instead of in the timed rounds.
#   mmap_threshold=4 MiB    every block the cases allocate (the largest is about 260 KiB) comes from
#                           the heap, never from a fresh mmap that is unmapped on free and faulted in
#                           again. Setting any of these also stops glibc's dynamic threshold, which
#                           otherwise raises the mmap and trim thresholds after the first large free,
#                           so the policy no longer depends on which case ran before.
# malloc and free calls, zero fills and copies are still timed, so code that adds or removes them still
# shows; what no longer shows is the page-fault cost of glibc's default trimming (Apple's libmalloc,
# which the apps use, does not trim this way). Ignored by other C libraries.
set -euo pipefail

root=$(git rev-parse --show-toplevel)
cd "$root"
pkg=Packages/TopspotCore
bench_src=Sources/topspot-bench/main.swift
pairs=${PAIRS:-3}
seconds=${SECONDS_PER_CASE:-0.5}
threshold=${THRESHOLD:-10}
out=${BENCH_OUT:-$(mktemp -d)}
tunables=${BENCH_GLIBC_TUNABLES-glibc.malloc.trim_threshold=268435456:glibc.malloc.top_pad=1048576:glibc.malloc.mmap_threshold=4194304}
mkdir -p "$out"
allocator=${tunables:+"GLIBC_TUNABLES=$tunables"}
allocator=${allocator:-"glibc malloc defaults"}

note() { printf '%s\n' "$*"; if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then printf '%s\n\n' "$*" >>"$GITHUB_STEP_SUMMARY"; fi; }
build() { # build <package-path> <copy-binary-to>
    swift build -c release --package-path "$1" --product topspot-bench &&
        cp "$(swift build -c release --package-path "$1" --show-bin-path)/topspot-bench" "$2"
}
bench() { # bench <binary>: one benchmark run under the fixed allocator settings
    if [ -n "$tunables" ]; then GLIBC_TUNABLES=$tunables "$1" "$seconds"; else env -u GLIBC_TUNABLES "$1" "$seconds"; fi
}
head_only() {
    note "bench-ab: $1; benchmarking HEAD alone ($allocator)."
    bench "$out/head-bench"
    exit 0
}

echo "::group::Build HEAD $(git rev-parse --short HEAD)"
build "$pkg" "$out/head-bench"
echo "::endgroup::"

base=${1:-}
if [ -z "$base" ] || [ -z "${base//0/}" ] || ! git cat-file -e "$base^{commit}" 2>/dev/null \
    || [ "$(git rev-parse "$base^{commit}")" = "$(git rev-parse HEAD)" ]; then
    base=HEAD^
fi
git cat-file -e "$base^{commit}" 2>/dev/null || head_only "no base commit (shallow clone or first commit)"
base=$(git rev-parse "$base^{commit}")
short=$(git rev-parse --short "$base")

tree="$out/base"
rm -rf "$tree" && mkdir -p "$tree"
git archive --format=tar "$base" "$pkg" | tar -x -C "$tree"
if [ ! -f "$tree/$pkg/$bench_src" ] || ! grep -q 'topspot-bench' "$tree/$pkg/Package.swift"; then
    head_only "base $short has no topspot-bench"
fi

source_note="HEAD's benchmark source"
cp "$pkg/$bench_src" "$tree/$pkg/$bench_src"
echo "::group::Build base $short"
if ! build "$tree/$pkg" "$out/base-bench"; then
    echo "HEAD's benchmark source does not build against base $short; using the base's own."
    git show "$base:$pkg/$bench_src" >"$tree/$pkg/$bench_src"
    source_note="each side's own benchmark source"
    build "$tree/$pkg" "$out/base-bench" || { echo "::endgroup::"; head_only "base $short does not build"; }
fi
echo "::endgroup::"

# Interleave and alternate which side goes first, so slow drift falls on both sides alike.
for i in $(seq 1 "$pairs"); do
    if [ $((i % 2)) -eq 1 ]; then order="head base"; else order="base head"; fi
    for side in $order; do
        echo "run $i: $side"
        if ! bench "$out/$side-bench" >"$out/$side-$i.txt"; then
            cat "$out/$side-$i.txt"
            [ "$side" = head ] && { echo "bench-ab: HEAD benchmark failed" >&2; exit 1; }
            head_only "base $short benchmark failed"
        fi
    done
done

echo "HEAD run 1:"
cat "$out/head-1.txt"
echo
echo "A/B: base $short against HEAD $(git rev-parse --short HEAD), $pairs pairs, $seconds s per case, $source_note, $allocator"
python3 "$root/tools/bench-compare.py" --threshold "$threshold" --base "$out"/base-*.txt --head "$out"/head-*.txt \
    ${GITHUB_STEP_SUMMARY:+--markdown "$GITHUB_STEP_SUMMARY"} \
    --title "topspot-bench: base $short against HEAD $(git rev-parse --short HEAD) ($source_note; $allocator)"
