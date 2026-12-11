#!/usr/bin/env python3
"""dup-scan.py TREE [--min-share R] [--min-grams N] [--only PATH...]: near-duplicate Lisp across xspe's areas.
Each .lisp under TREE/src (gen/ left out) becomes tokens (comments dropped, strings made one token, a machine or
ISA prefix such as gba- or nds- made M-), then its set of 8-grams; a pair of files in different areas is listed when
it shares at least R of the smaller file's 8-grams (0.25) and at least N of them (150). A lead to read, not a proof.
--only PATH...: list only pairs that involve these files (paths under src/, for a branch's own files).
Exit 0, the pairs on stdout as "share grams a <-> b", best first; 2 on a bad argument, naming it."""
import argparse, itertools, os, re, sys
PREFIX = re.compile(r'^(gba|gb|gbc|nds|ps1|ps2|ps3|ps4|ps5|n64|ctr|vita|orbis|horizon|ounce|nx|a2600|gc|wii|wiiu|psp|'
                    r'gbsm83|sm83|mips|ppc|a32|a64|x86|i386|rv64|sh|m68k|pdp11|vax|alpha|mtl|vk)[-.]')
def grams(path, k=8):
    s = open(path, errors='replace').read()
    s = re.sub(r';[^\n]*', '', s)
    s = re.sub(r'"(?:[^"\\]|\\.)*"', '"S"', s)
    t = [PREFIX.sub('M-', x) for x in re.findall(r'[A-Za-z0-9_*+/<>=!?%-]+|[()]', s.lower())]
    return set(tuple(t[i:i + k]) for i in range(len(t) - k)) if len(t) >= 300 else set()
def area(rel):
    p = rel.split('/')
    return tuple(p[:2]) if len(p) > 2 else tuple(p[:1])
def main():
    ap = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    ap.add_argument('tree'); ap.add_argument('--min-share', type=float, default=0.25)
    ap.add_argument('--min-grams', type=int, default=150); ap.add_argument('--only', nargs='*', default=[])
    a = ap.parse_args()
    src = os.path.join(a.tree, 'src')
    if not os.path.isdir(src):
        print(f"dup-scan: {a.tree} has no src/ folder", file=sys.stderr); return 2
    if not 0 < a.min_share <= 1:
        print(f"dup-scan: --min-share {a.min_share} is not in (0, 1]", file=sys.stderr); return 2
    sets = {}
    for d, _, fs in os.walk(src):
        if '/gen' in d.replace(src, ''): continue
        for f in fs:
            if f.endswith('.lisp'):
                rel = os.path.relpath(os.path.join(d, f), src)
                g = grams(os.path.join(d, f))
                if g: sets[rel] = g
    only = set(a.only)
    out = []
    for x, y in itertools.combinations(sorted(sets), 2):
        if area(x) == area(y) or (only and x not in only and y not in only): continue
        n = len(sets[x] & sets[y])
        if n >= a.min_grams and n / min(len(sets[x]), len(sets[y])) >= a.min_share:
            out.append((n / min(len(sets[x]), len(sets[y])), n, x, y))
    for r, n, x, y in sorted(out, reverse=True):
        print(f"{r:.2f} {n:5d} {x} <-> {y}")
    return 0
if __name__ == '__main__':
    sys.exit(main())
