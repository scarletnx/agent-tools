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
row() { grep -E "^[* ] $1" <<<"$out"; } # the row whose Agent cell starts with $1

run lines
check "three groups, each with its header row, in order" '[ $rc -eq 0 ] && [ "$(grep -c "^  Agent  *What  *Needs  *Since/for  *Touch?$" <<<"$out")" = 3 ] && [ "$(grep -E "^(RUNNING|WAITING TO RUN|RAN)" <<<"$out" | cut -c1-7 | tr "\n" ,)" = "RUNNING,WAITING,RAN (th," ]'
check "running: the GPU's holder first, marked red (*), its needs and since" 'sed -n 3p <<<"$out" | grep -qE "^\* an agent \(no name\) +xspe-flip-mode title b-1 +the measurement CPUs, the GPU alone +16:58 \(2 min\) +no: scripted or timed$"'
check "a job in two lanes is one row; an agent from the start of its label; a timeout said" 'row "Afugo" | grep -qE "^  Afugo +ps2 kit build timeout 600 ninja +the builds. CPUs, a build slot, up to 10 min +16:59 \(1 min\) +-$" && [ "$(row Afugo | wc -l)" = 1 ]'
check "waiting: a named label (Aogo PS1: ...) and the screen it will open on" 'row "Aogo PS1" | grep -qE "^  Aogo PS1 +re1 title on :0 +the GPU shared, the screen :0 +16:59 \(1 min\)"'
check "waiting: a run the person plays needs them, is theirs" 'row "DraVee watches" | grep -qE "the GPU alone, the person to play +waiting +yours to play$"'
check "a row with no name says so" 'grep -qE "^  an agent \(no name\) +xspe-run: bf4 \(ps3\) +the GPU shared" <<<"$out"'
run note queued --id a1 --owner AF52 --what "xspe-run: bf4 (ps3)" --kind hands-off --display :0 --needs "about 2 min" --pid $$
run lines
check "a queued board run joins its lock job by label: one row, its needs, its touch" '[ "$(grep -c "bf4" <<<"$out")" = 1 ] && row AF52 | grep -qE "^  AF52 +xspe-run: bf4 \(ps3\) +the GPU shared, the screen :0, about 2 min +[0-9:]+ \(.*\) +no: script or timer$"'
run run --id a1 --owner AF52 --what "xspe-run: bf4 (ps3)" --kind hands-off --display :0 -- sh -c 'python3 "$0" lines > "$1"; exit 7' "$B" "$tmp/during"
check "run: the command's exit (7) comes back, and the board keeps it" '[ $rc -eq 7 ] && [ "$(jq -r "select(.id == \"a1\" and .event == \"done\") | .rc" "$AGENT_BOARD_FILE")" = 7 ]'
check "while it ran: in the running group, red, first, on :0" 'awk "/^RUNNING/{f=1} /^WAITING/{f=0} f" "$tmp/during" | sed -n 3p | grep -qE "^\* AF52 +xspe-run: bf4 \(ps3\) .* on :0 "'
run lines
check "after: in the ran group, its exit said" 'awk "/^RAN/{f=1} f" <<<"$out" | grep -qE "^  AF52 +xspe-run: bf4 \(ps3\) .* done [0-9:]+, exit 7 "'
python3 "$B" note queued --id a2 --what "xspe-run: re1 (ps1)" --pid 999999999 > /dev/null
BOARD_OWNER="Aogo PS1" BOARD_NEEDS="about 30 s" python3 "$B" note queued --id a4 --what "Aogo PS1: a run of mine" --pid $$ > /dev/null
run lines
check "a runner gone with no done line: ran, said gone" 'awk "/^RAN/{f=1} f" <<<"$out" | grep -qE "^  an agent \(no name\) +xspe-run: re1 \(ps1\) .* gone [0-9:]+, no done line"'
check "BOARD_OWNER and BOARD_NEEDS; a label that opens with its owner does not say it twice" 'row "Aogo PS1 +a run of mine" | grep -q "about 30 s" && ! grep -q "Aogo PS1: a run" <<<"$out"'
( python3 "$B" run --id a3 --what "a long one" -- sleep 30 & echo $! > "$tmp/pid"; wait ) &
for i in $(seq 1 50); do [ -s "$tmp/pid" ] && jq -e 'select(.id == "a3" and .event == "open")' "$AGENT_BOARD_FILE" > /dev/null 2>&1 && break; sleep 0.1; done
kill -TERM "$(cat "$tmp/pid")"; wait
check "TERM goes to the command; the board keeps its exit (143)" '[ "$(jq -r "select(.id == \"a3\" and .event == \"done\") | .rc" "$AGENT_BOARD_FILE")" = 143 ]'
rm "$tmp/lock.sh"; run lines
check "a lock.sh that gives no status: said, the board still shown" '[ $rc -eq 0 ] && grep -q "lock.sh status gave no answer" <<<"$out"'
run note started --id x; check "an event that is not queued, open or done is refused with it" '[ $rc -eq 2 ] && grep -qF "started" <<<"$out"'
run note open --what y; check "no --id is refused" '[ $rc -eq 2 ] && grep -q -- "--id is needed" <<<"$out"'
run note open --id x --kind maybe; check "a kind that is not his, hands-off or check is refused with it" '[ $rc -eq 2 ] && grep -qF "maybe" <<<"$out"'
out=$(env -u DISPLAY python3 "$B" show 2>&1); rc=$?
check "show with no display is refused, no window" '[ $rc -eq 2 ] && grep -q "show needs a display" <<<"$out"'
[ $fails -eq 0 ] && echo "agent-board: passed" || { echo "agent-board: $fails failed"; exit 1; }
