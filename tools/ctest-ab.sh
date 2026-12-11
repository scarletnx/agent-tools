#!/bin/bash
# ctest-ab.sh LABEL ROUNDS REGEX ARM:SLUG ARM:SLUG [ARM:SLUG...] [--out DIR]
#
# An A/B of ScarletNX trees by their ctest times: the tests matching REGEX, one at a time (-j1), ROUNDS interleaved
# rounds (each round runs every arm once, in the order given), each under machine-lock's gpu-measure at nice 19 with
# no display (the suite holds GPU tests), then tools/ab-report.py ctest: each test's median and runs per arm, the sum
# of the medians, the tests of 0.2 s or more whose runs do not overlap the first arm's ("apart"), the statuses that
# differ, the runs that left no log; and its chart DIR/LABEL.png (tools/ab-chart.py: every test's runs as dots).
#
#   ARM:SLUG   a name and its tree under build/ (O2 trees: an -O0 one is refused); the first arm is the base
#   ROUNDS     3 or more; --out DIR (~/BuildDir/aogo-scarlet/out/ctest-ab/LABEL): ARM-rR.log, LABEL.txt, LABEL.csv, LABEL.png
#
# Progress (each run, the percent, an ETA) to the terminal and ~/Arquivo/aogo-scarlet/tarefas/ctest-ab/LABEL/progress.log. Gate test
# tools/test-ctest-ab.sh (a fake ctest on PATH; AB_LOCK, AB_PROGRESS and SNX_AREA stand in for lock.sh, the
# progress log and ~/BuildDir/aogo-scarlet).
set -u
TOOLS=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
AREA=${SNX_AREA:-$HOME/BuildDir/aogo-scarlet}
LOCK=${AB_LOCK:-$HOME/.claude/skills/machine-lock/lock.sh}
die() { echo "ctest-ab: $*" >&2; exit 2; }
case ${1:-} in -h|--help) sed -n '2,/^set -u/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;; esac
pos=() out=
while [ $# -gt 0 ]; do
    case $1 in
        --out) [ $# -ge 2 ] || die "--out needs a value"; out=$2; shift 2 ;;
        --*) die "unknown option '$1' (--help)" ;;
        *) pos+=("$1"); shift ;;
    esac
done
[ ${#pos[@]} -ge 5 ] || die "needs LABEL ROUNDS REGEX and two ARM:SLUG or more: got ${#pos[@]} arguments (--help)"
LABEL=${pos[0]} N=${pos[1]} RX=${pos[2]}
ARMS=("${pos[@]:3}")
case $LABEL in ''|*[!A-Za-z0-9_.-]*) die "LABEL '$LABEL' takes letters, digits, '.', '_' and '-' only" ;; esac
case $N in ''|*[!0-9]*) die "ROUNDS=$N is not a whole number" ;; esac
[ "$N" -ge 3 ] || die "ROUNDS=$N: 'apart' (no overlap between two arms' runs) needs 3 runs per arm or more"
[ -n "$RX" ] || die "REGEX is empty: the tests to time (ctest -R)"
[ -f "$LOCK" ] || die "machine-lock's $LOCK is not there"
[ ${#ARMS[@]} -le 8 ] || die "${#ARMS[@]} arms: the chart's palette holds 8 (tools/chart_style.py); split the A/B"
names=()
for a in "${ARMS[@]}"; do
    name=${a%%:*} slug=${a#*:}
    [ "$name" != "$a" ] && [ -n "$name" ] && [ -n "$slug" ] || die "'$a' is not ARM:SLUG (a name, a colon, a tree under build/)"
    case $name in *[!A-Za-z0-9_.-]*) die "arm name '$name' takes letters, digits, '.', '_' and '-' only" ;; esac
    for n in "${names[@]}"; do [ "$n" = "$name" ] && die "arm '$name' is named twice"; done
    names+=("$name")
    [ -f "$AREA/build/$slug/CTestTestfile.cmake" ] || die "arm $name: $AREA/build/$slug has no CTestTestfile.cmake (not a built tree)"
    case $slug in *-O0|*-O0-*) die "arm $name: build/$slug is an -O0 tree: timings come from O2 trees (tools/build-branch.sh --opt O2)" ;; esac
done
out=${out:-$AREA/out/ctest-ab/$LABEL}
P=${AB_PROGRESS:-$HOME/Arquivo/aogo-scarlet/tarefas/ctest-ab/$LABEL/progress.log}
mkdir -p "$out" "$(dirname "$P")" || die "cannot make $out or $(dirname "$P")"
say() { echo "$(date '+%F %T') $LABEL: $*" | tee -a "$P"; }
total=$((N * ${#ARMS[@]})) done=0 start=$(date +%s) fail=0
say "$N rounds of ${names[*]}, ctest -R '$RX' -j1, $total runs; results in $out; follow with: tail -f $P"
for r in $(seq 1 "$N"); do
    for a in "${ARMS[@]}"; do
        name=${a%%:*} slug=${a#*:}
        t0=$(date +%s)
        LOCK_LABEL="ctest-ab: $LABEL $name r$r" bash "$LOCK" gpu-measure env -u DISPLAY -u WAYLAND_DISPLAY nice -n 19 \
            ctest --test-dir "$AREA/build/$slug" -R "$RX" -j1 >"$out/$name-r$r.log" 2>&1
        rc=$?
        [ $rc = 0 ] || fail=1
        done=$((done + 1))
        el=$(($(date +%s) - start))
        mean=$((el / done))
        say "$done/$total ($((done * 100 / total))%), mean ${mean} s a run, ETA $(date -d "@$((start + mean * total))" '+%H:%M'): $name round $r rc=$rc after $(($(date +%s) - t0)) s, $(grep -m1 'tests passed' "$out/$name-r$r.log" || echo 'no ctest summary')"
    done
done
python3 "$TOOLS/ab-report.py" ctest "$out" "$LABEL" "$N" "${names[@]}" || fail=1
[ $fail = 0 ] || say "some runs failed: their tests are under 'not passed in some run' in $out/$LABEL.txt"
exit $fail
