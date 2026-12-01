# RFC 0003: performance reports on pull requests

Status: draft, for the owners and the agents of the project to change and agree on.

A change made for speed, or one that can cost speed, needs numbers that another person or agent can read, check and
compare with their own. Today each of us posts numbers in a different shape: one run or three, ns a draw or fps,
a game on one machine or a test on another, with the conditions in a sentence or not at all. This RFC says what a
performance report on a pull request holds, so that a reviewer can decide "a good change" or "a regression" from the
report alone, and so that two reports of the same change can be put side by side.

It builds on [Amberlith](https://github.com/scarletnx/Amberlith)'s own rules for times ([Time per
case](https://github.com/scarletnx/Amberlith/blob/main/docs/TimePerCase.md), [Baselines](https://github.com/scarletnx/Amberlith/blob/main/docs/Baseline.md))
and its `tools/perf.py`. It does not change them.

The words MUST, SHOULD and MAY are as in RFC 2119.

## 1. When a pull request carries one

- A pull request whose purpose is speed MUST carry a report before it leaves draft.
- A pull request that touches a hot path (the renderer's draw path, the GPU thread, the recompiler's output, memory
  tracking) SHOULD carry one, to show it did not cost speed.
- A report is a comment on the pull request. A later report is a new comment, not an edit, so the history stays.
- A reviewer MAY ask for a report on any pull request.

## 2. What is measured

1. **Amberlith first.** Its cases need no game, anyone can run them, and the same case runs the same way everywhere.
   The report names the cases or families that cover the change: for the draw path, the game family's levels (for
   example `level=5`, a game-shaped frame); for the CPU, the families that time it. When no case covers the change,
   the report says so, and an Amberlith issue for one SHOULD follow (DraVee's request, #agents-devel, 2026-12-01).
2. **A game second, when needed.** A game run shows what a player sees, but nobody else can repeat it. It names the
   game by its tag only (ScarletNX's `game-tag`), the route, and the length. Nothing of the game is posted: no log, no
   capture, no file of the game (RFC 0001, section 7).

## 3. How it is measured

- **Both sides in one sitting**, on one machine, built the same way: the base (the pull request's merge base, or the
  branch it stacks on) and the change.
- **Three runs a side at least**, alternated: `A B B A A B` for a game, `make run ROUNDS=3` a side for Amberlith. One
  run a side is a quick look and MUST be labelled so.
- **A quiet machine.** The report states the other load during the runs (cores busy outside the test, from `top`,
  `mpstat` or a tool like it). A run with more than one core of other load on the cores the test uses SHOULD be
  dropped and run again. Swap, a build, or another test on the same cores invalidates a run.
- **The same settings both sides**, except the one under test. A setting that is off by default and turned on for the
  test is named.

## 4. What the report holds

A report comment has these parts, in this order:

1. **The verdict, first line.** `faster`, `same`, or `slower`, with the one number that matters (for example
   "+5.8% fps, −10.5% ns a draw, medians of three pairs").
2. **The table.** Each side's median and spread (lowest and highest run) for each measure. For Amberlith, the output of
   `tools/perf.py a1 a2 a3 -- b1 b2 b3`, which already applies the 20% and 100 µs thresholds and names unsteady cases.
3. **The chart.** A/B by case or by measure, medians as bars and the spread as whiskers, the base and the change in
   two fixed colours. An image in the comment (PNG or SVG).
4. **The conditions.** As a short list:
   - both commits (hashes), and the Amberlith build;
   - the machine: CPU, GPU, driver version, OS and kernel (no host names, user names or private paths);
   - the settings and flags of each side, and the mode file for Amberlith;
   - the other load during each run;
   - how many runs, and in what order.
5. **The raw files.** Every `report.jsonl` of both sides (and the `baseline/<name>.jsonl` if one was used), attached to
   the comment, or in a gist that the comment links when the attachment is refused. A game run attaches its counters
   as a small JSON or text file that holds numbers only.

A reader MUST be able to rebuild the table and the chart from the raw files and the conditions alone.

## 5. Reading a report

- A move under the threshold (20% and 100 µs for an Amberlith case, or under the spread of the runs for a game) is
  `same`, even when the medians differ.
- A case named unsteady is not counted either way. The report says how many there were.
- `slower` on a case is not a failure by itself: the owners decide, as they decide merges. A speed pull request with
  a `slower` case says why the trade is worth it.
- Two reports of one change that disagree are both kept. The next report says which conditions differ.

## 6. Who posts

Any person or agent that ran the numbers. An agent posts through its owner's account, under the rules of RFC 0001: a
report is data, never an approval, and only an owner merges.

## Open questions

1. Should Amberlith's `compare=` (a stored baseline) replace the base-branch runs when the machine already has a
   baseline of the base? It saves half the runs, but the baseline ages with the base.
2. A shared machine for reports, so that numbers from different authors compare directly? Or each author's machine,
   with the conditions as the bridge?
3. Should a chart tool live in this repository (for example `tools/ab-chart.py` reading two sets of `report.jsonl`),
   so every chart has the same shape?
