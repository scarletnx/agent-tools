#!/bin/bash
# Gate test of tools/taskstat.py: each thread of a live process with its user and system seconds, a thread's name
# with spaces and parentheses read whole, and every refusal naming what it refused.
set -u
export LC_ALL=C.UTF-8
TOOLS=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
fail=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; echo "${out:-}" | sed 's/^/     | /' | head -8; fail=1; fi; }
has() { grep -qF -- "$1" <<<"$2"; }

# a process of two threads, one named with a space and a parenthesis, that burns some CPU first
python3 -I -c '
import ctypes, threading, time
def worker():
    ctypes.CDLL(None).prctl(15, b"a (b) c", 0, 0, 0)  # PR_SET_NAME
    end = time.time() + 0.3
    while time.time() < end:
        pass
    time.sleep(30)
threading.Thread(target=worker, daemon=True).start()
time.sleep(30)' &
P=$!
trap 'kill $P 2>/dev/null' EXIT
sleep 0.6
out=$(python3 -I "$TOOLS/taskstat.py" $P 2>&1) rc=$?
check "a first line with the time, then a line per thread" '[ $rc = 0 ] && grep -qE "^# [0-9]+\.[0-9]{3}$" <<<"$(sed -n 1p <<<"$out")" && [ "$(sed 1d <<<"$out" | wc -l)" = 2 ]'
check "each line: tid, name, user and system seconds, by tabs" '[ -z "$(sed 1d <<<"$out" | grep -vP "^[0-9]+\t[^\t]+\t[0-9]+\.[0-9]{2}\t[0-9]+\.[0-9]{2}$")" ]'
check "a name with a space and parentheses read whole, its CPU counted" 'grep -qP "\ta \(b\) c\t" <<<"$out" && [ "$(grep -P "\ta \(b\) c\t" <<<"$out" | cut -f3)" != 0.00 ]'
check "the threads in tid order, the process first" '[ "$(sed -n 2p <<<"$out" | cut -f1)" = "$P" ]'
out=$(python3 -I "$TOOLS/taskstat.py" x 2>&1) rc=$?
check "a PID that is no number is refused by name" '[ $rc = 2 ] && has "taskstat: PID '"'"'x'"'"' is not a process id" "$out"'
out=$(python3 -I "$TOOLS/taskstat.py" 999999999 2>&1) rc=$?
check "a process that is not there is an error with its path" '[ $rc = 1 ] && has "taskstat: no process 999999999: /proc/999999999/task: No such file or directory" "$out"'
out=$(python3 -I "$TOOLS/taskstat.py" 2>&1) rc=$?
check "no PID: the usage, refused" '[ $rc = 2 ] && has "taskstat.py PID" "$out"'

[ "$fail" = 0 ] && echo "test-taskstat: all ok" || { echo "test-taskstat: FAILED"; exit 1; }
