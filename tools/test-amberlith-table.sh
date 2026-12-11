#!/bin/bash
# Gate test of tools/amberlith-table.py and tools/amberlith-diff.py on made-up reports (Amberlith's and amberlith's
# report.jsonl): cases side by side by their median, the CSV, the reference split of our failures, and every refusal
# naming what it refused.
set -u
export LC_ALL=C.UTF-8
TOOLS=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
T=$(if [ -n "${TEST_TMP:-}" ]; then mkdir -p "$TEST_TMP" && mktemp -d "$TEST_TMP/t.XXXXXX"; else mktemp -d; fi) || exit 1
trap '[ -n "${KEEP:-}" ] && echo "kept $T" || rm -rf "$T"' EXIT
fail=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; echo "${out:-}" | sed 's/^/     | /' | head -8; fail=1; fi; }
has() { grep -qF -- "$1" <<<"$2"; }

rep() { # FILE SLOWER_US BREAKS_RESULT
    {
        echo '{"type":"note","text":"mode: quick, from the mode file"}'
        echo '{"type":"case","suite":"s","name":"steady","result":"pass","us":1000}'
        echo "{\"type\":\"case\",\"suite\":\"s\",\"name\":\"slower in pr\",\"result\":\"pass\",\"us\":$2}"
        echo "{\"type\":\"case\",\"suite\":\"s\",\"name\":\"breaks in pr\",\"result\":\"$3\",\"us\":2000}"
        echo '{"type":"case","suite":"t","name":"untimed","result":"pass"}'
        echo '{"type":"summary","pass":3,"fail":0}'
    } >"$1"
}
m=$T/main.jsonl; rep "$m" 5000 pass
p1=$T/pr-1.jsonl; rep "$p1" 12000 fail # first of pr's reports and far from the others: the median is not its value
p2=$T/pr-2.jsonl; rep "$p2" 9000 fail
p3=$T/pr-3.jsonl; rep "$p3" 9000 fail

# --- amberlith-table.py
out=$(python3 -I "$TOOLS/amberlith-table.py" --suite s main="$m" pr="$p1,$p2,$p3" --csv "$T/t.csv" 2>&1) rc=$?
want="    main main ms      pr   pr ms  case
    pass     1.0    pass     1.0  steady
    pass     5.0    pass     9.0  slower in pr
    pass     2.0    fail     2.0  breaks in pr
main: pass 3
pr: fail 1, pass 2"
check "table: one suite side by side, a NAME's reports by their median, the counts at the end" '[ $rc = 0 ] && [ "$out" = "$want" ]'
check "table: the CSV holds the same rows" '[ "$(cat "$T/t.csv")" = $'"'"'case,main,main ms,pr,pr ms\r\nsteady,pass,1.0,pass,1.0\r\nslower in pr,pass,5.0,pass,9.0\r\nbreaks in pr,pass,2.0,fail,2.0\r'"'"' ]'
out=$(python3 -I "$TOOLS/amberlith-table.py" main="$m" pr="$p2" 2>&1) rc=$?
check "table: without --suite every case, as suite/name" '[ $rc = 0 ] && has "t/untimed" "$out" && has "s/breaks in pr" "$out"'
out=$(python3 -I "$TOOLS/amberlith-table.py" main 2>&1) rc=$?
check "table: an argument that is not NAME=REPORT is refused" '[ $rc = 2 ] && has "'"'"'main'"'"' is not NAME=REPORT" "$out"'
out=$(python3 -I "$TOOLS/amberlith-table.py" main="$T/gone.jsonl" 2>&1) rc=$?
check "table: a report that cannot be read is an error with its path" '[ $rc = 1 ] && has "main: cannot read $T/gone.jsonl: No such file or directory" "$out"'
out=$(python3 -I "$TOOLS/amberlith-table.py" --suite nosuch main="$m" 2>&1) rc=$?
check "table: a suite no report has is an error" '[ $rc = 1 ] && has "no case of suite nosuch" "$out"'

# --- amberlith-diff.py: ours against two references; the first that has a case gives its result
ref1=$T/ref1.jsonl ref2=$T/ref2.jsonl
printf '%s\n' '{"type":"case","suite":"s","name":"breaks in pr","result":"pass","us":1}' '{"type":"summary","pass":1}' >"$ref1"
printf '%s\n' '{"type":"case","suite":"s","name":"breaks in pr","result":"fail","us":1}' \
    '{"type":"case","suite":"s","name":"steady","result":"fail","us":1}' \
    '{"type":"case","suite":"t","name":"lost","result":"fail","us":1}' '{"type":"summary","pass":0,"fail":3}' >"$ref2"
printf '%s\n' '{"type":"case","suite":"t","name":"lost","result":"fail","us":1}' >"$T/ours-lost.jsonl"
cat "$p2" "$T/ours-lost.jsonl" >"$T/ours.jsonl"
out=$(python3 -I "$TOOLS/amberlith-diff.py" "$T/ours.jsonl" "$ref1" "$ref2" --cases 2>&1) rc=$?
check "diff: each report's summary and mode, ours first" '[ $rc = 0 ] && has "$T/ours.jsonl" "$out" && has "mode: quick, from the mode file" "$out"'
check "diff: our failures split by the first reference that has the case" 'has "our failures: 2; a reference passes 1, none passes 1" "$out"'
check "diff: a failure no reference passes is listed to check the probe first" 'has "failed here and in no reference (check the probe before the emulator):" "$out" && has "fail    t: lost" "$out"'
check "diff: a case a reference fails and we pass" 'has "a reference fails, we pass:" "$out" && has "  s: steady" "$out"'
check "diff: --cases lists ours only" 'has "ours only (a reference passes):" "$out" && has "  s: breaks in pr" "$out"'
out=$(python3 -I "$TOOLS/amberlith-diff.py" "$T/ours.jsonl" "$T/gone.jsonl" 2>&1) rc=$?
check "diff: a report that cannot be read is an error with its path" '[ $rc = 1 ] && has "amberlith-diff: cannot read $T/gone.jsonl: No such file or directory" "$out"'
out=$(python3 -I "$TOOLS/amberlith-diff.py" "$T/ours.jsonl" "$ref1" --case 2>&1) rc=$?
check "diff: an option it does not know is refused by name" '[ $rc = 2 ] && has "unknown option '"'"'--case'"'"' (the one option is --cases)" "$out"'
out=$(python3 -I "$TOOLS/amberlith-diff.py" "$T/ours.jsonl" 2>&1) rc=$?
check "diff: one report alone is refused, with the usage" '[ $rc = 2 ] && has "OURS.jsonl REF.jsonl" "$out"'

[ "$fail" = 0 ] && echo "test-amberlith-table: all ok" || { echo "test-amberlith-table: FAILED"; exit 1; }
