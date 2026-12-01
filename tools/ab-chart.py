#!/usr/bin/env python3
"""ab-chart.py: the chart of an A/B run, so its timed cases are seen run by run and not as medians alone.

    tools/ab-chart.py edenprobe|ctest DIR LABEL ROUNDS ARM [ARM...] [--suites S,S...] [--out FILE.png]

It reads the table tools/ab-report.py wrote, DIR/LABEL.csv (every timed case, each arm's runs), and for edenprobe the
sampler's DIR/ARM-rR/run-1/mem.csv (and mem-launch-N.csv of a launch run-nro.sh made again). One PNG, DIR/LABEL.png
unless --out names another, of three parts, each chart on one axis:
  overview  every timed case of the table as a column of dots: x the first arm's median (log), y each run of another
            arm against that median (%), the first arm's own runs beside them (its noise), a dashed line where
            ab-report.py starts listing "apart" (1 ms, ctest 0.2 s), each apart case's median as a diamond; a panel per arm
            after the first; one arm alone, its runs against its own median. A run past the axis is a triangle at its
            edge, counted with the farthest in the panel's title
  cases     a panel per case, its own axis in ms (s for ctest) from 0: each run of each arm as a dot over the arm's
            name, the median as a line, the medians and apart or not under the name. First the cases apart, 12 at
            most: those of 1 ms (0.2 s) or more by their change, then the shorter ones by theirs; then the longest
            of the rest; 20 panels in all, every other case is in the overview and the CSV
  memory    edenprobe: RSS, VRAM and GTT of the game process (MiB) against each run's clock, a line per run in its
            arm's colour; a run's later launches follow its first
--suites keeps those suites (the answer for an area that is a suite). The medians stay in the tables
(LABEL.txt, the area's answer); this is their picture. Stdout: "chart: FILE", then a line per part and per panel, the
chart's text twin. Colours: tools/chart_style.py, an arm's colour by its place in ARM...; 8 arms at most.
Exit 0 drawn; 1 nothing to draw from (no LABEL.csv); 2 refused (usage, a header that is not these arms', an arm too
many). Called by tools/ab-report.py; gate test tools/test-ab-report.sh."""

import csv
import glob
import math
import os
import sys
import textwrap

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # chart_style beside it, under python3 -I too
from chart_style import INK, MUTED, SERIES, SURFACE, clean, setup  # noqa: E402

PANELS = 20
APART_PANELS = 12  # the apart cases' share of the panels, so the longest cases always have some
COLS = 4
MEM = (("rss_mib", "RSS"), ("vram_mib", "VRAM"), ("gtt_mib", "GTT"))


def fail(code, msg):
    print("ab-chart: " + msg, file=sys.stderr)
    sys.exit(code)


def pct(new, old):
    return (new - old) / old * 100


def read_table(path, kind, arms, keep):
    """[(name, suite, medians, runs, apart arms)] of ab-report's CSV, the header checked against the arms"""
    unit = "ms" if kind == "edenprobe" else "s"
    want = (["suite", "case"] if kind == "edenprobe" else ["test"]) + [f"{a} median {unit}" for a in arms] + \
        [f"{a} runs {unit}" for a in arms] + [f"apart from {arms[0]}"]
    try:
        with open(path, newline="") as f:
            rows = list(csv.reader(f))
    except OSError as e:
        fail(1, f"no table to draw: {path}: {e.strerror} (tools/ab-report.py writes it first)")
    if not rows or rows[0] != want:
        fail(2, f"{path}'s header is {','.join(rows[0]) if rows else 'empty'}, not this A/B's {','.join(want)}")
    k, h = len(arms), (2 if kind == "edenprobe" else 1)
    out = []
    for n, r in enumerate(rows[1:], 2):
        if len(r) != h + 2 * k + 1:
            fail(2, f"{path} line {n} has {len(r)} fields, not {h + 2 * k + 1}")
        suite = r[0] if kind == "edenprobe" else ""
        if keep and suite not in keep:
            continue
        try:
            med = [float(x) for x in r[h:h + k]]
            runs = [[float(x) for x in r[h + k + i].split()] for i in range(k)]
        except ValueError:
            fail(2, f"{path} line {n} holds a time that is not a number: {','.join(r)}")
        out.append((r[1] if kind == "edenprobe" else r[0], suite, med, runs, r[-1].split()))
    return out


def read_mem(run):
    """[(t, {col: value or None})] of a run's sampler CSVs, each later launch after the one before it; and how many
    launches were read (0: no mem.csv)"""
    paths = [os.path.join(run, "mem.csv")]
    paths += sorted(glob.glob(os.path.join(run, "mem-launch-*.csv")),
                    key=lambda p: int(p.rsplit("-", 1)[1].split(".")[0]) if p.rsplit("-", 1)[1].split(".")[0].isdigit() else 0)
    rows, base, launches = [], 0.0, 0
    for p in paths:
        try:
            with open(p, newline="") as f:
                got = list(csv.DictReader(f))
        except OSError:
            continue
        launches += 1
        last = base
        for r in got:
            try:
                t = base + float(r["t"])
            except (KeyError, ValueError):
                continue
            vals = {}
            for col, _ in MEM:
                try:
                    vals[col] = float(r[col]) if r.get(col) not in (None, "") else None
                except ValueError:
                    vals[col] = None
            rows.append((t, vals))
            last = t
        base = last
    return rows, launches


def fmt(v):
    return f"{v:.3g}" if v < 10 else f"{v:.1f}" if v < 1000 else f"{v:.0f}"


def main(argv):
    if argv[:1] in (["-h"], ["--help"]):
        print(__doc__)
        return 0
    keep, out = set(), None
    rest = []
    i = 0
    while i < len(argv):
        if argv[i] in ("--suites", "--out"):
            if i + 1 >= len(argv):
                fail(2, f"{argv[i]} needs a value")
            if argv[i] == "--suites":
                keep = {s for s in argv[i + 1].split(",") if s}
            else:
                out = argv[i + 1]
            i += 2
        elif argv[i].startswith("--"):
            fail(2, f"unknown option '{argv[i]}' (--help)")
        else:
            rest.append(argv[i])
            i += 1
    if len(rest) < 5 or rest[0] not in ("edenprobe", "ctest"):
        fail(2, "usage: tools/ab-chart.py edenprobe|ctest DIR LABEL ROUNDS ARM [ARM...] [--suites S,S] [--out FILE.png]")
    kind, d, label, n, arms = rest[0], rest[1], rest[2], rest[3], rest[4:]
    if not os.path.isdir(d):
        fail(2, f"DIR {d} is not a folder")
    if not n.isdigit() or int(n) < 1:
        fail(2, f"ROUNDS={n} is not a whole number above 0")
    n = int(n)
    if len(set(arms)) != len(arms):
        fail(2, f"an arm is named twice: {' '.join(arms)}")
    if len(arms) > len(SERIES):
        fail(2, f"{len(arms)} arms: a chart's palette holds {len(SERIES)} (tools/chart_style.py); split the A/B")
    if keep and kind != "edenprobe":
        fail(2, "--suites is edenprobe's: ctest's tests have no suite")
    out = out or os.path.join(d, f"{label}.png")
    if not out.endswith(".png"):
        fail(2, f"--out {out}: the chart is written as PNG, name it .png")
    unit, floor = ("ms", 1.0) if kind == "edenprobe" else ("s", 0.2)
    rows = read_table(os.path.join(d, f"{label}.csv"), kind, arms, keep)
    k, first = len(arms), arms[0]
    color = {a: SERIES[i] for i, a in enumerate(arms)}
    summary = [f"chart: {out}"]

    # the panels: the cases apart, those of the floor or more first, each by its change; then the longest of the rest
    def change(r):
        return max((abs(pct(r[2][arms.index(a)], r[2][0])) for a in r[4] if a in arms and r[2][0]), default=0.0)
    big = sorted((r for r in rows if r[4] and max(r[2]) >= floor), key=lambda r: -change(r))
    small = sorted((r for r in rows if r[4] and max(r[2]) < floor), key=lambda r: -change(r))
    far = (big + small)[:APART_PANELS]
    near = sorted((r for r in rows if not any(r is x for x in far)), key=lambda r: -max(r[2]))
    shown = far + near[:PANELS - len(far)]
    nbig, nsmall = min(len(big), len(far)), len(far) - min(len(big), len(far))

    # the overview's panels: one per arm after the first; one arm alone, its spread when it has two runs of a case
    over = []
    for a in (arms[1:] if k > 1 else arms[:1]):
        ia = arms.index(a)
        pts, own, med, zero, cases = [], [], [], 0, 0
        for name, suite, m, runs, apart in rows:
            if not m[0]:
                zero += 1
                continue
            cases += 1
            pts += [(m[0], pct(v, m[0])) for v in runs[ia]]
            if k > 1:
                own += [(m[0], pct(v, m[0])) for v in runs[0]]
                if a in apart:
                    med.append((m[0], pct(m[ia], m[0])))
        if k == 1 and not any(len(r[3][0]) > 1 for r in rows):
            pts = []
        if k > 1 and n < 2:
            own = []  # one run of the first arm is its own median: no noise to show
        over.append((a, pts, own, med, zero, cases))

    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    from matplotlib.lines import Line2D
    from matplotlib.ticker import FuncFormatter, MaxNLocator, NullFormatter

    setup(plt)
    mems = {}
    if kind == "edenprobe":
        for a in arms:
            for r in range(1, n + 1):
                mems[(a, r)] = read_mem(os.path.join(d, f"{a}-r{r}", "run-1"))
    prow = max(1, math.ceil(len(shown) / COLS))
    parts = [("overview", 3.1 if o[1] else 0.4) for o in over] + [("cases", 0.55 + 2.15 * prow)] + \
        ([("memory", 2.0)] * len(MEM) if kind == "edenprobe" else [])
    fig = plt.figure(figsize=(11, 0.5 + sum(h for _, h in parts)), dpi=110, layout="constrained")
    fig.get_layout_engine().set(h_pad=0.12, hspace=0.04)
    subs = fig.subfigures(len(parts), 1, height_ratios=[h for _, h in parts])
    subs = list(subs) if len(parts) > 1 else [subs]
    fig.suptitle(f"{label}: {', '.join(arms)}, {n} round{'s' if n > 1 else ''}" +
                 (f"; suites {', '.join(sorted(keep))}" if keep else ""), x=0.01, ha="left", color=INK, fontsize=12)
    si = 0

    for a, pts, own, med, zero, cases in over:
        sf = subs[si]
        si += 1
        ax = sf.subplots()
        clean(ax)
        ys = [y for _, y in pts + own]
        if not pts:
            ax.axis("off")
            ax.text(0, 0.5, f"Every timed case: {a} has one run of each, so no spread to draw" if k == 1 else
                    "Every timed case: none to compare", transform=ax.transAxes, ha="left", va="center", color=MUTED)
            summary.append(f"  overview {a}: nothing to draw ({'one run a case' if k == 1 else 'no timed case'})")
            continue
        ys.sort()
        q = lambda p: ys[min(len(ys) - 1, int(p * (len(ys) - 1)))]  # noqa: E731
        hi = min(300.0, max(20.0, 1.15 * q(0.99)))
        lo = max(-100.0, min(-20.0, 1.15 * q(0.01)))
        beyond = [y for y in ys if y > hi or y < lo]

        def dots(p, c, s, z, lab):
            if not p:
                return
            xs = [x for x, _ in p]
            ax.scatter(xs, [min(hi, max(lo, y)) for _, y in p], s=s, color=c, alpha=0.55, linewidths=0, zorder=z,
                       label=lab)
            up = [(x, y) for x, y in p if y > hi]
            dn = [(x, y) for x, y in p if y < lo]
            for sel, mk, edge in ((up, "^", hi), (dn, "v", lo)):
                if sel:
                    ax.scatter([x for x, _ in sel], [edge] * len(sel), marker=mk, s=34, color=c, edgecolors=SURFACE,
                               linewidths=1.0, zorder=z + 1, clip_on=False)
        if own:
            dots(own, color[first], 12, 2, f"{first}: each run against its own median (its noise)")
        dots(pts, color[a], 16, 3, f"{a}: each run against {first}'s median" if k > 1 else f"{a}: each run against its median")
        if med:
            ax.scatter([x for x, _ in med], [min(hi, max(lo, y)) for _, y in med], marker="D", s=40, color=color[a],
                       edgecolors=INK, linewidths=0.8, zorder=5, label=f"{a}: median of a case apart")
        ax.axhline(0, color=MUTED, linewidth=0.8)
        ax.set_xscale("log")
        ax.axvline(floor, color=MUTED, linewidth=0.8, linestyle=(0, (4, 3)))
        ax.text(floor, lo, f"  apart listed from {floor:g} {unit}", color=MUTED, fontsize=7.5, va="bottom", ha="left")
        ax.set_ylim(lo, hi)
        ax.xaxis.set_major_formatter(FuncFormatter(lambda v, _: f"{v:g}"))
        ax.xaxis.set_minor_formatter(NullFormatter())
        ax.yaxis.set_major_formatter(FuncFormatter(lambda v, _: f"{v:+.0f}%" if v else "0"))
        ax.set_xlabel(f"{first}'s median of the case ({unit}, log)" if k > 1 else f"the case's median ({unit}, log)")
        ax.set_ylabel(f"change against {first}'s median (below 0 is faster)" if k > 1 else "against its median")
        far_y = max(beyond, key=abs) if beyond else None
        title = (f"Every timed case, {cases} of them: {a} against {first}" if k > 1 else
                 f"Every timed case, {cases} of them: the spread of {a}'s runs")
        if beyond:
            title += f"   ({len(beyond)} runs past the axis, triangles at its edge; the farthest {far_y:+.0f}%)"
        if zero:
            title += f"   ({zero} cases of a 0 {unit} median left out)"
        ax.set_title(title, loc="left", color=INK, fontsize=10, pad=20)
        ax.legend(loc="lower left", bbox_to_anchor=(0, 1.0), frameon=False, fontsize=8, ncol=3, labelcolor=INK,
                  borderaxespad=0.2)
        summary.append(f"  overview {a}: {cases} cases, {len(pts)} runs of {a}" +
                       (f" against {first}'s median, {len(own)} of {first} against its own" if k > 1 else
                        " against its median") +
                       f", {len(med)} apart medians, {len(beyond)} past the axis" +
                       (f" (farthest {far_y:+.0f}%)" if beyond else "") + (f", {zero} of a 0 median left out" if zero else ""))

    sf = subs[si]
    si += 1
    head = f"Timed cases, every run of each arm ({unit}; the line is the arm's median)"
    if shown:
        how = []
        if nbig:
            how.append(f"{nbig} apart of {floor:g} {unit} or more" + (f" (of {len(big)})" if len(big) > nbig else ""))
        if nsmall:
            how.append(f"{nsmall} apart under {floor:g} {unit}" + (f" (of {len(small)})" if len(small) > nsmall else ""))
        if len(shown) > len(far):
            how.append(f"the {len(shown) - len(far)} longest" + (" of the rest" if far else ""))
        head += f": {len(shown)} of {len(rows)} cases, " + ", then ".join(how)
        if len(rows) > len(shown):
            head += f"; every case is in {'the overview and ' if any(o[1] for o in over) else ''}{label}.csv"
    sf.suptitle("\n".join(textwrap.wrap(head, 150, break_on_hyphens=False)), x=0.0, ha="left", color=INK, fontsize=10)
    axs = sf.subplots(prow, COLS, squeeze=False)
    for j, ax in enumerate(axs.flat):
        if j >= len(shown):
            ax.axis("off")
            if not shown and j == 0:
                ax.text(0, 0.5, "no timed case" + (f" in suites {', '.join(sorted(keep))}" if keep else ""),
                        transform=ax.transAxes, color=MUTED)
            continue
        name, suite, m, runs, apart = shown[j]
        clean(ax)
        ax.grid(False, axis="x")
        top = max(max(v) for v in runs if v) or 1.0
        for i, a in enumerate(arms):
            vs = runs[i]
            off = [(-0.13 + 0.26 * t / (len(vs) - 1)) if len(vs) > 1 else 0.0 for t in range(len(vs))]
            ax.scatter([i + o for o in off], vs, s=30, color=color[a], edgecolors=SURFACE, linewidths=1.0, zorder=3)
            ax.plot([i - 0.26, i + 0.26], [m[i], m[i]], color=INK, linewidth=1.4, zorder=4)
        ax.set_xlim(-0.6, k - 0.4)
        ax.set_ylim(0, top * 1.18)
        ax.set_xticks(range(k))
        ax.set_xticklabels(arms, fontsize=8, color=INK)
        ax.yaxis.set_major_locator(MaxNLocator(4))
        ax.tick_params(axis="y", labelsize=7.5)
        if j % COLS == 0:
            ax.set_ylabel(f"{unit} (lower is better)")
        if k == 1:
            verdict = f"{len(runs[0])} run{'s' if len(runs[0]) > 1 else ''}"
        elif apart:
            verdict = "apart: " + ", ".join(f"{a} {pct(m[arms.index(a)], m[0]):+.0f}%" for a in apart if a in arms and m[0])
        elif n < 3:
            verdict = f"{n} round{'s' if n > 1 else ''}: apart needs 3"
        else:
            verdict = "not apart"
        meds = "  ".join(f"{a} {fmt(m[i])}" for i, a in enumerate(arms))
        lines = textwrap.wrap((f"{suite}: " if suite else "") + name, 40)
        if len(lines) > 2:
            lines = lines[:2]
            lines[1] = lines[1][:37] + "..."
        ax.set_title("\n".join(lines), loc="left", color=INK, fontsize=7.8)
        ax.set_xlabel(f"{meds} {unit}\n{verdict}", fontsize=7.5, color=MUTED)
        summary.append(f"  panel {j + 1}: {(suite + '/') if suite else ''}{name}: {meds} {unit}; {verdict}")
    if not shown:
        summary.append("  panels: no timed case" + (f" in suites {', '.join(sorted(keep))}" if keep else ""))

    if kind == "edenprobe":
        sampled = [key for key, (rws, _) in mems.items() if rws]
        missing = [f"{a} round {r}" for (a, r), (_, nl) in mems.items() if not nl]
        empty = [f"{a} round {r}" for (a, r), (rws, nl) in mems.items() if nl and not rws]
        again = [f"{a} round {r}" for (a, r), (_, nl) in mems.items() if nl > 1]
        for col, name in MEM:
            sf = subs[si]
            si += 1
            ax = sf.subplots()
            clean(ax)
            drawn, lined = 0, []
            for (a, r), (rws, _) in mems.items():
                pts = [(t, v[col]) for t, v in rws if v.get(col) is not None]
                if pts:
                    ax.plot([t for t, _ in pts], [v for _, v in pts], color=color[a], linewidth=1.4, alpha=0.85)
                    drawn += 1
                    lined += [a] if a not in lined else []
            t = f"{name} of the game process (MiB), a line per run against its own clock"
            if again:
                t += f"; {', '.join(again)} relaunched: its launches one after another"
            if missing and sampled:
                t += f"; no mem.csv in {', '.join(missing)}"
            if empty and sampled:
                t += f"; no sample in the mem.csv of {', '.join(empty)}"
            ax.set_title("\n".join(textwrap.wrap(t, 130)), loc="left", color=INK, fontsize=10)
            if drawn:
                ax.set_ylim(bottom=0)
                ax.legend(handles=[Line2D([], [], color=color[a], linewidth=2) for a in lined], labels=lined,
                          loc="lower right", bbox_to_anchor=(1, 1.0), frameon=False, ncol=k, fontsize=8,
                          labelcolor=INK, borderaxespad=0.2)
            else:
                ax.text(0.5, 0.5, f"no {name} value in any run's mem.csv" +
                        (" (the sampler reads VRAM and GTT from amdgpu's fdinfo)" if col != "rss_mib" else "") +
                        (": no run left a sample" if not sampled else ""),
                        transform=ax.transAxes, ha="center", va="center", color=MUTED)
            ax.set_ylabel("MiB (lower is better)")
            if col == MEM[-1][0]:
                ax.set_xlabel("time in the run (s)")
            summary.append(f"  memory {col}: {drawn} of {len(mems)} runs")
        for (a, r), (rws, nl) in mems.items():
            peaks = ", ".join(f"{name} peak " + (f"{max(vs):.0f}" if vs else "-") for col, name in MEM
                              for vs in [[v[col] for _, v in rws if v.get(col) is not None]])
            summary.append(f"  memory {a} round {r}: " + (f"{nl} launch{'es' if nl > 1 else ''}, {len(rws)} samples over "
                           f"{rws[-1][0] if rws else 0:.1f} s; {peaks}" if nl else "no mem.csv"))

    fig.savefig(out, facecolor=SURFACE)
    plt.close(fig)
    print("\n".join(summary))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
