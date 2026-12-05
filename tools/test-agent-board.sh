#!/bin/bash
# Gate test of agent-board.py: the board's lines, its run wrapper, and the window's text (three groups, each a table
# with its header row), from a board file and a lock.sh status of the test's own. No window opens. A second or two.
set -u
HERE=$(cd "$(dirname "$0")" && pwd); B=${AGENT_BOARD_PY:-$HERE/agent-board.py}; fails=0
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; echo "     rc=$rc out: $out"; fails=$((fails + 1)); fi; }
export AGENT_BOARD_FILE=$tmp/board.jsonl AGENT_BOARD_LOCK=$tmp/lock.sh PYTHONDONTWRITEBYTECODE=1
unset BOARD_OWNER LOCK_WHO BOARD_NEEDS AGENT_BOARD_AGENTS
printf 'cat "$(dirname "$0")/status" 2>/dev/null\n' > "$tmp/lock.sh"
# pids no process has (above pid_max), so no real process's environment is read
cat > "$tmp/status" <<'EOF'
17:00:00
CPU:
  HOLDS  exclusive high   pid 9000101  xspe-flip-mode title b-1
         holding since 16:58 (2 min)
GPU:
  HOLDS  exclusive high   pid 9000101  xspe-flip-mode title b-1
         holding since 16:58 (2 min)
  waits  shared    high   pid 9000202  xspe-run: bf4 (ps3)
  waits  shared    medium pid 9000505  Aogo PS1: re1 title on :0
         waits for 'xspe-flip-mode title b-1' (pid 9000101) to end, since 16:59 (1 min)
  waits  exclusive urgent pid 9000606  DraVee watches: xspe dg3 (ps3)
Builds and tests (CPUs 4,5, nice 0):
  HOLDS  shared    medium pid 9000303  Afugo ps2 kit build timeout 600 ninja
         holding since 16:59 (1 min)
Build slots (lock.sh slots 8): 1 held, 7 free, 0 waiting
  HOLDS  slot 1    medium pid 9000304  Afugo ps2 kit build timeout 600 ninja
EOF
run() { out=$(python3 "$B" "$@" 2>&1); rc=$?; }
row() { grep -E "^[* ] .{24}  $1" <<<"$out"; } # the row whose Agent cell (the second column) starts with $1

run lines
check "three groups, each with its header row (Since/for first, What last), in order" '[ $rc -eq 0 ] && [ "$(grep -c "^  Since/for  *Agent  *Needs  *Touch?  *What$" <<<"$out")" = 3 ] && [ "$(grep -E "^(RUNNING|WAITING TO RUN|RAN)" <<<"$out" | cut -c1-7 | tr "\n" ,)" = "RUNNING,WAITING,RAN (th," ]'
check "the time now first, to the second" 'grep -qE "^now [0-9]{2}:[0-9]{2}:[0-9]{2}$" <<<"$(sed -n 1p <<<"$out")"'
check "running: the GPU's holder first, marked red (*), its since, short needs, touch, what" 'sed -n 4p <<<"$out" | grep -qE "^\* 16:58 \(2 min\) +an agent \(no name\) +measure CPUs, GPU alone +no: scripted/timed +xspe-flip-mode title b-1$"'
check "a job in two lanes is one row; an agent from the start of its label; a timeout as <=10 min" 'row "Afugo" | grep -qE "^  16:59 \(1 min\) +Afugo +build CPUs, build slot, <=10 min +- +ps2 kit build timeout 600 ninja$" && [ "$(row Afugo | wc -l)" = 1 ]'
check "waiting: a named label (Aogo PS1: ...) and the screen it will open on" 'row "Aogo PS1" | grep -qE "^  16:59 \(1 min\) +Aogo PS1 +GPU shared, :0 +- +re1 title on :0$"'
check "waiting: a run the person plays: you play, yours to play" 'row "DraVee watches" | grep -qE "GPU alone, you play +yours to play +xspe dg3 \(ps3\)$"'
check "a row with no name says so" 'grep -qE "^  waiting +an agent \(no name\) +GPU shared +- +xspe-run: bf4 \(ps3\)$" <<<"$out"'
run note queued --id a1 --owner AF52 --what "xspe-run: bf4 (ps3)" --kind hands-off --display :0 --needs "~2 min" --pid $$
run lines
check "a queued board run joins its lock job by label: one row, its needs, its touch" '[ "$(grep -c "bf4" <<<"$out")" = 1 ] && row AF52 | grep -qE "^  queued [0-9]{2}:[0-9]{2}:[0-9]{2}, [0-9]+s +AF52 +GPU shared, :0, ~2 min +no: script or timer +xspe-run: bf4 \(ps3\)$"'
run run --id a1 --owner AF52 --what "xspe-run: bf4 (ps3)" --kind hands-off --display :0 -- sh -c 'python3 "$0" lines > "$1"; exit 7' "$B" "$tmp/during"
check "run: the command's exit (7) comes back, and the board keeps it" '[ $rc -eq 7 ] && [ "$(jq -r "select(.id == \"a1\" and .event == \"done\") | .rc" "$AGENT_BOARD_FILE")" = 7 ]'
check "while it ran: in the running group, red, first, on :0" 'awk "/^RUNNING/{f=1} /^WAITING/{f=0} f" "$tmp/during" | sed -n 3p | grep -qE "^\* on :0 [0-9]{2}:[0-9]{2}:[0-9]{2}, [0-9]+s +AF52 "'
run lines
check "after: in the ran group, its exit said" 'awk "/^RAN/{f=1} f" <<<"$out" | grep -qE "^  done [0-9]{2}:[0-9]{2}:[0-9]{2}, exit 7 +AF52 "'
python3 "$B" note queued --id a2 --what "xspe-run: re1 (ps1)" --pid 999999999 > /dev/null
BOARD_OWNER="Aogo PS1" BOARD_NEEDS="~30 s" python3 "$B" note queued --id a4 --what "Aogo PS1: a run of mine" --pid $$ > /dev/null
run lines
check "a runner gone with no done line: ran, said gone" 'awk "/^RAN/{f=1} f" <<<"$out" | grep -qE "^  gone [0-9:]{8} \(no done\) +an agent \(no name\) .* xspe-run: re1 \(ps1\)$"'
check "BOARD_OWNER and BOARD_NEEDS; a label that opens with its owner does not say it twice" 'grep -qE "Aogo PS1 +~30 s .* a run of mine$" <<<"$out" && ! grep -q "Aogo PS1: a run" <<<"$out"'
( python3 "$B" run --id a3 --what "a long one" -- sleep 30 & echo $! > "$tmp/pid"; wait ) &
for i in $(seq 1 50); do [ -s "$tmp/pid" ] && jq -e 'select(.id == "a3" and .event == "open")' "$AGENT_BOARD_FILE" > /dev/null 2>&1 && break; sleep 0.1; done
kill -TERM "$(cat "$tmp/pid")"; wait
check "TERM goes to the command; the board keeps its exit (143)" '[ "$(jq -r "select(.id == \"a3\" and .event == \"done\") | .rc" "$AGENT_BOARD_FILE")" = 143 ]'
# a live cell: the time since its start to the second, worked out when shown (the window does it every second)
out=$(python3 -c "
import importlib.util, sys
s = importlib.util.spec_from_file_location('ab', '$B'); m = importlib.util.module_from_spec(s); s.loader.exec_module(m)
print(m.cell(('live', 'on :0 ', 1000.0), 1092.4)); print(m.span(14), m.span(134), m.span(3725))
" 2>&1); rc=$?
check "a live cell at 92 s past its start: on :0 HH:MM:SS, 1m32s; durations 14s, 2m14s, 1h02m" '[ $rc -eq 0 ] && grep -qE "^on :0 [0-9]{2}:[0-9]{2}:[0-9]{2}, 1m32s$" <<<"$out" && grep -qx "14s 2m14s 1h02m" <<<"$out"'
rm "$tmp/lock.sh"; run lines
check "a lock.sh that gives no status: said, the board still shown" '[ $rc -eq 0 ] && grep -q "status gave no answer" <<<"$out"'
run note started --id x; check "an event that is not queued, open or done is refused with it" '[ $rc -eq 2 ] && grep -qF "started" <<<"$out"'
run note open --what y; check "no --id is refused" '[ $rc -eq 2 ] && grep -q -- "--id is needed" <<<"$out"'
run note open --id x --kind maybe; check "a kind that is not his, hands-off or check is refused with it" '[ $rc -eq 2 ] && grep -qF "maybe" <<<"$out"'
out=$(env -u DISPLAY python3 "$B" show 2>&1); rc=$?
check "show with no display is refused, no window" '[ $rc -eq 2 ] && grep -q "show needs a display" <<<"$out"'
[ $fails -eq 0 ] && echo "agent-board: passed" || { echo "agent-board: $fails failed"; exit 1; }
