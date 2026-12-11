#!/bin/bash
# Gate test of tools/ctest-ab.sh, tools/ab-report.py ctest and tools/ab-chart.py ctest: a fake ctest on PATH (its times
# from the tree and the round, one test that crashes in every tree), a fake lock.sh, trees of its own. Offline, no
# build, no GPU. Its scratch goes to TEST_TMP (~/Arquivo/aogo-scarlet/tarefas/test-ctest-ab), never /tmp.
set -u
export LC_ALL=C.UTF-8
TOOLS=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
T=$(mkdir -p "${TEST_TMP:=$HOME/Arquivo/aogo-scarlet/tarefas/test-ctest-ab}" && mktemp -d "$TEST_TMP/t.XXXXXX") || exit 1
trap 'rm -rf "$T"' EXIT
fail=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; printf '%s\n' "rc=$rc" "$out" "$err" | sed 's/^/     | /'; fail=1; fi; }
has() { grep -qF -- "$1" <<<"$2"; }

export SNX_AREA=$T/area AB_LOCK=$T/lock.sh AB_PROGRESS=$T/progress.log FAKE=$T/fake PATH=$T/bin:$PATH
mkdir -p "$SNX_AREA/build/main" "$SNX_AREA/build/pr" "$SNX_AREA/build/half" "$SNX_AREA/build/main-O0" "$T/bin" "$FAKE"
for t in main pr main-O0; do : >"$SNX_AREA/build/$t/CTestTestfile.cmake"; done
cat >"$T/bin/ctest" <<'EOF'
#!/bin/bash
# Fake ctest: --test-dir TREE -R RX -j1; prints what ctest prints, its times from the tree and a count per tree.
dir= rx= j=
while [ $# -gt 0 ]; do case $1 in --test-dir) dir=$2; shift 2 ;; -R) rx=$2; shift 2 ;; -j1) j=1; shift ;; *) shift ;; esac; done
tree=$(basename "$dir")
k=$(($(cat "$FAKE/count-$tree" 2>/dev/null || echo 0) + 1)); echo $k >"$FAKE/count-$tree"
echo "tree=$tree rx=$rx j=$j nice=$(nice) display=${DISPLAY-unset} wayland=${WAYLAND_DISPLAY-unset}" >>"$FAKE/runs.log"
slow=1.0$k; [ "$tree" = pr ] && slow=1.5$k
echo "Test project $dir"
echo "1/3 Test #1: fast_test ........................   Passed    0.0$k sec"
echo "2/3 Test #2: slow_in_pr .......................   Passed    $slow sec"
echo "3/3 Test #3: crashes ..........................***Exception: SegFault  0.3$k sec"
echo
echo "67% tests passed, 1 tests failed out of 3"
exit 8
EOF
cat >"$AB_LOCK" <<'EOF'
#!/bin/bash
echo "$LOCK_LABEL|$1" >>"$FAKE/lock.log"
shift
exec "$@"
EOF
chmod +x "$T/bin/ctest" "$AB_LOCK"

C() { out=$(bash "$TOOLS/ctest-ab.sh" "$@" 2>"$T/err"); rc=$?; err=$(cat "$T/err"); }
C ab 2 vulkan main:main pr:pr
check "ROUNDS 2 is refused" '[ $rc = 2 ] && has "ROUNDS=2: '"'"'apart'"'"'" "$err"'
C ab 3 "" main:main pr:pr
check "an empty REGEX is refused" '[ $rc = 2 ] && has "REGEX is empty" "$err"'
C ab 3 vulkan main:main pr:half
check "a tree with no CTestTestfile.cmake is refused" '[ $rc = 2 ] && has "arm pr: $SNX_AREA/build/half has no CTestTestfile.cmake" "$err"'
C ab 3 vulkan main:main o0:main-O0
check "an -O0 arm is refused" '[ $rc = 2 ] && has "arm o0: build/main-O0 is an -O0 tree" "$err"'
C ab 3 vulkan main:main main:pr
check "an arm named twice is refused" '[ $rc = 2 ] && has "arm '"'"'main'"'"' is named twice" "$err"'
C ab 3 vulkan main:main pr:pr --bogus
check "an unknown option is refused" '[ $rc = 2 ] && has "unknown option '"'"'--bogus'"'"'" "$err"'
C ab 3 fast a:main b:main c:main d:main e:main f:main g:main h:main i:main
check "9 arms are refused, the chart's palette holds 8" '[ $rc = 2 ] && has "9 arms: the chart'"'"'s palette holds 8" "$err"'
check "nothing ran on a refusal" '[ ! -e "$FAKE/runs.log" ]'

C ab 3 'vulkan|fast' main:main pr:pr --out "$T/ab"
txt=$(cat "$T/ab/ab.txt" 2>/dev/null)
check "3 interleaved rounds, main then pr, one test at a time, the REGEX passed" '[ "$(sed "s/ .*//" "$FAKE/runs.log" | tr "\n" " ")" = "tree=main tree=pr tree=main tree=pr tree=main tree=pr " ] && grep -q "^tree=pr rx=vulkan|fast j=1 nice=19 display=unset wayland=unset$" "$FAKE/runs.log"'
check "each run under gpu-measure, labelled" '[ "$(grep -c "^ctest-ab: ab [a-z]* r[123]|gpu-measure$" "$FAKE/lock.log")" = 6 ]'
check "a failing test makes the exit 1, and says where to look" '[ $rc = 1 ] && grep -q "under '"'"'not passed in some run'"'"' in $T/ab/ab.txt" "$AB_PROGRESS"'
check "progress with the percent and an ETA" '[ "$(grep -c "ab: [1-6]/6 ([0-9]*%), mean [0-9]* s a run, ETA" "$AB_PROGRESS")" = 6 ] && grep -q "6/6 (100%).*67% tests passed" "$AB_PROGRESS"'
check "the sum of the medians per arm, with the change" 'has "sum of medians: main 1.4 s, pr 1.9 s (+37%)" "$txt"'
check "the test pr slows down is apart; the one under 0.2 s is not listed" 'has "apart (1):" "$txt" && has "slow_in_pr: main 1.02  pr 1.52  apart: pr +49%" "$txt" && ! has "fast_test:" "$(sed -n "/^apart/,/^results/p" <<<"$txt")"'
check "a test that crashes in every arm is listed with its status" 'has "not passed in some run (1):" "$txt" && has "crashes: main Exception: SegFault, pr Exception: SegFault" "$txt"'
check "the CSV, one row per test" '[ "$(wc -l <"$T/ab/ab.csv")" = 4 ] && head -1 "$T/ab/ab.csv" | grep -q "^test,main median s,pr median s,main runs s,pr runs s,apart from main"'
check "the table's second line names its chart, a PNG" '[ "$(sed -n 2p "$T/ab/ab.txt")" = "chart: $T/ab/ab.png" ] && [ "$(head -c 8 "$T/ab/ab.png" | od -An -tx1 | tr -d " \n")" = 89504e470d0a1a0a ]'
CH() { out=$(python3 -I "$TOOLS/ab-chart.py" "$@" 2>"$T/err"); rc=$?; err=$(cat "$T/err"); }
CH ctest "$T/ab" ab 3 main pr --out "$T/ab/again.png"
check "chart: every test in the overview, its runs against main's median" '[ $rc = 0 ] && has "  overview pr: 3 cases, 9 runs of pr against main'"'"'s median, 9 of main against its own, 1 apart medians" "$out"'
check "chart: the panels in seconds, the test apart first, then the longest; no memory for ctest" '[ "$(grep "^  panel" <<<"$out")" = "  panel 1: slow_in_pr: main 1.02  pr 1.52 s; apart: pr +49%
  panel 2: crashes: main 0.32  pr 0.32 s; not apart
  panel 3: fast_test: main 0.02  pr 0.02 s; not apart" ] && ! has "memory" "$out"'
CH ctest "$T/ab" ab 3 main pr --suites s
check "chart: --suites is refused for ctest" '[ $rc = 2 ] && has "--suites is edenprobe'"'"'s" "$err"'
rm "$T/ab/pr-r3.log"
out=$(python3 "$TOOLS/ab-report.py" ctest "$T/ab" ab 3 main pr 2>&1) rc=$? err=
check "a run with no log is listed" 'has "runs that left no file (1):" "$out" && has "pr round 3: $T/ab/pr-r3.log: No such file or directory" "$out"'

[ "$fail" = 0 ] && echo "test-ctest-ab: all ok" || { echo "test-ctest-ab: FAILED"; exit 1; }
