#!/usr/bin/env python3
"""amberlith-table.py NAME=REPORT[,REPORT...] ... [--suite SUITE] [--differ] [--details] [--mark REGEX=TEXT]...
[--csv OUT]: amberlith's (Amberlith's) cases side by side, one column per NAME (an emulator, a console, a build, a
branch): each case's result (pass, fail, skip, crashed; a/b when the NAME's reports disagree) and its time in ms (the
median of the reports' `us`). A case a NAME lacks shows '-'. The cases in the order of the first NAME's first report,
then any the others add. --suite keeps one suite (tex8k, the 8K texture cases, was the first use); without it every
case shows as suite/name. --differ keeps only the cases whose result is not the same in every NAME ('-' is a result:
a case one NAME lacks differs), and says how many of how many that is; the counts that close the table are of every
case either way. --details prints under each case shown what each NAME's report says of it (`detail`, each distinct
one once), and adds a `NAME detail` column to the CSV. --mark REGEX=TEXT, once per mark, writes [TEXT] after every
case whose suite/name matches REGEX (the CSV's `note` column): what a reader must know before reading the row, such
as a column run with no renderer. --csv OUT writes the same rows. Compare with eden's references:
tools/amberlith-diff.py; time A/B rounds: tools/amberlith-ab.sh. Exit 0 done, 1 a report could not be read, 2 refused
(usage)."""

import csv
import json
import re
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
            if not isinstance(c, dict) or c.get("type") != "case" or (suite and c.get("suite") != suite):
                continue
            out[f"{c.get('suite', '?')}/{c.get('name', '?')}"] = c
    return out


def main(argv):
    if not argv or argv[0] in ("-h", "--help"):
        print(__doc__, file=sys.stdout if argv else sys.stderr)
        return 0 if argv else 2
    csv_out = suite = None
    differ = details = False
    marks = []
    cols, k = [], 0
    while k < len(argv):
        a = argv[k]
        if a in ("--csv", "--suite", "--mark"):
            if k + 1 >= len(argv):
                print(f"amberlith-table: {a} needs a value", file=sys.stderr)
                return 2
            v = argv[k + 1]
            if a == "--csv":
                csv_out = v
            elif a == "--suite":
                suite = v
            else:
                pattern, eq, text = v.partition("=")
                if not pattern or not eq or not text:
                    print(f"amberlith-table: --mark {v!r} is not REGEX=TEXT", file=sys.stderr)
                    return 2
                try:
                    marks.append((re.compile(pattern), text))
                except re.error as e:
                    print(f"amberlith-table: --mark {v!r}: {pattern!r} is no regular expression: {e}", file=sys.stderr)
                    return 2
            k += 2
            continue
        if a == "--differ":
            differ = True
            k += 1
            continue
        if a == "--details":
            details = True
            k += 1
            continue
        if a.startswith("--"):
            print(f"amberlith-table: unknown option {a} (--help)", file=sys.stderr)
            return 2
        name, _, paths = a.partition("=")
        if not name or not paths:
            print(f"amberlith-table: {a!r} is not NAME=REPORT[,REPORT...]", file=sys.stderr)
            return 2
        cols.append((name, paths.split(",")))
        k += 1
    if not cols:
        print("amberlith-table: no NAME=REPORT given", file=sys.stderr)
        return 2
    read = []
    for name, paths in cols:
        reps = []
        for p in paths:
            try:
                reps.append(cases(p, suite))
            except OSError as e:
                print(f"amberlith-table: {name}: cannot read {p}: {e.strerror}", file=sys.stderr)
                return 1
        read.append((name, reps))
    order = []
    seen = set()
    for _, reps in read:
        for r in reps:
            for n in r:
                if n not in seen:
                    seen.add(n)
                    order.append(n)
    if not order:
        print(f"amberlith-table: no case{' of suite ' + suite if suite else ''} in the reports given", file=sys.stderr)
        return 1
    # One row per case: its key, its result and time per NAME, then its details per NAME and its note
    rows = []
    for n in order:
        row = [n.partition("/")[2] if suite else n]
        said = []
        for _, reps in read:
            got = [r[n] for r in reps if n in r]
            if not got:
                row += ["-", ""]
                said.append("")
                continue
            us = [g["us"] for g in got if "us" in g]
            row += ["/".join(sorted({str(g.get("result", "?")) for g in got})),
                    f"{statistics.median(us) / 1000:.1f}" if us else ""]
            said.append(" | ".join(dict.fromkeys(str(g.get("detail", "")) for g in got if g.get("detail"))))
        note = "; ".join(text for pattern, text in marks if pattern.search(n))
        rows.append((row, said, note))
    shown = [r for r in rows if len(set(r[0][1::2])) > 1] if differ else rows
    head = ["case"] + [h for name, _ in read for h in (name, name + " ms")]
    if csv_out:
        with open(csv_out, "w", newline="") as f:
            out = csv.writer(f)
            out.writerow(head + ([name + " detail" for name, _ in read] if details else []) + (["note"] if marks else []))
            for row, said, note in shown:
                out.writerow(row + (said if details else []) + ([note] if marks else []))
    w = max(len(h) for h in head[1:]) + 1
    print("".join(f"{h:>{w}}" for h in head[1:]) + "  case")
    for row, said, note in shown:
        print("".join(f"{v:>{w}}" for v in row[1:]) + "  " + row[0][:110] + (f"  [{note}]" if note else ""))
        if details:
            for (name, _), text in zip(read, said):
                if text:
                    print(f"{'':>{w}}{name}: {text}")
    if differ:
        print(f"{len(shown)} of {len(rows)} cases differ between {', '.join(name for name, _ in read)}")
    for i, (name, _) in enumerate(read):
        res = [r[0][1 + 2 * i] for r in rows]
        print(f"{name}: " + ", ".join(f"{x} {res.count(x)}" for x in sorted(set(res))))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
