#!/bin/bash
# test-ctest-split.sh - gate test of tools/ctest-split.sh on a throwaway ctest tree: a plain test, two RUN_SERIAL ones
# (side by side), a bench (alone, last), one that fails; the split's counts, the failed test's line, the exit, and a
# list that names no test refused. Seconds, no network.
set -u
here=$(cd "$(dirname "$0")" && pwd)
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
fails=0
check() { if eval "$2"; then echo "ok: $1"; else echo "FAIL: $1"; fails=$((fails + 1)); fi; }
mkdir -p "$t/src"
cat > "$t/src/CMakeLists.txt" <<'C'
cmake_minimum_required(VERSION 3.20)
project(t NONE)
enable_testing()
add_test(NAME plain_ok COMMAND sh -c "exit 0")
add_test(NAME plain_bad COMMAND sh -c "exit 1")
add_test(NAME gpu_a COMMAND sh -c "date +%s%N > a.t; sleep 1; date +%s%N >> a.t")
add_test(NAME gpu_b COMMAND sh -c "date +%s%N > b.t; sleep 1; date +%s%N >> b.t")
add_test(NAME gpu_bench COMMAND sh -c "exit 0")
set_tests_properties(gpu_a gpu_b gpu_bench PROPERTIES RUN_SERIAL TRUE)
C
cmake -S "$t/src" -B "$t/b" > /dev/null 2>&1
printf 'plain_ok\nplain_bad\ngpu_a\ngpu_b\ngpu_bench\n' > "$t/list"
"$here/ctest-split.sh" "$t/b" "$t/list" "$t/out" 4 > "$t/say" 2>&1
rc=$?
check "exit 1 when a test failed" '[ $rc -eq 1 ]'
check "the split said" 'grep -q "2 plain, 2 serial side by side, 1 alone" "$t/say"'
check "the failed test named" 'grep -q "plain_bad" "$t/say" && ! grep -q "plain_ok" "$t/say"'
check "the total said" 'grep -q "5 tests, 1 did not pass" "$t/say"'
check "the serial ones side by side" '[ "$(head -1 "$t/b/b.t")" -lt "$(tail -1 "$t/b/a.t")" ] && [ "$(head -1 "$t/b/a.t")" -lt "$(tail -1 "$t/b/b.t")" ]'
check "the bench alone" 'grep -q gpu_bench "$t/out/alone.txt"'
printf 'no_such_test\n' > "$t/none"
"$here/ctest-split.sh" "$t/b" "$t/none" "$t/out2" 4 > "$t/say2" 2>&1
rc=$?
check "a list that names no test refused (exit 2)" '[ $rc -eq 2 ] && grep -q "none of the list" "$t/say2"'
"$here/ctest-split.sh" "$t/b" 2> "$t/say3" > /dev/null
check "usage refused" '[ $? -eq 2 ] && grep -q usage "$t/say3"'
[ $fails -eq 0 ] && echo "test-ctest-split: PASS" || { echo "test-ctest-split: $fails failed"; exit 1; }
