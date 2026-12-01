#!/usr/bin/env python3
"""ab-report.py: the table of an A/B run, every arm against the first, from the files its runs left.

    tools/ab-report.py edenprobe DIR LABEL ROUNDS ARM [ARM...]   DIR/ARM-rR/run-1/report.jsonl and mem.txt
    tools/ab-report.py ctest DIR LABEL ROUNDS ARM [ARM...]       DIR/ARM-rR.log, ctest's output
(one ARM alone: its medians, runs and memory, with nothing to compare)

For each timed case (edenprobe: a case with `us`; ctest: a test's seconds) the median of each arm's runs and every run.
"apart" when an arm's runs and the first arm's runs do not overlap (the slowest of one faster than the fastest of the
other), listed for cases whose median is 1 ms or more (edenprobe) or 0.2 s or more (ctest), with the change against
the first arm. Results that differ between the arms are listed, and so is every run that left no file: a missing run
is said, never skipped quietly. edenprobe adds the game process's peak RSS, VRAM and GTT (the median of each run's
peak, from the sampler's mem.txt, and mem-launch-N.txt of a launch run-nro.sh made again after a crash) and, on the
table's third line, the fps_limit each run had in effect as its game's settings line in run.log says it: Amberlith's
and edenprobe's runs have none (0), and a run with a limit is said under it. Writes DIR/LABEL.txt and DIR/LABEL.csv
and prints the table.
Then tools/ab-chart.py draws DIR/LABEL.png from the CSV (every case's runs as dots, edenprobe's memory against each
run's clock), and the table's second line names it: "chart: DIR/LABEL.png", or "chart: not drawn" with ab-chart's
words and the exit 1. ScarletNX's workspace runners (edenprobe-ab.sh, ctest-ab.sh) leave this layout; runs made
another way are read when they leave it too. Run by hand to redo a table and its chart. Gate test tools/test-ab-report.sh.

Exit: 0 done; 1 no run left anything to read, or the chart was not drawn; 2 refused (usage)."""

import csv
import glob
import json
import os
import re
import statistics
import subprocess
import sys

MEM = ("rss_mib", "vram_mib", "gtt_mib")
MAX_ARMS = 8  # tools/chart_style.py's palette: each arm keeps its colour in the chart
CTEST = re.compile(r"Test +#\d+: (\S+) \.+\s*\**(.+?)\s+([\d.]+) sec")  # Passed, ***Failed, ***Exception: SegFault


def apart(x, y):
    # one or two runs an arm say nothing of the spread: apart needs 3 of each
    return len(x) >= 3 and len(y) >= 3 and (max(x) < min(y) or max(y) < min(x))


def pct(new, old):
    return f"{(new - old) / old * 100:+.0f}%" if old else "n/a"


def read_edenprobe(path):
    """{(suite, name): case} of a report.jsonl."""
    out = {}
    with open(path, encoding="utf-8", errors="replace") as f:
        for line in f:
            if not line.startswith("{"):
                continue
            try:
                c = json.loads(line)
            except ValueError:
                continue
            if c.get("type") == "case":
                out[(c.get("suite", "?"), c.get("name", "?"))] = c
    return out


def peak_run(run, col):
    """the highest of col's max over a run's launches: mem.txt, then mem-launch-N.txt for each launch run-nro.sh made
    again after a crash; None when no launch has one."""
    paths = [os.path.join(run, "mem.txt")] + sorted(glob.glob(os.path.join(run, "mem-launch-*.txt")))
    seen = [p for p in (peak(path, col) for path in paths) if p is not None]
    return max(seen) if seen else None


def peak(path, col):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            for line in f:
                if line.startswith(col + ":") and " max " in line:
                    return float(line.split(" max ")[1].split()[0].rstrip(","))
    except (OSError, ValueError, IndexError):
        return None
    return None


SETTINGS = re.compile(r"^settings: [a-z0-9_]+=\S* \(default ", re.M)
FPS = re.compile(r"(?:: |, )fps_limit=([^ ,]+)")


def fps_in_effect(run):
    """fps_limit as the game's "settings: key=value (default D), ..." line in run/run.log says it: that line names each
    setting off its default, so one without fps_limit is the default, game (the game's pace); "?" when there is no
    such line (no run.log, or a game that never got as far)."""
    try:
        with open(os.path.join(run, "run.log"), encoding="utf-8", errors="replace") as f:
            for line in f:
                if SETTINGS.match(line):
                    m = FPS.search(line)
                    return m.group(1) if m else "game"
    except OSError:
        pass
    return "?"


def read_ctest(path):
    """{test: (status, seconds)} of a ctest log."""
    with open(path, encoding="utf-8", errors="replace") as f:
        return {m.group(1): (m.group(2), float(m.group(3))) for m in CTEST.finditer(f.read())}


def table(kind, d, label, n, arms):
    runs = {a: [] for a in arms}
    missing = []
    for a in arms:
        for r in range(1, n + 1):
            path = os.path.join(d, f"{a}-r{r}", "run-1", "report.jsonl") if kind == "edenprobe" else \
                os.path.join(d, f"{a}-r{r}.log")
            try:
                runs[a].append(read_edenprobe(path) if kind == "edenprobe" else read_ctest(path))
            except OSError as e:
                missing.append(f"  {a} round {r}: {path}: {e.strerror}")
                runs[a].append({})
    if all(not x for a in arms for x in runs[a]):
        print(f"ab-report: no run of {label} left anything to read in {d}:\n" + "\n".join(missing), file=sys.stderr)
        return 1
    first, keys = arms[0], []
    for a in arms:
        for x in runs[a]:
            keys += [k for k in x if k not in keys]
    unit, floor = ("ms", 1.0) if kind == "edenprobe" else ("s", 0.2)
    rows, far, diff, partial, failed = [], [], [], [], []
    for k in keys:
        if kind == "edenprobe":
            v = {a: [x[k]["us"] / 1000 for x in runs[a] if k in x and "us" in x[k]] for a in arms}
            res = {a: sorted({str(x[k].get("result", "?")) for x in runs[a] if k in x}) for a in arms}
            name = f"{k[0]:10} {k[1]}"
        else:
            v = {a: [x[k][1] for x in runs[a] if k in x] for a in arms}
            res = {a: sorted({x[k][0] for x in runs[a] if k in x}) for a in arms}
            name = k
        if kind == "ctest" and any(s != "Passed" for a in arms for s in res[a]):
            failed.append(f"  {name[:100]}: " + ", ".join(f"{a} {'/'.join(res[a]) or 'absent'}" for a in arms))
        if len({tuple(r) for r in res.values()}) > 1:
            diff.append(f"  {name[:100]}: " + ", ".join(f"{a} {'/'.join(res[a]) or 'absent'}" for a in arms))
        counts = {a: len(v[a]) for a in arms}
        if any(counts.values()) and min(counts.values()) < n:
            partial.append(f"  {name[:100]}: " + ", ".join(f"{a} {counts[a]} of {n}" for a in arms))
        if not all(v[a] for a in arms):
            continue
        m = {a: statistics.median(v[a]) for a in arms}
        seps = [a for a in arms[1:] if apart(v[first], v[a])]
        head = [k[0], k[1]] if kind == "edenprobe" else [k]
        rows.append(head + [f"{m[a]:.3f}" for a in arms] + [" ".join(f"{x:.3f}" for x in v[a]) for a in arms] +
                    [" ".join(seps)])
        if seps and max(m.values()) >= floor:
            far.append(f"  {name[:100]}: " + "  ".join(f"{a} {m[a]:.2f}" for a in arms) + "  apart: " +
                       ", ".join(f"{a} {pct(m[a], m[first])}" for a in seps))
    head = (["suite", "case"] if kind == "edenprobe" else ["test"]) + [f"{a} median {unit}" for a in arms] + \
        [f"{a} runs {unit}" for a in arms] + [f"apart from {first}"]
    with open(os.path.join(d, f"{label}.csv"), "w", newline="") as f:
        csv.writer(f).writerows([head] + rows)
    out = [f"{label}: {n} rounds of {', '.join(arms)}, {len(rows)} timed {'cases' if kind == 'edenprobe' else 'tests'};"
           f" medians in {unit}; apart = no overlap with {first}'s runs ({floor:g} {unit} or more)"]
    if kind == "ctest":
        sums = {}
        for a in arms:
            per_test = ([r[t][1] for r in runs[a] if t in r] for t in keys)
            sums[a] = sum(statistics.median(xs) for xs in per_test if xs)
        out.append("sum of medians: " + ", ".join(f"{a} {sums[a]:.1f} s" + (
            f" ({pct(sums[a], sums[first])})" if a != first else "") for a in arms))
    out += [f"apart ({len(far)}):"] + (far or ["  none" + (" (one arm: nothing to compare)" if len(arms) == 1
                                                        else f" ({n} round(s): apart needs 3)" if n < 3 else "")])
    out += [f"results that differ ({len(diff)}):"] + (diff or ["  none"])
    if kind == "ctest":
        out += [f"not passed in some run ({len(failed)}):"] + (failed or ["  none"])
    if partial:
        out += [f"cases some runs lack ({len(partial)}):"] + partial
    out += [f"runs that left no file ({len(missing)}):"] + (missing or ["  none"])
    if kind == "edenprobe":
        fps = {a: [fps_in_effect(os.path.join(d, f"{a}-r{r}", "run-1")) for r in range(1, n + 1)] for a in arms}
        out.insert(1, "fps_limit in effect, as each run's game settings line says (0 = no limit): " +
                   " | ".join(f"{a} {' '.join(fps[a])}" for a in arms))
        paced = [f"{a}-r{r}" for a in arms for r, v in enumerate(fps[a], 1) if v != "0"]
        if paced:
            out.insert(2, f"  not 0 in {len(paced)} run(s), {' '.join(paced)}: a limit (game = the game's pace) paces "
                       "those runs' timed cases, and ? is a run whose run.log has no settings line")
        mem = []
        for col in MEM:
            per = {a: [p for p in (peak_run(os.path.join(d, f"{a}-r{r}", "run-1"), col) for r in range(1, n + 1))
                       if p is not None] for a in arms}
            if any(per.values()):
                mem.append(f"  {col[:-4]:5} " + "  ".join(
                    f"{a} {statistics.median(per[a]):.0f} [{' '.join(f'{x:.0f}' for x in per[a])}]" if per[a]
                    else f"{a} - (no peak in {n} runs)" for a in arms))
        out += ["peak memory of the game process, MiB (median of the runs' peaks [each run]):"] + (
            mem or ["  not sampled: no mem.txt with a max in any run"])
    chart = subprocess.run([sys.executable, os.path.join(os.path.dirname(os.path.abspath(__file__)), "ab-chart.py"), kind,
                            d, label, str(n)] + arms, capture_output=True, text=True)
    drawn = chart.returncode == 0 and chart.stdout.startswith("chart: ")
    out.insert(1, chart.stdout.splitlines()[0] if drawn else "chart: not drawn: tools/ab-chart.py exited " +
               f"{chart.returncode}: {(chart.stderr or chart.stdout).strip() or 'with nothing said'}")
    text = "\n".join(out) + "\n"
    with open(os.path.join(d, f"{label}.txt"), "w") as f:
        f.write(text)
    print(text, end="")
    return 0 if drawn else 1


def main(argv):
    if argv[:1] in (["-h"], ["--help"]):
        print(__doc__)
        return 0
    if len(argv) < 5 or argv[0] not in ("edenprobe", "ctest"):
        print("usage: tools/ab-report.py edenprobe|ctest DIR LABEL ROUNDS ARM [ARM...] (--help)", file=sys.stderr)
        return 2
    kind, d, label, n, arms = argv[0], argv[1], argv[2], argv[3], argv[4:]
    if not os.path.isdir(d):
        print(f"ab-report: DIR {d} is not a folder", file=sys.stderr)
        return 2
    if not n.isdigit() or int(n) < 1:
        print(f"ab-report: ROUNDS={n} is not a whole number above 0", file=sys.stderr)
        return 2
    if len(set(arms)) != len(arms):
        print(f"ab-report: an arm is named twice: {' '.join(arms)}", file=sys.stderr)
        return 2
    if len(arms) > MAX_ARMS:
        print(f"ab-report: {len(arms)} arms: the chart's palette holds {MAX_ARMS} (tools/chart_style.py); split the A/B",
              file=sys.stderr)
        return 2
    return table(kind, d, label, int(n), arms)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
