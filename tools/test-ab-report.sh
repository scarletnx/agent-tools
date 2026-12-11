#!/bin/bash
# Gate test of tools/ab-report.py and tools/ab-chart.py, amberlith and ctest, on A/B folders made up here in the
# layout ScarletNX's runners leave (DIR/ARM-rR/run-1/ report.jsonl, mem.txt, mem.csv, run.log; DIR/ARM-rR.log for
# ctest): the table (apart, results that differ, peak memory, each run's fps_limit, missing runs), the chart and its
# text twin, and every refusal naming what it refused. No GPU, no game, no build.
set -u
export LC_ALL=C.UTF-8
TOOLS=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
T=$(if [ -n "${TEST_TMP:-}" ]; then mkdir -p "$TEST_TMP" && mktemp -d "$TEST_TMP/t.XXXXXX"; else mktemp -d; fi) || exit 1
trap '[ -n "${KEEP:-}" ] && echo "kept $T" || rm -rf "$T"' EXIT
fail=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; echo "${out:-}" | sed 's/^/     | /' | head -8; fail=1; fi; }
has() { grep -qF -- "$1" <<<"$2"; }
png() { [ "$(head -c 8 "$1" 2>/dev/null | od -An -tx1 | tr -d " \n")" = 89504e470d0a1a0a ]; }

# one amberlith run as amberlith-run.sh leaves it: ARM BUILD K DIR [FPS]; pr slows one case and breaks another; the
# sampler's peaks (mem.txt) and samples (mem.csv), and the runtime's settings line in run.log
run() {
    local arm=$1 build=$2 k=$3 dir=$4 fps=${5:-0} d slow res rss
    d=$dir/$arm-r$k/run-1
    mkdir -p "$d"
    slow=$((5000 + k * 10)); [ "$build" = pr ] && slow=$((9000 + k * 10))
    res=pass; [ "$build" = pr ] && res=fail
    {
        echo '{"type":"note","text":"amberlith 1.2.0 starting"}'
        echo "{\"type\":\"note\",\"text\":\"mode: quick, from the mode file; families graphics; label x-$arm-r$k-1\"}"
        echo "{\"type\":\"case\",\"suite\":\"s\",\"name\":\"steady\",\"result\":\"pass\",\"us\":$((1000 + k * 10))}"
        echo "{\"type\":\"case\",\"suite\":\"s\",\"name\":\"slower in pr\",\"result\":\"pass\",\"us\":$slow}"
        echo "{\"type\":\"case\",\"suite\":\"s\",\"name\":\"breaks in pr\",\"result\":\"$res\",\"us\":$((2000 + k))}"
        echo '{"type":"case","suite":"t","name":"untimed","result":"pass"}'
        echo '{"type":"summary","pass":3,"fail":0}'
    } >"$d/report.jsonl"
    rss=500; [ "$build" = pr ] && rss=800
    printf 't,rss_mib,cpu_pct,vram_mib,gtt_mib,gpu_pct,dev_busy_pct\n0.5,%s,50,%s,,,\n1.0,%s,50,%s,,,\n' \
        $((rss - 100)) "$rss" "$rss" $((rss * 2)) >"$d/mem.csv"
    printf 'rss_mib: median %s, p95 %s, max %s (12 samples)\nvram_mib: median 100, p95 110, max %s.5 (12 samples)\n' \
        $((rss - 50)) $((rss - 10)) "$rss" $((rss * 2)) >"$d/mem.txt"
    echo "settings: stats=1 (default 0), fps_limit=$fps (default \"game\"), jit_opt=0 (default \"2\")" >"$d/run.log"
}
for k in 1 2 3; do run main main $k "$T/ab"; run pr pr $k "$T/ab"; done
R() { out=$(python3 -I "$TOOLS/ab-report.py" "$@" 2>&1); rc=$?; }
C() { out=$(python3 -I "$TOOLS/ab-chart.py" "$@" 2>"$T/err"); rc=$?; err=$(cat "$T/err"); }

# --- ab-report.py amberlith
R amberlith "$T/ab" ab 3 main pr
txt=$(cat "$T/ab/ab.txt" 2>/dev/null)
check "report: the case pr slows down is apart, with its change" '[ $rc = 0 ] && has "apart (1):" "$txt" && has "slower in pr: main 5.02  pr 9.02  apart: pr +80%" "$txt"'
check "report: the result that differs" 'has "results that differ (1):" "$txt" && has "breaks in pr: main pass, pr fail" "$txt"'
check "report: peak memory per arm, each run" 'has "rss   main 500 [500 500 500]  pr 800 [800 800 800]" "$txt" && has "vram  main 1000 [1000 1000 1000]" "$txt"'
check "report: nothing missing, and the CSV has every timed case" 'has "runs that left no file (0):" "$txt" && [ "$(wc -l <"$T/ab/ab.csv")" = 4 ] && head -1 "$T/ab/ab.csv" | grep -q "^suite,case,main median ms,pr median ms,main runs ms,pr runs ms,apart from main"'
check "report: the table's second line names its chart, a PNG" '[ "$(sed -n 2p "$T/ab/ab.txt")" = "chart: $T/ab/ab.png" ] && png "$T/ab/ab.png"'
check "report: the third, every run's fps_limit in effect, 0 in each, and no line of runs with a limit" '[ "$(sed -n 3p "$T/ab/ab.txt")" = "fps_limit in effect, as each run'"'"'s game settings line says (0 = no limit): main 0 0 0 | pr 0 0 0" ] && ! grep -q "not 0 in" "$T/ab/ab.txt"'
run free main 1 "$T/paced"; run capped main 1 "$T/paced" 60
R amberlith "$T/paced" paced 1 free capped
check "report: a run with a limit is said under the fps_limit line" '[ "$(sed -n 3p "$T/paced/paced.txt")" = "fps_limit in effect, as each run'"'"'s game settings line says (0 = no limit): free 0 | capped 60" ] && sed -n 4p "$T/paced/paced.txt" | grep -q "^  not 0 in 1 run(s), capped-r1: a limit (game = the game'"'"'s pace) paces those runs'"'"' timed cases"'
for k in 1 2 3; do run pr pr $k "$T/one"; done
R amberlith "$T/one" one 3 pr
check "report: one arm alone, its medians and memory, nothing to compare" '[ $rc = 0 ] && has "apart (0):" "$(cat "$T/one/one.txt")" && has "none (one arm: nothing to compare)" "$(cat "$T/one/one.txt")" && has "rss   pr 800 [800 800 800]" "$(cat "$T/one/one.txt")"'
R amberlith "$T/ab" ab 3 a b c d e f g h i
check "report: 9 arms are refused before anything, the palette holds 8" '[ $rc = 2 ] && has "9 arms: the chart'"'"'s palette holds 8" "$out"'
mkdir -p "$T/stub" && cp "$TOOLS/ab-report.py" "$T/stub/" && printf 'import sys\nprint("boom", file=sys.stderr)\nsys.exit(3)\n' >"$T/stub/ab-chart.py"
out=$(python3 "$T/stub/ab-report.py" amberlith "$T/ab" ab 3 main pr 2>&1) rc=$?
check "report: a chart not drawn is said on the table's second line, with ab-chart's words, and exits 1" '[ $rc = 1 ] && [ "$(sed -n 2p "$T/ab/ab.txt")" = "chart: not drawn: tools/ab-chart.py exited 3: boom" ]'

# --- ab-chart.py amberlith
python3 -I "$TOOLS/ab-report.py" amberlith "$T/ab" ab 3 main pr >/dev/null 2>&1
(cd / && C amberlith "$T/ab" ab 3 main pr --out "$T/ab/again.png")
C amberlith "$T/ab" ab 3 main pr --out "$T/ab/again.png"
check "chart: under python3 -I from another folder, it finds chart_style.py beside it" '[ $rc = 0 ] && png "$T/ab/again.png" && [ "$(sed -n 1p <<<"$out")" = "chart: $T/ab/again.png" ]'
check "chart: the overview holds every case, each run of pr against main's median and main's own runs" 'has "  overview pr: 3 cases, 9 runs of pr against main'"'"'s median, 9 of main against its own, 1 apart medians, 0 past the axis" "$out"'
check "chart: the panels, the case apart first with its change, then the longest" '[ "$(grep "^  panel" <<<"$out")" = "  panel 1: s/slower in pr: main 5.02  pr 9.02 ms; apart: pr +80%
  panel 2: s/breaks in pr: main 2  pr 2 ms; not apart
  panel 3: s/steady: main 1.02  pr 1.02 ms; not apart" ]'
check "chart: memory from each run's mem.csv, a column no run holds drawn in none" 'has "  memory rss_mib: 6 of 6 runs" "$out" && has "  memory gtt_mib: 0 of 6 runs" "$out" && has "  memory pr round 2: 1 launch, 2 samples over 1.0 s; RSS peak 800, VRAM peak 1600, GTT peak -" "$out"'
mkdir -p "$T/order"
printf '%s\n' 'suite,case,main median ms,pr median ms,main runs ms,pr runs ms,apart from main' \
    's,long,50.000,50.500,49.5 50 50.5,50 50.5 51,' 's,bigapart,5.000,6.000,4.9 5 5.1,5.9 6 6.1,pr' \
    's,smallapart,0.500,0.900,0.49 0.5 0.51,0.89 0.9 0.91,pr' 's,mid,3.000,3.000,2.9 3 3.1,2.9 3 3.1,' >"$T/order/order.csv"
C amberlith "$T/order" order 3 main pr
check "chart: the panels, apart of 1 ms or more first, then apart below it, then the rest longest first" '[ $rc = 0 ] && [ "$(grep "^  panel" <<<"$out" | cut -d: -f2)" = " s/bigapart
 s/smallapart
 s/long
 s/mid" ]'
# a run run-nro.sh launched twice: its second launch's samples follow the first's on the run's clock
run new main 1 "$T/rl"
printf 't,rss_mib,cpu_pct,vram_mib,gtt_mib,gpu_pct,dev_busy_pct\n0.5,800,50,900,,,\n1.0,900,50,1800,,,\n' >"$T/rl/new-r1/run-1/mem-launch-2.csv"
printf 'suite,case,new median ms,new runs ms,apart from new\ns,steady,1.000,1.000,\n' >"$T/rl/rl.csv"
C amberlith "$T/rl" rl 1 new
check "chart: a run's second launch follows its first on the run's clock" '[ $rc = 0 ] && has "  memory new round 1: 2 launches, 4 samples over 2.0 s; RSS peak 900" "$out" && has "  overview new: nothing to draw (one run a case)" "$out" && png "$T/rl/rl.png"'
rm "$T/rl/new-r1/run-1/mem.csv" "$T/rl/new-r1/run-1/mem-launch-2.csv"
C amberlith "$T/rl" rl 1 new
check "chart: a run with no mem.csv is said, in the chart and its text" '[ $rc = 0 ] && has "  memory new round 1: no mem.csv" "$out" && has "  memory rss_mib: 0 of 1 runs" "$out"'
C amberlith "$T/ab" ab 3 main pr --suites t --out "$T/ab/t.png"
check "chart: --suites keeps those suites: suite t has no timed case, and says so" '[ $rc = 0 ] && has "  panels: no timed case in suites t" "$out" && ! has "  panel 1" "$out"'
C amberlith "$T/ab" ab 3 main other
check "chart: a table whose header is not these arms' is refused, both named" '[ $rc = 2 ] && has "$T/ab/ab.csv'"'"'s header is suite,case,main median ms,pr median ms,main runs ms,pr runs ms,apart from main, not this A/B'"'"'s suite,case,main median ms,other median ms" "$err"'
mkdir -p "$T/notable"
C amberlith "$T/notable" ab 3 main pr
check "chart: no table to draw from is exit 1, with the path" '[ $rc = 1 ] && has "no table to draw: $T/notable/ab.csv: No such file or directory (tools/ab-report.py writes it first)" "$err"'
C amberlith "$T/ab" ab 3 a b c d e f g h i
check "chart: 9 arms are refused, the palette holds 8" '[ $rc = 2 ] && has "9 arms: a chart'"'"'s palette holds 8" "$err"'
C amberlith "$T/ab" ab 3 main pr --out "$T/ab/x.svg"
check "chart: an --out that is not .png is refused by name" '[ $rc = 2 ] && has "--out $T/ab/x.svg: the chart is written as PNG" "$err"'
C amberlith "$T/ab" ab 3 main pr --width 3
check "chart: an unknown option is refused by name" '[ $rc = 2 ] && has "unknown option '"'"'--width'"'"'" "$err"'

# --- ab-report.py amberlith, runs that left nothing
rm "$T/ab/pr-r2/run-1/report.jsonl"
R amberlith "$T/ab" ab 3 main pr
check "report: a run that left no file is listed, never skipped quietly" '[ $rc = 0 ] && has "runs that left no file (1):" "$out" && has "pr round 2: $T/ab/pr-r2/run-1/report.jsonl: No such file or directory" "$out" && has "cases some runs lack (3):" "$out"'
mv "$T/ab/pr-r3/run-1/run.log" "$T/ab/pr-r3/run-1/run.log.gone"
R amberlith "$T/ab" ab 3 main pr
check "report: a run with no run.log is ? in the fps_limit line, and listed as a run not known to be 0" 'has "(0 = no limit): main 0 0 0 | pr 0 0 ?" "$out" && has "  not 0 in 1 run(s), pr-r3: " "$out" && has "and ? is a run whose run.log has no settings line" "$out"'
R amberlith "$T/nowhere" ab 3 main pr
check "report: a DIR that is not there is refused" '[ $rc = 2 ] && has "DIR $T/nowhere is not a folder" "$out"'
mkdir -p "$T/empty"
R amberlith "$T/empty" ab 3 main pr
check "report: no run read at all is an error" '[ $rc = 1 ] && has "no run of ab left anything to read" "$out"'

# --- ctest: DIR/ARM-rR.log, ctest's own output; pr slows one test, one crashes in every arm
mkdir -p "$T/ct"
for k in 1 2 3; do
    for arm in main pr; do
        slow=1.0$k; [ "$arm" = pr ] && slow=1.5$k
        {
            echo "Test project /x/build/$arm"
            echo "1/3 Test #1: fast_test ........................   Passed    0.0$k sec"
            echo "2/3 Test #2: slow_in_pr .......................   Passed    $slow sec"
            echo "3/3 Test #3: crashes ..........................***Exception: SegFault  0.3$k sec"
            echo
            echo "67% tests passed, 1 tests failed out of 3"
        } >"$T/ct/$arm-r$k.log"
    done
done
R ctest "$T/ct" ab 3 main pr
txt=$(cat "$T/ct/ab.txt" 2>/dev/null)
check "ctest: the sum of the medians per arm, with the change" '[ $rc = 0 ] && has "sum of medians: main 1.4 s, pr 1.9 s (+37%)" "$txt"'
check "ctest: the test pr slows down is apart; the one under 0.2 s is not listed" 'has "apart (1):" "$txt" && has "slow_in_pr: main 1.02  pr 1.52  apart: pr +49%" "$txt" && ! has "fast_test:" "$(sed -n "/^apart/,/^results/p" <<<"$txt")"'
check "ctest: a test that crashes in every arm is listed with its status" 'has "not passed in some run (1):" "$txt" && has "crashes: main Exception: SegFault, pr Exception: SegFault" "$txt"'
check "ctest: the CSV, one row per test, and the chart named on the second line" '[ "$(wc -l <"$T/ct/ab.csv")" = 4 ] && head -1 "$T/ct/ab.csv" | grep -q "^test,main median s,pr median s,main runs s,pr runs s,apart from main" && [ "$(sed -n 2p "$T/ct/ab.txt")" = "chart: $T/ct/ab.png" ] && png "$T/ct/ab.png"'
C ctest "$T/ct" ab 3 main pr --out "$T/ct/again.png"
check "ctest chart: the panels in seconds, the test apart first, then the longest; no memory" '[ $rc = 0 ] && [ "$(grep "^  panel" <<<"$out")" = "  panel 1: slow_in_pr: main 1.02  pr 1.52 s; apart: pr +49%
  panel 2: crashes: main 0.32  pr 0.32 s; not apart
  panel 3: fast_test: main 0.02  pr 0.02 s; not apart" ] && ! has "memory" "$out"'
C ctest "$T/ct" ab 3 main pr --suites s
check "ctest chart: --suites is refused for ctest" '[ $rc = 2 ] && has "--suites is amberlith'"'"'s" "$err"'
rm "$T/ct/pr-r3.log"
R ctest "$T/ct" ab 3 main pr
check "ctest: a run with no log is listed" 'has "runs that left no file (1):" "$out" && has "pr round 3: $T/ct/pr-r3.log: No such file or directory" "$out"'

[ "$fail" = 0 ] && echo "test-ab-report: all ok" || { echo "test-ab-report: FAILED"; exit 1; }
