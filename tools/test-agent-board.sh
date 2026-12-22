#!/bin/bash
# Gate test of agent-board (C + X11): the board's lines, its run wrapper, and the window's text (three groups, each
# a table with its header row), from a board file, a lock.sh status and an ssh of the test's own. No window opens.
set -u
# a caller's own variables go, out of this process too: the board reads a holder's from /proc, and one holder is $$
[ -z "${BOARD_OWNER+x}${BOARD_NEEDS+x}${LOCK_WHO+x}${AGENT_ID+x}${AGENT_BOARD_AGENTS+x}${AGENT_BOARD_REPOS+x}" ] ||
    exec env -u BOARD_OWNER -u BOARD_NEEDS -u LOCK_WHO -u AGENT_ID -u AGENT_BOARD_AGENTS -u AGENT_BOARD_REPOS bash "$0" "$@"
HERE=$(cd "$(dirname "$0")" && pwd)
B=${AGENT_BOARD_BIN:-$HERE/agent-board}
if [ ! -x "$B" ] && [ -f "$HERE/Makefile" ]; then
    make -C "$HERE" agent-board >/dev/null || exit 1
fi
fails=0
tmp=$(mktemp -d); bg=()
trap 'kill "${bg[@]}" 2>/dev/null; rm -rf "$tmp"' EXIT
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; echo "     rc=$rc out: $out"; fails=$((fails + 1)); fi; }

# JSONL query helper (uses jq when installed, else python3)
jsonl_field() {
    local file=$1 id=$2 event=$3 field=$4
    if command -v jq >/dev/null 2>&1; then
        jq -r "select(.id == \"$id\" and .event == \"$event\" and .$field != null) | .$field" "$file" | tail -n1
    else
        python3 -c '
import json, sys
f, i, ev, fld = sys.argv[1:5]
val = ""
for l in open(f):
    try: o = json.loads(l)
    except ValueError: continue
    if o.get("id") == i and o.get("event") == ev and fld in o:
        val = str(o[fld])
print(val)
' "$file" "$id" "$event" "$field"
    fi
}

jsonl_events() {
    local file=$1 id=$2
    if command -v jq >/dev/null 2>&1; then
        jq -r "select(.id == \"$id\") | .event" "$file" | tr "\n" ,
    else
        python3 -c '
import json, sys
f, i = sys.argv[1:3]
evs = []
for l in open(f):
    try: o = json.loads(l)
    except ValueError: continue
    if o.get("id") == i and "event" in o:
        evs.append(str(o["event"]))
print(",".join(evs) + ("," if evs else ""), end="")
' "$file" "$id"
    fi
}

export AGENT_BOARD_FILE=$tmp/board.jsonl AGENT_BOARD_LOCK=$tmp/lock.sh AGENT_BOARD_HOSTS=
printf 'cat "$(dirname "$0")/status" 2>/dev/null\n' > "$tmp/lock.sh"
touch -d '-1 hour' "$tmp/lock.sh" # older than every process here: a holder's lock.sh says when its command runs
# two processes that look like a lock.sh with lock.sh's own label (its command's words, cut at 100), and the command
# one of them runs
long="make -j8 $(printf 'target%02d ' $(seq 1 20))END"
python3 -c 'import time; time.sleep(60)' /x/lock.sh build $long & bg+=($!); p1=$!
python3 -c 'import time; time.sleep(60)' /x/lock.sh gpu runme ARG & bg+=($!); p2=$!
python3 -c 'import time; time.sleep(60)' runme ARG FULL-CMD-MARK & bg+=($!); c2=$!
for i in $(seq 1 50); do grep -q FULL-CMD-MARK "/proc/$c2/cmdline" 2>/dev/null && break; sleep 0.05; done
h1=$(date -d '-130 sec' +%T)
# pids 9000xxx: above pid_max, so no real process's environment is read; $$ is this shell, a holder that has not
# started its command
cat > "$tmp/status" <<EOS
17:00:00
CPU:
  HOLDS  exclusive high   pid 9000101  xspe-flip-mode title b-1 timeout 300
         its command runs since $h1 (2 min), pid 9000111
  HOLDS  exclusive high   pid $$  a248 title, timed
GPU:
  HOLDS  exclusive high   pid 9000101  xspe-flip-mode title b-1 timeout 300
         its command runs since $h1 (2 min), pid 9000111
  HOLDS  shared    medium pid $p2  runme ARG
         its command runs since $h1 (2 min), pid $c2
  waits  shared    high   pid 9000202  xspe-run: bf4 (ps3)
  waits  shared    medium pid 9000505  Aogo PS1: re1 title on :0
         waits for 'xspe-flip-mode title b-1' (pid 9000101) to end, since 16:59:00 (1 min)
  waits  exclusive urgent pid 9000606  DraVee watches: xspe dg3 (ps3)
Builds and tests (CPUs 4,5, nice 0):
  HOLDS  shared    medium pid 9000303  Afugo ps2 kit build timeout 600 ninja
         its command runs since $h1 (2 min), pid 9000313
  waits  shared    low    pid $p1  ${long:0:100}
Build slots (lock.sh slots 8): 1 held, 7 free, 0 waiting
  HOLDS  slot 1    medium pid 9000304  Afugo ps2 kit build timeout 600 ninja
         holding since 16:59:00 (1 min)
EOS
run() { out=$("$B" "$@" 2>&1); rc=$?; }
row() { grep -E "^[* ] .{59}  $1" <<<"$out"; } # the row whose Agent cell (the seventh column) starts with $1
T='[0-9]{2}:[0-9]{2}:[0-9]{2}'

run lines
check "three groups, each with its header row (Since, For, Left, Priority, PID, Host first, What last), in order" '[ $rc -eq 0 ] && [ "$(grep -c "^  Since  *For  *Left  *Priority  *PID  *Host  *Agent  *Needs  *You  *What$" <<<"$out")" = 3 ] && [ "$(grep -E "^(RUNNING|WAITING TO RUN|RAN)" <<<"$out" | cut -c1-7 | tr "\n" ,)" = "RUNNING,WAITING,RAN (th," ]'
check "the time now first, to the second" 'sed -n 1p <<<"$out" | grep -qE "^now $T$"'
check "running: the GPU's holder first, red (*): since its command started, for, left of its timeout 300, priority, its command's pid, this PC" 'sed -n 4p <<<"$out" | grep -qE "^\* $h1 +2m1[0-2]s +2m(4[89]|50)s +high +9000111 +this PC +an agent \(no name\) +measure CPUs, GPU alone, <=5 min +hands off +xspe-flip-mode title b-1 timeout 300$"'
check "a held lock whose command has not started waits, since its lock.sh began, with its pid" 'awk "/^WAITING/{f=1} /^RAN/{f=0} f" <<<"$out" | grep -qE "^  $T +[0-9hms]+ +- +high +$$ +this PC +an agent \(no name\) +measure CPUs +hands off +a248 title, timed$" && ! awk "/^RUNNING/{f=1} /^WAITING/{f=0} f" <<<"$out" | grep -q a248'
check "a build whose command started: running, one row, its command's pid, left of its timeout 600" 'row "Afugo" | grep -qE "^  $h1 +2m1[0-2]s +7m(4[89]|50)s +medium +9000313 +this PC +Afugo +build CPUs, build slot, <=10 min +- +ps2 kit build timeout 600 ninja$" && [ "$(row Afugo | wc -l)" = 1 ]'
check "waiting: a named label (Aogo PS1: ...) and the screen it will open on" 'row "Aogo PS1" | grep -qE " +medium +9000505 +this PC +Aogo PS1 +GPU shared, :0 +- +re1 title on :0$"'
check "waiting: a run the person plays: you play, play it" 'row "DraVee watches" | grep -qE " urgent +9000606 +this PC +DraVee watches +GPU alone, you play +play it +xspe dg3 \(ps3\)$"'
check "lock.sh's own label (cut at 100): the whole command line" 'grep -qE " low +$p1 +this PC .* make -j8 target01 .* target20 END$" <<<"$out"'
check "lock.sh's own label on a running job: its command's own command line" 'grep -qE "^\* $h1 .* $c2 +this PC .* runme ARG FULL-CMD-MARK$" <<<"$out"'
touch -d '+1 hour' "$tmp/lock.sh"; run lines; touch -d '-1 hour' "$tmp/lock.sh"
check "a holder whose lock.sh is older than lock.sh: waiting, said so" 'grep -qE " $$ +this PC .* \[holds its locks; its lock.sh, older than .*lock.sh, does not say when its command runs\] a248 title, timed$" <<<"$out"'
run lines
check "a holder whose lock.sh is newer than lock.sh: no such word" '! grep -q "older than" <<<"$out"'
lab="Aogo PS1: xspe-run: $(printf 'x%.0s' $(seq 1 90)) (ps1)"
printf '  waits  shared    medium pid 9000808  %s\n' "${lab:0:100}" >> "$tmp/status"
"$B" note queued --id long1 --what "$lab" --pid $$ > /dev/null; run lines
check "a label over 100 characters joins its lock job by the 100 lock.sh keeps: one row, its priority and pid" '[ "$(grep -c "xxxxxxxxxx" <<<"$out")" = 1 ] && grep -qE " medium +$$ +this PC +Aogo PS1 +.* xspe-run: x{90} \(ps1\)$" <<<"$out"'
run note done --id long1 --rc 0
printf '  waits  slot      urgent pid 9000809  AO55 kit of mine (speed-up)\n' >> "$tmp/status"
"$B" note queued --id sped1 --what "AO55 kit of mine" --pid $$ > /dev/null; run lines
check "a job lock.sh sped up joins its board run: one row, said among its needs" '[ "$(grep -c "kit of mine" <<<"$out")" = 1 ] && grep -qE " urgent +$$ +this PC +AO55 +build slot, sped up +- +kit of mine$" <<<"$out"'
sed -i '$d' "$tmp/status"
run note done --id sped1 --rc 0
printf '  yields slot      urgent pid 9000810  AO55 old kit (aged from medium)\n' >> "$tmp/status"
"$B" note queued --id aged1 --what "AO55 old kit" --pid $$ > /dev/null; run lines
check "so does one that aged" '[ "$(grep -c "old kit" <<<"$out")" = 1 ] && grep -qE " urgent +$$ +this PC +AO55 +build slot, aged from medium +- +old kit$" <<<"$out"'
sed -i '$d' "$tmp/status"
run note done --id aged1 --rc 0
run note queued --id a1 --owner AF52 --what "xspe-run: bf4 (ps3)" --kind hands-off --display :0 --needs "~2 min" --pid $$
run lines
check "a queued board run joins its lock job by label: one row, since queued, its priority, pid and needs" '[ "$(grep -c "bf4" <<<"$out")" = 1 ] && row AF52 | grep -qE "^  $T +[0-9]+s +- +high +$$ +this PC +AF52 +GPU shared, :0, ~2 min +hands off +xspe-run: bf4 \(ps3\)$"'
run run --id a1 --owner AF52 --what "xspe-run: bf4 (ps3)" --kind hands-off --display :0 -- sh -c 'for i in $(seq 1 100); do grep -q cmd_pid "$2" && break; sleep 0.05; done; "$0" lines > "$1"; exit 7' "$B" "$tmp/during" "$AGENT_BOARD_FILE"
check "run: the command's exit (7) comes back, and the board keeps it" '[ $rc -eq 7 ] && [ "$(jsonl_field "$AGENT_BOARD_FILE" a1 done rc)" = 7 ]'
cpid=$(jsonl_field "$AGENT_BOARD_FILE" a1 open cmd_pid)
check "run: one open line, with its command's pid ($cpid), between queued and done" '[ "$(jsonl_events "$AGENT_BOARD_FILE" a1)" = "queued,open,done," ] && [ -n "$cpid" ]'
check "while it ran: running, red, first, its left of ~2 min, its command's pid ($cpid)" 'awk "/^RUNNING/{f=1} /^WAITING/{f=0} f" "$tmp/during" | sed -n 3p | grep -qE "^\* $T +[0-9]+s +(1m5[0-9]s|2m00s) +high +$cpid +this PC +AF52 "'
run lines
check "after: ran, For its length and Left when it ended, its exit said" 'awk "/^RAN/{f=1} f" <<<"$out" | grep -qE "^  $T +[0-9]+s +$T +high +$cpid +this PC +AF52 .* \[exit 7\] xspe-run: bf4 \(ps3\)$"'
"$B" note queued --id a2 --what "xspe-run: re1 (ps1)" --pid 9999999 > /dev/null
BOARD_OWNER="Aogo PS1" BOARD_NEEDS="~30 s" "$B" note queued --id a4 --what "Aogo PS1: a run of mine" --pid $$ > /dev/null
run lines
check "a runner gone with no done line: ran, said gone" 'awk "/^RAN/{f=1} f" <<<"$out" | grep -qE "^  $T +- +- +- +9999999 +this PC +an agent \(no name\) .* \[gone, no done line\] xspe-run: re1 \(ps1\)$"'
check "BOARD_OWNER and BOARD_NEEDS; a label that opens with its owner does not say it twice" 'grep -qE "Aogo PS1 +~30 s .* a run of mine$" <<<"$out" && ! grep -q "Aogo PS1: a run" <<<"$out"'
( "$B" run --id a3 --what "a long one" -- sleep 30 & echo $! > "$tmp/pid"; wait ) &
for i in $(seq 1 50); do [ -s "$tmp/pid" ] && [ -n "$(jsonl_field "$AGENT_BOARD_FILE" a3 open cmd_pid)" ] && break; sleep 0.1; done
kill -TERM "$(cat "$tmp/pid")"; wait "$!"
check "TERM goes to the command; the board keeps its exit (143)" '[ "$(jsonl_field "$AGENT_BOARD_FILE" a3 done rc)" = 143 ]'
# the cells worked out when shown (the window does it every second), the limits read from a needs text, a time today
out=$("$B" selftest cells 2>&1); rc=$?
check "cells: for 1m32s, a run of 14s, 7s left, over 1m32s; spans 14s 2m14s 1h02m" '[ $rc -eq 0 ] && sed -n 1p <<<"$out" | grep -qx "1m32s 14s 7s over_1m32s 14s 2m14s 1h02m"'
check "limits: <=10 min 600, ~90 s 90, up to 2 h 7200, the first time in a needs text, none in 2 GB or nothing" 'sed -n 2p <<<"$out" | grep -qxF "[600, 90, 7200, 30, None, None]"'
check "a since an hour later than now is yesterday's (a job that began before midnight)" 'sed -n 3p <<<"$out" | grep -qx "23 True"'
# the window's queue: lock.sh status only when machine-lock's records (who, prio, slots) changed, or a minute passed
mkdir -p "$tmp/locks/who" "$tmp/locks/prio" "$tmp/locks/slots"
printf 'echo call >> "%s/calls"; cat "%s/status"\n' "$tmp" "$tmp" > "$tmp/count.sh"
out=$(CLAUDE_LOCK_DIR=$tmp/locks AGENT_BOARD_LOCK=$tmp/count.sh "$B" selftest queue "$tmp/calls" "$tmp/locks/who/123" 2>&1); rc=$?
check "the queue: one lock.sh status while nothing changes, another when a record changes, another after a minute" '[ $rc -eq 0 ] && [ "$(tr "\n" " " <<<"$out")" = "1 2 9 3 " ]'
# the other machines: their ps over an ssh of the test's own; one answers nothing
cat > "$tmp/ssh" <<'EOS'
#!/bin/bash
host=${@: -2:1}
case $host in
popola) printf '%s\n' '  100     1  3600 bash -c cd /root/aogo-x && bash /root/run.sh' '  101   100  3599 bash /root/run.sh' \
    '  102   101  3598 timeout 7200 ctest --test-dir /root/aogo-x/build' '  103   102  3598 ctest --test-dir /root/aogo-x/build' \
    '  200     1    50 sshd: root' ;;
zero) printf '%s\n' '  300     1   120 bash /root/zero-run.sh' '  301   300   119 ninja -C /root/aogo-y/build' ;;
*) echo "ssh: connect to host $host: No route to host" >&2; exit 255 ;;
esac
EOS
chmod +x "$tmp/ssh"
"$B" note open --id r1 --host zero --pid 300 --owner AF52 --what "zero: #270 suite" --needs "<=1 h" > /dev/null
"$B" note open --id r2 --host popola --pid 999 --owner AF52 --what "popola: an old one" > /dev/null
AGENT_BOARD_HOSTS="popola zero down" AGENT_BOARD_SSH=$tmp/ssh run lines
check "a job of ours on popola no board run names: one row, its topmost process, Host popola, left of its child's timeout" '[ "$(grep -c "aogo-x" <<<"$out")" = 1 ] && grep -qE "^  $T +(59m59s|1h00m) +(1h00m|59m59s) +- +100 +popola +an agent \(no name\) +- +- +bash -c cd /root/aogo-x && bash /root/run.sh$" <<<"$out"'
check "a run registered on zero: its board row, Host zero, its child left out" '[ "$(grep -c "zero" <<<"$out")" = 1 ] && row AF52 | grep -qE "^  $T +[0-9]+s +(59m59s|1h00m|59m5[0-9]s) +- +300 +zero +AF52 +<=1 h +- +zero: #270 suite$"'
check "a registered run whose process is gone there: ran, gone" 'grep -qE "^  $T +- +- +- +999 +popola +AF52 .*\[gone, no done line\] popola: an old one$" <<<"$out"'
check "a machine that answers nothing: said, with its name" 'grep -qx "down: ssh gave no answer, its jobs are not shown" <<<"$out"'
"$B" note open --id rb_live --host popola --client-pid $$ --what "shared-build on popola: live" > /dev/null
"$B" note open --id rb_dead --host popola --client-pid 9999999 --what "shared-build on popola: dead client_pid" > /dev/null
"$B" note open --id shared-build-9999998-popola --host popola --what "shared-build on popola: legacy dead id" > /dev/null
AGENT_BOARD_HOSTS="popola" AGENT_BOARD_SSH=$tmp/ssh run lines
check "remote entry with live --client-pid stays RUNNING" 'awk "/^RUNNING/{f=1} /^WAITING/{f=0} f" <<<"$out" | grep -qF "shared-build on popola: live"'
check "remote entry with dead --client-pid is reaped to RAN (gone)" 'awk "/^RAN/{f=1} f" <<<"$out" | grep -qF "[gone, no done line] shared-build on popola: dead client_pid" && ! awk "/^RUNNING/{f=1} /^WAITING/{f=0} f" <<<"$out" | grep -qF "dead client_pid"'
check "legacy shared-build-<deadpid>-<host> without client_pid is reaped to RAN (gone)" 'awk "/^RAN/{f=1} f" <<<"$out" | grep -qF "[gone, no done line] shared-build on popola: legacy dead id" && ! awk "/^RUNNING/{f=1} /^WAITING/{f=0} f" <<<"$out" | grep -qF "legacy dead id"'
m_since=$(date -d '-125 sec' +%T)
m_defer=$(date -d '+175 sec' +%T)
cat > "$tmp/status" <<EOS
17:00:00
CPU:
  waits  exclusive medium pid 9000909  bench-measure-waiting
         waiting since $m_since (2 min); defers at $m_defer (LOCK_PATIENCE=5 min) if shared holders still keep it out
EOS
run lines
check "waiting measure with dead/ephemeral pid gets Since, For, and Left (patience countdown) from lock.sh detail line" 'awk "/^WAITING/{f=1} /^RAN/{f=0} f" <<<"$out" | grep -qE "^  $m_since +2m0[4-9]s +2m(5[0-9]|4[5-9])s +medium +9000909 +this PC +an agent \(no name\) +measure CPUs +hands off +bench-measure-waiting$"'
# the team: who is who from a Markdown table, and each agent's jobs under it
mkdir -p "$tmp/sessions/p/s/subagents"
seen() { touch -d "$2" "$tmp/sessions/p/s/subagents/agent-$1.jsonl"; } # ID WHEN: its session log last grew then
seen b01 now; seen b02 '-12 min'; seen c01 '-41 min'; seen c02 '-14 hours'; seen d01 now; seen d02 now
touch -d '-7 min' "$tmp/sessions/p/s.jsonl"; mkdir -p "$tmp/sessions/p/a-other/subagents"; touch "$tmp/sessions/p/a-other.jsonl"
cat > "$tmp/team.md" <<'EOS'
# Who is who
| Other | Table |
|---|---|
| x | y |

| Group | Role | Id | Works on | Branches, files | Label |
|---|---|---|---|---|---|
| **Engines** | sound | b01 | the mixer | `src/snd/{mix,dsp}.lisp`, src/out | Bsound |
| | LEADER, pictures | b02 | #12 a \| b | src/gfx, vu.lisp | Afugo, Bpic |
| **Away** | LEADER, one | c01 | nothing | docs | |
| | two | c02 | nothing | docs | |
| **Twins** | LEADER, one | d01 | reads | | Same |
| | two | d02 | reads | | Same |
| | short | e01 | x |
| | no id | (started 14:05) | x | y | |
| **Coordinator** | LEADER | main | all of it | | |
EOS
export AGENT_BOARD_TEAM=$tmp/team.md AGENT_BOARD_SESSIONS=$tmp/sessions
ids() { "$B" who "$@" 2>/dev/null | grep -oE '^[bcde]0[0-9]' | tr '\n' ' '; }
run who
check "who: one line an agent, id and group first, its state, a leader said so, its work with its own |, its files" '[ $rc -eq 0 ] && [ "$(grep -c "^[bcd]0" <<<"$out")" = 6 ] && grep -qE "^b02 +Engines +quiet 12m +LEADER, pictures: #12 a \| b  \[src/gfx, vu.lisp\]$" <<<"$out"'
check "who: a log that grew now: works; 14 h ago: gone" 'grep -qE "^b01 +Engines +works +sound: the mixer" <<<"$out" && grep -qE "^c02 +Away +gone 14h00m +two" <<<"$out"'
check "a row that does not parse is named with its line and why, not left out in silence" 'grep -qF "team.md line 14: 4 cells, the header has 6" <<<"$out" && grep -qF "team.md line 15: its id '"'(started 14:05)'"' is not one word" <<<"$out"'
got="$(ids src/snd/dsp.lisp)/$(ids src/gfx/a/b.lisp)/$(ids src/core/vu.lisp)/$(ids dsp.lisp)/$(ids src/out)/$(ids eNGines)/$(ids '#12')"
check "who FILE: a{b,c}, a folder above it, a name in any folder; a name with no folder; else any text: $got" '[ "$got" = "b01 /b02 /b02 /b01 /b01 /b01 b02 /b02 " ]'
run who
check "who: the id main is the session of the others, its log beside their folder, not another session's newer one" 'grep -qE "^main +Coordinator +quiet 7m +LEADER: all of it$" <<<"$out"'
run who src/nobody.c
check "who with no answer: exit 1, said with the text" '[ $rc -eq 1 ] && grep -qF "has '"'src/nobody.c'"'" <<<"$out"'
AGENT_ID=b01 python3 -c 'import time; time.sleep(60)' /x/lock.sh build make thing & bg+=($!); p3=$!
for i in $(seq 1 50); do grep -q 'thing' "/proc/$p3/cmdline" 2>/dev/null && break; sleep 0.05; done
cat > "$tmp/status" <<EOS
17:00:00
GPU:
  HOLDS  shared    medium pid 9000301  Bsound: a run on the card
         its command runs since $h1 (2 min), pid 9000311
Build slots (lock.sh slots 8): 0 held, 8 free, 3 waiting
  waits  slot      high   pid 9000302  Bpic kit, both halves
         waiting since $(date -d '-300 sec' +%T) (5 min), 1st in line
  yields slot      medium pid $p3  make thing
         waiting since $(date -d '-200 sec' +%T) (3 min), 2nd in line
  yields slot      low    pid 9000304  Same: whose
         waiting since $(date -d '-100 sec' +%T) (1 min), 3rd in line
EOS
AGENT_ID=b01 "$B" note open --id t1 --what "a note with an id" --pid $$ > /dev/null
AGENT_BOARD_HOSTS= run groups
under() { awk -v a=" $1 " 'f && !/^[* ] {9}(runs|waits)  /{exit} f; index($0, a){f=1}' <<<"$out"; } # ROLE: the jobs under it
check "groups: the group with its counts, then its leader first, though its row is the second" 'grep -qxF "Engines  (2 agents, 1 at work; 2 jobs running, 2 waiting)" <<<"$out" && sed -n "/^Engines/{n;p}" <<<"$out" | grep -qE "^  LEADER  waits 12m +pictures +#12 a \| b$"'
check "a job is under the agent whose name its label begins with, with its place in line" 'under pictures | grep -qE "^          waits    5m0[0-9]s    1st in line   Bpic kit, both halves  \[high, build slot\]$" && [ "$(under pictures | wc -l)" = 1 ]'
check "its running job, red (*), a note with AGENT_ID, and one the lock knows by its process's AGENT_ID alone" 'under sound | grep -qE "^\* +runs +2m[0-9]+s +- +Bsound: a run on the card  \[medium, GPU shared\]$" && under sound | grep -qE "^ +runs .* a note with an id " && under sound | grep -qE "^ +waits +3m2[0-9]s +2nd in line +make thing"'
check "a name two agents have ties to neither: under nobody's, not guessed" 'sed -n "/^NOBODY/,\$p" <<<"$out" | grep -qF "Same: whose" && [ "$(grep -c "whose" <<<"$out")" = 1 ]'
check "a group with nobody at work and no job is one line; the bad rows are named here too" 'grep -qxF "Away  (2 agents, quiet 41m)" <<<"$out" && ! grep -q "nothing" <<<"$out" && grep -qF "line 14: 4 cells" <<<"$out"'
AGENT_BOARD_HOSTS= run groups --all
check "groups --all: the quiet ones too" 'grep -qE "^  LEADER  quiet 41m +one +nothing$" <<<"$out" && grep -qE "^          gone 14h00m +two +nothing$" <<<"$out"'
AGENT_BOARD_HOSTS= run lines
check "lines: a job whose label names no agent says the role of the agent it is tied to" 'grep -qE " high +9000302 +this PC +pictures +build slot +- +Bpic kit, both halves$" <<<"$out" && grep -qE " low +9000304 +this PC +an agent \(no name\) " <<<"$out"'
run selftest groups b01 100
check "the selected agent's lines are whole, on lines of the window's 100 columns, with its files and id" 'grep -A1 -E "^ +works +sound +the mixer  \[src/snd/\{mix,dsp\}.lisp,$" <<<"$out" | tail -n 1 | grep -qE "^ {59}src/out\]  id b01$" && grep -qE "^  LEADER .* #12 a \| b$" <<<"$out"'
run who --team "$tmp/none.md"
check "no list of the team: exit 2, said with its path and how to name one" '[ $rc -eq 2 ] && grep -qF "$tmp/none.md: " <<<"$out" && grep -qF -- "--team FILE" <<<"$out"'
cat > "$tmp/status" <<EOS
17:00:00
Device f8:
  HOLDS  shared    medium pid 9000401  Bpic tests, first half
         its command runs since $h1 (2 min), pid 9000411
  HOLDS  shared    low    pid 9000402  a run of a stranger
         its command runs since $(date -d '-65 sec' +%T) (1 min), pid 9000412
  waits  exclusive high   pid $p3  make thing
         waiting since $(date -d '-200 sec' +%T) (3 min), 1st in line
Device m3: free
Device m4: battery low
  HOLDS  exclusive low    pid 9000403  the last run
Device ps3: not reachable
Build slots (lock.sh slots 8): 0 held, 8 free, 0 waiting
EOS
AGENT_BOARD_HOSTS= run groups
check "groups: a line for each device lock.sh status names: who holds it and who waits, each with its time; a state and a holder together; free; not reachable" 'grep -A3 -x Devices <<<"$out" | sed -n 2p | grep -qE "^          f8           held by pictures: Bpic tests, first half \(2m1[0-9]s\), a run of a stranger \(1m0[5-9]s\); 1 waiting: sound: make thing \(3m2[0-9]s\)$" && grep -qxE " +m3 +free" <<<"$out" && grep -qxE " +m4 +battery low, held by the last run" <<<"$out" && grep -qxE " +ps3 +not reachable" <<<"$out"'
check "its jobs are under their agents too, and the device is what they need" 'under pictures | grep -qE "^ +runs +2m1[0-9]s .* Bpic tests, first half  \[medium, f8\]$" && under sound | grep -qE "waits +3m2[0-9]s +1st in line +make thing  \[high, f8\]$"'
run groups
check "groups: with no repository named nothing is asked and nothing said of pull requests" '! grep -q "Pull requests" <<<"$out" && [ ! -e "$tmp/prs" ]'
# the states of the pull requests that the rows name: one question to a gh of the test's own, for both repositories
cat > "$tmp/gh.sh" <<'EOS'
echo "$*" >> "$(dirname "$0")/asked"
[ -e "$(dirname "$0")/gh-down" ] && { echo "error connecting" >&2; exit 1; }
printf '%s' '{"data":{"r0":{"n12":{"__typename":"PullRequest","state":"OPEN","isDraft":true,"commits":{"nodes":[{"commit":{"statusCheckRollup":null}}]}},"n13":{"__typename":"PullRequest","state":"MERGED","isDraft":false,"commits":{"nodes":[{"commit":{"statusCheckRollup":{"state":"FAILURE"}}}]}},"n14":{"__typename":"Issue","state":"OPEN"},"n999":null},"r1":{"n12":{"__typename":"PullRequest","state":"OPEN","isDraft":false,"commits":{"nodes":[{"commit":{"statusCheckRollup":{"state":"FAILURE"}}}]}}}},"errors":[{"type":"NOT_FOUND"}]}'
exit 1
EOS
chmod +x "$tmp/gh.sh"
printf '| Group | Role | Id | Works on | Branches, files |\n|---|---|---|---|---|\n| G | LEADER | b01 | #12 a, #13 b (#14), #999, tools #12 c, x#12 | |\n' > "$tmp/prteam.md"
export AGENT_BOARD_GH=$tmp/gh.sh AGENT_BOARD_REPOS="own/main own/tools"
asked() { for i in $(seq 1 100); do grep -q "^asked" "$tmp/prs" 2>/dev/null && return; sleep 0.05; done; } # its answer is there
AGENT_BOARD_HOSTS= run groups --team "$tmp/prteam.md"
check "pull requests: the first call waits for no answer, and says the states are unknown" 'grep -qxF "Pull requests: state unknown, GitHub is being asked now" <<<"$out" && grep -qF "#12 a, #13 b" <<<"$out"'
asked; AGENT_BOARD_HOSTS= run groups --team "$tmp/prteam.md"
check "each number has its state: draft, merged, an issue, one GitHub does not know, another repository's by its name, red; x#12 is none" 'grep -qF "#12[draft] a, #13[merged] b (#14[issue]), #999[?], tools #12[ready, red] c, x#12" <<<"$out"'
check "the age of the answer is said" 'grep -qE "^Pull requests: their states are [0-9]+s old$" <<<"$out"'
AGENT_BOARD_HOSTS= run groups --team "$tmp/prteam.md"; "$B" prs --team "$tmp/prteam.md"
check "one question for all, and no second one within five minutes" '[ "$(wc -l < "$tmp/asked")" = 1 ] && grep -qF "own" "$tmp/asked" && [ "$(grep -o "issueOrPullRequest(number:" "$tmp/asked" | wc -l)" = 5 ]'
sed -i "1s/.*/asked $(($(date +%s) - 700)) ok/" "$tmp/prs"; touch "$tmp/gh-down"
AGENT_BOARD_HOSTS= run groups --team "$tmp/prteam.md"
check "an answer that nobody renewed is not shown as if it were new" 'grep -qE "^Pull requests: state unknown, GitHub was last asked 11m4[0-9]s ago$" <<<"$out" && ! grep -q "draft" <<<"$out"'
for i in $(seq 1 100); do grep -q "failed" "$tmp/prs" && break; sleep 0.05; done
AGENT_BOARD_HOSTS= run groups --team "$tmp/prteam.md"
check "gh gives no answer: state unknown, said, and no old state is left" 'grep -qE "^Pull requests: state unknown, GitHub gave no answer [0-9]+s ago$" <<<"$out" && [ "$(wc -l < "$tmp/prs")" = 1 ]'
unset AGENT_BOARD_GH AGENT_BOARD_REPOS
run groups all; check "groups refuses a word that is not --all, by name" '[ $rc -eq 2 ] && grep -qF "'"'all'"'" <<<"$out"'
"$B" note done --id t1 --rc 0 > /dev/null
rm "$tmp/lock.sh"; run lines
check "a lock.sh that gives no status: said, the board still shown" '[ $rc -eq 0 ] && grep -q "status gave no answer" <<<"$out"'
run note started --id x; check "an event that is not queued, open or done is refused with it" '[ $rc -eq 2 ] && grep -qF "started" <<<"$out"'
run note open --what y; check "no --id is refused" '[ $rc -eq 2 ] && grep -q -- "--id is needed" <<<"$out"'
run note open --id x --kind maybe; check "a kind that is not his, hands-off or check is refused with it" '[ $rc -eq 2 ] && grep -qF "maybe" <<<"$out"'
out=$(env -u DISPLAY -u WAYLAND_DISPLAY "$B" show 2>&1); rc=$?
check "show with no display is refused, no window" '[ $rc -eq 2 ] && grep -q "show needs a display" <<<"$out"'
out=$("$B" selftest icon 2>&1); rc=$?
if ldd "$B" 2>/dev/null | grep -q libX11; then
    for g in 1280 0x40 wide; do
        out=$(env -u WAYLAND_DISPLAY DISPLAY=:none "$B" show groups --geometry $g 2>&1); rc=$?
        check "--geometry $g is refused with it, before any display is opened" '[ $rc -eq 2 ] && grep -qF "not '"'\$g'"'" <<<"$out"'
    done
    out=$("$B" selftest icon 2>&1); rc=$?
    check "with Xlib the window's icon is the 64x64 Aogo Wimsy, mostly opaque: $out" '[ $rc -eq 0 ] && [[ $out =~ ^64x64,\ ([0-9]+)\ opaque\ pixels$ ]] && [ "${BASH_REMATCH[1]}" -gt 500 ]'
else
    check "built without Xlib (NO_X11): no icon, said: $out" '[ $rc -eq 0 ] && [ "$out" = none ]'
fi
[ $fails -eq 0 ] && echo "agent-board: passed" || { echo "agent-board: $fails failed"; exit 1; }
