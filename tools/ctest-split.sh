#!/bin/bash
# ctest-split.sh - a list of ctest tests on every CPU: ctest runs a RUN_SERIAL test alone, with every other CPU idle
# (2026-12-09: 15 GPU tests took ctest's queue one by one, DraVee: "Outro build que nao ta usando toda a CPU").
# Here the plain tests run at -jN; each RUN_SERIAL test runs in its own ctest, side by side (they share the GPU:
# correctness tests that time nothing); the ones whose name has bench or measure run alone at the end.
#
#   ctest-split.sh TREE LIST OUT [N]   TREE a configured and built tree, LIST a file of test names (one a line),
#                                      OUT the folder for the logs, N the jobs (default: every CPU)
# Run it inside the lock: lock.sh gpu-shared for the GPU's, with LOCK_CPUS=N. Prints one line a test that did not
# pass, then a total; exit 1 when one failed.
set -u
[ $# -ge 3 ] || { echo "usage: ctest-split.sh TREE LIST OUT [N]" >&2; exit 2; }
tree=$1 list=$2 out=$3 n=${4:-$(nproc)}
[ -f "$tree/CTestTestfile.cmake" ] || { echo "ctest-split.sh: $tree is no ctest tree" >&2; exit 2; }
[ -s "$list" ] || { echo "ctest-split.sh: $list is empty or missing" >&2; exit 2; }
mkdir -p "$out"
re=$(sed 's/[][\.*^$+?(){}|]/\\&/g; s/.*/^&$/' "$list" | paste -sd'|')
env -u DISPLAY -u WAYLAND_DISPLAY ctest --test-dir "$tree" -R "$re" --show-only=json-v1 > "$out/props.json" 2>/dev/null
python3 - "$out/props.json" "$out" "$list" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); out = sys.argv[2]
plain, serial, alone = [], [], []
for t in d["tests"]:
    p = {x["name"]: x["value"] for x in t.get("properties", [])}
    n = t["name"]
    if p.get("RUN_SERIAL") and ("bench" in n or "measure" in n): alone.append(n)
    elif p.get("RUN_SERIAL"): serial.append(n)
    else: plain.append(n)
for name, l in (("plain", plain), ("serial", serial), ("alone", alone)):
    open(f"{out}/{name}.txt", "w").write("".join(x + "\n" for x in l))
print(f"ctest-split.sh: {len(plain)} plain, {len(serial)} serial side by side, {len(alone)} alone", file=sys.stderr)
want = len([l for l in open(sys.argv[3]) if l.strip()])
if not d["tests"]:
    print(f"ctest-split.sh: none of the list's {want} names is a test of the tree (a name a line, no header)", file=sys.stderr)
    sys.exit(2)
if len(d["tests"]) != want:
    print(f"ctest-split.sh: the list's {want} names are {len(d['tests'])} tests of the tree", file=sys.stderr)
PY
[ $? -eq 0 ] || exit 2
rx() { sed 's/[][\.*^$+?(){}|]/\\&/g; s/.*/^&$/' "$1" | paste -sd'|'; }
one() { env -u DISPLAY -u WAYLAND_DISPLAY timeout 3700 ctest --test-dir "$tree" -R "^$1\$" --timeout 2400 --output-on-failure > "$out/one-$1.log" 2>&1; }
export -f one; export tree out
[ -s "$out/plain.txt" ] && env -u DISPLAY -u WAYLAND_DISPLAY ctest --test-dir "$tree" -R "$(rx "$out/plain.txt")" -j"$n" --timeout 2400 > "$out/plain.log" 2>&1
[ -s "$out/serial.txt" ] && xargs -P "$n" -I{} bash -c 'one {}' < "$out/serial.txt"
[ -s "$out/alone.txt" ] && while read -r t; do one "$t"; done < "$out/alone.txt"
fails=$( { grep -h -E 'Test +#[0-9]+: ' "$out"/plain.log "$out"/one-*.log 2>/dev/null; } | grep -v -E 'Passed|Skipped|Not Run.*Disabled' )
total=$( { grep -h -E 'Test +#[0-9]+: ' "$out"/plain.log "$out"/one-*.log 2>/dev/null; } | wc -l)
[ -n "$fails" ] && echo "$fails" | sed -E 's/^ *[0-9]+\/[0-9]+ //'
echo "ctest-split.sh: $total tests, $(printf '%s' "$fails" | grep -c . ) did not pass; logs in $out"
[ -z "$fails" ]
