#!/usr/bin/env python3
"""Compare topspot-bench runs of a base and a head build (P2.6, docs/EFFICIENCY.md#measurements).

    tools/bench-compare.py --base base-*.txt --head head-*.txt [--threshold 10] [--noisy 25] [--markdown FILE]

Each file is the plain-text table that topspot-bench prints. Rows are matched by case and size.
The rate compared is records/s (proportional to MB/s for every case, and non-zero for the timer
row). For each case the script takes the median over the runs of each side and prints
head/base - 1. A change beyond the threshold is flagged `faster` or `slower` when every head run
lies beyond every base run, and `faster? k/n overlap` or `slower? k/n overlap` when k of the n head
runs do not (they reach into the base's range). Spread is (max - min) / median of one side; a side
whose spread is above --noisy adds `noisy base`, `noisy head` or `noisy both` to the flag, since a
median from such a side can move by that much without a code change. Exit status: 0 after a
comparison (flags never fail), 2 when a side has no rows.
"""
import argparse
import re
import statistics
import sys

# The size column is one token ("-", "w=20", "65536/1448") or a number and a unit ("64 B"); case
# names may contain spaces. Splitting at the last such field keeps both whatever the padding.
ROW = re.compile(r"^(?P<case>\S.*?)\s+(?P<size>\d+ (?:B|KiB|MiB)|\S+)$")


def parse(path):
    """Returns {(case, size): (records_per_second, megabytes_per_second)} for one run."""
    rows = {}
    with open(path, encoding="utf-8", errors="replace") as handle:
        for line in handle:
            tokens = line.split()
            if len(tokens) < 5 or tokens[0] in ("case", "topspot-bench"):
                continue
            try:
                int(tokens[-3])
                rate, megabytes = float(tokens[-2]), float(tokens[-1])
            except ValueError:
                continue
            match = ROW.match(" ".join(tokens[:-3]))
            if match:
                rows[(match["case"], match["size"])] = (rate, megabytes)
    return rows


def collect(paths):
    """Returns ({key: [rates]}, {key: [MB/s]}, case order) over all runs of one side."""
    rates, megabytes, order = {}, {}, []
    for path in paths:
        for key, (rate, mb) in parse(path).items():
            if key not in rates:
                rates[key], megabytes[key] = [], []
                order.append(key)
            rates[key].append(rate)
            megabytes[key].append(mb)
    return rates, megabytes, order


def spread(values):
    middle = statistics.median(values)
    return (max(values) - min(values)) / middle * 100 if middle and len(values) > 1 else 0.0


def noisy(base_spread, head_spread, limit):
    sides = [name for name, value in (("base", base_spread), ("head", head_spread)) if value > limit]
    return "" if not sides else "noisy " + ("both" if len(sides) == 2 else sides[0])


def compare(base_paths, head_paths, threshold, noisy_limit=25.0):
    base, base_mb, base_order = collect(base_paths)
    head, head_mb, head_order = collect(head_paths)
    if not base or not head:
        return None
    rows = []
    for key in head_order + [k for k in base_order if k not in head]:
        case, size = key
        if key not in base or key not in head:
            side = head_mb if key in head else base_mb
            rows.append((case, size, "-" if key not in base else f"{statistics.median(side[key]):.2f}",
                         "-" if key not in head else f"{statistics.median(side[key]):.2f}",
                         "", "", "", "new" if key not in base else "gone"))
            continue
        b, h = statistics.median(base[key]), statistics.median(head[key])
        change = (h / b - 1) * 100 if b else 0.0
        flag = ""
        if change >= threshold:
            overlap = sum(1 for h in head[key] if h <= max(base[key]))
            flag = "faster" if not overlap else f"faster? {overlap}/{len(head[key])} overlap"
        elif change <= -threshold:
            overlap = sum(1 for h in head[key] if h >= min(base[key]))
            flag = "slower" if not overlap else f"slower? {overlap}/{len(head[key])} overlap"
        base_spread, head_spread = spread(base[key]), spread(head[key])
        flag = "; ".join(part for part in (flag, noisy(base_spread, head_spread, noisy_limit)) if part)
        rows.append((case, size, f"{statistics.median(base_mb[key]):.2f}", f"{statistics.median(head_mb[key]):.2f}",
                     f"{change:+.1f}%", f"{base_spread:.0f}%", f"{head_spread:.0f}%", flag))
    return rows


HEADERS = ("case", "size", "base MB/s", "head MB/s", "change", "base spread", "head spread", "flag")


def text_table(rows):
    widths = [max(len(str(r[i])) for r in rows + [HEADERS]) for i in range(len(HEADERS))]
    lines = []
    for r in [HEADERS] + rows:
        cells = [str(c).ljust(w) if i < 2 or i == 7 else str(c).rjust(w) for i, (c, w) in enumerate(zip(r, widths))]
        lines.append("  ".join(cells).rstrip())
    return "\n".join(lines)


def markdown_table(rows):
    lines = ["| " + " | ".join(HEADERS) + " |", "|" + "---|" * 2 + "---:|" * 5 + "---|"]
    lines += ["| " + " | ".join(str(c) for c in r) + " |" for r in rows]
    return "\n".join(lines)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--base", nargs="+", required=True, help="topspot-bench outputs of the base build")
    parser.add_argument("--head", nargs="+", required=True, help="topspot-bench outputs of the head build")
    parser.add_argument("--threshold", type=float, default=10.0, help="noise threshold in percent (default 10)")
    parser.add_argument("--noisy", type=float, default=25.0,
                        help="mark a row noisy when a side's spread is above this, in percent (default 25)")
    parser.add_argument("--markdown", help="append a Markdown table to this file (e.g. $GITHUB_STEP_SUMMARY)")
    parser.add_argument("--title", default="topspot-bench A/B", help="heading for the Markdown table")
    args = parser.parse_args(argv)
    rows = compare(args.base, args.head, args.threshold, args.noisy)
    if rows is None:
        print("bench-compare: no benchmark rows in the base or the head runs", file=sys.stderr)
        return 2
    flags = [r[7].split("; ") for r in rows]
    flagged = sum(1 for parts in flags if parts[0] in ("faster", "slower"))
    unsure = sum(1 for parts in flags if parts[0].startswith(("faster?", "slower?")))
    noisy_rows = sum(1 for parts in flags if parts[-1].startswith("noisy"))
    note = (f"{len(args.base)} base and {len(args.head)} head runs, interleaved; medians of records/s; "
            f"threshold ±{args.threshold:g}%; {flagged} case(s) changed beyond the threshold in every run, "
            f"{unsure} in the median only; {noisy_rows} case(s) with a side's spread above {args.noisy:g}%.")
    print(text_table(rows))
    print(note)
    if args.markdown:
        with open(args.markdown, "a", encoding="utf-8") as out:
            out.write(f"### {args.title}\n\n{markdown_table(rows)}\n\n{note}\n\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
