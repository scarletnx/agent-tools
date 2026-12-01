#!/usr/bin/env python3
"""edenprobe-table.py NAME=REPORT[,REPORT...] ... [--suite SUITE] [--csv OUT]: edenprobe's cases side by side, one
column per NAME (an emulator, a build, a branch): each case's result (pass, fail, skip, crashed; a/b when the NAME's
reports disagree) and its time in ms (the median of the reports' `us`). A case a NAME lacks shows '-'. The cases in
the order of the first NAME's first report, then any the others add. --suite keeps one suite (tex8k, the 8K texture
cases, was the first use); without it every case shows as suite/name. The counts of each result close the table.
--csv OUT writes the same rows. Compare with eden's references: tools/edenprobe-diff.py; the table and chart of
A/B rounds: tools/ab-report.py. Exit 0 done, 1 a report could not be read, 2 refused (usage). Gate test
tools/test-edenprobe-table.sh."""

import csv
import json
import statistics
import sys


def cases(path, suite):
    out = {}
    with open(path, encoding="utf-8", errors="replace") as f:
        for line in f:
            try:
                c = json.loads(line)
            except ValueError:
                continue
            if c.get("type") != "case" or (suite and c.get("suite") != suite):
                continue
            out[c.get("name", "?") if suite else f"{c.get('suite', '?')}/{c.get('name', '?')}"] = c
    return out


def main(argv):
    if not argv or argv[0] in ("-h", "--help"):
        print(__doc__, file=sys.stdout if argv else sys.stderr)
        return 0 if argv else 2
    csv_out = suite = None
    cols, k = [], 0
    while k < len(argv):
        a = argv[k]
        if a in ("--csv", "--suite"):
            if k + 1 >= len(argv):
                print(f"edenprobe-table: {a} needs a value", file=sys.stderr)
                return 2
            if a == "--csv":
                csv_out = argv[k + 1]
            else:
                suite = argv[k + 1]
            k += 2
            continue
        if a.startswith("--"):
            print(f"edenprobe-table: unknown option {a} (--help)", file=sys.stderr)
            return 2
        name, _, paths = a.partition("=")
        if not name or not paths:
            print(f"edenprobe-table: {a!r} is not NAME=REPORT[,REPORT...]", file=sys.stderr)
            return 2
        cols.append((name, paths.split(",")))
        k += 1
    if not cols:
        print("edenprobe-table: no NAME=REPORT given", file=sys.stderr)
        return 2
    read = []
    for name, paths in cols:
        reps = []
        for p in paths:
            try:
                reps.append(cases(p, suite))
            except OSError as e:
                print(f"edenprobe-table: {name}: cannot read {p}: {e.strerror}", file=sys.stderr)
                return 1
        read.append((name, reps))
    order = []
    for _, reps in read:
        for r in reps:
            order += [n for n in r if n not in order]
    if not order:
        print(f"edenprobe-table: no case{' of suite ' + suite if suite else ''} in the reports given", file=sys.stderr)
        return 1
    rows = []
    for n in order:
        row = [n]
        for _, reps in read:
            got = [r[n] for r in reps if n in r]
            if not got:
                row += ["-", ""]
                continue
            us = [g["us"] for g in got if "us" in g]
            row += ["/".join(sorted({str(g.get("result", "?")) for g in got})),
                    f"{statistics.median(us) / 1000:.1f}" if us else ""]
        rows.append(row)
    head = ["case"] + [h for name, _ in read for h in (name, name + " ms")]
    if csv_out:
        with open(csv_out, "w", newline="") as f:
            csv.writer(f).writerows([head] + rows)
    w = max(len(h) for h in head[1:]) + 1
    print("".join(f"{h:>{w}}" for h in head[1:]) + "  case")
    for r in rows:
        print("".join(f"{v:>{w}}" for v in r[1:]) + "  " + r[0][:110])
    for i, (name, _) in enumerate(read):
        res = [r[1 + 2 * i] for r in rows]
        print(f"{name}: " + ", ".join(f"{x} {res.count(x)}" for x in sorted(set(res))))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
