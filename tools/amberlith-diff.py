#!/usr/bin/env python3
"""Compare an amberlith report from ScarletNX against reference reports (eden, a console).

    tools/amberlith-diff.py OURS.jsonl REF.jsonl [REF.jsonl ...] [--cases]

A case's reference result is the first reference report that has the case. Prints the summary
of each report, then our failures per suite split by the reference's result, then the cases we
fail that no reference passes (the ones where the probe itself may be what is wrong), then the
cases a reference fails and we pass. --cases also lists every one of our failures that a
reference passes. This reads, it does not judge: exit 0 done, 1 a report could not be read, 2 refused (usage).
Amberlith's reports read the same. Gate test tools/test-amberlith-diff.sh.
"""
import collections
import json
import sys


def load(path):
    cases, summary, mode = {}, None, ""
    with open(path, encoding="utf-8", errors="replace") as f:
        for line in f:
            try:
                o = json.loads(line)
            except ValueError:
                continue
            t = o.get("type")
            if t == "case":
                cases[(o["suite"], o["name"])] = o
            elif t == "summary":
                summary = o
            elif t == "note" and o.get("text", "").startswith("mode:"):
                mode = o["text"]
    return cases, summary, mode


def main(argv):
    show_cases = "--cases" in argv
    paths = [a for a in argv if a != "--cases"]
    unknown = [a for a in paths if a.startswith("--")]
    if unknown:
        print(f"amberlith-diff: unknown option {unknown[0]!r} (the one option is --cases)", file=sys.stderr)
        return 2
    if len(paths) < 2:
        print(__doc__.strip(), file=sys.stderr)
        return 2
    try:
        ours, *refs = [load(p) for p in paths]
    except OSError as e:
        print(f"amberlith-diff: cannot read {e.filename}: {e.strerror}", file=sys.stderr)
        return 1
    for p, (_, summary, mode) in zip(paths, [ours, *refs]):
        counts = {k: v for k, v in (summary or {}).items() if k != "type"}
        print(f"{p}\n    {counts or 'no summary (run did not finish)'}\n    {mode}")

    def ref_result(key):
        for cases, _, _ in refs:
            if key in cases:
                return cases[key]["result"]
        return "absent"

    table = collections.Counter()
    ours_only, shared = [], []
    for key, case in ours[0].items():
        if case["result"] != "fail":
            continue
        ref = ref_result(key)
        table[(key[0], ref)] += 1
        (ours_only if ref == "pass" else shared).append((key, ref, case))

    print(f"\nour failures: {len(ours_only) + len(shared)}; a reference passes "
          f"{len(ours_only)}, none passes {len(shared)}")
    print(f"{'suite':12} {'reference':10} count")
    for (suite, ref), n in sorted(table.items(), key=lambda kv: (-kv[1], kv[0])):
        print(f"{suite:12} {ref:10} {n}")

    print("\nfailed here and in no reference (check the probe before the emulator):")
    for (suite, name), ref, _ in sorted(shared):
        print(f"  {ref:7} {suite}: {name}")

    print("\na reference fails, we pass:")
    for key, case in sorted(ours[0].items()):
        if case["result"] == "pass" and ref_result(key) == "fail":
            print(f"  {key[0]}: {key[1]}")

    if show_cases:
        print("\nours only (a reference passes):")
        for (suite, name), _, case in sorted(ours_only):
            print(f"  {suite}: {name}\n      {case.get('detail', '')[:160]}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
