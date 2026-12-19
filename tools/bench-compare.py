#!/usr/bin/env python3
"""Compare topspot-bench runs of a base and a head build (P2.6, docs/EFFICIENCY.md#measurements).

    tools/bench-compare.py --base base-*.txt --head head-*.txt [--threshold 10] [--markdown FILE]

Each file is the plain-text table that topspot-bench prints. Rows are matched by case and size.
The rate compared is records/s (proportional to MB/s for every case, and non-zero for the timer
row). For each case the script takes the median over the runs of each side and prints
head/base - 1. A change beyond the threshold is flagged `faster` or `slower` when every head run
lies beyond every base run, and `faster?` or `slower?` when the runs overlap. Spread is
(max - min) / median of one side. Exit status: 0 after a comparison (flags never fail), 2 when a
side has no rows.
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


def compare(base_paths, head_paths, threshold):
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
            flag = "faster" if min(head[key]) > max(base[key]) else "faster?"
        elif change <= -threshold:
            flag = "slower" if max(head[key]) < min(base[key]) else "slower?"
        rows.append((case, size, f"{statistics.median(base_mb[key]):.2f}", f"{statistics.median(head_mb[key]):.2f}",
                     f"{change:+.1f}%", f"{spread(base[key]):.0f}%", f"{spread(head[key]):.0f}%", flag))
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
    parser.add_argument("--markdown", help="append a Markdown table to this file (e.g. $GITHUB_STEP_SUMMARY)")
    parser.add_argument("--title", default="topspot-bench A/B", help="heading for the Markdown table")
    args = parser.parse_args(argv)
    rows = compare(args.base, args.head, args.threshold)
    if rows is None:
        print("bench-compare: no benchmark rows in the base or the head runs", file=sys.stderr)
        return 2
    flagged = sum(1 for r in rows if r[7] in ("faster", "slower"))
    note = (f"{len(args.base)} base and {len(args.head)} head runs, interleaved; medians of records/s; "
            f"threshold ±{args.threshold:g}%; {flagged} case(s) changed beyond the threshold in every run.")
    print(text_table(rows))
    print(note)
    if args.markdown:
        with open(args.markdown, "a", encoding="utf-8") as out:
            out.write(f"### {args.title}\n\n{markdown_table(rows)}\n\n{note}\n\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
