#!/bin/bash
# Gate test of machine-lock, in private lock folders: shared builds overlap, a measurement excludes them, a gpu
# run takes the GPU lock exclusive and then the CPU lock shared, holding nothing while it waits for the GPU, status names the label and the level, the exit status
# passes through, what a command leaves running behind it does not keep its lock, the levels order who waits, and
# busy, notice and hold give a background job (root's backup pull) what it waits for and a lock it can hold, an
# exclusive wait that shared holders keep out past LOCK_PATIENCE stops holding the builds back, and at most
# LOCK_BUILD_SLOTS builds run at once, the others waiting by level, a count lock.sh slots changes while they wait, and a
# build that has not started waits while a GPU request labelled "$LOCK_WATCHED..." ("a person watches" by default) holds or waits. No network, about
# 13 s. LOCK_SH=FILE runs the cases against another lock.sh (a mutant, a slowed copy), LOCK_TEST_CASES="NAME..." only
# those cases. speedup marks requests urgent, and pause and resume stop and restart waiting ones in their place.
set -u
export LC_ALL=C
# Run under lock.sh itself, as every test is: the label and level it was given are not the cases'.
unset LOCK_LABEL LOCK_PRIORITY LOCK_PATIENCE LOCK_RETRY LOCK_DRAIN LOCK_LOAD_WAIT LOCK_BUILD_SLOTS LOCK_WATCHED LOCK_NICE \
    LOCK_PROC_LOADAVG LOCK_ELASTIC_IDLE LOCK_PREEMPT_AFTER LOCK_STAGE LOCK_AGE_STEP LOCK_CPUS LOCK_ADMIT_GAP LOCK_PROC_STAT \
    LOCK_JOBS LOCK_JOBSERVER CMAKE_BUILD_PARALLEL_LEVEL CTEST_PARALLEL_LEVEL MAKEFLAGS LOCK_STALL_FOR LOCK_PROC_PRESSURE \
    LOCK_IO_MAX LOCK_PROC_IO \
    LOCK_MEASURE_REQUEUE_AFTER LOCK_MEASURE_REQUEUE_QUEUE LOCK_MEASURE_REQUEUE_UTIL LOCK_MEASURE_CPU_BUSY
# The count unset is 0.8 x the CPUs: the cases take 4 (3 slots) on every machine, and no slot past the count nor a
# preemption but in their own cases
export LOCK_NCPU=4 LOCK_ELASTIC_IDLE=999999 LOCK_PREEMPT_AFTER=0 LOCK_MEASURE_REQUEUE_AFTER=0
# The CPU gate and the stall watch only in their own cases: the machine's running processes are not the cases'
export LOCK_RUNNABLE_MAX=0 LOCK_STALL_WINDOW=0 LOCK_IO_MAX=0
# The cases but split's run with no CPUs split (both lists empty): builds take the CPU lock shared, as before the split
export LOCK_MEASURE_CPUS= LOCK_BUILD_CPUS=
# The disk floor only in its own case: the machine's free space is not the cases'
export LOCK_DISK_FLOOR_GB=0
L=${LOCK_SH:-$(dirname "$(readlink -f "$0")")/lock.sh}
fail=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fail=1; fi; }

# Each case runs in a lock folder of its own (CLAUDE_LOCK_DIR), four cases a CPU at once (LOCK_TEST_JOBS). Every request has a timeout, so a
# broken rule (two requests that give way to each other) fails instead of hanging; the order of events is read from
# the times the commands write. No case leans on how long lock.sh takes to get anywhere: under a load of 35 to 47 it
# took longer than the 0.4 s the cases once slept. A holder runs until its go file appears (hold_until, go), and a
# request is followed in the kernel's view of the locks (inkernel) or in status before the next step.
lk() { timeout 30 bash "$L" "$@"; }
stamp() { echo "date +%s.%N > '$T/$1'"; } # NAME: a command that writes the time to T/NAME
before() { # A B: the time in T/A is before the one in T/B. awk compares the seconds, then the nanoseconds: a double
    # holds no 19 digits, and bc is not on every machine
    [ -s "$T/$1" ] && [ -s "$T/$2" ] && awk -v a="$(cat "$T/$1")" -v b="$(cat "$T/$2")" 'BEGIN { split(a, x, "."); split(b, y, ".")
        exit !(x[1] + 0 < y[1] + 0 || (x[1] + 0 == y[1] + 0 && x[2] + 0 < y[2] + 0)) }'
}
wait_for() { # CONDITION: up to 20 s for it to hold
    local end=$((SECONDS + 20))
    until eval "$1"; do
        [ "$SECONDS" -lt "$end" ] || { echo "FAIL timed out waiting for: $1"; return 1; }; sleep 0.05
    done
}
# NAME: a command that writes T/NAME once it runs, runs until T/NAME.go is there, then writes the time to T/NAME.end
hold_until() { echo "touch '$T/$1'; until [ -e '$T/$1.go' ]; do sleep 0.05; done; $(stamp "$1.end")"; }
go() { touch "$T/$1.go"; } # NAME: lets hold_until NAME end
# status, line and busy read /proc/locks, and a read of it while other locks come and go (the other cases', another
# run's) can miss a line or give one twice: what they must show is read again, up to 20 s, until it is there
seen() { # CMD REGEX [LOCK]: lock.sh's CMD prints a line that matches REGEX, under status's LOCK (CPU or GPU) if given
    local cmd=$1 re=$2 lock=${3:-}
    if [ -n "$lock" ]; then
        wait_for "lk \$cmd 2>&1 | awk -v s=\"\$lock:\" '\$0 == s { on = 1; next } /^[^ ]/ { on = 0 } on' | grep -qE -- \"\$re\""
    else
        wait_for "lk \$cmd 2>&1 | grep -qE -- \"\$re\""
    fi
}
only() { local cmd=$1 want=$2; wait_for "[ \"\$(lk \$cmd 2>&1)\" = \"\$want\" ]"; } # CMD TEXT: CMD prints TEXT alone
nomarks() { [ -z "$(find "$T/who" "$T/prio" -type f)" ]; }
state_of() { # LABEL: the state in its CPU mark (yields, asks, defers) of the request in T that registered LABEL
    local f l k lv s st
    for f in "$T"/who/*; do
        read -r l 2>/dev/null < "$f" && [ "$l" = "$1" ] || continue
        read -r k lv s st l 2>/dev/null < "$T/prio/${f##*/}.cpu" && echo "$st"; return 0
    done
}
is_state() { [ "$(state_of "$1")" = "$2" ]; } # LABEL STATE
slot_state() { # LABEL: the state in its build slot mark (waits, yields, holds) of the request in T that registered LABEL
    local f l k lv s st
    for f in "$T"/who/*; do
        read -r l 2>/dev/null < "$f" && [ "$l" = "$1" ] || continue
        read -r k lv s st l 2>/dev/null < "$T/prio/${f##*/}.slot" && echo "$st"; return 0
    done
}
in_line() { case $(slot_state "$1") in waits|yields) return 0 ;; esac; return 1; } # LABEL: it waits for a build slot
slot_is() { [ "$(slot_state "$1")" = "$2" ]; } # LABEL STATE
bwait_of() { # LABEL: the time in the mark (prio/PID.bwait) of the request in T that registered LABEL, while it waits for
    # measurements; nothing once it has none
    local f l
    for f in "$T"/who/*; do
        read -r l 2>/dev/null < "$f" && [ "$l" = "$1" ] || continue
        cat "$T/prio/${f##*/}.bwait" 2>/dev/null; return 0
    done
}
xfield() { # N: field N of the CPU mark of the exclusive request that waits in T: 4 its state, 6 when it asked, 7 when it
    # deferred, 8 reserved, 9 its patience (microseconds)
    awk -v n="$1" '$1 == "exclusive" { print $n; exit }' "$T"/prio/*.cpu 2>/dev/null
}
past() { [ "$(date +%s%N)" -gt $(($1 * 1000 + ${2:-0} * 1000000)) ]; } # US [MS]: the clock is MS past the epoch US
# The patience cases have a window: a build must start, and give way, before a LOCK_PATIENCE runs out. With eight runs
# of this test at once at a load of 45, a build did not get to give way within a 3 s one, and the 30 s timeouts ended
# holders mid-case; so the window is ten times the longest of three build starts timed here and now, 3 s at least,
# and the requests that live through a case get 120 s before their timeout
patience_for() { # in pmin the minutes of a LOCK_PATIENCE ten times the longest of three build starts, 0.05 at least
    local i s ms=0 d
    for i in 1 2 3; do
        s=$(date +%s%N); lk build true; d=$((($(date +%s%N) - s) / 1000000)); [ "$d" -gt "$ms" ] && ms=$d
    done
    pmin=$(LC_ALL=C awk -v ms="$ms" 'BEGIN { m = ms * 10 / 60000; printf "%.4f", (m < 0.05 ? 0.05 : m) }')
}
lkl() { timeout 120 bash "$L" "$@"; }
defers_by() { # LABEL: until the exclusive request in T that registered LABEL defers, up to 20 s past the time its mark
    # says its LOCK_PATIENCE runs out (when it asked, field 6, and its patience, field 9). The patience is ten build
    # starts, and a defer comes one start, the patience and a turn of its loop after the request: on a 4-CPU runner with
    # every case at once, starts of 1.5 to 1.8 s made it 0.25 to 0.30 min, and a fixed 20 s from the request ran out
    # first (2 CI runs). Until it has a mark, 20 s
    local end=$((SECONDS + 20)) a p
    until is_state "$1" defers; do
        a=$(xfield 6) p=$(xfield 9)
        if [[ $a =~ ^[0-9]+$ && $p =~ ^[0-9]+$ ]]; then
            past $((a + p)) 20000 || { sleep 0.05; continue; }
        elif [ "$SECONDS" -lt "$end" ]; then sleep 0.05; continue; fi
        echo "FAIL timed out waiting for '$1' to defer (asked ${a:-?} us, patience ${p:-?} us, now $(date +%s%6N) us)"
        return 1
    done
}
seen_all() { # CMD REGEX...: an output of lock.sh's CMD, read again for up to 20 s, that matches every REGEX; the last
    # one read is printed when none does
    local cmd=$1 out re miss end=$((SECONDS + 20)); shift
    while :; do
        out=$(lk "$cmd" 2>&1); miss=
        for re; do grep -qE -- "$re" <<<"$out" || { miss=$re; break; }; done
        [ -z "$miss" ] && return 0
        if [ "$SECONDS" -ge "$end" ]; then
            echo "FAIL timed out waiting for $cmd to show: $miss"; printf '%s\n' "$out" | sed 's/^/     | /'; return 1
        fi
        sleep 0.05
    done
}
inkernel() { # LOCK HOW KIND: how many hold (HOLDS) or wait for (waits) T's LOCK (cpu or gpu) as KIND (READ, WRITE)
    [ -e "$T/$1.lock" ] || { echo 0; return; }
    local m; m=$(findmnt -no MAJ:MIN -T "$T/$1.lock" | tr -d ' ') # the superblock's device, as lock.sh's key
    awk -v k="$(printf '%02x:%02x:%s' "${m%:*}" "${m#*:}" "$(stat -L -c %i "$T/$1.lock")")" -v how="$2" -v t="$3" '
        ($2 == "->") == (how == "waits") && ($2 == "->" ? $5 : $4) == t && ($2 == "->" ? $7 : $6) == k { n++ }
        END { print n + 0 }' /proc/locks
}

case_before() { # before, which reads the order of events in every case, compares the times exactly, with no bc
    mkdir -p "$T/who" "$T/prio" # no lock.sh runs here, and the check after each case reads them
    echo 1796000000.000000001 > "$T/t1"; echo 1796000000.000000002 > "$T/t2"; echo 1795999999.999999999 > "$T/t0"
    check "before: one nanosecond apart, in order" "before t1 t2 && before t0 t1"
    check "before: not out of order, and not equal" "! before t2 t1 && ! before t1 t1 && ! before t1 t0"
}

case_share() { # shared builds overlap, a measurement excludes them
    lk build sh -c "$(hold_until a)" &
    wait_for "[ -e '$T/a' ]"
    lk build sh -c "$(stamp b1)"; rc=$? # were the lock not shared, this one would wait for a build nothing lets go
    go a; wait
    check "two builds share the CPU lock (the second ran while the first held it, exit $rc)" "[ $rc = 0 ] && before b1 a.end"
    LOAD_MAX=1000 lk measure sh -c "$(hold_until m)" &
    wait_for "[ -e '$T/m' ]"
    lk build sh -c "$(stamp b2)" &
    wait_for "[ \$(inkernel cpu waits READ) = 1 ]"
    go m; wait
    check "a build waits for a measurement" "before m.end b2"
}

case_gpu_basic() { # a gpu run takes the CPU lock shared and the GPU lock exclusive; status and line name it
    LOCK_LABEL="the gpu one" lk gpu sh -c "$(hold_until g)" &
    wait_for "[ -e '$T/g' ]"
    check "status shows the GPU lock held exclusive by its label" "seen status 'HOLDS  exclusive.*the gpu one' GPU"
    check "status shows the CPU lock held shared by the gpu run" "seen status 'HOLDS  shared.*the gpu one' CPU"
    check "line names both holders by label, the GPU one as exclusive" "only line 'cpu the gpu one | gpu the gpu one x'"
    lk gpu sh -c "$(stamp b)" &
    wait_for "[ \$(inkernel gpu waits WRITE) = 1 ]"
    go g; wait
    check "a second gpu run waits for the first" "before g.end b"
}

case_yield() {
    # A measurement waiting for the exclusive lock goes before the builds that ask after it: flock alone hands each new
    # shared lock out at once, and on 2026-11-03 two measurements waited over two hours behind a stream of builds
    lk build sh -c "$(hold_until h)" &
    wait_for "[ -e '$T/h' ]"
    LOAD_MAX=1000 lk measure sh -c "$(stamp m)" &
    wait_for "[ \$(inkernel cpu waits WRITE) = 1 ]"
    LOCK_LABEL="the late build" lk build sh -c "$(stamp b)" &
    check "status lists the build that yields to the measurement" \
        "seen status 'yields .*the late build' CPU" # the whole CPU section: a holder has lines under it (its command, its jobs)
    go h; wait
    check "a build that asks after a waiting measurement runs after it" "before m b"
    check "no yield mark is left behind" "[ -z \"\$(find '$CLAUDE_LOCK_DIR/who' '$CLAUDE_LOCK_DIR/prio' -type f)\" ]"
}

case_disk() { # a new job waits for no lock and runs nothing while a watched file system is under the floor
    local out rc
    out=$(LOCK_DISK_FLOOR_GB=999999999 LOCK_DISK_PATHS=$T timeout 30 bash "$L" build sh -c "touch '$T/ran'" 2>&1); rc=$?
    check "under the disk floor: refused (3), nothing run" "[ $rc = 3 ] && [ ! -e '$T/ran' ]"
    check "the refusal names the path, its free space and the floor" "grep -q 'refused: $T has [0-9]* GB free, under the floor of 999999999 GB' <<< \"\$out\""
    LOCK_DISK_FLOOR_GB=1 LOCK_DISK_PATHS=$T timeout 30 bash "$L" build sh -c "touch '$T/ran'"; rc=$?
    check "over the floor: it runs" "[ $rc = 0 ] && [ -e '$T/ran' ]"
    out=$(LOCK_DISK_FLOOR_GB=ten timeout 30 bash "$L" build true 2>&1); rc=$?
    check "a floor that is no number: refused (2), the value named" "[ $rc = 2 ] && grep -q \"LOCK_DISK_FLOOR_GB='ten'\" <<< \"\$out\""
    out=$(LOCK_DISK_FLOOR_GB=1 LOCK_DISK_PATHS=/no/such/fs timeout 30 bash "$L" build true 2>&1); rc=$?
    check "a path that is not there: refused (2), named" "[ $rc = 2 ] && grep -q '/no/such/fs, which is not there' <<< \"\$out\""
    # unset paths: the harness's CLAUDE_CODE_TMPDIR and the BUILD_AREA of the nearest .claude/skills.env (the build disk)
    mkdir -p "$T/proj/.claude" "$T/proj/sub" "$T/tmpdir"
    echo "BUILD_AREA=/no/such/build/area" > "$T/proj/.claude/skills.env"
    out=$(cd "$T/proj/sub" && env -u LOCK_DISK_PATHS LOCK_DISK_FLOOR_GB=1 CLAUDE_CODE_TMPDIR=$T/tmpdir timeout 30 bash "$L" build true 2>&1); rc=$?
    check "unset paths take the skills.env's BUILD_AREA beside CLAUDE_CODE_TMPDIR (a missing one named)" "[ $rc = 2 ] && grep -q '/no/such/build/area, which is not there' <<< \"\$out\""
    out=$(cd "$T/proj/sub" && env -u LOCK_DISK_PATHS LOCK_DISK_FLOOR_GB=999999999 CLAUDE_CODE_TMPDIR=$T/tmpdir timeout 30 bash "$L" build true 2>&1); rc=$?
    check "unset paths: CLAUDE_CODE_TMPDIR is checked first, refused under the floor" "[ $rc = 3 ] && grep -q 'refused: $T/tmpdir has' <<< \"\$out\""
    echo "BUILD_AREA=$T/proj" > "$T/proj/.claude/skills.env"
    out=$(cd "$T/proj/sub" && env -u LOCK_DISK_PATHS -u LOCK_DISK_FLOOR_GB CLAUDE_CODE_TMPDIR=$T/tmpdir timeout 30 bash "$L" build true 2>&1); rc=$?
    free=$(df -P -k "$T" | awk 'NR == 2 { print int($4 / 1048576) }')
    if [ "$free" -ge 20 ]; then check "the floor unset is 20 GB: over it, it runs" "[ $rc = 0 ]"
    else check "the floor unset is 20 GB: under it ($free GB), refused naming 20" "[ $rc = 3 ] && grep -q 'floor of 20 GB' <<< \"\$out\""; fi
}

case_misc() { # the exit status, an unknown mode, status and line with nobody there
    lk build sh -c 'exit 7'; rc=$?
    check "the command's exit status comes back (7)" "[ $rc = 7 ]"
    m=$(env -u MACHINE_LOCK_MODE timeout 30 bash "$L" build sh -c 'echo "$MACHINE_LOCK_MODE"')
    check "the command sees the lock it runs under (MACHINE_LOCK_MODE=build)" "[ '$m' = build ]"
    m=$(MACHINE_LOCK_MODE=gpu timeout 30 bash "$L" build sh -c 'echo "$MACHINE_LOCK_MODE"')
    check "an outer lock's mode is kept (gpu)" "[ '$m' = gpu ]"
    m=$(D=/caller/folder timeout 30 bash "$L" build sh -c 'echo "$D"')
    check "the command keeps the caller's D (/caller/folder), not the lock folder" "[ '$m' = /caller/folder ]"
    lk nope >/dev/null 2>&1; rc=$?
    check "an unknown mode is refused (2)" "[ $rc = 2 ]"
    check "no label is left behind" "wait_for nomarks"
    check "status exits 0 with nothing to clean" "bash '$L' status >/dev/null"
    check "line says free when nobody holds" "[ \"\$(bash '$L' line)\" = 'cpu free | gpu free' ]"
    LOCK_SH_FROM_PY=1 lk build sh -c 'exit 9'; rc=$?
    check "LOCK_SH_FROM_PY=1 stays local with no recursion (exit 9)" "[ $rc = 9 ]"
    LOCK_NO_AUTO_SPILL=1 lk build sh -c 'exit 5'; rc=$?
    check "LOCK_NO_AUTO_SPILL=1 stays local (exit 5)" "[ $rc = 5 ]"
}

case_leftover() {
    # What a command leaves running (a server it started, a daemon) must not keep the lock once the command returns: on
    # 2026-10-18 a test server started under `lock.sh build` held the CPU lock for an hour, and every measure waited.
    # The leftovers live until the case ends: a lock one of them kept is never given, and the request times out (124).
    # They carry no mark of their run, as a measurement stops one that does (case_mark)
    leftover() {
        echo "env -u LOCK_RUN_MARK bash -c \"until [ -e '$T/left.go' ]; do sleep 0.05; done\" >/dev/null 2>&1 & echo \$! >> '$CLAUDE_LOCK_DIR/leftovers'"
    }
    lk build bash -c "$(leftover)"
    LOAD_MAX=1000 lk measure true; rc=$?
    check "what a build leaves running does not keep the CPU lock (measure: $rc)" "[ $rc = 0 ]"
    lk gpu bash -c "$(leftover)"
    lk gpu true; rc=$?
    check "what a gpu run leaves running does not keep the GPU lock (gpu: $rc)" "[ $rc = 0 ]"
    LOAD_MAX=1000 lk measure true; rc=$?
    check "what a gpu run leaves running does not keep the CPU lock (measure: $rc)" "[ $rc = 0 ]"
    LOAD_MAX=1000 lk measure bash -c "$(leftover)"
    lk build true; rc=$?
    check "what a measurement leaves running does not keep the CPU lock (build: $rc)" "[ $rc = 0 ]"
    check "the leftovers were still running then" "[ \$(xargs -n1 kill -0 < '$CLAUDE_LOCK_DIR/leftovers' 2>&1 | wc -l) = 0 ] && [ \$(wc -l < '$CLAUDE_LOCK_DIR/leftovers') = 3 ]"
    touch "$T/left.go"
}

case_fd() {
    # A lock taken on a descriptor is listed under the flock that took it, gone by then: the holder is found by its open
    # file, and among the processes that have the file open (an older one first) it is the one whose descriptor holds it
    runs_as() { [ "$(tr '\0' ' ' 2>/dev/null < "/proc/$1/cmdline" | cut -d' ' -f1)" = "$2" ]; } # PID NAME
    ( exec 8> "$CLAUDE_LOCK_DIR/cpu.lock"; exec -a openonly sleep 60 ) & p1=$!
    wait_for "runs_as $p1 openonly"
    ( exec 8> "$CLAUDE_LOCK_DIR/cpu.lock"; flock -x 8; exec -a heldbyfd sleep 60 ) & p2=$!
    wait_for "runs_as $p2 heldbyfd"
    ( exec 8> "$CLAUDE_LOCK_DIR/cpu.lock"; flock -x 8; exec -a waitsbyfd sleep 0.1 ) &
    wait_for "[ \$(inkernel cpu waits WRITE) = 1 ]"
    check "a lock held on a descriptor is named by its holder" "only line 'cpu heldbyfd x +1 | gpu free'"
    check "status names a lock held on a descriptor by its holder's pid and level, not the kernel's command line" \
        "seen status 'HOLDS  exclusive medium pid [0-9]+ +heldbyfd' CPU"
    kill "$p2" "$p1"; wait
}

case_superblock() { # a lock file's key is the device of its file system's superblock, as findmnt gives it, not stat's
    # st_dev: btrfs gives each subvolume a device of its own, and no lock in a lock folder there was found. A findmnt
    # that names another device than stat's, and a /proc/locks that names a holder on it, stand for one
    local p
    mkdir -p "$T/bin"; : > "$T/cpu.lock"
    printf '#!/bin/sh\necho " 0:99 "\n' > "$T/bin/findmnt"; chmod +x "$T/bin/findmnt"
    ( exec -a sbholder sleep 60 ) & p=$!
    wait_for "[ \"\$(tr '\\0' ' ' < /proc/$p/cmdline 2>/dev/null)\" = 'sbholder 60 ' ]"
    printf '1: FLOCK  ADVISORY  WRITE %s 00:63:%s 0 EOF\n' "$p" "$(stat -c %i "$T/cpu.lock")" > "$T/locks"
    out=$(PATH="$T/bin:$PATH" LOCK_PROC_LOCKS="$T/locks" lk line 2>&1)
    check "a holder that /proc/locks names on the superblock's device (00:63, findmnt 0:99) is found: $out" \
        "[ \"\$out\" = 'cpu sbholder x | gpu free' ]"
    printf '#!/bin/sh\nexit 1\n' > "$T/bin/findmnt"
    out=$(PATH="$T/bin:$PATH" lk line 2>&1); rc=$?
    check "a findmnt that gives no device stops the call (exit $rc), named: $out" \
        "[ $rc = 2 ] && grep -q \"findmnt -no MAJ:MIN -T '$T' gave '', not the device\" <<<\"\$out\""
    kill "$p"; wait
}

case_linked() { # a lock file that links to another file system is keyed by that file system's device: cpu.lock and
    # gpu.lock linked into the build disk were keyed by the lock folder's, so status and line said "free" under a
    # holder and no build gave way to a measurement. findmnt here says 0:99 for the lock folder and 0:63 for the other
    local p
    mkdir -p "$T/bin" "$T/other"
    : > "$T/other/measure.lock"; rm -f "$T/cpu.lock"; ln -s "$T/other/measure.lock" "$T/cpu.lock"
    printf '#!/bin/sh\ncase "$*" in *"%s/other"*) echo " 0:63 " ;; *) echo " 0:99 " ;; esac\n' "$T" > "$T/bin/findmnt"
    chmod +x "$T/bin/findmnt"
    ( exec -a linkedholder sleep 60 ) & p=$!
    wait_for "[ \"\$(tr '\\0' ' ' < /proc/$p/cmdline 2>/dev/null)\" = 'linkedholder 60 ' ]"
    printf '1: FLOCK  ADVISORY  WRITE %s 00:3f:%s 0 EOF\n' "$p" "$(stat -L -c %i "$T/cpu.lock")" > "$T/locks"
    out=$(PATH="$T/bin:$PATH" LOCK_PROC_LOCKS="$T/locks" lk line 2>&1)
    check "a holder of a linked cpu.lock, on the device of the file it points to (0:63), is found: $out" \
        "[ \"\$out\" = 'cpu linkedholder x | gpu free' ]"
    printf '#!/bin/sh\ncase "$*" in *"%s/other"*) exit 1 ;; *) echo " 0:99 " ;; esac\n' "$T" > "$T/bin/findmnt"
    out=$(PATH="$T/bin:$PATH" LOCK_PROC_LOCKS="$T/locks" lk line 2>&1); rc=$?
    check "a findmnt that gives no device for the linked file stops the call (exit $rc), named: $out" \
        "[ $rc = 2 ] && grep -q \"findmnt -no MAJ:MIN -T '$T/other/measure.lock' (where $T/cpu.lock points) gave ''\" <<<\"\$out\""
    kill "$p"; wait
}

case_misread() { # a read of /proc/locks that misses a line hides no holder: the kernel gives it a page at a time, and a
    # lock that comes or goes moves the lines after it, so a held lock was missing from 1 read in 30230 beside a test
    # run (a measurement then saw its blocker gone and asked again too early). Here a fifo stands for /proc/locks, and
    # every second read of it misses the line of the GPU lock's holder
    local p f m k full
    : > "$T/gpu.lock"; mkfifo "$T/locks"
    ( exec -a missedholder sleep 60 ) & p=$!
    wait_for "[ \"\$(tr '\\0' ' ' < /proc/$p/cmdline 2>/dev/null)\" = 'missedholder 60 ' ]"
    m=$(findmnt -no MAJ:MIN -T "$T" | tr -d ' ')
    k=$(printf '%02x:%02x:%s' "${m%:*}" "${m#*:}" "$(stat -c %i "$T/gpu.lock")")
    full=$(printf '1: FLOCK  ADVISORY  WRITE 1 00:00:1 0 EOF\n2: FLOCK  ADVISORY  WRITE %s %s 0 EOF' "$p" "$k")
    (
        trap '' PIPE # a reader that closes as this one opens: the line was for nobody, and is written again
        i=1
        while :; do
            if [ $((i % 2)) = 1 ]; then echo "$full"; else echo "${full%%$'\n'*}"; fi 2>/dev/null > "$T/locks" && i=$((i + 1))
        done
    ) & f=$!
    out=$(LOCK_PROC_LOCKS="$T/locks" lk line 2>&1)
    check "line names a holder that one read of two misses: $out" "[ \"\$out\" = 'cpu free | gpu missedholder x' ]"
    kill "$f" "$p"; wait
}

case_comm() { # status and line name a holder that registered no label by the label of the lock.sh it runs under, its
    # parent read past its comm: a comm with a space ("my holder") moved awk's 4th field of /proc/PID/stat to the state
    printf '#!/bin/sh\nexec 9> "%s/gpu.lock"; flock -x 9; touch "%s/c"\nuntil [ -e "%s/c.go" ]; do sleep 0.05; done\n' \
        "$T" "$T" "$T" > "$T/my holder"
    chmod +x "$T/my holder"
    LOCK_LABEL="outer label" lk build "$T/my holder" &
    wait_for "[ -e '$T/c' ]"
    check "line names a holder whose comm has a space by the label of its lock.sh" \
        "only line 'cpu outer label | builds 1/3 | gpu outer label x'"
    check "status does too" "seen status 'HOLDS  exclusive medium pid [0-9]+ +outer label\$' GPU"
    go c; wait
}

case_refuse() {
    LOCK_PRIORITY=highest lk build touch "$T/ran" 2> "$T/err"; rc=$?
    check "LOCK_PRIORITY=highest is refused (exit $rc) and its command does not run" "[ $rc = 2 ] && [ ! -e '$T/ran' ]"
    check "the refusal names the value and the levels: $(cat "$T/err")" \
        "grep -qx \"lock.sh: LOCK_PRIORITY='highest' is not a level; the levels are urgent, high, medium, low\" '$T/err'"
    LOCK_PRIORITY= lk build touch "$T/ran" 2> "$T/err"; rc=$?
    check "an empty LOCK_PRIORITY is refused too (exit $rc): $(cat "$T/err")" "[ $rc = 2 ] && [ ! -e '$T/ran' ]"
    printf 'wtx lowest\n' > "$T/priorities"
    LOCK_LABEL="wtx a" lk build touch "$T/ran" 2> "$T/err"; rc=$?
    check "a priorities line with an unknown level is refused (exit $rc): $(cat "$T/err")" \
        "[ $rc = 2 ] && [ ! -e '$T/ran' ] &&
         grep -q \"priorities line 1: 'lowest' is not a level; the levels are urgent, high, medium, low\" '$T/err'"
    LOCK_PRIORITY=high LOCK_LABEL="wtx a" lk build touch "$T/ran"; rc=$?
    check "a set LOCK_PRIORITY beats the file, which it does not read (exit $rc)" "[ $rc = 0 ] && [ -e '$T/ran' ]"
}

case_low_measure() { # a low measurement that waits does not hold back a medium build
    lk build sh -c "$(hold_until h)" &
    wait_for "[ -e '$T/h' ]"
    LOCK_PRIORITY=low LOCK_LABEL="low measure" LOAD_MAX=1000 lk measure sh -c "$(stamp m)" &
    check "status lists the low measurement as yielding to the build, with its level" \
        "wait_for \"lk status | grep -qE '^  yields +exclusive +low +pid [0-9]+ +low measure'\""
    lk build sh -c "$(stamp b)"
    go h; wait
    check "a medium build does not wait for a low measurement that waits" "before b h.end"
    check "the low measurement runs once the builds are done" "before h.end m"
}

case_low_load() { # a low measurement that has the lock but waits for the load gives it to a medium build
    # The measurement runs until this case stops it: a lock it kept is never given, and the build ends with 124. It
    # has no timeout of its own: timeout passes a TERM on to its command and then to the whole group, and a bash that
    # gets the second one inside its EXIT trap dies there, its label and marks left (2 runs in 40)
    LOCK_PRIORITY=low LOAD_MAX=0 bash "$L" measure touch "$T/ran" & p=$!
    wait_for "[ \$(inkernel cpu HOLDS WRITE) = 1 ]"
    lk build true; rc=$?
    check "a low measurement waiting for the load gives the CPU lock to a medium build (exit $rc)" "[ $rc = 0 ]"
    kill "$p"; wait "$p"
    check "the low measurement did not run (the load never fell under LOAD_MAX=0)" "[ ! -e '$T/ran' ]"
}

case_runs() { # status says under a holder whether its command runs: holding the locks is not yet running it
    local out c cmd
    LOAD_MAX=0 LOCK_LABEL="the quiet wait" bash "$L" measure touch "$T/ran" & p=$!
    wait_for "out=\$(lk status 2>&1); grep -qE 'HOLDS +exclusive .*the quiet wait' <<<\"\$out\""
    check "a measurement that holds the CPU lock while it waits for quiet CPUs: no 'its command runs' under it" \
        "! grep -A1 'the quiet wait' <<<\"\$out\" | grep -q 'its command runs'"
    kill "$p"; wait "$p"
    LOCK_LABEL="the gpu one" lk gpu sh -c "$(hold_until g)" &
    wait_for "[ -e '$T/g' ]"
    wait_for "out=\$(lk status 2>&1); grep -qE 'its command runs since' <<<\"\$out\""
    c=$(grep -m1 -oE '^ +its command runs since [0-9]{2}:[0-9]{2}:[0-9]{2} \([0-9]+ s\), pid [0-9]+$' <<<"$out" | grep -oE '[0-9]+$')
    cmd=$([ -n "$c" ] && tr '\0' ' ' < "/proc/$c/cmdline")
    check "a gpu run whose command started: its command runs since HH:MM:SS (N s), pid $c, that command ($cmd)" \
        "[[ \$cmd == 'sh -c touch '* ]]"
    go g; wait
    lk build sh -c "$(hold_until b)" &
    wait_for "[ -e '$T/b' ]"
    wait_for "out=\$(lk status 2>&1); grep -qE 'its command runs since' <<<\"\$out\""
    c=$(grep -m1 -oE '^ +its command runs since [0-9]{2}:[0-9]{2}:[0-9]{2} \([0-9]+ s\), pid [0-9]+$' <<<"$out" | grep -oE '[0-9]+$')
    cmd=$([ -n "$c" ] && tr '\0' ' ' < "/proc/$c/cmdline")
    check "a build whose command started (its flock holds the lane): its command runs since HH:MM:SS, pid $c ($cmd)" \
        "[[ \$cmd == 'sh -c touch '* ]]"
    go b; wait
}

case_running() { # a holder is never preempted
    LOCK_PRIORITY=low LOAD_MAX=1000 lk measure sh -c "$(hold_until m)" &
    wait_for "[ -e '$T/m' ]"
    LOCK_PRIORITY=urgent lk build sh -c "$(stamp b)" &
    wait_for "[ \$(inkernel cpu waits READ) = 1 ]"
    go m; wait
    check "an urgent build waits for a low measurement that runs: a holder is never preempted" "before m.end b"
}

case_high_measure() { # a high measurement that waits goes before a medium build that asks after it
    lk build sh -c "$(hold_until h)" &
    wait_for "[ -e '$T/h' ]"
    LOCK_PRIORITY=high LOCK_LABEL="high measure" LOAD_MAX=1000 lk measure sh -c "$(stamp m); sleep 0.3" &
    wait_for "[ \$(inkernel cpu waits WRITE) = 1 ]"
    LOCK_LABEL="the late build" lk build sh -c "$(stamp b)" &
    wait_for "lk status | grep -q '^  yields .*the late build'"
    check "status shows the holder's level" "seen status '^  HOLDS +shared +medium +pid [0-9]+ '"
    check "status shows the waiting measurement's level" \
        "seen status '^  waits +exclusive +high +pid [0-9]+ +high measure'"
    check "status shows the yielding build's level" \
        "seen status '^  yields +shared +medium +pid [0-9]+ +the late build'"
    go h; wait
    check "a medium build yields to a high measurement that waits" "before m b"
}

case_equal() { # equal levels keep the rule from before levels
    LOCK_PRIORITY=low lk build sh -c "$(hold_until h)" &
    wait_for "[ -e '$T/h' ]"
    LOCK_PRIORITY=low LOAD_MAX=1000 lk measure sh -c "$(stamp m); sleep 0.3" &
    wait_for "[ \$(inkernel cpu waits WRITE) = 1 ]"
    LOCK_PRIORITY=low LOCK_LABEL="low late build" lk build sh -c "$(stamp b)" &
    wait_for "lk status | grep -qE '^  yields +shared +low .*low late build'"
    go h; wait
    check "equal levels as before: a low build yields to a low measurement that waits" "before m b"
}

tick() { local s; s=$(cat "/proc/$1/stat") && set -- ${s##*) } && echo "${20}"; } # PID: when it started (ticks)

case_fifo() { # exclusive requests of one level go in the order they asked: a later one gives the lock to the first
    mkdir -p "$T/prio"
    sleep 60 & a=$!
    printf 'exclusive medium %s asks\n' "$(tick $a)" > "$T/prio/$a.cpu" # a measurement that asked first and waits
    LOAD_MAX=1000 LOCK_LABEL="later measure" lk measure sh -c "$(stamp l)" &
    wait_for "is_state 'later measure' yields"
    check "a later measurement of the same level yields to the first, the lock free" "[ ! -e '$T/l' ]"
    kill $a; rm "$T/prio/$a.cpu"
    wait_for "[ -s '$T/l' ]"
    check "it runs once the first is gone" "[ -s '$T/l' ]"
    lk build sh -c "$(hold_until h)" &
    wait_for "[ -e '$T/h' ]"
    LOAD_MAX=1000 LOCK_LABEL="first measure" lk measure sh -c "$(stamp f)" &
    wait_for "[ \$(inkernel cpu waits WRITE) = 1 ]"
    sleep 60 & b=$!
    printf 'exclusive medium %s asks\n' "$(tick $b)" > "$T/prio/$b.cpu" # one of the same level that asked later
    go h
    wait_for "[ -s '$T/f' ]"
    check "the first measurement does not yield to a later one of its level" "[ -s '$T/f' ]"
    kill $b; rm "$T/prio/$b.cpu"; wait
}

case_urgent_reserved() { # urgent is the coordinator-build's and the watched game's (DraVee, 2026-12-03): any other
    # label that asks it, by LOCK_PRIORITY or the file, runs at high and says so
    printf 'agent x urgent\n' > "$T/priorities"
    LOCK_LABEL="agent x build" lk build true 2> "$T/e1"; rc=$?
    check "a file's urgent for another label runs at high, said (exit $rc): $(cat "$T/e1")" \
        "[ $rc = 0 ] && grep -q \"urgent is the coordinator-build's and the watched game's; 'agent x build' runs at high\" '$T/e1'"
    LOCK_PRIORITY=urgent LOCK_LABEL="someone" lk build true 2> "$T/e2"; rc=$?
    check "LOCK_PRIORITY=urgent for another label runs at high, said (exit $rc)" \
        "[ $rc = 0 ] && grep -q \"'someone' runs at high\" '$T/e2'"
    LOCK_PRIORITY=urgent LOCK_LABEL="coordinator-build x" lk build true 2> "$T/e3"; rc=$?
    check "a coordinator-build keeps urgent, nothing said (exit $rc)" "[ $rc = 0 ] && ! grep -q 'runs at high' '$T/e3'"
    LOCK_PRIORITY=urgent LOCK_LABEL="a person watches: x" lk build true 2> "$T/e4"; rc=$?
    check "the watched game's label keeps urgent (exit $rc)" "[ $rc = 0 ] && ! grep -q 'runs at high' '$T/e4'"
    rm -f "$T/priorities"
}

case_file() { # the priorities file gives a level by label; LOCK_PRIORITY beats it
    export LOCK_BUILD_SLOTS=4 # its four builds hold at once
    printf '# levels by label\nwtx low\nwtx urgent-thing high\n\n' > "$T/priorities"
    LOCK_LABEL="wtx fork: perf a" lk build sh -c "$(hold_until a)" &
    LOCK_LABEL="wtx urgent-thing b" lk build sh -c "$(hold_until b)" &
    LOCK_PRIORITY=urgent LOCK_LABEL="coordinator-build by env c" lk build sh -c "$(hold_until c)" &
    LOCK_LABEL="other d" lk build sh -c "$(hold_until d)" &
    wait_for "[ -e '$T/a' ] && [ -e '$T/b' ] && [ -e '$T/c' ] && [ -e '$T/d' ]"
    check "the file gives its level to the labels a line starts (wtx: low)" \
        "seen status '^  HOLDS +shared +low +pid [0-9]+ +wtx fork: perf a'"
    check "the longest prefix wins (wtx urgent-thing: high)" \
        "seen status '^  HOLDS +shared +high +pid [0-9]+ +wtx urgent-thing b'"
    check "a set LOCK_PRIORITY beats the file (urgent, a coordinator-build)" \
        "seen status '^  HOLDS +shared +urgent +pid [0-9]+ +coordinator-build by env c'"
    check "a label no line starts is medium" "seen status '^  HOLDS +shared +medium +pid [0-9]+ +other d'"
    check "status lists the priorities file" \
        "lk status | grep -qx 'priorities: \"wtx\" low; \"wtx urgent-thing\" high'"
    go a; go b; go c; go d; wait
}

case_gpu() { # a high gpu run takes the GPU before a low one that asked first
    lk gpu sh -c "$(hold_until g)" &
    wait_for "[ -e '$T/g' ]"
    LOCK_PRIORITY=low LOCK_LABEL="low game" lk gpu sh -c "$(stamp low)" &
    wait_for "[ \$(inkernel gpu waits WRITE) = 1 ]"
    LOCK_PRIORITY=high LOCK_LABEL="high game" lk gpu sh -c "$(stamp high)" &
    wait_for "[ \$(inkernel gpu waits WRITE) = 2 ]"
    check "status shows the levels of the gpu runs that wait" \
        "seen status '^  waits +exclusive +low +pid [0-9]+ +low game' GPU &&
         seen status '^  waits +exclusive +high +pid [0-9]+ +high game' GPU"
    go g; wait
    check "a high gpu run takes the GPU before a low one that asked first" "before high low"
}

case_race() { # a low measurement the kernel woke with medium builds gives them the lock back
    LOAD_MAX=1000 lk measure sh -c "$(hold_until x)" &
    wait_for "[ -e '$T/x' ]"
    LOCK_PRIORITY=low LOAD_MAX=1000 lk measure sh -c "$(stamp low)" &
    wait_for "[ \$(inkernel cpu waits WRITE) = 1 ]"
    lk build sh -c "$(stamp b); sleep 0.3" &
    wait_for "[ \$(inkernel cpu waits READ) = 1 ]"
    go x; wait
    check "a medium build that waited with a low measurement runs before it" "before b low"
}

case_shared() { # shared requests never wait for each other
    lk build sh -c "$(hold_until h)" &
    wait_for "[ -e '$T/h' ]"
    LOCK_PRIORITY=low lk build sh -c "$(stamp b)"
    go h; wait
    check "a low build runs beside a medium one" "before b h.end"
}

case_late() { # status names who waits also when it looks too late: a request waits with a flock of one second after the
    # other, and on a busy machine the one that the kernel named is gone before status has looked at it. Status then left the
    # run out, or gave it another level and no label, with an error line. Here it reads the locks as they were before that
    # flock ended, three times
    local n p k m out gpu late=0 busy=0
    lk gpu sh -c "$(hold_until g)" &
    wait_for "[ -e '$T/g' ]"
    # the shared one first: behind a waiting exclusive one of its level it yields, and never stands in the kernel's queue
    LOCK_PRIORITY=low LOCK_LABEL="low test" lk gpu-shared sh -c "$(stamp shared)" &
    wait_for "[ \$(inkernel gpu waits READ) = 1 ]"
    LOCK_PRIORITY=low LOCK_LABEL="low game" lk gpu sh -c "$(stamp low)" &
    m=$(findmnt -no MAJ:MIN -T "$T" | tr -d ' ')
    k=$(printf '%02x:%02x:%s' "${m%:*}" "${m#*:}" "$(stat -L -c %i "$T/gpu.lock")")
    for n in 1 2 3; do
        wait_for "cat /proc/locks > '$T/locks'; [ \"\$(awk -v k='$k' '\$2 == \"->\" && \$7 == k { print \$5 }' '$T/locks' | sort | paste -sd' ')\" = 'READ WRITE' ]"
        for p in $(awk -v k="$k" '$2 == "->" && $7 == k { print $6 }' "$T/locks"); do wait_for "[ ! -e /proc/$p ]"; done
        out=$(LOCK_PROC_LOCKS="$T/locks" lk status 2>&1)
        gpu=$(awk '$0 == "GPU:" { on = 1; next } /^[^ ]/ { on = 0 } on' <<< "$out")
        if [ "$(grep -cE '^  waits ' <<< "$gpu")" = 2 ] && grep -qE '^  waits +exclusive +low +pid [0-9]+ +low game$' <<< "$gpu" &&
            grep -qE '^  waits +shared +low +pid [0-9]+ +low test$' <<< "$gpu" && ! grep -q 'No such file' <<< "$out"; then late=$((late + 1))
        else echo "status, look $n:"; echo "$out" | sed -n '1,/^Build slots/p'; fi
        out=$(LOCK_PROC_LOCKS="$T/locks" lk busy 2>&1)
        if [ "$(grep -c 'gpu waits: ' <<< "$out")" = 1 ] && grep -qx 'gpu waits: low game' <<< "$out" && ! grep -q 'No such file' <<< "$out"; then busy=$((busy + 1))
        else echo "busy, look $n:"; echo "$out"; fi
    done
    check "status names the runs that wait for the GPU though their flock is gone ($late of 3)" "[ $late = 3 ]"
    check "busy names the one that wants it alone, and nothing without a name ($busy of 3)" "[ $busy = 3 ]"
    go g; wait
}

case_gpu_shared() { # correctness runs share the GPU; an exclusive gpu run waits for them and they for it
    lk gpu-shared sh -c "$(hold_until s1)" &
    wait_for "[ -e '$T/s1' ]"
    lk gpu-shared sh -c "$(stamp s1b)"
    check "status shows the GPU held shared" "seen status 'HOLDS  shared' GPU"
    lk gpu sh -c "$(stamp x)" &
    wait_for "[ \$(inkernel gpu waits WRITE) = 1 ]"
    go s1; wait
    check "a second gpu-shared run does not wait for the first" "before s1b s1.end"
    check "a gpu run waits for the gpu-shared one that holds the GPU" "before s1.end x"
    lk gpu sh -c "$(hold_until x2)" &
    wait_for "[ -e '$T/x2' ]"
    lk gpu-shared sh -c "$(stamp s2)" &
    wait_for "[ \$(inkernel gpu waits READ) = 1 ]"
    go x2; wait
    check "a gpu-shared run waits for the gpu run that holds the GPU" "before x2.end s2"
    lk gpu-shared sh -c "$(hold_until s3)" &
    wait_for "[ -e '$T/s3' ]"
    lk gpu sh -c "$(stamp x3)" &
    wait_for "[ \$(inkernel gpu waits WRITE) = 1 ]"
    lk gpu-shared sh -c "$(stamp s4)" &
    seen status '^  yields +shared +medium ' GPU # the whole GPU section: the holder has lines under it (its command, its jobs)
    go s3; wait
    check "a gpu-shared run gives way to a gpu run that waits, as a build does to a measurement" "before x3 s4"
}

case_gpu_kill() { # the lock.sh of a gpu, gpu-measure or measure run, which holds the locks, passes a TERM, INT or HUP it
    # gets on to its command, and keeps the locks until the command has ended: a game told to end saves and quits, and
    # nothing takes the GPU or the CPUs while it does. The command here notes the signal and runs on until its go file
    local mode sig n other tp rc cp
    for mode in "gpu TERM gt gpu" "gpu INT gi gpu" "gpu-measure HUP gm gpu" "measure INT mi build"; do
        set -- $mode; mode=$1 sig=$2 n=$3 other=$4
        # env: a job started with & has INT ignored, and a shell cannot trap a signal ignored when it started
        LOAD_MAX=1000 env --default-signal=INT timeout 30 bash "$L" "$mode" sh -c "trap 'touch $T/$n.got' $sig; $(hold_until "$n")" & tp=$!
        wait_for "[ -e '$T/$n' ]"
        pkill -"$sig" -P "$tp"
        check "$mode: its command gets the $sig sent to its lock.sh" "wait_for \"[ -e '$T/$n.got' ]\""
        lk "$other" sh -c "$(stamp "$n.b")" &
        if [ "$other" = gpu ]; then wait_for "[ \$(inkernel gpu waits WRITE) = 1 ]"; else wait_for "[ \$(inkernel cpu waits READ) = 1 ]"; fi
        go "$n"; wait "$tp"; rc=$?; wait
        check "$mode: a $other run waits for the command that got $sig to end, and the exit status is its (exit $rc)" \
            "[ $rc = 0 ] && before $n.end $n.b"
    done
    LOAD_MAX=1000 timeout 30 bash "$L" measure sh -c "echo \$\$ > '$T/cmd.pid'; exec sleep 30" & tp=$!
    wait_for "[ -s '$T/cmd.pid' ]"; cp=$(cat "$T/cmd.pid")
    pkill -TERM -P "$tp"; wait "$tp"; rc=$?
    check "measure: a command that does not catch TERM ends with it, and so does its lock.sh (exit $rc)" \
        "[ $rc = 143 ] && ! kill -0 $cp 2>/dev/null"
    kill "$cp" 2>/dev/null
}

case_stale() { # a mark left by a request that was killed holds nobody back, even once its pid is another's
    mkdir -p "$T/prio"
    printf 'exclusive urgent 1 asks\n' > "$T/prio/$$.cpu" # this shell is alive, but did not start at tick 1
    check "the mark of an urgent measurement that is gone is there" "[ -s '$T/prio/$$.cpu' ]"
    lk build sh -c "$(stamp b)"; rc=$?
    check "a build does not yield to it (exit $rc)" "[ $rc = 0 ] && [ -s '$T/b' ]"
    rm "$T/prio/$$.cpu"
}

case_board() {
    export LOAD_MAX=1000
    LOCK_LABEL="asuto build" lkl build sh -c "$(hold_until anchor)" &
    wait_for "[ -e '$T/anchor' ]"
    LOCK_LABEL="gena measure" lkl measure true &
    wait_for "is_state 'gena measure' asks"
    mkdir "$T/archive"
    printf '{"archive":"%s","hosts":{"remote":{"os":"FreeBSD"},"ci":{"github":{}}}}' "$T/archive" > "$T/hosts.json"
    printf '{"pid":%d,"hosts":{"ci":2}}' "$BASHPID" > "$T/archive/.slot-1.json"
    SHARED_TEST_HOSTS="$T/hosts.json" lk status --json > "$T/snapshot"
    python3 - "$T/snapshot" <<'PY'
import json
import sys

data = json.load(open(sys.argv[1]))
assert all(k in data for k in ('sampled', 'cpu', 'memory', 'gpu'))
run, = [r for r in data['jobs'] if r['running']]
wait, = [r for r in data['jobs'] if not r['running']]
assert data['other']['GitHub'] and not data['other']['FreeBSD server']
assert 0 < run['since'] <= wait['since'] <= data['sampled']
assert run['kind'].startswith('slot ') and run['since'] and run['label'] == 'asuto build'
assert wait['reason'] and wait['since'] and wait['label'] == 'gena measure'
PY
    check "local JSON has one build, one waiter and resource readings" "[ $? = 0 ]"
    go anchor
    wait
}

case_busy() { # busy says what a background job waits for: a measurement or a game, held or waiting; never a build.
    # Each step waits for the kernel's view of the locks (/proc/locks), not for a time, and each holder runs until
    # the file that lets it go appears: on a loaded machine lock.sh takes more than a fixed sleep to get anywhere
    out=$(lk busy); rc=$?
    check "busy with nobody there exits 1 and says nothing (exit $rc: $out)" "[ $rc = 1 ] && [ -z \"\$out\" ]"
    until_go() { echo "until [ -e '$T/$1' ]; do sleep 0.05; done"; }
    lk build bash -c "$(until_go go1)" &
    LOCK_LABEL="a gpu-shared check" lk gpu-shared bash -c "$(until_go go1)" &
    wait_for "[ \$(inkernel cpu HOLDS READ) = 2 ] && [ \$(inkernel gpu HOLDS READ) = 1 ]"
    lk busy > /dev/null; rc=$?
    check "a build and a gpu-shared run keep nothing (exit $rc)" "[ $rc = 1 ]"
    LOCK_LABEL="the timing" LOAD_MAX=1000 lk measure bash -c "$(until_go go2)" &
    wait_for "[ \$(inkernel cpu waits WRITE) = 1 ]"
    check "a measurement that waits for a build is said" "seen busy '^measure waits: the timing\$'"
    touch "$T/go1"
    wait_for "[ \$(inkernel cpu HOLDS WRITE) = 1 ]"
    check "a measurement that holds is said" "seen busy '^measure holds: the timing\$'"
    touch "$T/go2"; wait
    LOCK_LABEL="the game" lk gpu bash -c "$(until_go go3)" &
    wait_for "[ \$(inkernel gpu HOLDS WRITE) = 1 ]"
    check "a game on the GPU is said, not its shared CPU lock" "only busy 'gpu holds: the game' && lk busy >/dev/null"
    touch "$T/go3"; wait
}

case_wait_free() { # wait-free returns at once when nothing keeps the machine, and after its minutes when something does
    lk wait-free 1; rc=$?
    check "wait-free on a free machine returns 0 at once (exit $rc)" "[ $rc = 0 ]"
    LOCK_LABEL="a game" lk notice 5
    err=$(LOCK_LABEL=agent LOCK_WAIT_STEP=0.1 lk wait-free 0 2>&1 >/dev/null); rc=$?
    check "wait-free 0 while busy gives up with 3 and says what keeps it (exit $rc)" \
        "[ $rc = 3 ] && grep -q 'still busy after 0 min' <<<\"\$err\" && grep -q 'notice until .* a game' <<<\"\$err\""
    LOCK_LABEL="a game" lk notice 0
    err=$(lk wait-free soon 2>&1); rc=$?
    check "wait-free refuses minutes that are no number (exit $rc)" "[ $rc = 2 ] && grep -q \"not 'soon'\" <<<\"\$err\""
}

case_notice() { # a notice stands until it expires or is taken back; busy counts it, but not the caller's own
    LOCK_LABEL="live profiling" lk notice 30; rc=$?
    out=$(lk busy); b=$?
    check "a notice posted is said by busy until its time (exit $rc, busy $b: $out)" \
        "[ $rc = 0 ] && [ $b = 0 ] && grep -qE '^notice until [0-9]{2}:[0-9]{2}:[0-9]{2} live profiling\$' <<<\"\$out\""
    LOCK_LABEL="live profiling" lk busy > /dev/null; b=$?
    check "busy leaves out the caller's own notice (exit $b)" "[ $b = 1 ]"
    check "status lists the notice" "lk status | grep -qE '^notices: [0-9]{2}:[0-9]{2}:[0-9]{2} live profiling\$'"
    LOCK_LABEL="live profiling" lk notice 0
    lk busy > /dev/null; b=$?
    check "a notice taken back is gone (busy $b)" "[ $b = 1 ] && [ -z \"\$(ls '$T/notices')\" ]"
    printf '%s old one\n' "$(( $(date +%s) - 5 ))" > "$T/notices/0123456789abcdef"
    lk busy > /dev/null; b=$?
    check "an expired notice counts for nothing and is removed (busy $b)" "[ $b = 1 ] && [ ! -e '$T/notices/0123456789abcdef' ]"
    lk notice 5 2> "$T/err"; rc=$?
    check "a notice without LOCK_LABEL is refused (exit $rc): $(cat "$T/err")" "[ $rc = 2 ] && grep -q 'needs LOCK_LABEL' '$T/err'"
    LOCK_LABEL=x lk notice soon 2> "$T/err"; rc=$?
    check "a notice of no whole minutes is refused (exit $rc): $(cat "$T/err")" "[ $rc = 2 ] && grep -q \"not 'soon'\" '$T/err'"
}

case_hold() { # hold keeps the CPU lock shared for another process until it ends, and says when it has it. The order
    # of events is read from the times each one wrote, and every holder runs until its file appears
    bash -c "until [ -e '$T/go' ]; do sleep 0.05; done; $(stamp ended)" & sp=$!
    LOCK_PRIORITY=low LOCK_LABEL="zfs pull" lk hold --pid "$sp" > "$T/hold.out" & hp=$!
    wait_for "grep -qxs held '$T/hold.out'"
    check "status shows the hold as a low shared holder" "seen status 'HOLDS  shared    low .*zfs pull' CPU"
    LOAD_MAX=1000 lk measure bash -c "$(stamp m)" & mp=$!
    wait_for "[ \$(inkernel cpu waits WRITE) = 1 ]"
    touch "$T/go"; wait "$hp"; rc=$?; wait "$mp"
    check "a measurement waits for the process held for to end (hold exit $rc)" "[ $rc = 0 ] && before ended m"
    LOAD_MAX=1000 lk measure bash -c "until [ -e '$T/go2' ]; do sleep 0.05; done; $(stamp mend)" &
    wait_for "[ \$(inkernel cpu HOLDS WRITE) = 1 ]"
    sleep 30 & sp=$!
    LOCK_PRIORITY=low LOCK_LABEL="zfs pull" lk hold --pid "$sp" | { read -r l; echo "$l" > "$T/held.line"; date +%s.%N > "$T/held"; cat > /dev/null; } &
    wait_for "[ \$(inkernel cpu waits READ) = 1 ]"
    touch "$T/go2"
    wait_for "[ -s '$T/held' ]"
    check "a hold waits for a measurement that holds, then says held ($(cat "$T/held.line"))" "before mend held && grep -qx held '$T/held.line'"
    kill "$sp"; wait
    lk hold --pid 999999999 2> "$T/err"; rc=$?
    check "a hold for no process is refused (exit $rc): $(cat "$T/err")" "[ $rc = 2 ] && grep -q 'no such process' '$T/err'"
    lk hold > /dev/null 2>&1; rc=$?
    check "a hold without --pid is refused (exit $rc)" "[ $rc = 2 ]"
}

case_line_priority() {
    export LOAD_MAX=1000
    LOCK_LABEL=anchor lkl build sh -c "$(hold_until anchor)" &
    wait_for "[ -e '$T/anchor' ]"
    LOCK_PATIENCE=0 LOCK_LABEL=early LOCK_PRIORITY=low lkl measure sh -c "$(stamp low)" &
    defers_by early
    LOCK_LABEL=fill LOCK_PRIORITY=low lkl build sh -c "$(hold_until fill)" &
    wait_for "[ -e '$T/fill' ]"
    go anchor
    wait_for "is_state early asks"
    LOCK_PRIORITY=urgent LOCK_LABEL=coordinator-build-landing lkl build sh -c "$(stamp landing)" &
    check "an urgent build passes a low measurement during the drain" \
        "wait_for \"[ -s '$T/landing' ]\" && [ ! -e '$T/fill.end' ]"
    go fill
    wait

    LOCK_LABEL=anchor2 lkl build sh -c "$(hold_until anchor2)" &
    wait_for "[ -e '$T/anchor2' ]"
    LOCK_PATIENCE=0 LOCK_LABEL=early2 LOCK_PRIORITY=low lkl measure sh -c "$(stamp low2)" &
    defers_by early2
    LOCK_PRIORITY=urgent LOCK_LABEL=coordinator-build-newer lkl measure sh -c "$(stamp urgent)" &
    wait_for "is_state coordinator-build-newer defers"
    go anchor2
    wait
    check "a newer urgent measurement beats the low one" "before urgent low2"
}

case_line_load() {
    local one two
    export LOAD_MAX=0 LOCK_LOAD_WAIT=0.02
    LOCK_LABEL=anchor lkl build sh -c "$(hold_until anchor)" &
    wait_for "[ -e '$T/anchor' ]"
    LOCK_PATIENCE=0 LOCK_LABEL=one bash "$L" measure touch "$T/ran" 2>"$T/one.log" & one=$!
    defers_by one
    LOCK_LABEL=two bash "$L" measure touch "$T/ran" 2>"$T/two.log" & two=$!
    wait_for "is_state two defers"
    go anchor
    wait_for "[ \$(inkernel cpu HOLDS WRITE) = 1 ]"
    # Keep the second snapshot visible across the handoff, independent of scheduling.
    kill -STOP "$two"
    LOCK_PRIORITY=low LOCK_LABEL=queued lkl build sh -c "cat '$T/one.log' '$T/two.log' > '$T/entry'; $(stamp build-start)" &
    check "a load timeout lets a build in despite the other waiting measurement" \
        "wait_for \"[ -s '$T/build-start' ]\" && [ \$(grep -c 'stayed busy' '$T/entry') = 1 ] && [ ! -e '$T/ran' ]"
    kill "$one" "$two"
    kill -CONT "$two" 2>/dev/null || :
    wait
}

case_measure_line() {
    export LOAD_MAX=1000 LOCK_RETRY=30
    LOCK_LABEL=anchor lkl build sh -c "$(hold_until anchor)" &
    wait_for "[ -e '$T/anchor' ]"
    LOCK_PATIENCE=30 LOCK_LABEL=first lkl measure sh -c "$(stamp m1)" &
    wait_for "is_state first asks"
    # One deadline releases both the older waiter and a later arrival.
    LOCK_PATIENCE=0 LOCK_LABEL=second lkl gpu-measure sh -c "$(stamp m2)" &
    wait_for "is_state second defers"
    LOCK_PATIENCE=30 LOCK_LABEL=third lkl gpu-measure sh -c "$(stamp m3)" &
    check "both peers share the expired wait" "wait_for \"is_state first defers && is_state third defers\""
    LOCK_LABEL=fill1 lkl build sh -c "$(hold_until fill1)" &
    LOCK_LABEL=fill2 lkl build sh -c "$(stamp fill2)" &
    check "both builds start beside the original holder despite three measurements" \
        "wait_for \"[ -e '$T/fill1' ] && [ -s '$T/fill2' ]\""
    check "status names the common blocker and all three measurements" \
        "seen status '3 measurements waiting for anchor to finish; builds continue'"
    go anchor
    wait_for "is_state first asks"
    LOCK_LABEL=late lkl build sh -c "$(stamp late)" &
    check "the queue closes while the admitted build drains" \
        "wait_for \"is_state late yields\" && [ ! -e '$T/late' ]"
    go fill1
    wait
    check "the first measurement goes first" "before fill1.end m1 && before m1 m2 && before m2 m3 && before m1 late"
}

case_patience() { # an exclusive wait that shared holders keep out past LOCK_PATIENCE defers: the builds stop giving way
    # to it, status says so with the values, and it gets in once the holders leave, without asking again first. It
    # runs under a locale with a decimal comma when there is one, as some sessions do
    local loc=C pmin
    locale -a 2>/dev/null | grep -qx 'pt_BR.utf8' && loc=pt_BR.utf8
    patience_for
    LOCK_LABEL="the long holder" lkl build sh -c "$(hold_until h)" &
    wait_for "[ -e '$T/h' ]"
    LC_ALL=$loc LOCK_PATIENCE=$pmin LOCK_RETRY=30 LOCK_LABEL="the timing" LOAD_MAX=1000 lkl measure sh -c "$(stamp m)" &
    wait_for "is_state 'the timing' asks"
    LOCK_LABEL="the early build" lkl build sh -c "$(stamp b0)" & # it lives through the patience
    check "a build gives way to it while its LOCK_PATIENCE=$pmin min lasts" \
        "wait_for \"is_state 'the early build' yields\" && is_state 'the timing' asks && [ ! -e '$T/b0' ]"
    check "it defers once its LOCK_PATIENCE runs out (LC_ALL=$loc)" "defers_by 'the timing'"
    check "the build that gave way runs then, while the holder still holds" "wait_for \"[ -s '$T/b0' ]\" && [ ! -e '$T/h.end' ]"
    check "status lists it once, as deferring, with its deadline and blocker" \
        "seen_all status '^  defers +exclusive +medium +pid [0-9]+ +the timing\$' \
            '^ +waiting since [0-9]{2}:[0-9]{2}:[0-9]{2} \([0-9]+ (s|min)\), deferred at [0-9]{2}:[0-9]{2}:[0-9]{2} \(LOCK_PATIENCE=$pmin min\): shared requests no longer give way to it\$' \
            '^ +kept out by pid [0-9]+ \(the long holder\), holding since [0-9]{2}:[0-9]{2}:[0-9]{2} \([0-9]+ (s|min)\)\$' \
            '^ +new builds stop entering once the original holders leave\$' \
            '^ +it gets the lock as soon as the CPU lock is free\$' && ! lk status | grep -q 'waits .*the timing'"
    check "busy says the measurement defers" "seen busy '^measure defers: the timing\$'"
    LOCK_LABEL="the new build" lk build sh -c "$(stamp b1)"; rc=$?
    check "a new build runs at once (exit $rc)" "[ $rc = 0 ] && [ -s '$T/b1' ] && [ ! -e '$T/h.end' ]"
    go h
    check "it gets in once the holder leaves, LOCK_RETRY=30 min before it would ask again" "wait_for \"[ -s '$T/m' ]\""
    wait
    check "it ran after the holder" "before h.end m"
}

case_retry() { # LOCK_RETRY cannot extend the admission window or start another one.
    local pmin first
    patience_for
    LOCK_LABEL="the blocker" lkl build sh -c "$(hold_until h)" &
    wait_for "[ -e '$T/h' ]"
    LOCK_PATIENCE=$pmin LOCK_RETRY=0.01 LOCK_LABEL="the timing" LOAD_MAX=1000 lkl measure sh -c "$(stamp m)" &
    defers_by 'the timing'
    first=$(xfield 7)
    LOCK_LABEL="the later build" lkl build sh -c "$(hold_until b1)" &
    wait_for "[ -e '$T/b1' ]"
    wait_for "past $first 1600" # 0.01 min plus one polling interval
    lk build sh -c "$(stamp b2)"; rc=$?
    check "past LOCK_RETRY=0.01 min, with the blocker holding, it still defers: a new build runs at once (exit $rc)" \
        "[ $rc = 0 ] && [ -s '$T/b2' ] && [ ! -e '$T/h.end' ] && is_state 'the timing' defers && [ \"\$(xfield 7)\" = '$first' ]"
    go h
    check "once the blocker is gone the measure drains the backfill" "wait_for \"is_state 'the timing' asks\""
    LOCK_LABEL="the late build" lkl build sh -c "$(stamp b3)" &
    check "a new build gives way to it again" "wait_for \"is_state 'the late build' yields\""
    wait_for "past $(( $(xfield 6) + $(xfield 9) )) 1000"
    check "no second deferral behind a backfill build" \
        "is_state 'the timing' asks && [ ! -e '$T/b3' ] && [ \"\$(xfield 7)\" = '$first' ]"
    go b1; wait
    check "it runs between the admitted and the late build" "before b1.end m && before m b3"
}

case_behind() { # behind an exclusive holder a wait keeps its place past LOCK_PATIENCE: nothing runs beside that one, and
    # builds let in would take the lock from it when that one ends
    LOAD_MAX=1000 lkl measure sh -c "$(hold_until x)" &
    wait_for "[ -e '$T/x' ]"
    LOCK_PATIENCE=0.02 LOCK_LABEL="the second timing" LOAD_MAX=1000 lkl measure sh -c "$(stamp m)" &
    wait_for "is_state 'the second timing' asks"
    wait_for "past $(( $(xfield 6) + $(xfield 9) )) 1000"
    LOCK_LABEL="the build" lkl build sh -c "$(stamp b)" &
    check "a second past LOCK_PATIENCE=0.02 min behind an exclusive holder it still asks, and a build gives way to it" \
        "wait_for \"is_state 'the build' yields\" && is_state 'the second timing' asks"
    check "status says it keeps its place" \
        "seen status '^ +waiting since [0-9:]+ \([0-9]+ (s|min)\); LOCK_PATIENCE=0.02 min ran out at [0-9:]+, and it keeps its place behind an exclusive holder\$'"
    go x; wait
    check "it gets in before the build" "before m b"
}

case_gpu_wait() { # a gpu run that waits for the GPU holds no CPU lock, so a measurement asked meanwhile goes first
    lk gpu sh -c "$(hold_until g)" &
    wait_for "[ -e '$T/g' ]"
    lk gpu sh -c "$(stamp b)" &
    wait_for "[ \$(inkernel gpu waits WRITE) = 1 ]"
    # one read can come while the second run still lets go of the CPU lock on its way to the GPU wait: wait for the
    # state, so that only a run that holds the CPU lock while it waits fails
    check "a gpu run that waits for the GPU holds no CPU lock (the one that runs holds it alone)" \
        "wait_for \"[ \\\$(inkernel cpu HOLDS READ) = 1 ]\""
    LOAD_MAX=1000 lk measure sh -c "$(stamp m)" &
    wait_for "[ \$(inkernel cpu waits WRITE) = 1 ]"
    go g; wait
    check "a measurement asked while a gpu run waited for the GPU runs before that gpu run" "before m b"
}

case_gpu_backoff() { # a gpu run that got the GPU while a gpu-measure run holds the CPU gives the GPU back: no deadlock
    flock -x "$T/gpu.lock" sh -c "$(hold_until h)" &
    wait_for "[ -e '$T/h' ]"
    LOAD_MAX=1000 lk gpu-measure sh -c "$(stamp gm)" &
    wait_for "[ \$(inkernel gpu waits WRITE) = 1 ]"
    GPU_CPU_WAIT=1 lk gpu sh -c "$(stamp x)" &
    wait_for "[ \$(inkernel gpu waits WRITE) = 2 ]"
    go h; wait
    check "the gpu-measure run and the gpu run both end, the gpu-measure one first" "before gm x"
    GPU_CPU_WAIT=soon lk gpu touch "$T/ran" 2> "$T/err"; rc=$?
    check "GPU_CPU_WAIT=soon is refused (exit $rc), naming the value: $(cat "$T/err")" \
        "[ $rc = 2 ] && [ ! -e '$T/ran' ] && grep -q 'GPU_CPU_WAIT=soon is not a whole number of seconds from 1' '$T/err'"
}

case_split_gpu_shared() { # with the CPUs split, a gpu-shared run that holds the GPU and waits for the builds' lock
    # gives the GPU back after GPU_CPU_WAIT seconds: a gpu-measure run holds that lock while it waits for the GPU, and
    # the two held each other for 6 minutes on 2026-11-23
    export LOCK_MEASURE_CPUS=0 LOCK_BUILD_CPUS=1
    flock -x "$T/build.lock" sh -c "$(hold_until hb)" &
    wait_for "[ -e '$T/hb' ]"
    GPU_CPU_WAIT=1 lk gpu-shared sh -c "$(stamp gs)" &
    wait_for "[ \$(inkernel gpu HOLDS READ) = 1 ]"
    flock -x -w 8 "$T/gpu.lock" touch "$T/gx"
    check "while the builds' lock is held, an exclusive GPU request gets the GPU from the waiting gpu-shared run" "[ -e '$T/gx' ]"
    go hb; wait
    check "the gpu-shared run ends once the builds' lock is free" "[ -e '$T/gs' ]"
}

case_minutes() { # LOCK_PATIENCE and LOCK_RETRY take whole or decimal minutes; any other value stops the call, named
    LOCK_PATIENCE=soon LOAD_MAX=1000 lk measure touch "$T/ran" 2> "$T/err"; rc=$?
    check "LOCK_PATIENCE=soon is refused (exit $rc) and its command does not run" "[ $rc = 2 ] && [ ! -e '$T/ran' ]"
    check "the refusal names the value given and the one unset gives: $(cat "$T/err")" \
        "grep -qx \"lock.sh: LOCK_PATIENCE='soon' is not a number of minutes from 0 to 999999 (such as 10 or 0.5); unset, it is 5\" '$T/err'"
    LOCK_RETRY=-1 lk build touch "$T/ran" 2> "$T/err"; rc=$?
    check "LOCK_RETRY=-1 is refused on a build too (exit $rc): $(cat "$T/err")" \
        "[ $rc = 2 ] && [ ! -e '$T/ran' ] && grep -qx \"lock.sh: LOCK_RETRY='-1' is not a number of minutes from 0 to 999999 (such as 10 or 0.5); unset, it is 15\" '$T/err'"
    LOCK_PATIENCE= lk hold --pid $$ 2> "$T/err"; rc=$?
    check "an empty LOCK_PATIENCE is refused on a hold (exit $rc): $(cat "$T/err")" \
        "[ $rc = 2 ] && grep -q \"^lock.sh: LOCK_PATIENCE='' is not a number of minutes\" '$T/err'"
    LOCK_PATIENCE=0.5 LOCK_RETRY=0 LOAD_MAX=1000 lk measure touch "$T/ran"; rc=$?
    check "decimal and zero minutes are taken (exit $rc)" "[ $rc = 0 ] && [ -e '$T/ran' ]"
}

case_split_whole() { # LOCK_WHOLE=1 (DraVee, 2026-12-05): a measurement that needs the whole machine waits for the build
    # that runs when it asks, keeps the builds that ask meanwhile out until it ends, and leaves no mark; a build inside a
    # build does not wait for it; any value but 1 or 0 is refused, named
    export LOCK_MEASURE_CPUS=0 LOCK_BUILD_CPUS=1
    lk build sh -c "$(hold_until bw)" &
    wait_for "[ -e '$T/bw' ]"
    LOCK_WHOLE=1 LOAD_MAX=1000 lk measure sh -c "$(stamp mw.start); $(hold_until mw)" &
    wait_for "[ \$(inkernel build waits WRITE) = 1 ]"
    check "a whole-machine measurement waits for the build that runs when it asks" "[ ! -e '$T/mw.start' ]"
    lk build sh -c "$(stamp b2)" &
    wait_for "[ \$(inkernel cpu waits READ) = 1 ]"
    go bw; wait_for "[ -e '$T/mw' ]"
    check "it starts once that build ends" "before bw.end mw.start"
    # inkernel is read again until it says 1: a read of /proc/locks can miss a line, and a request asks the kernel a
    # second at a time (so that a pause finds it out of the queue)
    check "a build that asks while it waits or runs waits for the CPU lock and does not start" \
        "wait_for \"[ \\\$(inkernel cpu waits READ) = 1 ]\" && [ ! -e '$T/b2' ]"
    go mw; wait
    check "that build runs once the measurement ends" "before mw.end b2"
    check "no whole-machine mark is left" "[ ! -e '$T/whole' ]"
    lk build sh -c "$(hold_until bo); LOCK_LABEL=inner timeout 20 bash '$L' build sh -c \"$(stamp bi)\"" &
    wait_for "[ -e '$T/bo' ]"
    LOCK_WHOLE=1 LOAD_MAX=1000 lk measure sh -c "$(stamp mo)" &
    wait_for "[ -s '$T/whole' ]"
    go bo; wait
    check "a build inside a build does not wait for a whole-machine measurement that waits for its outer one" \
        "[ -s '$T/bi' ] && before bi mo"
    LOCK_WHOLE=yes lk measure touch "$T/ran" 2> "$T/err"; rc=$?
    check "LOCK_WHOLE=yes is refused (exit $rc) and its command does not run: $(cat "$T/err")" \
        "[ $rc = 2 ] && [ ! -e '$T/ran' ] && grep -qx \"lock.sh: LOCK_WHOLE='yes' is not 1 or 0; unset, it is 0: a measurement runs beside the builds\" '$T/err'"
}

case_split() { # with the CPUs split a measurement runs beside the builds (DraVee, 2026-12-03, T748): it does not wait
    # for a running build, which it moves onto the builds' CPUs and gives every CPU back as it ends, and a build does not
    # wait for it; with no measurement a build takes every CPU, at LOCK_NICE (0 unset); a game still keeps a measurement
    # out; wrong CPU lists are refused, named
    export LOCK_MEASURE_CPUS=0 LOCK_BUILD_CPUS=1
    taskset -p $$ | sed 's/.*mask: //' > "$T/own"
    lk build sh -c "taskset -p \$\$ | sed 's/.*mask: //' > '$T/faff'"
    check "with no measurement a build takes every CPU its caller has: $(cat "$T/faff" 2>/dev/null), the caller $(cat "$T/own")" \
        "[ -s '$T/faff' ] && cmp -s '$T/faff' '$T/own'"
    lk build sh -c "$(hold_until bm)" &
    wait_for "[ -e '$T/bm' ]"
    LOAD_MAX=1000 lk measure sh -c "$(stamp mm)" &
    wait_for "[ -s '$T/mm' ]"
    go bm; wait
    check "a measurement runs beside the build that runs when it asks" "before mm bm.end"
    LOCK_LABEL="the widened build" lk build sh -c "$(hold_until bp); taskset -p \$\$ | sed 's/.*mask: //' > '$T/bpaff'; $(hold_until bq); taskset -p \$\$ | sed 's/.*mask: //' > '$T/bqaff'" &
    wait_for "[ -e '$T/bp' ]"
    LOAD_MAX=1000 lk measure sh -c "$(hold_until mp)" &
    wait_for "[ -e '$T/mp' ]"
    go bp; wait_for "[ -s '$T/bpaff' ]"
    check "a build running when a measurement starts moves onto the builds' CPU: $(cat "$T/bpaff" 2>/dev/null)" \
        "[ \"\$(cat '$T/bpaff')\" = 2 ]"
    # the lane widens as the measurement's lock.sh ends, which a loaded machine makes take more than a second
    go mp; wait_for "[ -e '$T/mp.end' ] && [ \"\$(aff 'the widened build')\" = 3 ]"; go bq; wait
    check "and gets every CPU of the split back once the measurement ends: $(cat "$T/bqaff" 2>/dev/null)" \
        "[ \"\$(cat '$T/bqaff')\" = 3 ]"
    LOAD_MAX=1000 lk measure sh -c "taskset -p \$\$ > '$T/maff'; $(hold_until m)" &
    wait_for "[ -e '$T/m' ]"
    lk build sh -c "ps -o ni= -p \$\$ > '$T/bni'; $(stamp b)" &
    seen status "Builds and tests \(CPUs 1, nice 0; measurements on CPUs 0\)"
    wait_for "[ -s '$T/b' ]"; go m; wait
    check "a build runs beside the measurement that holds the CPU lock" "before b m.end"
    check "the build ran at nice 0 (LOCK_NICE unset): $(tr -d ' ' < "$T/bni" 2>/dev/null)" "[ \"\$(tr -d ' ' < '$T/bni')\" = 0 ]"
    check "the measurement ran on its CPU only: $(cat "$T/maff" 2>/dev/null)" "grep -q 'mask: 1\$' '$T/maff'"
    lk build sh -c "$(stamp ck)"; rc=$?
    check "with no measurement a run that times nothing (a check, marked dirty) still goes beside other work (exit $rc)" \
        "[ $rc = 0 ] && [ -s '$T/ck' ]"
    lk gpu sh -c "$(hold_until g)" &
    wait_for "[ -e '$T/g' ]"
    LOAD_MAX=1000 lk measure sh -c "$(stamp m2)" &
    wait_for "[ \$(inkernel cpu waits WRITE) = 1 ]"
    go g; wait
    check "a measurement still waits for a game (gpu) to end" "before g.end m2"
    LOCK_MEASURE_CPUS=0-x lk build touch "$T/ran" 2> "$T/err"; rc=$?
    check "LOCK_MEASURE_CPUS=0-x is refused (exit $rc), named: $(cat "$T/err")" \
        "[ $rc = 2 ] && [ ! -e '$T/ran' ] && grep -qx \"lock.sh: LOCK_MEASURE_CPUS='0-x' is not a CPU list (such as 0-3,6-9); unset, no split\" '$T/err'"
    LOCK_MEASURE_CPUS=0 LOCK_BUILD_CPUS= lk build touch "$T/ran" 2> "$T/err"; rc=$?
    check "one CPU list set and the other empty is refused (exit $rc): $(cat "$T/err")" \
        "[ $rc = 2 ] && [ ! -e '$T/ran' ] && grep -q \"LOCK_MEASURE_CPUS='0' and LOCK_BUILD_CPUS='': both CPU lists, or both empty\" '$T/err'"
}





case_load_wait() { # with the CPUs split a measurement waits for the load on its own CPUs only, never for the builds'
    # lane, and says once that LOCK_DRAIN no longer acts; it gives the CPU lock back once LOCK_LOAD_WAIT passed with the
    # CPUs still busy: held without a bound, every build waited behind it. LOAD_MAX=0 is never met
    local p rc
    export LOCK_MEASURE_CPUS=0 LOCK_BUILD_CPUS=1
    lkl build sh -c "$(hold_until long)" &
    wait_for "[ -e '$T/long' ]"
    LOCK_DRAIN=5 LOCK_LOAD_WAIT=5 LOAD_MAX=0 bash "$L" measure touch "$T/ran" 2> "$T/derr" & p=$!
    wait_for "[ \$(inkernel cpu HOLDS WRITE) = 1 ]"
    lkl build sh -c "$(stamp beside)"
    check "with the load never under LOAD_MAX a build still starts beside it" "[ -s '$T/beside' ]"
    check "it never waits for the builds' lane, and says LOCK_DRAIN=5 no longer acts: $(grep -h LOCK_DRAIN "$T/derr" | head -n 1)" \
        "! grep -q 'builds and tests of the builds. lane' '$T/derr' && grep -q 'LOCK_DRAIN=5 has no effect since 2026-12-03' '$T/derr'"
    kill "$p"; wait "$p"; go long; wait
    export LOCK_MEASURE_CPUS= LOCK_BUILD_CPUS=
    # A child of the terminated split measurement can still hold its descriptor.
    # Drain it before counting writers, or the build can beat the new measurement.
    flock -w 15 -x "$T/cpu.lock" true || { echo "FAIL previous CPU writer did not drain"; return 1; }
    LOCK_LOAD_WAIT=0.02 LOAD_MAX=0 bash "$L" measure touch "$T/ran" 2> "$T/lerr" & p=$!
    wait_for "[ \$(inkernel cpu HOLDS WRITE) = 1 ]"
    timeout 15 bash "$L" build sh -c "$(stamp b)"; rc=$?
    check "a build behind it runs once LOCK_LOAD_WAIT=0.02 min passed (exit $rc)" "[ $rc = 0 ] && [ -s '$T/b' ]"
    check "the give-back names the busy CPUs and LOCK_LOAD_WAIT: $(grep -h 'stayed busy' "$T/lerr" | head -n 1)" \
        "grep -qE 'CPUs stayed busy \([0-9.]+, LOAD_MAX=0\) for LOCK_LOAD_WAIT=0.02 min: it gives the CPU lock back' '$T/lerr'"
    kill "$p"; wait "$p"
    check "the measurement did not run" "[ ! -e '$T/ran' ]"
    LOCK_LOAD_WAIT=x lk measure true 2> "$T/err"; rc=$?
    check "LOCK_LOAD_WAIT=x is refused (exit $rc), named: $(cat "$T/err")" \
        "[ $rc = 2 ] && grep -q \"LOCK_LOAD_WAIT='x' is not a number of minutes\" '$T/err'"
}

case_nice() { # a build runs at LOCK_NICE (0 unset) whatever the caller's niceness, with the CPUs split or not, and so
    # does a gpu-shared test with them split: nice -n adds to the caller's, so the step is the difference (a caller at -4
    # asks -n 4 for 0, -n 23 for 19). The caller's niceness here is a nice on PATH that says -4 with no arguments
    local mode want step
    mkdir -p "$T/bin"
    printf '#!/bin/sh\n[ $# = 0 ] && { echo -4; exit 0; }\necho "$*" > "%s/nice.args"\nshift 2\nexec "$@"\n' "$T" > "$T/bin/nice"
    chmod +x "$T/bin/nice"
    for want in unset 19; do
        if [ "$want" = unset ]; then unset LOCK_NICE; step=4; else export LOCK_NICE=$want; step=23; fi
        for mode in "none build" "split build" "split gpu-shared"; do
            set -- $mode
            if [ "$1" = split ]; then export LOCK_MEASURE_CPUS=0 LOCK_BUILD_CPUS=1; else export LOCK_MEASURE_CPUS= LOCK_BUILD_CPUS=; fi
            rm -f "$T/nice.args"
            PATH="$T/bin:$PATH" lk "$2" true
            check "LOCK_NICE $want, CPUs split: $1; from a caller at -4 a $2 runs under nice -n $step: $(cat "$T/nice.args" 2>/dev/null)" \
                "grep -q '^-n $step true\$' '$T/nice.args'"
        done
    done
    unset LOCK_NICE
    LOCK_NICE=x PATH="$T/bin:$PATH" lk build true 2> "$T/err"; rc=$?
    check "LOCK_NICE=x is refused (exit $rc), named: $(cat "$T/err")" \
        "[ $rc = 2 ] && grep -q \"LOCK_NICE='x' is not a niceness from 0 to 19; unset, builds run at 0\" '$T/err'"
    LOCK_NICE=20 PATH="$T/bin:$PATH" lk build true 2> "$T/err"; rc=$?
    check "LOCK_NICE=20 is refused (exit $rc)" "[ $rc = 2 ] && grep -q \"LOCK_NICE='20'\" '$T/err'"
    printf '#!/bin/sh\n[ $# = 0 ] && { echo 10; exit 0; }\necho "$*" > "%s/nice.args"\nshift 2\nexec "$@"\n' "$T" > "$T/bin/nice"
    rm -f "$T/nice.args"
    LOCK_NICE=0 PATH="$T/bin:$PATH" lk build true 2> "$T/err"
    check "below the caller's 10, LOCK_NICE=0 runs at 10 and says so: $(cat "$T/err")" \
        "grep -q '^-n 0 true\$' '$T/nice.args' && grep -q 'LOCK_NICE=0 is below this process.s niceness 10' '$T/err'"
    printf '#!/bin/sh\necho x\n' > "$T/bin/nice"
    PATH="$T/bin:$PATH" lk build true 2> "$T/err"; rc=$?
    check "a nice that gives no niceness stops the build (exit $rc), named: $(cat "$T/err")" \
        "[ $rc = 2 ] && grep -q \"nice gave 'x'\" '$T/err'"
}

case_nosplit() { # no CPU lists and no LOCK_SPLIT: no split (DraVee 2026-12-05), whatever the topology; a build runs
    # on every CPU the test has, and a LOCK_SPLIT other than topology stops the call, named
    env -u LOCK_MEASURE_CPUS -u LOCK_BUILD_CPUS -u LOCK_SPLIT bash "$L" status > "$T/st" 2>&1
    check "nosplit: status shows no builds' CPU list" "! grep -q 'Builds and tests (CPUs' '$T/st'"
    env -u LOCK_MEASURE_CPUS -u LOCK_BUILD_CPUS -u LOCK_SPLIT timeout 30 bash "$L" build sh -c "taskset -cp \$\$ > '$T/aff'" 2> "$T/err"; rc=$?
    check "nosplit: a build runs (exit $rc) on the test's CPUs: $(sed 's/.*: //' "$T/aff" 2>/dev/null) of $(taskset -cp $$ | sed 's/.*: //')" \
        "[ $rc = 0 ] && [ \"\$(sed 's/.*: //' '$T/aff')\" = \"\$(taskset -cp $$ | sed 's/.*: //')\" ]"
    env -u LOCK_MEASURE_CPUS -u LOCK_BUILD_CPUS LOCK_SPLIT=yes bash "$L" build touch "$T/ran" 2> "$T/err"; rc=$?
    check "nosplit: LOCK_SPLIT=yes is refused (exit $rc), named: $(cat "$T/err")" \
        "[ $rc = 2 ] && [ ! -e '$T/ran' ] && grep -q \"LOCK_SPLIT='yes' is not 'topology'\" '$T/err'"
}

case_badcpus() { # with LOCK_SPLIT=topology and no CPU lists, the topology's split leaves out the CPUs the lock folder's bad-cpus lists
    # (2026-11-26: a measurement the default put on the faulting core 2 died there); a wrong file stops the call, named
    local n
    n=$(lscpu -p=CORE 2>/dev/null | grep -v '^#' | sort -nu | grep -c .)
    if [ "$n" -lt 4 ]; then check "badcpus: under 4 cores no split, nothing to check" true; return; fi
    echo 0 > "$T/bad-cpus"
    env -u LOCK_MEASURE_CPUS -u LOCK_BUILD_CPUS LOCK_SPLIT=topology bash "$L" status > "$T/st" 2>&1
    line=$(grep -o 'Builds and tests (CPUs [^;]*; measurements on CPUs [^)]*' "$T/st")
    check "the split names neither list with CPU 0, which bad-cpus lists: $line" \
        "[ -n \"\$line\" ] && ! grep -qE '(CPUs |,)0(,|;|$)' <<< \"\$line\""
    echo '2;8' > "$T/bad-cpus"
    env -u LOCK_MEASURE_CPUS -u LOCK_BUILD_CPUS LOCK_SPLIT=topology bash "$L" build true 2> "$T/err"; rc=$?
    check "a bad-cpus that is no comma list stops the call (exit $rc), named: $(cat "$T/err")" \
        "[ $rc = 2 ] && grep -q \"bad-cpus holds '2;8', not a comma list\" '$T/err'"
    rm -f "$T/bad-cpus"
}

# The build slots: about 7 builds at once on 10 CPUs each crawled; at most LOCK_BUILD_SLOTS
# run, the others wait by level. The cases but slots_cpu run with the CPUs split, as this machine does
case_slots() { # with LOCK_BUILD_SLOTS=2 a third build waits until one of two ends; status says who holds and who waits,
    # with the level and since when; what a build leaves running keeps no slot
    export LOCK_MEASURE_CPUS=0 LOCK_BUILD_CPUS=1 LOCK_BUILD_SLOTS=2
    LOCK_LABEL="first holder" lk build sh -c "$(hold_until a)" &
    LOCK_LABEL="second holder" lk build sh -c "$(hold_until b)" &
    wait_for "[ -e '$T/a' ] && [ -e '$T/b' ]"
    LOCK_LABEL="the third build" lk build sh -c "$(stamp c)" &
    check "a third build waits for a slot while two builds hold them" "wait_for \"in_line 'the third build'\" && [ ! -e '$T/c' ]"
    check "status says 2 held, 0 free, 1 waiting, names each holder since when and the build that waits, its level and since when" \
        "seen_all status '^Build slots \(LOCK_BUILD_SLOTS=2\): 2 held, 0 free, 1 waiting\$' \
            '^  HOLDS +slot [12] +medium +pid [0-9]+ +first holder\$' '^  HOLDS +slot [12] +medium +pid [0-9]+ +second holder\$' \
            '^ +holding since [0-9]{2}:[0-9]{2}:[0-9]{2} \([0-9]+ (s|min)\)\$' \
            '^  waits +slot +medium +pid [0-9]+ +the third build\$' \
            '^ +waiting since [0-9]{2}:[0-9]{2}:[0-9]{2} \([0-9]+ (s|min)\), 1st in line\$'"
    check "busy says nothing for builds that hold or wait for a slot" "! lk busy > /dev/null"
    go a
    check "the third build runs once one of the two ends, the other still holding" "wait_for \"[ -s '$T/c' ]\" && [ ! -e '$T/b.end' ]"
    go b; wait
    LOCK_BUILD_SLOTS=1 lk build bash -c "(until [ -e '$T/left.go' ]; do sleep 0.05; done) > /dev/null 2>&1 & echo \$! > '$T/left.pid'"
    LOCK_BUILD_SLOTS=1 lk build true; rc=$?
    check "what a build leaves running keeps no slot: the next build with LOCK_BUILD_SLOTS=1 runs (exit $rc)" \
        "[ $rc = 0 ] && kill -0 \$(cat '$T/left.pid')"
    touch "$T/left.go"
}

case_line_slots() { # line shows the build slots while a build holds or waits for one (the builds' lane takes no CPU
    # lock with the CPUs split, and line said "cpu free" under five builds), and leaves them out when none does
    export LOCK_MEASURE_CPUS=0 LOCK_BUILD_CPUS=1 LOCK_BUILD_SLOTS=1
    LOCK_LABEL="the holder" lk build sh -c "$(hold_until h)" &
    wait_for "[ -e '$T/h' ]"
    out=$(lk line 2>&1)
    check "one build holding: $out" "[ \"\$out\" = 'cpu free | builds 1/1 | gpu free' ]"
    LOCK_LABEL="the waiter" lk build sh -c "$(stamp w)" &
    wait_for "in_line 'the waiter'"
    out=$(lk line 2>&1)
    check "and one waiting: $out" "[ \"\$out\" = 'cpu free | builds 1/1 +1 | gpu free' ]"
    go h; wait
    out=$(lk line 2>&1)
    check "none left: $out" "[ \"\$out\" = 'cpu free | gpu free' ]"
}

case_slots_prio() { # a high build that waits for a slot goes before a medium one that asked first
    export LOCK_MEASURE_CPUS=0 LOCK_BUILD_CPUS=1 LOCK_BUILD_SLOTS=1
    LOCK_LABEL="the holder" lk build sh -c "$(hold_until h)" &
    wait_for "[ -e '$T/h' ]"
    LOCK_LABEL="the medium build" lk build sh -c "$(stamp m)" &
    wait_for "in_line 'the medium build'"
    LOCK_PRIORITY=high LOCK_LABEL="the high build" lk build sh -c "$(stamp hi)" &
    check "status lists the high build 1st in line and the medium one, which asked first, behind it" \
        "seen_all status '^  waits +slot +high +pid [0-9]+ +the high build\$' '^  yields +slot +medium +pid [0-9]+ +the medium build\$' \
            ', 2nd in line\$'"
    go h; wait
    check "the high build runs before the medium one that asked first" "before hi m"
}

case_slots_kill() { # a holder killed with KILL frees its slot, and the mark a killed waiter left holds nobody back
    export LOCK_MEASURE_CPUS=0 LOCK_BUILD_CPUS=1 LOCK_BUILD_SLOTS=1
    # timeout leads a process group of its own: the KILL to it reaches its lock.sh, flock and command
    LOCK_LABEL="the holder" timeout 30 bash "$L" build sh -c "$(hold_until h)" & hp=$!
    wait_for "[ -e '$T/h' ]"
    LOCK_LABEL="the first waiter" timeout 30 bash "$L" build sh -c "$(stamp w1)" & wp=$!
    wait_for "in_line 'the first waiter'"
    LOCK_LABEL="the second waiter" lk build sh -c "$(stamp w2)" &
    wait_for "[ \"\$(slot_state 'the second waiter')\" = yields ]"
    kill -KILL -- -"$wp"; wait "$wp" 2> /dev/null
    check "the waiter killed with KILL left its mark behind" "[ -n \"\$(slot_state 'the first waiter')\" ]"
    kill -KILL -- -"$hp"; wait "$hp" 2> /dev/null
    check "the holder killed with KILL frees its slot: the second waiter runs, past the first one's mark" \
        "wait_for \"[ -s '$T/w2' ]\" && [ ! -e '$T/h.end' ] && [ ! -e '$T/w1' ]"
    wait
    lk status > /dev/null # it removes what the killed requests left
}

case_slots_lane() { # with the CPUs split a gpu-shared test takes a slot too; a lock.sh build that a build's command
    # runs takes none (waiting for one there would never end)
    export LOCK_MEASURE_CPUS=0 LOCK_BUILD_CPUS=1 LOCK_BUILD_SLOTS=1
    LOCK_LABEL="the holder" lk build sh -c "$(hold_until h)" &
    wait_for "[ -e '$T/h' ]"
    LOCK_LABEL="vk checks" lkl gpu-shared sh -c "$(stamp gs)" &
    check "a gpu-shared test waits for the slot a build holds" "wait_for \"in_line 'vk checks'\" && [ ! -e '$T/gs' ]"
    go h
    check "it gets the slot once the build ends" "wait_for \"[ -s '$T/gs' ]\" && before h.end gs"
    wait
    LOCK_LABEL="outer build" lk build bash "$L" build sh -c "$(stamp inner)"; rc=$?
    check "a lock.sh build inside a build that holds the only slot runs (exit $rc)" "[ $rc = 0 ] && [ -s '$T/inner' ]"
}

case_slots_hold() { # a hold takes no build slot: with the 3 slots full it is held at once, with the CPUs split and with
    # none. It guards root's zfs pull from measurements, and waiting in the slots' line left the pull unguarded
    local mode i
    for mode in split none; do
        if [ "$mode" = split ]; then export LOCK_MEASURE_CPUS=0 LOCK_BUILD_CPUS=1; else export LOCK_MEASURE_CPUS= LOCK_BUILD_CPUS=; fi
        for i in 1 2 3; do LOCK_LABEL="$mode build $i" lk build sh -c "$(hold_until "$mode$i")" & done
        wait_for "[ -e '$T/${mode}1' ] && [ -e '$T/${mode}2' ] && [ -e '$T/${mode}3' ]"
        LOCK_LABEL="$mode fourth build" lk build true &
        wait_for "in_line '$mode fourth build'"
        sleep 60 & sp=$!
        LOCK_LABEL="zfs pull" lk hold --pid "$sp" > "$T/held.$mode" &
        check "CPUs split: $mode; with the 3 slots full (a fourth build waits for one) a hold is held at once" \
            "wait_for \"grep -qx held '$T/held.$mode'\" && in_line '$mode fourth build'"
        kill "$sp"; go "${mode}1"; go "${mode}2"; go "${mode}3"; wait
    done
}

case_slots_measure() { # a measurement that asks while a build waits for a slot runs before that build once the holder
    # ends: no slot is taken while a measurement holds the CPU lock
    export LOCK_MEASURE_CPUS=0 LOCK_BUILD_CPUS=1 LOCK_BUILD_SLOTS=1
    LOCK_LABEL="the holder" lkl build sh -c "$(hold_until h)" &
    wait_for "[ -e '$T/h' ]"
    LOCK_LABEL="the waiting build" lkl build sh -c "$(stamp b)" &
    wait_for "in_line 'the waiting build'"
    # the measurement holds until let go: status has to see it hold, and a loaded machine took longer than its command
    LOCK_DRAIN=5 LOAD_MAX=1000 lkl measure sh -c "$(stamp m); $(hold_until mh)" 2> /dev/null &
    wait_for "[ \$(inkernel cpu HOLDS WRITE) = 1 ]"
    check "status says no slot is taken while the measurement holds the CPU lock" \
        "seen status '^ +none takes a slot while the measurement holds the CPU lock\$'"
    # the holder goes once the measurement's command runs: before that, it may still be sampling its CPUs (1 s)
    wait_for "[ -s '$T/m' ]"; go h; go mh; wait
    check "the measurement runs before the build that waited for a slot" "before m b"
}

case_slots_cpu() { # with no CPUs split the slots count the builds that take the CPU lock shared: a third waits for one of
    # two to end, holding no CPU lock, and a measurement that asks meanwhile still goes before a build that waits
    export LOCK_BUILD_SLOTS=2
    LOCK_LABEL="first holder" lk build sh -c "$(hold_until a)" &
    LOCK_LABEL="second holder" lk build sh -c "$(hold_until b)" &
    wait_for "[ -e '$T/a' ] && [ -e '$T/b' ] && [ \$(inkernel cpu HOLDS READ) = 2 ]"
    LOCK_LABEL="the third build" lk build sh -c "$(stamp c)" &
    # inkernel is read again until it says 2: a read of /proc/locks can miss a line or give one twice (above seen)
    check "a third build waits for a slot, holding no CPU lock" \
        "wait_for \"in_line 'the third build' && [ \\\$(inkernel cpu HOLDS READ) = 2 ]\" && [ ! -e '$T/c' ]"
    go a
    check "it runs once one of the two ends, the other still holding" "wait_for \"[ -s '$T/c' ]\" && [ ! -e '$T/b.end' ]"
    LOCK_LABEL="the next holder" lk build sh -c "$(hold_until n)" &
    wait_for "[ -e '$T/n' ]"
    LOAD_MAX=1000 LOCK_LABEL="the timing" lk measure sh -c "$(stamp m)" &
    wait_for "[ \$(inkernel cpu waits WRITE) = 1 ]"
    LOCK_LABEL="the late build" lk build sh -c "$(stamp l)" &
    wait_for "in_line 'the late build'"
    go b
    check "with a slot free the late build still gives way to the measurement that waits" \
        "wait_for \"lk status | grep -qE '^  yields +shared +medium +pid [0-9]+ +the late build'\" && [ ! -e '$T/l' ]"
    go n; wait
    check "the measurement runs before it" "before m l"
}

case_slots_value() { # LOCK_BUILD_SLOTS takes a whole number from 1; any other value stops the call, named with the default
    local v
    for v in 0 x '' 1.5 -1 03; do
        LOCK_BUILD_SLOTS=$v lk build touch "$T/ran" 2> "$T/err"; rc=$?
        check "LOCK_BUILD_SLOTS='$v' is refused on a build (exit $rc), its command not run: $(cat "$T/err")" \
            "[ $rc = 2 ] && [ ! -e '$T/ran' ] && grep -qxF \"lock.sh: LOCK_BUILD_SLOTS='$v' is not a whole number from 1 to 999999 (such as 3); unset, it is 3, 0.8 x 4 CPUs\" '$T/err'"
    done
    LOCK_BUILD_SLOTS=0 LOAD_MAX=1000 lk measure touch "$T/ran" 2> "$T/err"; rc=$?
    check "on a measurement too (exit $rc)" "[ $rc = 2 ] && [ ! -e '$T/ran' ] && grep -qF \"LOCK_BUILD_SLOTS='0'\" '$T/err'"
    LOCK_BUILD_SLOTS=0 lk hold --pid $$ 2> "$T/err"; rc=$?
    check "on a hold too (exit $rc)" "[ $rc = 2 ] && grep -qF \"LOCK_BUILD_SLOTS='0'\" '$T/err'"
    LOCK_BUILD_SLOTS=none lk status > /dev/null 2> "$T/err"; rc=$?
    check "and on status (exit $rc)" "[ $rc = 2 ] && grep -qF \"LOCK_BUILD_SLOTS='none'\" '$T/err'"
    LOCK_BUILD_SLOTS=1 lk build touch "$T/ran"; rc=$?
    check "LOCK_BUILD_SLOTS=1 is taken (exit $rc)" "[ $rc = 0 ] && [ -e '$T/ran' ]"
    check "unset, status says 3, 0.8 x the 4 CPUs" "seen status '^Build slots \(3, 0.8 x 4 CPUs\): 0 held, 3 free, 0 waiting\$'"
}

# the slots can change while builds wait (LOCK_BUILD_SLOTS read again at each look)
case_watched() { # a build that has not started waits while a GPU request labelled "$LOCK_WATCHED..." ("a person watches" by default) holds or waits for
    # the GPU, and starts by itself once none is left; a build that runs goes on; another label keeps no build out; status
    # says why and for whom; the caller's timeout ends the wait, said
    local rc
    LOCK_LABEL="agent game" lk gpu sh -c "$(hold_until o)" &
    wait_for "[ -e '$T/o' ]"
    LOCK_LABEL="free build" lk build sh -c "$(stamp f)"; rc=$?
    check "watched: a GPU request of another label keeps no build out (exit $rc)" "[ $rc = 0 ] && [ -s '$T/f' ]"
    go o; wait
    LOCK_LABEL="running build" lk build sh -c "$(hold_until r)" &
    wait_for "[ -e '$T/r' ]"
    LOCK_LABEL="a person watches: a game" lk gpu sh -c "$(hold_until g)" &
    wait_for "[ -e '$T/g' ]"
    LOCK_LABEL="late build" lk build sh -c "$(stamp b)" 2> "$T/b.err" &
    seen_all status "waits +build +medium +pid [0-9]+ +late build" \
        "waits for 'a person watches: a game' \(pid [0-9]+\) to end, since"
    go r
    wait_for "[ -s '$T/r.end' ]"
    check "watched: the build that ran when the game began went on beside it" "[ -s '$T/r.end' ] && [ ! -e '$T/g.end' ]"
    timeout 3 bash "$L" build sh -c "$(stamp t)" 2> "$T/t.err"; rc=$?
    check "watched: the caller's timeout ends a build that waits (exit $rc), said with for whom and its status" \
        "[ $rc = 124 ] && [ ! -e '$T/t' ] && grep -qE \"TERM after [0-9]+ s waiting for 'a person watches: a game' \\(pid [0-9]+\\) to end: the build did not start \\(exit 143\\)\" '$T/t.err'"
    check "watched: the build that asked during the game has not run while it holds the GPU" "[ ! -e '$T/b' ]"
    go g; wait
    check "watched: it ran by itself once the game ended" "before g.end b"
    check "watched: it said for whom it waited, and when it went on" \
        "grep -q \"the build waits for 'a person watches: a game' (pid [0-9]*, lock.sh gpu) to end\" '$T/b.err' && grep -q 'the build goes on' '$T/b.err'"
    # a game of his that waits for the GPU, another run holding it, keeps the builds out too
    LOCK_LABEL="agent game" lk gpu sh -c "$(hold_until a)" &
    wait_for "[ -e '$T/a' ]"
    LOCK_LABEL="a person watches: next" lk gpu sh -c "$(hold_until n)" &
    wait_for "[ \$(inkernel gpu waits WRITE) = 1 ]"
    LOCK_LABEL="build two" lk build sh -c "$(stamp b2)" 2>/dev/null &
    seen_all status "waits for 'a person watches: next' \(pid [0-9]+\) to end"
    check "watched: a build waits while his game waits for the GPU" "[ ! -e '$T/b2' ]"
    go a
    wait_for "[ -e '$T/n' ]"
    check "watched: and while that game then holds it" "[ ! -e '$T/b2' ]"
    go n; wait
    check "watched: it ran once that game ended" "before n.end b2"
}

case_watched_split() { # the same with the CPUs split: a build waits for his game out of the slots' line, then runs
    export LOCK_MEASURE_CPUS=0 LOCK_BUILD_CPUS=1
    LOCK_LABEL="a person watches: split" lk gpu sh -c "$(hold_until g)" &
    wait_for "[ -e '$T/g' ]"
    LOCK_LABEL="split build" lk build sh -c "$(stamp b)" 2>/dev/null &
    seen_all status "waits +build +medium +pid [0-9]+ +split build" "waits for 'a person watches: split'"
    check "watched_split: the build is in no slot's line while it waits" "! in_line 'split build' && [ ! -e '$T/b' ]"
    go g; wait
    check "watched_split: it ran once the game ended" "before g.end b"
}

case_slots_live() { # lock.sh slots N sets the count for every request from then on, those that wait included: raised,
    # a waiting build starts; lowered with more holding, a new build waits until fewer than N hold; a bad N is refused
    # with the count in effect, a bad file stops the call, LOCK_BUILD_SLOTS in a shell still wins there
    export LOCK_MEASURE_CPUS=0 LOCK_BUILD_CPUS=1
    unset LOCK_BUILD_SLOTS
    check "with no file, slots says 3, 0.8 x the 4 CPUs" "[ \"\$(lk slots)\" = 'build slots: 3, 0.8 x 4 CPUs, and up to 4 while the CPUs idle' ]"
    lk slots 1 > "$T/out"; rc=$?
    check "slots 1 is written (exit $rc), saying what it was: $(cat "$T/out")" \
        "[ $rc = 0 ] && grep -qxF 'lock.sh: build slots 1 (was 3, 0.8 x 4 CPUs); the requests that wait take it within a second' '$T/out' && [ \"\$(cat '$T/build-slots')\" = 1 ]"
    LOCK_LABEL="first holder" lk build sh -c "$(hold_until a)" &
    wait_for "[ -e '$T/a' ]"
    LOCK_LABEL="the raised build" lk build sh -c "$(hold_until b)" &
    check "with 1 slot a second build waits" "wait_for \"in_line 'the raised build'\" && [ ! -e '$T/b' ]"
    lk slots 2 > /dev/null
    check "raised to 2 while it waits, it starts, the first still holding" "wait_for \"[ -e '$T/b' ]\" && [ ! -e '$T/a.end' ]"
    lk slots 1 > /dev/null
    LOCK_LABEL="the lowered build" lk build sh -c "$(stamp c)" &
    check "lowered to 1 with 2 holding, a third build waits" "wait_for \"in_line 'the lowered build'\" && [ ! -e '$T/c' ]"
    check "status says where the count comes from: lock.sh slots 1, 2 held, 0 free, 1 waiting" \
        "seen status '^Build slots \(lock.sh slots 1\): 2 held, 0 free, 1 waiting\$'"
    go a
    wait_for "[ -s '$T/a.end' ]" && sleep 2.5 # two of its turns: a broken rule takes slot 1 in one
    check "slot 1 freed with slot 2 still held, the third still waits (1 held is not under 1)" "[ ! -e '$T/c' ]"
    go b
    check "it runs once none holds" "wait_for \"[ -s '$T/c' ]\""
    wait
    lk slots x 2> "$T/err"; rc=$?
    check "slots x is refused (exit $rc), naming the count that stays: $(cat "$T/err")" \
        "[ $rc = 2 ] && grep -qxF \"lock.sh: slots takes a whole number from 1 to 999999, or auto, not 'x': it stays 1, set by lock.sh slots\" '$T/err' && [ \"\$(cat '$T/build-slots')\" = 1 ]"
    check "LOCK_BUILD_SLOTS in a shell wins there, and slots says so with the file's count" \
        "[ \"\$(LOCK_BUILD_SLOTS=4 lk slots)\" = 'build slots: 4, from LOCK_BUILD_SLOTS in this shell (1 without it)' ] && LOCK_BUILD_SLOTS=4 lk status | grep -q '^Build slots (LOCK_BUILD_SLOTS=4)'"
    echo bad > "$T/build-slots"
    lk build touch "$T/ran" 2> "$T/err"; rc=$?
    check "a file holding 'bad' stops a build (exit $rc), its command not run, naming the file and the value" \
        "[ $rc = 2 ] && [ ! -e '$T/ran' ] && grep -qxF \"lock.sh: $T/build-slots holds 'bad', not a whole number from 1 to 999999: lock.sh slots N sets it (lock.sh slots auto takes it away: 3, 0.8 x 4 CPUs)\" '$T/err'"
    lk slots 3 > "$T/out"; rc=$?
    check "slots 3 mends it (exit $rc): $(cat "$T/out")" "[ $rc = 0 ] && grep -qF \"(was 'bad', which no call took)\" '$T/out' && lk build true"
}

# speedup, pause and resume (DraVee, 2026-12-07): marks in the lock folder that a waiting request reads at each turn
pid_of() { # LABEL: the pid of the request in T that registered LABEL
    local f l
    for f in "$T"/who/*; do
        read -r l 2>/dev/null < "$f" && [ "$l" = "$1" ] && { echo "${f##*/}"; return 0; }
    done
    return 1
}
start_of() { sed 's/.*) //' "/proc/$1/stat" | awk '{ print $20 }'; } # PID: when it started, in ticks, as lock.sh reads it
fake_old() { # LABEL: a request as the lock.sh from before pause leaves it while it waits for a build slot (its label, its
    # level, a slot mark, no P/PID.can), for a process that stands for it and reads as "lock.sh build"; its pid in fp
    mkdir -p "$T/who" "$T/prio"
    cat > "$T/old-lock.sh" <<'EOF'
trap 'kill $c; exit 0' TERM
sleep 60 & c=$!
wait $c
EOF
    bash "$T/old-lock.sh" build & fp=$!
    wait_for "[ -r /proc/$fp/stat ]"
    printf '%s\n' "$1" > "$T/who/$fp"; echo medium > "$T/prio/$fp"
    printf 'slot medium %s waits %s -\n' "$(start_of $fp)" "$(date +%s%6N)" > "$T/prio/$fp.slot"
}
gpu_state() { # LABEL: the state in its GPU mark of the request in T that registered LABEL
    local p k lv s st rest
    p=$(pid_of "$1") && read -r k lv s st rest 2>/dev/null < "$T/prio/$p.gpu" && echo "$st"
}
aff() { # LABEL: the CPU mask of the command of the request in T that registered LABEL, from its run mark
    local p c rest
    p=$(pid_of "$1") && read -r c rest 2>/dev/null < "$T/prio/$p.run" && taskset -p "$c" | sed 's/.*mask: //'
}

case_speedup() { # speedup TEXT ranks the requests whose label contains it urgent until each ends, waiting ones included,
    # from their next look: a medium build in the slots' line goes before a high one that asked first; status says so;
    # --clear gives it its own level back; no TEXT, or one that matches nothing, is refused with the labels
    local out rc re
    export LOCK_BUILD_SLOTS=1
    LOCK_LABEL="the holder" lk build sh -c "$(hold_until h)" &
    wait_for "[ -e '$T/h' ]"
    LOCK_PRIORITY=high LOCK_LABEL="the high build" lk build sh -c "$(stamp hi)" &
    wait_for "in_line 'the high build'"
    LOCK_LABEL="the sped build" lk build sh -c "$(stamp sp)" 2> "$T/sp.err" &
    wait_for "in_line 'the sped build'"
    out=$(LOCK_LABEL=coordinator lk speedup sped build 2>&1); rc=$?
    re="^lock.sh: speedup: pid [0-9]+ \(build, waits\) 'the sped build' ranks urgent until it ends$"
    check "speedup: the build whose label holds 'sped build' is marked (exit $rc): $out" "[ $rc = 0 ] && grep -qE \"\$re\" <<< \"\$out\""
    seen_all status '^  waits +slot +urgent +pid [0-9]+ +the sped build \(speed-up\)$' \
        '^  yields +slot +high +pid [0-9]+ +the high build$' \
        "^speed-up \(urgent until each ends; lock.sh speedup --clear TEXT takes it back\): 'the sped build' \(pid [0-9]+, since [0-9:]{8} by coordinator\)$"
    rc=$?
    check "speedup: status lists it urgent and 1st in line, the high one behind it, and the speed-up line" "[ $rc = 0 ]"
    check "speedup: its level file says urgent, where the others and the lock.sh from before read it" \
        "[ \"\$(cat '$T/prio/$(pid_of 'the sped build')')\" = urgent ]"
    out=$(lk speedup sped build 2>&1); rc=$?
    check "speedup again: said, the mark kept (exit $rc): $out" "[ $rc = 0 ] && grep -q 'ranks urgent already, until it ends' <<< \"\$out\""
    go h; wait
    check "speedup: the sped build ran before the high one that asked first" "before sp hi"
    check "speedup: the waiting build printed nothing of it" "[ ! -s '$T/sp.err' ]"

    LOCK_LABEL="the second holder" lk build sh -c "$(hold_until h2)" &
    wait_for "[ -e '$T/h2' ]"
    LOCK_PRIORITY=high LOCK_LABEL="the high two" lk build sh -c "$(stamp hi2)" &
    wait_for "in_line 'the high two'"
    LOCK_LABEL="the cleared build" lk build sh -c "$(stamp cl)" &
    wait_for "in_line 'the cleared build'"
    lk speedup cleared > /dev/null
    seen_all status '^  waits +slot +urgent +pid [0-9]+ +the cleared build \(speed-up\)$' > /dev/null
    out=$(lk speedup --clear cleared 2>&1); rc=$?
    re="^lock.sh: speedup --clear: pid [0-9]+ \(build, waits\) 'the cleared build' ranks at its own level again from its next look$"
    check "speedup --clear: said (exit $rc): $out" "[ $rc = 0 ] && grep -qE \"\$re\" <<< \"\$out\""
    seen_all status '^  waits +slot +high +pid [0-9]+ +the high two$' '^  yields +slot +medium +pid [0-9]+ +the cleared build$'
    rc=$?
    check "speedup --clear: medium again, behind the high one, and no speed-up line" "[ $rc = 0 ] && ! lk status | grep -q '^speed-up'"
    go h2; wait
    check "speedup --clear: the high one ran first" "before hi2 cl"

    out=$(lk speedup 2>&1); rc=$?
    check "speedup with no TEXT is refused (exit $rc): $out" \
        "[ $rc = 2 ] && [ \"\$out\" = 'lock.sh: speedup takes the text of a label: the requests whose label contains it rank urgent until each ends' ]"
    LOCK_LABEL="the lone holder" lk build sh -c "$(hold_until lone)" &
    wait_for "[ -e '$T/lone' ]"
    out=$(lk speedup no such label 2>&1); rc=$?
    re="^lock.sh: speedup 'no such label' matches no request's label; the requests: 'the lone holder' \(pid [0-9]+, holds\)$"
    check "speedup of a TEXT that matches nothing is refused, naming it and the requests (exit $rc): $out" \
        "[ $rc = 2 ] && grep -qE \"\$re\" <<< \"\$out\""
    out=$(lk speedup --clear lone 2>&1); rc=$?
    check "speedup --clear of a request with no mark is refused, naming the marked ones (exit $rc): $out" \
        "[ $rc = 2 ] && [ \"\$out\" = \"lock.sh: speedup --clear 'lone' matches no request with the speed-up mark; marked: none\" ]"
    go lone; wait
}

case_speedup_old() { # a request of the lock.sh from before speedup never raises itself, so the others raise it: a high
    # build in the slots' line gives way to it once it is marked
    local out rc
    export LOCK_BUILD_SLOTS=1
    LOCK_LABEL="the holder" lk build sh -c "$(hold_until h)" &
    wait_for "[ -e '$T/h' ]"
    fake_old "the old waiter"
    LOCK_PRIORITY=high LOCK_LABEL="the high build" lk build sh -c "$(stamp hi)" &
    wait_for "in_line 'the high build'"
    out=$(lk speedup old waiter 2>&1); rc=$?
    check "speedup marks the old request and says it does not raise itself (exit $rc): $out" \
        "[ $rc = 0 ] && grep -qF \"pid $fp was started by the lock.sh from before speedup: the others rank it urgent, while it still gives way as medium itself\" <<< \"\$out\""
    go h
    wait_for "[ -s '$T/h.end' ]" && sleep 2.5 # two turns of the high build's wait
    check "the high build gives way to the old request, urgent in its eyes" "[ ! -e '$T/hi' ]"
    seen_all status '^  waits +slot +urgent +pid [0-9]+ +the old waiter \(speed-up\)$' '^  yields +slot +high +pid [0-9]+ +the high build$'
    rc=$?
    check "status lists the old request urgent, 1st in line" "[ $rc = 0 ]"
    kill "$fp"; wait "$fp" 2> /dev/null
    wait_for "[ -s '$T/hi' ]"; rc=$?
    check "once it is gone the high build runs" "[ $rc = 0 ]"
    wait
    # a speed-up mark left for a process that started at another time (its pid taken since) raises nobody
    LOCK_LABEL="the third holder" lk build sh -c "$(hold_until h3)" &
    wait_for "[ -e '$T/h3' ]"
    fake_old "the stale one"
    printf '1 0 someone\n' > "$T/prio/$fp.speedup"
    LOCK_PRIORITY=high LOCK_LABEL="the high three" lk build sh -c "$(stamp hi3)" &
    wait_for "in_line 'the high three'"
    go h3
    wait_for "[ -s '$T/hi3' ]"; rc=$?
    check "a speed-up mark left for a pid taken since raises nobody: the high build goes before the old request" "[ $rc = 0 ]"
    kill "$fp"; wait "$fp" 2> /dev/null
    wait
    lk status > /dev/null # it removes what the old requests left
}

case_pause() { # pause TEXT: a waiting build takes no slot, holds nothing and prints nothing while paused, the next in line
    # goes in its stead, and once resumed it goes on in its place, before one that asked after it
    local out rc re
    export LOCK_BUILD_SLOTS=1
    LOCK_LABEL="the holder" lk build sh -c "$(hold_until h)" &
    wait_for "[ -e '$T/h' ]"
    LOCK_LABEL="the paused build" lk build sh -c "$(stamp p1)" 2> "$T/p1.err" &
    wait_for "in_line 'the paused build'"
    LOCK_LABEL="the second build" lk build sh -c "$(hold_until s2)" &
    wait_for "in_line 'the second build'"
    wait_for "ws=\$(lk status | grep -A1 ' the paused build\$' | sed -n 's/^ *waiting since \([0-9:]*\) .*/\1/p'); [ -n \"\$ws\" ]"
    sleep 1.1 # the clock of status moves past the time it asked
    out=$(LOCK_LABEL=coordinator lk pause paused build 2>&1); rc=$?
    re="^lock.sh: paused: pid [0-9]+ \(build, medium\) 'the paused build': it keeps its place and takes no lock until lock.sh resume$"
    check "pause: the waiting build is paused (exit $rc): $out" "[ $rc = 0 ] && grep -qE \"\$re\" <<< \"\$out\""
    seen_all status '^Paused \(lock.sh resume \[TEXT\] lets them go on, each in its place\):$' \
        '^  paused +build +medium +pid [0-9]+ +the paused build$' '^         paused since [0-9:]{8} \([0-9]+ s\) by coordinator$' \
        '^  waits +slot +medium +pid [0-9]+ +the second build$'
    rc=$?
    check "pause: status lists it paused, since when and by whom, and the second build 1st in line" \
        "[ $rc = 0 ] && slot_is 'the paused build' paused"
    LOCK_LABEL="the late build" lk build sh -c "$(stamp l3)" &
    wait_for "in_line 'the late build'"
    go h
    wait_for "[ -e '$T/s2' ]"; rc=$?
    check "pause: the second build takes the slot, the paused one does not" "[ $rc = 0 ] && [ ! -e '$T/p1' ]"
    out=$(lk resume paused 2>&1); rc=$?
    re="^lock.sh: resumed: pid [0-9]+ 'the paused build', paused since [0-9:]{8} by coordinator: it goes on in its place within a second$"
    check "resume: said with since when and by whom (exit $rc): $out" "[ $rc = 0 ] && grep -qE \"\$re\" <<< \"\$out\""
    seen_all status '^  waits +slot +medium +pid [0-9]+ +the paused build$' '^  yields +slot +medium +pid [0-9]+ +the late build$'
    rc=$?
    check "resume: back in line, 1st, before the build that asked after it" "[ $rc = 0 ] && ! lk status | grep -q '^Paused'"
    check "resume: waiting since the time it first asked, $ws" "lk status | grep -A1 ' the paused build\$' | grep -q \"waiting since \$ws \""
    go s2; wait
    check "resume: it ran before the late build" "before p1 l3"
    check "pause: the paused build printed nothing" "[ ! -s '$T/p1.err' ]"
}

case_pause_default() { # pause with no TEXT: every waiting request but the urgent ones (the coordinator-build and a speed-up
    # mark); resume with no TEXT: every paused one; nothing to resume is said
    local out rc re1 re2 re3
    export LOCK_BUILD_SLOTS=1
    LOCK_LABEL="the holder" lk build sh -c "$(hold_until h)" &
    wait_for "[ -e '$T/h' ]"
    LOCK_PRIORITY=urgent LOCK_LABEL="coordinator-build x" lk build sh -c "$(stamp u)" &
    wait_for "in_line 'coordinator-build x'"
    LOCK_LABEL="a sped one" lk build sh -c "$(stamp s)" &
    wait_for "in_line 'a sped one'"
    lk speedup sped one > /dev/null
    LOCK_LABEL="a medium one" lk build sh -c "$(stamp m)" &
    wait_for "in_line 'a medium one'"
    out=$(lk pause 2>&1); rc=$?
    re1="^lock.sh: paused: pid [0-9]+ \(build, medium\) 'a medium one': it keeps its place"
    re2="^lock.sh: pause: pid [0-9]+ \(build, urgent\) 'coordinator-build x' goes on: with no TEXT an urgent request \(a speed-up mark included\) and the watched game are left to run$"
    re3="^lock.sh: pause: pid [0-9]+ \(build, urgent\) 'a sped one' goes on: "
    check "pause, no TEXT: the medium one paused, the coordinator-build and the sped one left, the holder untouched (exit $rc): $out" \
        "[ $rc = 0 ] && grep -qE \"\$re1\" <<< \"\$out\" && grep -qE \"\$re2\" <<< \"\$out\" && grep -qE \"\$re3\" <<< \"\$out\" && ! grep -q 'the holder' <<< \"\$out\""
    wait_for "slot_is 'a medium one' paused"; rc=$?
    check "pause, no TEXT: only the medium one is paused" "[ $rc = 0 ] && in_line 'coordinator-build x' && in_line 'a sped one'"
    out=$(lk resume 2>&1); rc=$?
    re1="^lock.sh: resumed: pid [0-9]+ 'a medium one', paused since "
    check "resume, no TEXT: the medium one goes on (exit $rc): $out" "[ $rc = 0 ] && grep -qE \"\$re1\" <<< \"\$out\""
    out=$(lk resume 2>&1); rc=$?
    check "resume with none paused: said (exit $rc): $out" "[ $rc = 0 ] && [ \"\$out\" = 'lock.sh: resume: no request is paused' ]"
    go h; wait
    check "all three ran" "[ -s '$T/u' ] && [ -s '$T/s' ] && [ -s '$T/m' ]"
}

case_pause_refuse() { # pause and resume refuse a TEXT that matches nothing, naming it and the labels waiting or paused; a
    # holder is never paused; a request of the lock.sh from before pause cannot be, said
    local out rc re
    mkdir -p "$T/who" "$T/prio"
    out=$(lk pause 2>&1); rc=$?
    check "pause with nothing waiting: said (exit $rc): $out" "[ $rc = 0 ] && [ \"\$out\" = 'lock.sh: pause: no request was paused; waiting: none' ]"
    out=$(lk pause no such 2>&1); rc=$?
    check "pause 'no such' with nothing there is refused (exit $rc): $out" \
        "[ $rc = 2 ] && [ \"\$out\" = \"lock.sh: pause 'no such' matches no waiting request's label; waiting: none\" ]"
    LOCK_LABEL="the holder" lk build sh -c "$(hold_until h)" &
    wait_for "[ -e '$T/h' ]"
    fake_old "the old waiter"
    out=$(lk pause holder 2>&1); rc=$?
    re="^lock.sh: pause 'holder' matches no waiting request's label \(it matches requests that hold, which are never paused: 'the holder' \(pid [0-9]+\)\); waiting: 'the old waiter' \(pid $fp\)$"
    check "pause of a holder is refused, naming it and the labels waiting (exit $rc): $out" "[ $rc = 2 ] && grep -qE \"\$re\" <<< \"\$out\""
    out=$(lk pause old waiter 2>&1); rc=$?
    check "pause of a request from the lock.sh before pause is refused (exit $rc): $out" \
        "[ $rc = 1 ] && grep -qF \"pid $fp (build, medium) 'the old waiter' was started by the lock.sh from before pause: it cannot be paused, and takes the lock in its turn\" <<< \"\$out\" && [ ! -e '$T/prio/$fp.pause' ]"
    out=$(lk resume no such 2>&1); rc=$?
    check "resume 'no such' is refused, naming the paused labels (exit $rc): $out" \
        "[ $rc = 2 ] && [ \"\$out\" = \"lock.sh: resume 'no such' matches no paused request's label; paused: none\" ]"
    kill "$fp"; wait "$fp" 2> /dev/null
    go h; wait
    lk status > /dev/null # it removes what the old request left
}

case_pause_measure() { # a paused measurement leaves the kernel's queue and its mark: the builds no longer give way to it;
    # resumed, they do again, and it runs before a build that asked after it
    local out rc
    LOCK_LABEL="the holder" lk build sh -c "$(hold_until b1)" &
    wait_for "[ -e '$T/b1' ]"
    LOAD_MAX=1000 LOCK_LABEL="the timing" lk measure sh -c "$(stamp m)" 2> "$T/m.err" &
    wait_for "[ \$(inkernel cpu waits WRITE) = 1 ]"
    out=$(lk pause the timing 2>&1); rc=$?
    check "pause: the measurement is paused (exit $rc): $out" "[ $rc = 0 ] && grep -qF \"(measure, medium) 'the timing': it keeps its place\" <<< \"\$out\""
    wait_for "[ \$(inkernel cpu waits WRITE) = 0 ] && [ -z \"\$(state_of 'the timing')\" ]"; rc=$?
    check "pause: it leaves the kernel's queue and its mark" "[ $rc = 0 ]"
    lk build sh -c "$(stamp b2)"; rc=$?
    check "pause: a build runs at once beside the holder, giving no way to the paused measurement (exit $rc)" "[ $rc = 0 ] && [ -s '$T/b2' ]"
    lk resume the timing > /dev/null
    wait_for "[ \$(inkernel cpu waits WRITE) = 1 ]"; rc=$?
    check "resume: it asks the kernel again" "[ $rc = 0 ]"
    LOCK_LABEL="the late build" lk build sh -c "$(stamp b3)" &
    wait_for "is_state 'the late build' yields"; rc=$?
    check "resume: a build that asks now gives way to it again" "[ $rc = 0 ] && [ ! -e '$T/b3' ]"
    go b1; wait
    check "resume: the measurement ran before that build" "before m b3"
    check "pause: the paused measurement printed nothing" "[ ! -s '$T/m.err' ]"
}

case_pause_blocked() { # a build that holds its slot and waits in the kernel's queue behind a measurement that runs: paused,
    # it leaves the queue and gives its slot back, does not start when the measurement ends, and does once resumed
    local rc
    export LOCK_BUILD_SLOTS=1
    LOAD_MAX=1000 LOCK_LABEL="the timing" lk measure sh -c "$(hold_until m)" &
    wait_for "[ -e '$T/m' ]"
    LOCK_LABEL="the blocked build" lk build sh -c "$(stamp b)" &
    wait_for "[ \$(inkernel cpu waits READ) = 1 ] && slot_is 'the blocked build' holds"; rc=$?
    check "the build holds its slot and waits in the kernel's queue" "[ $rc = 0 ]"
    lk pause blocked > /dev/null
    wait_for "[ \$(inkernel cpu waits READ) = 0 ] && slot_is 'the blocked build' paused"; rc=$?
    check "paused: it leaves the kernel's queue, its slot given back" \
        "[ $rc = 0 ] && seen status '^Build slots \(LOCK_BUILD_SLOTS=1\): 0 held, 1 free, 0 waiting$'"
    go m
    wait_for "[ -s '$T/m.end' ]" && sleep 2.5 # two turns of its wait
    check "paused: it did not start when the measurement ended" "[ ! -e '$T/b' ]"
    lk resume blocked > /dev/null
    wait_for "[ -s '$T/b' ]"; rc=$?
    check "resumed: it runs" "[ $rc = 0 ]"
    wait
}

case_pause_gpu() { # a gpu run that waits in the kernel's queue for the GPU: paused, it leaves it and does not take the GPU
    # once free, while with no TEXT the watched game is left to run; resumed, it runs
    local out rc re1 re2
    LOCK_LABEL="agent game" lk gpu sh -c "$(hold_until g)" &
    wait_for "[ -e '$T/g' ]"
    LOCK_LABEL="the paused game" lk gpu sh -c "$(stamp g2)" &
    wait_for "[ \$(inkernel gpu waits WRITE) = 1 ]"
    LOCK_LABEL="a person watches: his game" lk gpu sh -c "$(stamp w)" &
    wait_for "[ -n \"\$(gpu_state 'a person watches: his game')\" ]"
    out=$(lk pause 2>&1); rc=$?
    re1="^lock.sh: paused: pid [0-9]+ \(gpu, medium\) 'the paused game': "
    re2="^lock.sh: pause: pid [0-9]+ \(gpu, urgent\) 'a person watches: his game' goes on: "
    check "pause, no TEXT: the gpu run paused, the watched game left (exit $rc): $out" \
        "[ $rc = 0 ] && grep -qE \"\$re1\" <<< \"\$out\" && grep -qE \"\$re2\" <<< \"\$out\""
    wait_for "[ -z \"\$(gpu_state 'the paused game')\" ]"; rc=$?
    check "paused: its GPU mark is gone" "[ $rc = 0 ]"
    go g
    wait_for "[ -s '$T/w' ]" && sleep 2.5 # two turns of its wait
    check "the watched game ran; the paused one did not take the GPU" "[ ! -e '$T/g2' ] && [ \$(inkernel gpu HOLDS WRITE) = 0 ]"
    lk resume > /dev/null
    wait_for "[ -s '$T/g2' ]"; rc=$?
    check "resumed: it runs" "[ $rc = 0 ]"
    wait
}

case_pause_split() { # with the CPUs split, a measurement paused while it waits for quiet CPUs gives the CPU lock back and
    # the builds' lane every CPU of the split
    local rc
    export LOCK_MEASURE_CPUS=0 LOCK_BUILD_CPUS=1
    LOCK_LABEL="the lane build" lk build sh -c "$(hold_until bp)" &
    wait_for "[ -e '$T/bp' ]"
    LOAD_MAX=0 LOCK_LABEL="the quiet wait" lk measure true &
    wait_for "[ \$(inkernel cpu HOLDS WRITE) = 1 ] && [ \"\$(aff 'the lane build')\" = 2 ]"; rc=$?
    check "the measurement holds the CPU lock, waiting for quiet CPUs; the build moved onto the builds' CPU" "[ $rc = 0 ]"
    lk pause quiet wait > /dev/null
    wait_for "[ \$(inkernel cpu HOLDS WRITE) = 0 ] && [ \"\$(aff 'the lane build')\" = 3 ]"; rc=$?
    check "paused: it gives the CPU lock back, and the build every CPU of the split: $(aff 'the lane build')" "[ $rc = 0 ]"
    kill "$(pid_of 'the quiet wait')"
    go bp; wait 2> /dev/null # the measurement's lk ends on the TERM it was sent
}

case_pause_inner() { # a request inside another that runs is part of that one's work: pause leaves it, said
    local out rc re
    LOCK_LABEL="agent game" lk gpu sh -c "$(hold_until g)" &
    wait_for "[ -e '$T/g' ]"
    LOCK_LABEL="the outer build" lk build env LOCK_LABEL="the inner game" bash "$L" gpu sh -c "$(stamp i)" &
    wait_for "[ -n \"\$(gpu_state 'the inner game')\" ]"
    out=$(lk pause 2>&1); rc=$?
    re="^lock.sh: pause: pid [0-9]+ \(gpu, medium\) 'the inner game' runs inside request pid [0-9]+ \('the outer build'\), whose command runs: not paused$"
    check "pause, no TEXT: the request inside a running build is left, said (exit $rc): $out" "[ $rc = 0 ] && grep -qE \"\$re\" <<< \"\$out\""
    out=$(lk pause inner game 2>&1); rc=$?
    re="^lock.sh: pause: pid [0-9]+ \(gpu, medium\) 'the inner game' runs inside request pid [0-9]+ \('the outer build'\), whose command runs: never paused$"
    check "pause by its label is refused (exit $rc): $out" "[ $rc = 1 ] && grep -qE \"\$re\" <<< \"\$out\" && ! ls '$T'/prio/*.pause > /dev/null 2>&1"
    go g; wait
    check "it ran once the GPU was free" "[ -s '$T/i' ]"
}

# rerun and requeue (DraVee, 2026-12-07): a running build's command stopped from outside and run again in its request
mkrepo() { # NAME: in T a bare origin NAME.git with main (a, then b pushed from another clone) and a work tree NAME on
    # branch topic, one commit (t) past the first main; git reads no config of this machine
    export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_AUTHOR_NAME=tester GIT_AUTHOR_EMAIL=tester@example.org \
        GIT_COMMITTER_NAME=tester GIT_COMMITTER_EMAIL=tester@example.org
    git init -q --bare -b main "$T/$1.git"
    git clone -q "$T/$1.git" "$T/$1" 2> /dev/null
    ( cd "$T/$1" && echo a > a && git add a && git commit -qm a && git push -q origin main 2> /dev/null &&
      git switch -qc topic && echo t > t && git add t && git commit -qm t )
    git clone -q "$T/$1.git" "$T/$1-other" 2> /dev/null
    ( cd "$T/$1-other" && echo b > b && git add b && git commit -qm b && git push -q origin main 2> /dev/null )
}
job() { # NAME LABEL [MODE]: a build (or MODE) under LABEL from NAME's tree that appends a line to T/NAME.runs at each run,
    # writes the tree's HEAD to T/NAME.head, then holds until T/NAME.go; its output in T/NAME.out and .err, its exit
    # status in T/NAME.rc
    ( cd "$T/$1" && LOCK_LABEL="$2" lkl "${3:-build}" sh -c "echo run >> '$T/$1.runs'; git rev-parse HEAD > '$T/$1.head'; until [ -e '$T/$1.go' ]; do sleep 0.05; done" \
        > "$T/$1.out" 2> "$T/$1.err"; echo $? > "$T/$1.rc" ) &
}
runs_are() { [ "$(wc -l 2> /dev/null < "$T/$1.runs")" = "$2" ]; } # NAME N: the job of NAME has run N times
cmd_pid() { local p c rest; p=$(pid_of "$1") && read -r c rest 2> /dev/null < "$T/prio/$p.run" && echo "$c"; } # LABEL: its command's pid

case_rerun() { # rerun TEXT: a running build's tree is rebased onto origin/main, fetched, and its command runs again in the
    # same request, which keeps its slot: its lock.sh ends with the second run's status, its errors end with one line
    # that says so and hold nothing else; a second rerun finds nothing to rebase
    local out rc old new re
    export LOCK_BUILD_SLOTS=10
    mkrepo r
    old=$(git -C "$T/r" rev-parse HEAD)
    job r "the job"
    wait_for "runs_are r 1"
    out=$(LOCK_LABEL=coordinator lkl rerun the job 2>&1); rc=$?
    new=$(git -C "$T/r" rev-parse HEAD)
    re="^lock.sh: rerun: pid [0-9]+ 'the job', stopped after [0-9]+ s: rebased topic from ${old:0:12} onto origin/main $(git -C "$T/r-other" rev-parse --short=12 HEAD) and reran \(requested by coordinator\)$"
    check "rerun: said (exit $rc): $out" "[ $rc = 0 ] && grep -qE \"\$re\" <<< \"\$out\""
    check "rerun: topic is on the new origin/main, its commit made by its tip's committer" \
        "git -C '$T/r' merge-base --is-ancestor origin/main HEAD && [ \"\$(git -C '$T/r' log -1 --format='%cn %s %G?')\" = 'tester t N' ]"
    wait_for "runs_are r 2 && [ \"\$(cat '$T/r.head')\" = '$new' ]"; rc=$?
    check "rerun: the command ran again, on the rebased tree" "[ $rc = 0 ]"
    out=$(lkl rerun the job 2>&1); rc=$?
    check "rerun again: nothing to rebase, refused, the job left running (exit $rc): $out" \
        "[ $rc = 1 ] && grep -qF \"topic at ${new:0:12} is on origin/main\" <<< \"\$out\" && grep -q 'nothing to rebase; left running' <<< \"\$out\" && runs_are r 2"
    touch "$T/r.go"; wait
    check "rerun: the job's lock.sh ended with the second run's status, 0" "[ \"\$(cat '$T/r.rc')\" = 0 ]"
    check "rerun: its errors are the one line, at the end: $(cat "$T/r.err")" \
        "[ \"\$(cat '$T/r.err')\" = 'lock.sh rerun: rebased topic from ${old:0:12} onto origin/main $(git -C "$T/r-other" rev-parse --short=12 HEAD) and reran (requested by coordinator)' ]"
}

case_rerun_refuse() { # rerun refuses, naming the value and leaving the job as it was: uncommitted changes, a detached HEAD,
    # the base branch, a tree no command or folder names, several trees, a process that writes in the tree, a job of the
    # same tree not rerun with it, a measurement, a request of the lock.sh from before rerun; a waiting one is left; a
    # TEXT that matches nothing is refused with the labels
    local out rc w
    export LOCK_BUILD_SLOTS=10
    mkrepo d
    job d "the dirty job"
    wait_for "runs_are d 1"
    echo changed >> "$T/d/t"
    out=$(lkl rerun dirty job 2>&1); rc=$?
    check "uncommitted changes: refused, named, the job left running (exit $rc): $out" \
        "[ $rc = 1 ] && grep -qF \"rerun refused: pid $(pid_of 'the dirty job') 'the dirty job': $T/d has uncommitted changes (t); left running\" <<< \"\$out\" && runs_are d 1 && kill -0 $(cmd_pid 'the dirty job')"
    git -C "$T/d" checkout -q t
    git -C "$T/d" checkout -q --detach
    out=$(lkl rerun dirty job 2>&1); rc=$?
    check "a detached HEAD: refused (exit $rc): $out" "[ $rc = 1 ] && grep -qF \"its tree $T/d is on a detached HEAD at \" <<< \"\$out\""
    git -C "$T/d" switch -q topic
    ( exec 7>> "$T/d/t"; exec sleep 60 ) & w=$! # a process that writes a file of the tree
    wait_for "[ \"\$(cat /proc/$w/comm 2> /dev/null)\" = sleep ]"
    out=$(lkl rerun dirty job 2>&1); rc=$?
    kill "$w"; wait "$w" 2> /dev/null
    check "a process that writes in the tree: refused, named (exit $rc): $out" \
        "[ $rc = 1 ] && grep -qF \"a process outside the job writes in $T/d: pid $w (sleep) writes $T/d/t\" <<< \"\$out\""
    echo junk > "$T/d/b" # origin/main adds b
    out=$(lkl rerun dirty job 2>&1); rc=$?
    rm "$T/d/b"
    check "an untracked file the rebase would overwrite: refused, named (exit $rc): $out" \
        "[ $rc = 1 ] && grep -qF \"untracked files in $T/d that the rebase would overwrite: b; left running\" <<< \"\$out\""
    out=$(lkl rerun --onto topic dirty job 2>&1); rc=$?
    check "a REF that contains the branch: nothing to rebase (exit $rc): $out" \
        "[ $rc = 1 ] && grep -qE 'topic \\([0-9a-f]{12}\\) already contains topic at [0-9a-f]{12}: nothing to rebase' <<< \"\$out\""
    ( cd "$T/d" && LOCK_LABEL="the second job" lkl build sh -c "until [ -e '$T/d.go' ]; do sleep 0.05; done" ) &
    wait_for "[ -n \"\$(cmd_pid 'the second job')\" ]"
    out=$(lkl rerun dirty job 2>&1); rc=$?
    check "a job of the same tree not rerun with it: refused, named (exit $rc): $out" \
        "[ $rc = 1 ] && grep -qE \"pid [0-9]+ \\('the second job'\\) runs in the same tree and is not rerun with it\" <<< \"\$out\""
    git clone -q "$T/d.git" "$T/onmain" 2> /dev/null
    ( cd "$T/onmain" && LOCK_LABEL="the main job" lkl build sh -c "until [ -e '$T/d.go' ]; do sleep 0.05; done" ) &
    ( cd "$T" && LOCK_LABEL="the treeless job" lkl build sh -c "until [ -e '$T/d.go' ]; do sleep 0.05; done" ) &
    ( cd "$T/d" && LOCK_LABEL="the two-tree job" lkl build sh -c "cat '$T/onmain/a' > /dev/null; until [ -e '$T/d.go' ]; do sleep 0.05; done" ) &
    LOCK_LABEL="the game job" lkl gpu sh -c "until [ -e '$T/d.go' ]; do sleep 0.05; done" &
    wait_for "[ -n \"\$(cmd_pid 'the main job')\" ] && [ -n \"\$(cmd_pid 'the treeless job')\" ] && [ -n \"\$(cmd_pid 'the two-tree job')\" ] && [ -n \"\$(cmd_pid 'the game job')\" ]"
    out=$(lkl rerun main job 2>&1); rc=$?
    check "the base branch itself: refused (exit $rc): $out" "[ $rc = 1 ] && grep -qF \"its tree $T/onmain is on main, the branch origin/main follows\" <<< \"\$out\""
    out=$(lkl rerun treeless job 2>&1); rc=$?
    check "no git tree: refused (exit $rc): $out" "[ $rc = 1 ] && grep -qF \"neither its command nor its folder ($T) is in a git work tree\" <<< \"\$out\""
    out=$(lkl rerun two-tree job 2>&1); rc=$?
    check "two trees named: refused, both named (exit $rc): $out" \
        "[ $rc = 1 ] && grep -qF \"its command and folder name 2 git work trees\" <<< \"\$out\" && grep -qF \"'$T/onmain'\" <<< \"\$out\" && grep -qF \"'$T/d'\" <<< \"\$out\""
    out=$(lkl rerun game job 2>&1); rc=$?
    check "a game: refused (exit $rc): $out" "[ $rc = 1 ] && grep -qF \"is a gpu run: only builds and tests (build, gpu-shared) are stopped and run again\" <<< \"\$out\""
    fake_old "the old waiter"
    out=$(lkl rerun old waiter 2>&1); rc=$?
    check "a waiting request: left, said (exit $rc): $out" "[ $rc = 0 ] && grep -qF \"'the old waiter' waits: nothing runs to rerun\" <<< \"\$out\""
    out=$(lkl rerun no such 2>&1); rc=$?
    check "a TEXT that matches nothing: refused, naming the requests (exit $rc): $out" \
        "[ $rc = 2 ] && grep -qF \"lock.sh: rerun 'no such' matches no request's label; the requests: \" <<< \"\$out\" && grep -qF \"'the dirty job' (pid \" <<< \"\$out\""
    out=$(lkl rerun 2>&1); rc=$?
    check "no TEXT and no --all: refused (exit $rc)" "[ $rc = 2 ] && [ \"\$out\" = 'lock.sh: rerun takes the text of a label, or --all for every running build and test' ]"
    out=$(lkl rerun --all x 2>&1); rc=$?
    check "TEXT and --all: refused (exit $rc)" "[ $rc = 2 ] && [ \"\$out\" = \"lock.sh: rerun takes TEXT or --all, not both ('x' and --all)\" ]"
    out=$(lkl rerun --bogus 2>&1); rc=$?
    check "an unknown option: refused, named (exit $rc)" "[ $rc = 2 ] && grep -qF \"not '--bogus'\" <<< \"\$out\""
    check "every refused job is still on its first run" "runs_are d 1"
    kill "$fp"; wait "$fp" 2> /dev/null
    touch "$T/d.go"; wait
    lk status > /dev/null
}

case_rerun_old() { # a running request of the lock.sh from before rerun is refused, named
    local out rc c
    fake_old "the old holder"
    c=$(ps -o pid= --ppid "$fp" | tr -d ' ' | head -1)
    printf '%s %s\n' "$c" "$(date +%s%6N)" > "$T/prio/$fp.run"
    out=$(lkl rerun old holder 2>&1); rc=$?
    check "from before rerun: refused (exit $rc): $out" \
        "[ $rc = 1 ] && grep -qF \"pid $fp (build) 'the old holder' was started by the lock.sh from before rerun: it cannot be stopped and run again from here; left as it is\" <<< \"\$out\""
    kill "$fp"; wait "$fp" 2> /dev/null
    lk status > /dev/null
}

case_rerun_inner() { # a request inside a running build is part of that one's work: refused, the outer one named
    local out rc
    mkrepo i
    ( cd "$T/i" && LOCK_LABEL="the outer build" lkl build env LOCK_LABEL="the inner build" bash "$L" build sh -c "until [ -e '$T/i.go' ]; do sleep 0.05; done" ) &
    wait_for "[ -n \"\$(cmd_pid 'the inner build')\" ]"
    out=$(lkl rerun inner build 2>&1); rc=$?
    check "rerun of a request inside a build: refused, the outer one named (exit $rc): $out" \
        "[ $rc = 1 ] && grep -qE \"pid [0-9]+ \\(build\\) 'the inner build' runs inside request pid [0-9]+ \\('the outer build'\\): stop that one; left as it is\" <<< \"\$out\""
    touch "$T/i.go"; wait
}

case_rerun_conflict() { # a rebase that conflicts is found in memory: refused, named, the job left running and nothing of
    # the tree moved
    local out rc old
    export LOCK_BUILD_SLOTS=10
    mkrepo c
    ( cd "$T/c-other" && echo other > t && git add t && git commit -qm "t too" && git push -q origin main 2> /dev/null )
    old=$(git -C "$T/c" rev-parse HEAD)
    job c "the conflicting job"
    wait_for "runs_are c 1"
    out=$(lkl rerun conflicting 2>&1); rc=$?
    check "a conflict: refused, the commit and the file named (exit $rc): $out" \
        "[ $rc = 1 ] && grep -qE \"topic's commit ${old:0:12} conflicts with origin/main \\([0-9a-f]{12}\\): CONFLICT \\(add/add\\): Merge conflict in t\" <<< \"\$out\""
    check "nothing moved: the same HEAD, a clean tree, no rebase under way, the job on its first run" \
        "[ \"\$(git -C '$T/c' rev-parse HEAD)\" = '$old' ] && [ -z \"\$(git -C '$T/c' status --porcelain)\" ] && [ ! -e '$T/c.git/rebase-merge' ] && [ ! -d \"\$(git -C '$T/c' rev-parse --absolute-git-dir)/rebase-merge\" ] && runs_are c 1"
    touch "$T/c.go"; wait
    check "the job ended as it would have, exit 0, nothing said" "[ \"\$(cat '$T/c.rc')\" = 0 ] && [ ! -s '$T/c.err' ]"
}

case_rerun_all() { # rerun --all: every running build and test; --dry-run says what it would do and stops nothing; jobs
    # of one tree go together, rebased once; a refused one is one line, the rest done
    local out rc oa ob
    export LOCK_BUILD_SLOTS=10
    mkrepo a; mkrepo b; mkrepo x
    oa=$(git -C "$T/a" rev-parse HEAD) ob=$(git -C "$T/b" rev-parse HEAD)
    job a "job a"; job b "job b"; job x "job x"
    ( cd "$T/a" && LOCK_LABEL="job a two" lkl build sh -c "echo run >> '$T/a2.runs'; until [ -e '$T/a.go' ]; do sleep 0.05; done" ) &
    wait_for "runs_are a 1 && runs_are b 1 && runs_are x 1 && runs_are a2 1"
    echo dirty >> "$T/x/t"
    out=$(lkl rerun --all --dry-run 2>&1); rc=$?
    check "--dry-run: what it would do for each, the dirty one refused (exit $rc): $out" \
        "[ $rc = 1 ] && [ \$(grep -c \"would rebase topic in $T/a from ${oa:0:12} onto origin/main\" <<< \"\$out\") = 2 ] && grep -qF \"would rebase topic in $T/b from ${ob:0:12}\" <<< \"\$out\" && grep -qF \"'job x': $T/x has uncommitted changes (t); left running\" <<< \"\$out\""
    check "--dry-run: nothing stopped or moved" \
        "runs_are a 1 && runs_are b 1 && runs_are a2 1 && [ \"\$(git -C '$T/a' rev-parse HEAD)\" = '$oa' ] && [ \"\$(git -C '$T/b' rev-parse HEAD)\" = '$ob' ]"
    out=$(lkl rerun --all 2>&1); rc=$?
    check "--all: a, its second job and b rebased and rerun, x refused in one line (exit $rc): $out" \
        "[ $rc = 1 ] && [ \$(grep -c 'rebased topic' <<< \"\$out\") = 3 ] && [ \$(grep -c 'rerun refused' <<< \"\$out\") = 1 ]"
    wait_for "runs_are a 2 && runs_are b 2 && runs_are a2 2"; rc=$?
    check "--all: each ran again; the refused one did not" "[ $rc = 0 ] && runs_are x 1"
    git -C "$T/x" checkout -q t
    touch "$T/a.go" "$T/b.go" "$T/x.go"; wait
    check "--all: their lock.sh ended with 0" "[ \"\$(cat '$T/a.rc')\" = 0 ] && [ \"\$(cat '$T/b.rc')\" = 0 ] && [ \"\$(cat '$T/x.rc')\" = 0 ]"
}

case_rerun_kill() { # a command that ignores TERM is KILLed 10 s later, and the rerun goes on
    local out rc
    export LOCK_BUILD_SLOTS=10
    mkrepo k
    ( cd "$T/k" && LOCK_LABEL="the stubborn job" lkl build sh -c "echo run >> '$T/k.runs'; trap '' TERM; until [ -e '$T/k.go' ]; do sleep 0.05; done" ) &
    wait_for "runs_are k 1"
    out=$(lkl rerun stubborn 2>&1); rc=$?
    check "rerun of a command that ignores TERM: rebased and reran after the KILL (exit $rc): $out" \
        "[ $rc = 0 ] && grep -qE \"stopped after [0-9]+ s: rebased topic from \" <<< \"\$out\""
    wait_for "runs_are k 2"; rc=$?
    check "it ran again" "[ $rc = 0 ]"
    touch "$T/k.go"; wait
}

case_rerun_protocol() { # the request's side of a stop: while its stopper lives it waits for go (and is a holder, which
    # pause leaves), runs again on go and says the note at the end; a stopper gone before go is said, and the command
    # does not run again
    local p c s out rc me ms
    mkdir -p "$T/who" "$T/prio"
    me=$BASHPID; ms=$(start_of "$me") # this shell stands for the stopper
    ( LOCK_LABEL="the stopped job" lkl build sh -c "echo run >> '$T/p.runs'; until [ -e '$T/p.go' ]; do sleep 0.05; done" 2> "$T/p.err"; echo $? > "$T/p.rc" ) &
    wait_for "runs_are p 1"
    p=$(pid_of 'the stopped job') c=$(cmd_pid 'the stopped job') s=$(start_of "$p")
    printf '%s stop %s %s\n\n' "$s" "$me" "$ms" > "$T/prio/$p.rerun"
    kill "$c"
    wait_for "[ ! -e /proc/$c ]" && sleep 1
    check "stopped, its stopper alive: it waits for go, running nothing" "runs_are p 1 && [ ! -e '$T/p.rc' ]"
    out=$(lkl pause stopped job 2>&1); rc=$?
    check "pause leaves it: a holder while it is stopped (exit $rc): $out" "[ $rc = 2 ] && grep -q 'which are never paused' <<< \"\$out\""
    printf '%s go %s %s\nthe note of the test\n' "$s" "$me" "$ms" > "$T/prio/$p.rerun"
    wait_for "runs_are p 2"; rc=$?
    check "on go it runs again" "[ $rc = 0 ]"
    c=$(cmd_pid 'the stopped job')
    printf '%s stop 999999999 1\n\n' "$s" > "$T/prio/$p.rerun"
    kill "$c"; wait
    check "a stopper gone before go: said, exit the stopped run's status (143), no third run, the first note kept: $(tr '\n' '|' < "$T/p.err")" \
        "[ \"\$(cat '$T/p.rc')\" = 143 ] && runs_are p 2 && grep -q 'the rerun asked by pid 999999999 stopped the command and ended before it said go: the command does not run again; that run ended with exit 143' '$T/p.err' && [ \"\$(tail -1 '$T/p.err')\" = 'the note of the test' ]"
}

case_rerun_gpu_shared() { # a gpu-shared test is rerun as a build is
    local out rc
    export LOCK_BUILD_SLOTS=10
    mkrepo g
    job g "the gpu test" gpu-shared
    wait_for "runs_are g 1"
    out=$(lkl rerun gpu test 2>&1); rc=$?
    check "rerun of a gpu-shared test (exit $rc): $out" "[ $rc = 0 ] && grep -q 'rebased topic from ' <<< \"\$out\""
    wait_for "runs_are g 2"; rc=$?
    touch "$T/g.go"; wait
    check "it ran again and ended with 0, the note at the end" "[ $rc = 0 ] && [ \"\$(cat '$T/g.rc')\" = 0 ] && grep -q '^lock.sh rerun: rebased topic' '$T/g.err'"
}

case_requeue() { # requeue TEXT: a running build stops, its slot goes to the urgent request that waits, and it runs again
    # once it gets one, in its place; its lock.sh ends with the second run's status and one line at the end
    local out rc re
    export LOCK_BUILD_SLOTS=1
    mkdir -p "$T/who" "$T/prio"
    ( LOCK_LABEL="the long build" lkl build sh -c "echo run >> '$T/q.runs'; until [ -e '$T/q.go' ]; do sleep 0.05; done; $(stamp q.end)" 2> "$T/q.err"; echo $? > "$T/q.rc" ) &
    wait_for "runs_are q 1"
    LOCK_PRIORITY=urgent LOCK_LABEL="coordinator-build u" lkl build sh -c "$(hold_until u)" &
    wait_for "in_line 'coordinator-build u'"
    LOCK_LABEL="a medium build" lkl build sh -c "$(stamp m)" &
    wait_for "in_line 'a medium build'"
    out=$(LOCK_LABEL=coordinator lkl requeue long build 2>&1); rc=$?
    re="^lock.sh: requeued: pid [0-9]+ 'the long build', stopped after [0-9]+ s for 'coordinator-build u': it waits in its place and runs again$"
    check "requeue: said, with what it makes way for (exit $rc): $out" "[ $rc = 0 ] && grep -qE \"\$re\" <<< \"\$out\""
    wait_for "[ -e '$T/u' ]"; rc=$?
    check "requeue: the urgent build takes the slot; the long one waits, 1st in line before the medium one that asked after it" \
        "[ $rc = 0 ] && runs_are q 1 && seen_all status '^  waits +slot +medium +pid [0-9]+ +the long build\$' '^  yields +slot +medium +pid [0-9]+ +a medium build\$'"
    go u
    wait_for "runs_are q 2"; rc=$?
    check "requeue: it runs again once the urgent one ends, before the medium one" "[ $rc = 0 ] && [ ! -e '$T/m' ]"
    touch "$T/q.go"; wait
    check "requeue: its lock.sh ended with 0, the one line at the end: $(cat "$T/q.err")" \
        "[ \"\$(cat '$T/q.rc')\" = 0 ] && grep -qxE \"lock.sh requeue: stopped after [0-9]+ s for 'coordinator-build u', rerun\" '$T/q.err' && [ \$(wc -l < '$T/q.err') = 1 ] && before q.end m"
    out=$(lkl requeue no such 2>&1); rc=$?
    check "requeue of a TEXT that matches nothing: refused (exit $rc)" "[ $rc = 2 ] && grep -qF \"lock.sh: requeue 'no such' matches no request's label; the requests: \" <<< \"\$out\""
    out=$(lkl requeue 2>&1); rc=$?
    check "requeue with no TEXT: refused (exit $rc)" "[ $rc = 2 ] && grep -qF 'lock.sh: requeue takes the text of a label' <<< \"\$out\""
}

# the build slots from the CPUs, elastic past them while the CPUs idle, and preemption for an urgent build (2026-12-07)
case_slots_auto() { # unset, the count is 0.8 x the CPUs, rounded (DraVee, 2026-12-07: 10 on his 12 threads); slots auto
    # takes a written count away; a CPU count, LOCK_PREEMPT_AFTER or LOCK_ELASTIC_IDLE that is no number stops the call
    local out rc
    out=$(LOCK_NCPU=12 lk slots)
    check "12 CPUs: 10, and up to 15 while they idle: $out" "[ \"\$out\" = 'build slots: 10, 0.8 x 12 CPUs, and up to 15 while the CPUs idle' ]"
    out=$(LOCK_NCPU=1 lk slots)
    check "1 CPU: 1: $out" "[ \"\$out\" = 'build slots: 1, 0.8 x 1 CPUs, and up to 1 while the CPUs idle' ]"
    check "status names where the count comes from" "LOCK_NCPU=12 seen status '^Build slots \\(10, 0.8 x 12 CPUs\\): 0 held, 10 free, 0 waiting\$'"
    lk slots 6 > /dev/null
    out=$(LOCK_NCPU=12 lk slots 2>&1)
    check "a written count says how to go back: $out" "[ \"\$out\" = 'build slots: 6, set by lock.sh slots (lock.sh slots auto gives 10, 0.8 x 12 CPUs, and more while the CPUs idle)' ]"
    out=$(LOCK_NCPU=12 lk slots auto 2>&1); rc=$?
    check "slots auto: the CPUs' again, saying what it was (exit $rc): $out" \
        "[ $rc = 0 ] && [ \"\$out\" = 'lock.sh: build slots 10, 0.8 x 12 CPUs, and more while the CPUs idle (was 6, set by lock.sh slots); the requests that wait take it within a second' ] && [ ! -e '$T/build-slots' ]"
    out=$(LOCK_NCPU=12 lk slots auto 2>&1); rc=$?
    check "slots auto again: said (exit $rc): $out" "[ $rc = 0 ] && [ \"\$out\" = \"lock.sh: build slots are the CPUs' already: 10, 0.8 x 12 CPUs\" ]"
    out=$(LOCK_NCPU=x lk build touch "$T/ran" 2>&1); rc=$?
    check "a CPU count that is no number stops a build, named (exit $rc): $out" \
        "[ $rc = 2 ] && [ ! -e '$T/ran' ] && grep -qF \"the CPU count is 'x' (getconf _NPROCESSORS_ONLN, or LOCK_NCPU), not a whole number from 1\" <<< \"\$out\""
    out=$(LOCK_PREEMPT_AFTER=soon lk build touch "$T/ran" 2>&1); rc=$?
    check "LOCK_PREEMPT_AFTER='soon' is refused, the default named (exit $rc): $out" \
        "[ $rc = 2 ] && [ ! -e '$T/ran' ] && [ \"\$out\" = \"lock.sh: LOCK_PREEMPT_AFTER='soon' is not a number of minutes from 0 to 999999 (such as 10 or 0.5); unset, it is 5\" ]"
    out=$(LOCK_ELASTIC_IDLE=0 lk status 2>&1); rc=$?
    check "LOCK_ELASTIC_IDLE='0' is refused, the default named (exit $rc): $out" \
        "[ $rc = 2 ] && [ \"\$out\" = \"lock.sh: LOCK_ELASTIC_IDLE='0' is not whole seconds from 1 to 999999; unset, it is 60\" ]"
}

case_elastic() { # with the count computed and every slot held, the first in line takes one more once the 1-min load has
    # stayed under 0.7 x the CPUs for LOCK_ELASTIC_IDLE seconds, up to 1.5 x the count, a free one of the count included;
    # a load over that line starts none; a set count is never passed
    local rc # its requests live 40 s and more: lkl
    export LOCK_NCPU=2 LOCK_ELASTIC_IDLE=6 LOCK_PROC_LOADAVG=$T/loadavg # 2 slots, up to 3; the line at 1.4
    echo '2.00 2.00 2.00 1/100 1' > "$T/loadavg"
    LOCK_LABEL="holder one" lkl build sh -c "$(hold_until h1)" &
    LOCK_LABEL="holder two" lkl build sh -c "$(hold_until h2)" &
    wait_for "[ -e '$T/h1' ] && [ -e '$T/h2' ]"
    LOCK_LABEL="the third build" lkl build sh -c "$(hold_until e3)" &
    wait_for "in_line 'the third build'"
    sleep 7 # past an idle window
    check "a load over 0.7 x the CPUs starts no slot past the count" "in_line 'the third build' && [ ! -e '$T/e3' ]"
    check "status says why none starts" \
        "seen status '^  elastic: 0 of 1 past the 2 in use; the 1-min load 2.00 is not under 1.4 \\(0.7 x 2 CPUs\\): none starts past the count\$'"
    echo '0.50 0.50 0.50 1/100 1' > "$T/loadavg"
    sleep 1.5
    check "under the line for less than LOCK_ELASTIC_IDLE: it still waits" "in_line 'the third build' && [ ! -e '$T/e3' ]"
    wait_for "[ -e '$T/e3' ]"; rc=$?
    check "under the line for LOCK_ELASTIC_IDLE (6 s): the third build takes a slot past the count" "[ $rc = 0 ]"
    check "status says it, with the load and the line" \
        "seen_all status '^Build slots \\(2, 0.8 x 2 CPUs\\): 3 held, 0 free, 0 waiting\$' '^  elastic: 1 of 1 past the 2 in use; the 1-min load 0.50 has been under 1.4 \\(0.7 x 2 CPUs\\) for [0-9]+ s'"
    LOCK_LABEL="the fourth build" lkl build sh -c "$(hold_until e4)" &
    wait_for "in_line 'the fourth build'"
    go h1 # a slot of the count frees while one past it is held: still 2 held, so only one more past the count
    sleep 1.5
    check "each one past the count starts a new idle window: the fourth waits" "in_line 'the fourth build' && [ ! -e '$T/e4' ]"
    wait_for "[ -e '$T/e4' ]"; rc=$?
    check "a new window later the fourth takes the free slot" "[ $rc = 0 ]"
    LOCK_LABEL="the fifth build" lkl build sh -c "$(stamp e5)" &
    wait_for "in_line 'the fifth build'"
    sleep 7
    check "up to 1.5 x the count: a fifth waits however idle the CPUs" "in_line 'the fifth build' && [ ! -e '$T/e5' ]"
    go h2; go e3; go e4; wait
    # a set count of 2, which 1.5 x would take to 3
    LOCK_BUILD_SLOTS=2 LOCK_LABEL="the set holder" lkl build sh -c "$(hold_until s1)" &
    LOCK_BUILD_SLOTS=2 LOCK_LABEL="the other set holder" lkl build sh -c "$(hold_until s0)" &
    wait_for "[ -e '$T/s1' ] && [ -e '$T/s0' ]"
    LOCK_BUILD_SLOTS=2 LOCK_LABEL="the set waiter" lkl build sh -c "$(stamp s2)" &
    wait_for "in_line 'the set waiter'"
    sleep 7
    check "a set count is never passed, however idle the CPUs" "in_line 'the set waiter' && [ ! -e '$T/s2' ]"
    check "status says so" "LOCK_BUILD_SLOTS=2 seen status '^  elastic: off: the count is set \\(LOCK_BUILD_SLOTS=2\\), and no build starts past it\$'"
    go s1; go s0; wait
}

case_preempt() { # an urgent build with no slot for LOCK_PREEMPT_AFTER sends one holder back to the queue: the lowest level
    # first, then the one whose command started last; never the watched game or one requeued twice; status lists each;
    # the holder runs again once it has a slot, its last line saying for whom; 0 turns it off, and a high build never does it
    local rc p s
    export LOCK_BUILD_SLOTS=3 LOCK_PREEMPT_AFTER=0.05 # 3 s
    mkdir -p "$T/who" "$T/prio"
    longjob() { # NAME LABEL [LEVEL]: a build that appends to T/NAME.runs and holds until T/NAME.go
        LOCK_PRIORITY=${3:-medium} LOCK_LABEL="$2" lkl build sh -c "echo run >> '$T/$1.runs'; until [ -e '$T/$1.go' ]; do sleep 0.05; done" 2> "$T/$1.err" &
        wait_for "runs_are $1 1"
    }
    longjob w "a person watches: a build"; longjob lo "the low build" low; longjob me "the medium build"
    LOCK_PRIORITY=urgent LOCK_LABEL="coordinator-build u" lkl build sh -c "$(hold_until u)" &
    wait_for "[ -e '$T/u' ]"; rc=$?
    check "preempt: the urgent build gets a slot" "[ $rc = 0 ]"
    check "preempt: the low build went back to the queue, not the medium one nor the watched game" \
        "runs_are lo 1 && in_line 'the low build' && runs_are me 1 && runs_are w 1"
    check "preempt: status lists it, with the values" \
        "seen status \"^  preempted at [0-9:]{8}: 'the low build' \\\\(pid [0-9]+, low, after [0-9]+ s\\\\) for 'coordinator-build u' \\\\(urgent, no slot for [0-9]+ s\\\\)\\\$\""
    go u
    wait_for "runs_are lo 2"; rc=$?
    check "preempt: the low build runs again once the urgent one ends" "[ $rc = 0 ]"
    touch "$T/lo.go" "$T/me.go" "$T/w.go"; wait
    check "preempt: its last line says for whom: $(tail -1 "$T/lo.err")" \
        "grep -qxE \"lock.sh requeue: stopped after [0-9]+ s for 'coordinator-build u' \\\\(urgent, no slot for [0-9]+ s\\\\), rerun\" '$T/lo.err'"
    # of one level, the one that started last, but never the watched game; then never one requeued twice
    longjob m1 "medium one"; longjob m2 "medium two"; longjob w2 "a person watches: two"
    LOCK_PRIORITY=urgent LOCK_LABEL="coordinator-build v" lkl build sh -c "$(hold_until v)" &
    wait_for "[ -e '$T/v' ]"; rc=$?
    check "preempt: of one level the latest started went back, the watched game passed over" "[ $rc = 0 ] && runs_are m2 1 && in_line 'medium two' && runs_are w2 1"
    go v
    wait_for "runs_are m2 2"
    p=$(pid_of 'medium two'); s=$(start_of "$p")
    check "preempt: the holder counts its requeues" "[ \"\$(cat '$T/prio/$p.requeues')\" = '$s 1' ]"
    printf '%s 2\n' "$s" > "$T/prio/$p.requeues"
    LOCK_PRIORITY=urgent LOCK_LABEL="coordinator-build x" lkl build sh -c "$(hold_until x)" &
    wait_for "[ -e '$T/x' ]"; rc=$?
    check "preempt: one requeued twice is passed over: the other medium went back" "[ $rc = 0 ] && runs_are m1 1 && in_line 'medium one' && runs_are m2 2"
    go x
    wait_for "runs_are m1 2"
    touch "$T/m1.go" "$T/m2.go" "$T/w2.go"; wait
    # only an urgent build does it, and 0 turns it off
    LOCK_BUILD_SLOTS=1 longjob o "the only holder"
    LOCK_BUILD_SLOTS=1 LOCK_PRIORITY=high LOCK_LABEL="a high build" lkl build sh -c "$(stamp hi)" &
    wait_for "slot_is 'a high build' waits"
    sleep 6.5 # two LOCK_PREEMPT_AFTER, first in line
    check "preempt: a high build first in line never preempts" "runs_are o 1 && [ ! -e '$T/hi' ]"
    LOCK_BUILD_SLOTS=1 LOCK_PREEMPT_AFTER=0 LOCK_PRIORITY=urgent LOCK_LABEL="coordinator-build off" lkl build sh -c "$(stamp off)" &
    wait_for "slot_is 'coordinator-build off' waits"
    sleep 6.5
    check "preempt: off with 0" "runs_are o 1 && [ ! -e '$T/off' ] && [ ! -e '$T/hi' ]"
    touch "$T/o.go"; wait
}

case_option() { # an option after the mode (an agent wrote "lock.sh build --why ..."): refused at once, naming it, with
    # nothing queued, instead of reaching nice once its turn came
    local out rc
    out=$(lk build --why x true 2>&1); rc=$?
    check "option: build --why is refused, the option named (exit $rc): $out" \
        "[ $rc = 2 ] && grep -q \"lock.sh: build '--why': no option goes after the mode\" <<< \"\$out\""
    out=$(lk gpu-shared -n true 2>&1); rc=$?
    check "option: gpu-shared -n is refused too (exit $rc): $out" "[ $rc = 2 ] && grep -q \"gpu-shared '-n'\" <<< \"\$out\""
    check "option: nothing was left in the line" "! lk status | grep -q 'waits'"
    out=$(lk build sh -c 'echo ran' 2>&1); rc=$?
    check "option: a command that takes options after its own name still runs (exit $rc): $out" "[ $rc = 0 ] && [ \"\$out\" = ran ]"
}

case_urgent_age() { # LOCK_URGENT_AGE (minutes, 45 unset, 0 off; DraVee, 2026-12-22): a build or test that has waited that long
    # ranks urgent, whatever its level, sends no holder back, and is at its own level again once its command runs; a game
    # or a measurement never does
    local out rc p g
    out=$(LOCK_URGENT_AGE=soon lk build true 2>&1); rc=$?
    check "urgent age: LOCK_URGENT_AGE=soon is refused, its value said (exit $rc): $out" \
        "[ $rc = 2 ] && grep -q \"LOCK_URGENT_AGE='soon' is not a number of minutes\" <<< \"\$out\""
    export LOCK_BUILD_SLOTS=1 LOCK_PREEMPT_AFTER=0.02 LOCK_URGENT_AGE=0.04 # 2.4 s
    LOCK_LABEL="the holder" lk build sh -c "echo run >> '$T/h.runs'; $(hold_until h)" &
    LOCK_LABEL="the gpu holder" lk gpu sh -c "$(hold_until gh)" &
    wait_for "[ -e '$T/h' ] && [ -e '$T/gh' ]"
    LOCK_PRIORITY=low LOCK_LABEL="the old low build" lk build sh -c "$(hold_until lo)" &
    LOCK_LABEL="the old gpu run" lk gpu sh -c "$(stamp g)" &
    wait_for "in_line 'the old low build' && pid_of 'the old gpu run' > /dev/null"
    seen status '^  waits +slot +urgent +pid [0-9]+ +the old low build \(aged from low\)$'; rc=$?
    check "urgent age: past it the low build ranks urgent, tagged (aged from low)" "[ $rc = 0 ]"
    p=$(pid_of 'the old low build') g=$(pid_of 'the old gpu run')
    LOCK_URGENT_AGE=0 LOCK_PRIORITY=high LOCK_LABEL="the new high build" lk build sh -c "$(stamp hi)" &
    wait_for "in_line 'the new high build'"
    sleep 3
    check "urgent age: a gpu run that waited as long keeps its level" "[ \"\$(cat '$T/prio/$g')\" = medium ]"
    check "urgent age: with LOCK_URGENT_AGE=0 the high build stays high" "[ \"\$(cat '$T/prio/$(pid_of 'the new high build')')\" = high ]"
    check "urgent age: it sent no holder back, past LOCK_PREEMPT_AFTER" "runs_are h 1 && [ ! -e '$T/h.end' ] && [ ! -e '$T/lo' ]"
    go h; go gh
    wait_for "[ -e '$T/lo' ]"
    check "urgent age: it ran before the high build" "[ ! -e '$T/hi' ]"
    wait_for "[ \"\$(cat '$T/prio/$p' 2> /dev/null)\" = low ] && [ ! -e '$T/prio/$p.why' ]"; rc=$?
    check "urgent age: once its command runs it is low again" "[ $rc = 0 ]"
    go lo; wait
}

case_infra() { # LOCK_KIND=infra (DraVee, 2026-12-22): what makes builds or tests faster for everybody goes before the other
    # urgent requests in the slots' line, for the AGENT_IDs of the file infra alone
    local out rc
    out=$(AGENT_ID=a1 LOCK_KIND=infra lk build true 2>&1); rc=$?
    check "infra: with no list nobody may ask it (exit $rc): $out" \
        "[ $rc = 2 ] && grep -qF \"LOCK_KIND=infra is not for AGENT_ID='a1': $T/infra lists who may set it\" <<< \"\$out\""
    printf '# who\na1 the tools\n' > "$T/infra"
    out=$(AGENT_ID=a2 LOCK_KIND=infra lk build true 2>&1); rc=$?
    check "infra: an id the list has not is refused with it (exit $rc)" "[ $rc = 2 ] && grep -qF \"AGENT_ID='a2'\" <<< \"\$out\""
    out=$(AGENT_ID= LOCK_KIND=infra lk build true 2>&1); rc=$?
    check "infra: no id is refused (exit $rc)" "[ $rc = 2 ] && grep -qF \"AGENT_ID=''\" <<< \"\$out\""
    out=$(AGENT_ID=a1 LOCK_KIND=fast lk build true 2>&1); rc=$?
    check "infra: another kind is refused with it (exit $rc)" "[ $rc = 2 ] && grep -qF \"LOCK_KIND='fast' is not a kind\" <<< \"\$out\""
    out=$(AGENT_ID=a1 LOCK_KIND=infra lk gpu true 2>&1); rc=$?
    check "infra: a gpu run is refused it (exit $rc)" "[ $rc = 2 ] && grep -qF \"not for 'gpu'\" <<< \"\$out\""
    export LOCK_BUILD_SLOTS=1 LOCK_REQUEUE_AGE=0
    LOCK_LABEL="the holder" lk build sh -c "$(hold_until h)" &
    wait_for "[ -e '$T/h' ]"
    LOCK_PRIORITY=urgent LOCK_LABEL="coordinator-build first" lk build sh -c "$(stamp co)" &
    wait_for "in_line 'coordinator-build first'"
    AGENT_ID=a1 LOCK_KIND=infra LOCK_LABEL="a faster ctil" lk build sh -c "$(stamp in)" &
    wait_for "in_line 'a faster ctil'"
    seen_all status '^  waits +slot +urgent +pid [0-9]+ +a faster ctil \(infra\)$' '^  yields +slot +urgent +pid [0-9]+ +coordinator-build first$'
    rc=$?
    check "infra: status has it first in line, tagged (infra), before the urgent one that asked first" "[ $rc = 0 ]"
    go h; wait
    check "infra: and it ran first" "before in co"
}

case_young() { # an infra request, or one that waited past LOCK_REQUEUE_AGE, sends the youngest low or medium holder back
    # (DraVee, 2026-12-22): never a high one, one past LOCK_REQUEUE_RUN, or one that had waited until it aged; said to both
    local rc
    printf 'a1\n' > "$T/infra"
    export LOCK_BUILD_SLOTS=3
    yjob() { # NAME LABEL LEVEL: a build that appends to T/NAME.runs and holds until T/NAME.go
        LOCK_PRIORITY=$3 LOCK_LABEL="$2" lkl build sh -c "echo run >> '$T/$1.runs'; until [ -e '$T/$1.go' ]; do sleep 0.05; done" 2> "$T/$1.err" &
        wait_for "runs_are $1 1"
    }
    yjob lo "the low one" low; yjob x "medium x" medium; yjob y "medium y" medium
    LOCK_REQUEUE_RUN=0 AGENT_ID=a1 LOCK_KIND=infra LOCK_LABEL="infra zero" lkl build sh -c "$(stamp z)" &
    wait_for "slot_is 'infra zero' waits"; sleep 3
    check "young: none that ran past LOCK_REQUEUE_RUN is sent back" "runs_are lo 1 && runs_are x 1 && runs_are y 1 && [ ! -e '$T/z' ]"
    touch "$T/x.go"; wait_for "[ -e '$T/z' ]"
    yjob me "the medium one" medium; touch "$T/y.go"; yjob hi "the high one" high
    AGENT_ID=a1 LOCK_KIND=infra LOCK_LABEL="infra one" lkl build sh -c "$(hold_until i)" 2> "$T/i.err" &
    wait_for "[ -e '$T/i' ]"; rc=$?
    check "young: the youngest of low and medium went back, not the older low one nor the high one that started last" \
        "[ $rc = 0 ] && in_line 'the medium one' && runs_are lo 1 && runs_are hi 1"
    check "young: the request says whom it sent back: $(cat "$T/i.err")" \
        "grep -qE \"^lock.sh: pid [0-9]+ 'the medium one' \\(medium, its command ran for [0-9]+ s\\) goes back to the queue for this request\$\" '$T/i.err'"
    go i; wait_for "runs_are me 2"
    touch "$T/me.go" "$T/lo.go" "$T/hi.go"; wait
    check "young: and the one sent back says for whom: $(tail -1 "$T/me.err")" \
        "grep -qxE \"lock.sh requeue: stopped after [0-9]+ s for 'infra one' \\(infra, waiting for [0-9]+ s\\), rerun\" '$T/me.err'"
    # an old one does it too, and one that waited until it aged is left alone once it runs
    export LOCK_BUILD_SLOTS=1 LOCK_URGENT_AGE=0
    rm -f "$T"/*.go "$T"/*.runs
    yjob f "the first one" medium
    LOCK_URGENT_AGE=0.02 LOCK_REQUEUE_AGE=0.02 yjob old "the old one" low; rc=$?
    check "young: one that waited past LOCK_REQUEUE_AGE sends the holder back" "[ $rc = 0 ] && in_line 'the first one'"
    AGENT_ID=a1 LOCK_KIND=infra LOCK_LABEL="infra two" lkl build sh -c "$(stamp i2)" 2> "$T/i2.err" &
    wait_for "slot_is 'infra two' waits"; sleep 3
    check "young: the holder had waited long itself: it is left alone, low as it is again" \
        "runs_are old 1 && [ ! -e '$T/i2' ] && [ ! -s '$T/i2.err' ] && [ \"\$(cut -d' ' -f2 '$T/prio/$(pid_of 'the old one').slot')\" = low ]"
    touch "$T/old.go" "$T/f.go"; wait
}

case_preempt_limits() { # a request that is urgent by speedup alone sends no high run back and none past LOCK_REQUEUE_RUN
    # (2026-12-22, one had sent back a high run 7 minutes in); one that asked for urgent takes both (DraVee, 2026-12-07)
    local rc
    export LOCK_BUILD_SLOTS=2 LOCK_PREEMPT_AFTER=0.05 # 3 s
    pjob() { # NAME LABEL LEVEL: a build that appends to T/NAME.runs and holds until T/NAME.go
        LOCK_PRIORITY=$3 LOCK_LABEL="$2" lkl build sh -c "echo run >> '$T/$1.runs'; until [ -e '$T/$1.go' ]; do sleep 0.05; done" 2> "$T/$1.err" &
        wait_for "runs_are $1 1"
    }
    pjob a "high a" high; pjob b "high b" high
    LOCK_PRIORITY=medium LOCK_LABEL="a sped one" lkl build sh -c "$(stamp s)" 2> /dev/null &
    wait_for "slot_is 'a sped one' waits"
    lk speedup "a sped one" > /dev/null
    seen status '^  waits +slot +urgent +pid [0-9]+ +a sped one \(speed-up\)$'
    sleep 7 # two LOCK_PREEMPT_AFTER
    check "preempt limits: a speed-up sends no high run back" "runs_are a 1 && runs_are b 1 && [ ! -e '$T/s' ]"
    touch "$T/a.go"; wait_for "[ -e '$T/s' ]"
    pjob m "medium m" medium
    LOCK_LABEL="another sped one" lkl build sh -c "$(stamp s2)" 2> /dev/null &
    wait_for "slot_is 'another sped one' waits"
    lk speedup "another sped one" > /dev/null
    wait_for "[ -e '$T/s2' ]"; rc=$?
    check "preempt limits: but the medium one" "[ $rc = 0 ] && runs_are b 1"
    wait_for "runs_are m 2"
    LOCK_REQUEUE_RUN=0 LOCK_LABEL="a third sped one" lkl build sh -c "$(stamp s3)" 2> /dev/null &
    wait_for "slot_is 'a third sped one' waits"
    lk speedup "a third sped one" > /dev/null
    sleep 7
    check "preempt limits: a speed-up sends none back that ran past LOCK_REQUEUE_RUN" \
        "runs_are b 1 && runs_are m 2 && [ ! -e '$T/s3' ]"
    touch "$T/m.go"; wait_for "[ -e '$T/s3' ]"
    pjob h "high h" high
    LOCK_REQUEUE_RUN=0 LOCK_PRIORITY=urgent LOCK_LABEL="coordinator-build asked" lkl build sh -c "$(stamp c)" 2> /dev/null &
    wait_for "[ -e '$T/c' ]"; rc=$?
    check "preempt limits: one that asked for urgent sends a high run back that ran past it" "[ $rc = 0 ]"
    wait_for "runs_are h 2"
    touch "$T/b.go" "$T/h.go"; wait
}

case_build_kill() { # a TERM or HUP to a build's lock.sh alone ends its command and what that started, and the slot is free
    # only once they are gone (2026-12-22: a ctest ran on under no label, and held the slot)
    local sig tp rc c k
    export LOCK_BUILD_SLOTS=1
    for sig in TERM HUP; do
        rm -f "$T"/k.*
        # the command and its child take 1 s to end
        timeout 60 bash "$L" build sh -c "trap 'sleep 1; date +%s.%N > $T/k.end; exit 0' TERM; sleep 61 & echo \$! > '$T/k.kid'; echo \$\$ > '$T/k.cmd'; while :; do sleep 0.1; done" 2> "$T/k.err" & tp=$!
        wait_for "[ -s '$T/k.cmd' ] && [ -s '$T/k.kid' ]"; c=$(cat "$T/k.cmd") k=$(cat "$T/k.kid")
        lk build sh -c "$(stamp k.next)" &
        pkill -"$sig" -P "$tp"; wait "$tp"; rc=$?
        check "build $sig: with its lock.sh (exit $rc) its command and that one's child are gone, said: $(cat "$T/k.err")" \
            "[ $rc -gt 128 ] && ! kill -0 $c 2> /dev/null && ! kill -0 $k 2> /dev/null && grep -qF 'lock.sh: stopped: its command (pid $c) and all it started end with it' '$T/k.err'"
        wait
        check "build $sig: the next build got the slot only after the command had ended" "before k.end k.next"
        kill "$c" "$k" 2> /dev/null
    done
    # one that waits for its lock yet starts nothing afterwards
    LOAD_MAX=1000 lk measure sh -c "$(hold_until m)" &
    wait_for "[ -e '$T/m' ]"
    timeout 60 bash "$L" build sh -c "$(stamp never)" 2> /dev/null & tp=$!
    wait_for "[ \$(inkernel cpu waits READ) = 1 ]"
    pkill -TERM -P "$tp"; wait "$tp"
    go m; wait; sleep 1
    check "build TERM: one that waited for its lock starts nothing once it is free" "[ ! -e '$T/never' ]"
}

case_gate() { # the CPU gate (DraVee, 2026-12-08, 64 processes on 12 threads): a build takes a free slot only while
    # the running processes (the mean of its looks) and its LOCK_CPUS stay within LOCK_RUNNABLE_MAX; near it, past half,
    # LOCK_ADMIT_GAP after the last start; off at 0; a bad value refused, named
    local out rc
    printf 'cpu 1 2 3\nprocs_running 21\nprocs_blocked 0\n' > "$T/stat"
    export LOCK_PROC_STAT=$T/stat LOCK_RUNNABLE_MAX=6 LOCK_ADMIT_GAP=0
    out=$(LOCK_CPUS=0 lk build true 2>&1); rc=$?
    check "gate: LOCK_CPUS=0 is refused, its value said (exit $rc): $out" \
        "[ $rc = 2 ] && grep -qF \"LOCK_CPUS='0' is not a whole number of processes from 1 to 999\" <<< \"\$out\""
    out=$(LOCK_RUNNABLE_MAX=x lk build true 2>&1); rc=$?
    check "gate: LOCK_RUNNABLE_MAX=x is refused, its value said (exit $rc): $out" \
        "[ $rc = 2 ] && grep -qF \"LOCK_RUNNABLE_MAX='x' is not a whole number of running processes\" <<< \"\$out\""
    out=$(LOCK_ADMIT_GAP=-1 lk build true 2>&1); rc=$?
    check "gate: LOCK_ADMIT_GAP=-1 is refused, its value said (exit $rc): $out" \
        "[ $rc = 2 ] && grep -qF \"LOCK_ADMIT_GAP='-1' is not whole seconds\" <<< \"\$out\""
    check "gate: status says how many run and the line" \
        "seen status '^  CPU gate: 20 running; a build starts while they and its LOCK_CPUS stay within 6 \\(LOCK_RUNNABLE_MAX=6\\)'"
    LOCK_LABEL="the gated build" lk build sh -c "$(stamp g1)" &
    wait_for "in_line 'the gated build'"
    sleep 2
    check "gate: 20 running (21 less the look), a slot free: the build waits" "[ ! -e '$T/g1' ]"
    printf 'procs_running 3\n' > "$T/stat"
    wait_for "[ -e '$T/g1' ]"
    check "gate: once 2 run, it starts" "[ -e '$T/g1' ]"
    wait
    LOCK_CPUS=5 LOCK_LABEL="the wide build" lk build sh -c "$(stamp w1)" &
    wait_for "in_line 'the wide build'"
    sleep 2
    check "gate: 2 running and its LOCK_CPUS=5 pass 6: it waits" "[ ! -e '$T/w1' ]"
    printf 'procs_running 2\n' > "$T/stat"
    wait_for "[ -e '$T/w1' ]"
    check "gate: 1 running and its 5 fit 6: it starts" "[ -e '$T/w1' ]"
    wait
    printf 'procs_running 4\n' > "$T/stat" # 3 and 1 make 4, past half of 6: near the line
    LOCK_ADMIT_GAP=3 LOCK_LABEL="first near" lk build sh -c "$(stamp n1)" &
    LOCK_ADMIT_GAP=3 LOCK_LABEL="second near" lk build sh -c "$(stamp n2)" &
    wait
    check "gate: near the line, two builds start LOCK_ADMIT_GAP (3 s) apart" \
        "[ -s '$T/n1' ] && [ -s '$T/n2' ] && awk -v a=\"\$(cat '$T/n1')\" -v b=\"\$(cat '$T/n2')\" 'BEGIN { d = b - a; if (d < 0) d = -d; exit !(d >= 2.9) }'"
    # the threads in state R by nice, ps's own left out: 4 + 10 x 0.328 + 10 x 0.014 = 7.4, and its 1 within 9
    { printf 'R 0 work\nRl 0 work\nR+ 0 work\nR< -5 kwork\nR 0 ps\n'; for i in 1 2 3 4 5 6 7 8 9 10; do printf 'RN 5 fast\nRNl 19 low\nS 0 idle\nD 0 disk\n'; done; } > "$T/threads"
    export LOCK_PROC_THREADS=$T/threads LOCK_RUNNABLE_MAX=9
    check "gate: status counts the threads in state R, and says what the niced ones count for" \
        "seen status '^  CPU gate: 24 running, 20 of them niced \(they count as 7[.]4 in all\); a build starts while they and its LOCK_CPUS stay within 9 '"
    out=$(lk build echo ran 2>&1)
    check "gate: threads niced above the build count for what they take from it: it starts ($out)" "[ \"\$out\" = ran ]"
    LOCK_NICE=19 LOCK_LABEL="a niced build" lk build sh -c "$(stamp ni)" &
    wait_for "in_line 'a niced build'"
    sleep 4
    check "gate: for a build at nice 19 they count in full: it waits" "[ ! -e '$T/ni' ]"
    printf 'R 0 work\n' > "$T/threads"
    wait_for "[ -e '$T/ni' ]"; wait
    unset LOCK_PROC_THREADS
    LOCK_PROC_STAT= lk status > "$T/st"
    check "gate: with no file of the test's, ps gives the count, and the look is kept for the others: $(cat "$T/running" 2> /dev/null)" \
        "grep -qE '^  CPU gate: [0-9]+ running' '$T/st' && grep -qE '^[0-9]{16} looked( -?[0-9]+:[0-9]+)*$' '$T/running'"
    export LOCK_RUNNABLE_MAX=6
    # an urgent request first in line for LOCK_URGENT_AFTER has twice the limit: 8 running, its 1, 12 for it and 6 for others
    printf 'procs_running 9\n' > "$T/stat"
    check "gate: status says the urgent request's own limit" \
        "seen status '^ +an urgent one that has been first in line for 2 min \(LOCK_URGENT_AFTER\) starts within 12 \(LOCK_URGENT_RUNNABLE_MAX\)'"
    out=$(LOCK_URGENT_RUNNABLE_MAX=5 lk build true 2>&1); rc=$?
    check "gate: LOCK_URGENT_RUNNABLE_MAX=5 under the 6 of the others is refused, both said (exit $rc): $out" \
        "[ $rc = 2 ] && grep -qF \"LOCK_URGENT_RUNNABLE_MAX='5' is not a whole number of running processes from LOCK_RUNNABLE_MAX (6)\" <<< \"\$out\""
    date +%s.%N > "$T/uat"
    LOCK_URGENT_AFTER=0 LOCK_PRIORITY=urgent LOCK_LABEL="coordinator-build off" lk build sh -c "$(stamp u0)" &
    wait_for "in_line 'coordinator-build off'"
    LOCK_URGENT_AFTER=0.05 LOCK_PRIORITY=high LOCK_LABEL="a high one" lk build sh -c "$(stamp h1)" &
    sleep 5
    check "gate: past the limit, LOCK_URGENT_AFTER=0: the urgent one waits as the others do" "[ ! -e '$T/u0' ]"
    printf 'procs_running 2\n' > "$T/stat"
    wait_for "[ -s '$T/u0' ] && [ -s '$T/h1' ]"; wait
    printf 'procs_running 9\n' > "$T/stat"; rm -f "$T/h1"
    date +%s.%N > "$T/uat"
    LOCK_URGENT_AFTER=0.05 LOCK_PRIORITY=urgent LOCK_LABEL="coordinator-build first" lk build sh -c "$(stamp u1)" &
    LOCK_URGENT_AFTER=0.05 LOCK_PRIORITY=high LOCK_LABEL="a high one" lk build sh -c "$(stamp h1)" &
    wait_for "[ -s '$T/u1' ]"
    check "gate: an urgent one starts once it was first for LOCK_URGENT_AFTER (3 s), not before" \
        "awk -v a=\"\$(cat '$T/uat')\" -v b=\"\$(cat '$T/u1')\" 'BEGIN { exit !(b - a >= 3) }'"
    printf 'procs_running 13\n' > "$T/stat" # 12 and its 1 pass 12
    LOCK_URGENT_AFTER=0.05 LOCK_PRIORITY=urgent LOCK_LABEL="coordinator-build past it" lk build sh -c "$(stamp u2)" &
    wait_for "in_line 'coordinator-build past it'"
    sleep 5
    check "gate: past its own limit too, the urgent one waits" "[ ! -e '$T/u2' ]"
    check "gate: a high one waits however long" "[ ! -e '$T/h1' ]"
    printf 'procs_running 2\n' > "$T/stat"
    wait_for "[ -s '$T/u2' ] && [ -s '$T/h1' ]"
    check "gate: and both start once few run" "[ -s '$T/u2' ] && [ -s '$T/h1' ]"
    wait
    printf 'procs_running 99\n' > "$T/stat"
    out=$(LOCK_RUNNABLE_MAX=0 lk build echo ran 2>&1)
    check "gate: LOCK_RUNNABLE_MAX=0 turns it off: 98 running, the build runs at once ($out)" "[ \"\$out\" = ran ]"
    check "gate: off, status says so" "LOCK_RUNNABLE_MAX=0 seen status '^  CPU gate: off \\(LOCK_RUNNABLE_MAX=0\\)'"
    printf 'nothing here\n' > "$T/stat"
    out=$(lk build echo ran 2>&1)
    check "gate: a stat file with no procs_running is said, and the build runs on the slots ($out)" \
        "grep -qF \"gives no procs_running ('')\" <<< \"\$out\" && grep -qx ran <<< \"\$out\""
}

case_io_gate() { # the io gate (a choked disk, 46 processes in disk wait, ten builds started at once): no build starts
    # while the io pressure's some avg10 is over LOCK_IO_MAX; measure waits for it too
    local out rc
    psi() { printf 'some avg10=%s avg60=0.00 avg300=0.00 total=1\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=1\n' "$1" > "$T/io"; }
    psi 98.30
    export LOCK_PROC_IO=$T/io LOCK_IO_MAX=60
    out=$(LOCK_IO_MAX=101 lk build true 2>&1); rc=$?
    check "io gate: LOCK_IO_MAX=101 is refused, its value said (exit $rc): $out" \
        "[ $rc = 2 ] && grep -qF \"LOCK_IO_MAX='101' is not a whole percent\" <<< \"\$out\""
    check "io gate: status says it is shut, and why" \
        "seen status '^  io gate: SHUT: some avg10 98.30 is over LOCK_IO_MAX=60'"
    LOCK_LABEL="the io build" lk build sh -c "$(stamp i1)" &
    LOCK_PRIORITY=urgent LOCK_LABEL="coordinator-build urgent io" lk build sh -c "$(stamp u1)" &
    wait_for "in_line 'the io build'"
    sleep 3
    check "io gate: 98.30 over 60: no build starts, urgent or not" "[ ! -e '$T/i1' ] && [ ! -e '$T/u1' ]"
    psi 60.00
    wait_for "[ -e '$T/i1' ] && [ -e '$T/u1' ]"
    check "io gate: at 60.00, not over it, they start" "[ -e '$T/i1' ] && [ -e '$T/u1' ]"
    wait
    psi 75.00
    LOAD_MAX=1000 LOCK_LABEL="the io measure" lk measure sh -c "$(stamp m1)" &
    sleep 3
    check "io gate: a measurement waits for it" "[ ! -e '$T/m1' ]"
    psi 1.00
    wait_for "[ -e '$T/m1' ]"
    check "io gate: and runs once it falls" "[ -e '$T/m1' ]"
    wait
    psi 99.00
    out=$(LOCK_IO_MAX=0 lk build echo ran 2>&1)
    check "io gate: LOCK_IO_MAX=0 turns it off ($out)" "[ \"\$out\" = ran ]"
    echo nothing > "$T/io"
    out=$(lk build echo ran 2>&1)
    check "io gate: a file with no figure is said once, and the build runs ($out)" \
        "[ \$(grep -cF 'gives no io pressure' <<< \"\$out\") = 1 ] && grep -qx ran <<< \"\$out\""
}

case_stage() { # LOCK_STAGE=final (DraVee, 2026-12-08): the last check before Ready ranks urgent while it waits, ahead of a
    # high build that asked first, status tags it "(final)", it sends no holder back past LOCK_PREEMPT_AFTER (a
    # speed-up would), and any other value is refused with it
    local out rc
    out=$(LOCK_STAGE=soon lk build true 2>&1); rc=$?
    check "stage: LOCK_STAGE=soon is refused, its value said (exit $rc): $out" \
        "[ $rc = 2 ] && grep -q \"LOCK_STAGE='soon' is not a stage\" <<< \"\$out\""
    out=$(LOCK_STAGE= lk build true 2>&1); rc=$?
    check "stage: empty, the request runs as before (exit $rc): $out" "[ $rc = 0 ] && [ -z \"\$out\" ]"
    export LOCK_BUILD_SLOTS=1 LOCK_PREEMPT_AFTER=0.02 # 1.2 s
    LOCK_LABEL="the holder" lk build sh -c "echo run >> '$T/h.runs'; $(hold_until h)" &
    wait_for "[ -e '$T/h' ]"
    LOCK_PRIORITY=high LOCK_LABEL="the high build" lk build sh -c "$(stamp hi)" &
    wait_for "in_line 'the high build'"
    LOCK_STAGE=final LOCK_LABEL="the final check" lk build sh -c "$(stamp fc)" 2> "$T/fc.err" &
    wait_for "in_line 'the final check'"
    seen_all status '^  waits +slot +urgent +pid [0-9]+ +the final check \(final\)$' \
        '^  yields +slot +high +pid [0-9]+ +the high build$'
    rc=$?
    check "stage: status lists the final check urgent and 1st in line, tagged (final), the high one behind" "[ $rc = 0 ]"
    sleep 3 # more than LOCK_PREEMPT_AFTER, with the final check first in line all along
    check "stage: no holder was sent back to the queue: the holder still runs, the final check has not" \
        "runs_are h 1 && [ ! -e '$T/h.end' ] && [ ! -e '$T/fc' ] && ! lk status | grep -q 'preempted at'"
    go h; wait
    check "stage: the final check ran before the high build that asked first" "before fc hi"
    check "stage: the final check printed nothing of it" "[ ! -s '$T/fc.err' ]"
}

case_age() { # LOCK_AGE_STEP (minutes, 10 unset, 0 off): a waiting request rises one level per step waited, to high at
    # most, tagged "(aged from LEVEL)", so a low build that waited goes before a medium one that asked later; once its
    # command runs it is at its own level again, its why mark gone; a value that is no number of minutes is refused
    local out rc p
    out=$(LOCK_AGE_STEP=soon lk build true 2>&1); rc=$?
    check "age: LOCK_AGE_STEP=soon is refused, its value said (exit $rc): $out" \
        "[ $rc = 2 ] && grep -q \"LOCK_AGE_STEP='soon' is not a number of minutes\" <<< \"\$out\""
    export LOCK_BUILD_SLOTS=1 LOCK_AGE_STEP=0.02 # 1.2 s a level
    LOCK_LABEL="the holder" lk build sh -c "$(hold_until h)" &
    wait_for "[ -e '$T/h' ]"
    LOCK_PRIORITY=low LOCK_LABEL="the old low build" lk build sh -c "$(hold_until lo)" &
    wait_for "in_line 'the old low build'"
    seen status '^  waits +slot +high +pid [0-9]+ +the old low build \(aged from low\)$'; rc=$?
    check "age: two steps waited, the low build ranks high, tagged (aged from low)" "[ $rc = 0 ]"
    p=$(pid_of 'the old low build')
    sleep 2.5 # two steps more
    check "age: never past high" "[ \"\$(cat '$T/prio/$p')\" = high ]"
    LOCK_LABEL="the new medium build" lk build sh -c "$(stamp me)" &
    wait_for "in_line 'the new medium build'"
    go h
    wait_for "[ -e '$T/lo' ]"
    check "age: the old low build ran before the medium one that asked later" "[ ! -e '$T/me' ]"
    wait_for "[ \"\$(cat '$T/prio/$p' 2> /dev/null)\" = low ] && [ ! -e '$T/prio/$p.why' ]"; rc=$?
    check "age: once its command runs it is low again, its why mark gone" "[ $rc = 0 ]"
    go lo; wait
    export LOCK_AGE_STEP=0
    LOCK_LABEL="holder two" lk build sh -c "$(hold_until h2)" &
    wait_for "[ -e '$T/h2' ]"
    LOCK_PRIORITY=low LOCK_LABEL="the unaged low build" lk build true &
    wait_for "in_line 'the unaged low build'"
    p=$(pid_of 'the unaged low build')
    sleep 2.5
    check "age: LOCK_AGE_STEP=0 leaves a waiting low build low, with no why mark" \
        "[ \"\$(cat '$T/prio/$p')\" = low ] && [ ! -e '$T/prio/$p.why' ]"
    go h2; wait
}

jobs_env() { # the four job variables in the env output on stdin, sorted, on one line
    grep -E '^(LOCK_JOBS|CMAKE_BUILD_PARALLEL_LEVEL|CTEST_PARALLEL_LEVEL|MAKEFLAGS)=' | sort | paste -sd' ' -
}
jobs_are() { # N [PATH]: the four job variables, all N; with PATH the jobserver there beside it, for ctil's workers
    echo "CMAKE_BUILD_PARALLEL_LEVEL=$1 CTEST_PARALLEL_LEVEL=$1 LOCK_JOBS=$1 MAKEFLAGS=-j$1${2:+ --jobserver-auth=fifo:$2}"
}
case_jobs() { # the jobs (DraVee, 2026-12-15): a build, a gpu-shared test and a measurement get N in LOCK_JOBS,
    # CMAKE_BUILD_PARALLEL_LEVEL, CTEST_PARALLEL_LEVEL and MAKEFLAGS: the CPUs (4 here) less what is in use, never under
    # an even share with the requests whose command runs; one the caller set wins, said with N in one line; LOCK_CPUS or
    # the jobs a holder got is what it counts for; one with no jobs mark (a lock.sh from before) counts 1; a request
    # inside another keeps what that one gave; status shows each holder's jobs
    local out rc p
    printf 'procs_running 1\n' > "$T/stat" # none running, less the look's own
    export LOCK_PROC_STAT=$T/stat
    out=$(lk build env 2> "$T/err" | jobs_env)
    check "jobs: a build alone gets every CPU in the four variables, and says nothing ($out; $(cat "$T/err"))" \
        "[ \"\$out\" = \"$(jobs_are 4)\" ] && [ ! -s '$T/err' ]"
    out=$(lk gpu-shared env 2> "$T/err" | jobs_env)
    check "jobs: a gpu-shared test alone the same ($out; $(cat "$T/err"))" "[ \"\$out\" = \"$(jobs_are 4)\" ] && [ ! -s '$T/err' ]"
    out=$(LOAD_MAX=1000 lk measure env 2> "$T/err" | jobs_env)
    check "jobs: a measurement gets every CPU, as it has them alone ($out; $(cat "$T/err"))" \
        "[ \"\$out\" = \"$(jobs_are 4)\" ] && [ ! -s '$T/err' ]"
    out=$(LOCK_MEASURE_CPUS=0 LOCK_BUILD_CPUS=1 LOAD_MAX=1000 lk measure env 2> "$T/err" | jobs_env)
    check "jobs: with the CPUs split a measurement gets its own CPUs, 1 ($out; $(cat "$T/err"))" \
        "[ \"\$out\" = \"$(jobs_are 1)\" ]"
    LOCK_LABEL="the wide one" lk build sh -c "$(hold_until w)" &
    wait_for "[ -e '$T/w' ]"
    check "jobs: status shows a holder's jobs and how they came under its command" \
        "seen_all status '^ +its command runs since .*' '^ +jobs: 4 \(4 CPUs; 0 other requests run, counted 0; 0 processes running\)\$'"
    printf 'procs_running 3\n' > "$T/stat"
    out=$(lk build env 2> /dev/null | jobs_env)
    check "jobs: beside a holder that counts 4, with 2 running, a build gets the even share, 2 ($out)" "[ \"\$out\" = \"$(jobs_are 2)\" ]"
    p=$(pid_of 'the wide one'); rm -f "$T/prio/$p.jobs"
    printf 'procs_running 1\n' > "$T/stat"
    out=$(lk build env 2> /dev/null | jobs_env)
    check "jobs: a holder with no jobs mark (a lock.sh from before) counts 1: 4 less 1 is 3 ($out)" "[ \"\$out\" = \"$(jobs_are 3)\" ]"
    go w; wait
    LOCK_CPUS=1 LOCK_LABEL="the narrow one" lk build sh -c "$(hold_until n)" &
    wait_for "[ -e '$T/n' ]"
    check "jobs: status says a holder with LOCK_CPUS counts for it" \
        "seen status '^ +jobs: 4 \(4 CPUs; .*\), counted as 1 \(LOCK_CPUS\)\$'"
    out=$(lk build env 2> /dev/null | jobs_env)
    check "jobs: beside a holder of LOCK_CPUS=1, 3 ($out)" "[ \"\$out\" = \"$(jobs_are 3)\" ]"
    go n; wait
    out=$(CTEST_PARALLEL_LEVEL=7 lk build env 2> "$T/err" | jobs_env)
    check "jobs: a variable the caller set wins, the others computed ($out)" \
        "[ \"\$out\" = 'CMAKE_BUILD_PARALLEL_LEVEL=4 CTEST_PARALLEL_LEVEL=7 LOCK_JOBS=4 MAKEFLAGS=-j4' ]"
    check "jobs: and it says so in one line, naming the given value and the computed one ($(cat "$T/err"))" \
        "[ \"\$(wc -l < '$T/err')\" = 1 ] && grep -q \"^lock.sh: CTEST_PARALLEL_LEVEL='7' given, kept over the computed 4 jobs (\" '$T/err'"
    LOCK_JOBS=1 LOCK_LABEL="the given one" lk build sh -c "$(hold_until g)" 2> "$T/gerr" &
    wait_for "[ -e '$T/g' ]"
    check "jobs: status says LOCK_JOBS given, with what was computed" \
        "seen status '^ +jobs: 1 \(LOCK_JOBS given; computed 4: 4 CPUs; .*\)\$'"
    out=$(lk build env 2> /dev/null | jobs_env)
    check "jobs: a holder of LOCK_JOBS=1 counts 1: 3 ($out)" "[ \"\$out\" = \"$(jobs_are 3)\" ]"
    go g; wait
    out=$(LOCK_JOBS=x lk build true 2>&1); rc=$?
    check "jobs: LOCK_JOBS=x is refused, its value said (exit $rc): $out" \
        "[ $rc = 2 ] && grep -qF \"LOCK_JOBS='x' is not a whole number of jobs from 1 to 999\" <<< \"\$out\""
    out=$(lk build bash -c "bash '$L' build env" 2> "$T/err" | jobs_env)
    check "jobs: a build inside a build keeps the outer one's jobs and says nothing ($out; $(cat "$T/err"))" \
        "[ \"\$out\" = \"$(jobs_are 4)\" ] && [ ! -s '$T/err' ]"
}

case_jobserver() { # LOCK_JOBSERVER, or the file jobserver in the lock folder: a build and a gpu-shared test get the machine's
    # jobserver in MAKEFLAGS, ctest's level at the CPUs and no CMAKE_BUILD_PARALLEL_LEVEL (a -j takes ninja out of it); the
    # variable goes before the file; the count, said, when it is not there, does not open, beside a -j of the caller's,
    # with a run-tests.py that does not know it, and for a rerun after a stall; a measurement always gets its count
    local out rc js=$T/tokens want p f
    printf 'procs_running 1\n' > "$T/stat"
    export LOCK_PROC_STAT=$T/stat
    mkfifo "$js"
    want="CTEST_PARALLEL_LEVEL=4 LOCK_JOBS=4 MAKEFLAGS=--jobserver-auth=fifo:$js"
    printf '%s\n' "$js" > "$T/jobserver"
    mkdir "$T/seen"; printf '#!/bin/sh\nenv\n' > "$T/seen/ninja"; chmod +x "$T/seen/ninja" # a command whose jobs lock.sh sees
    for p in build gpu-shared; do
        out=$(lk "$p" "$T/seen/ninja" 2> "$T/err" | jobs_env)
        check "jobserver: $p gets it from the file, and says nothing ($out; $(cat "$T/err"))" "[ \"\$out\" = '$want' ] && [ ! -s '$T/err' ]"
    done
    out=$(LOAD_MAX=1000 lk measure env 2> /dev/null | jobs_env)
    check "jobserver: a measurement has its CPUs alone and gets its count ($out)" "[ \"\$out\" = \"$(jobs_are 4)\" ]"
    out=$(LOCK_JOBSERVER=0 lk build "$T/seen/ninja" 2> "$T/err" | jobs_env)
    check "jobserver: LOCK_JOBSERVER=0 goes before the file, and says nothing ($out; $(cat "$T/err"))" \
        "[ \"\$out\" = \"$(jobs_are 4)\" ] && [ ! -s '$T/err' ]"
    echo 0 > "$T/jobserver"
    out=$(LOCK_JOBSERVER=$js lk build "$T/seen/ninja" 2> "$T/err" | jobs_env)
    check "jobserver: a 0 in the file is off for one with LOCK_JOBSERVER too, and says nothing ($out; $(cat "$T/err"))" \
        "[ \"\$out\" = \"$(jobs_are 4)\" ] && [ ! -s '$T/err' ]"
    rm "$T/jobserver"
    out=$(LOCK_JOBSERVER=$js lk build "$T/seen/ninja" 2> /dev/null | jobs_env)
    check "jobserver: without the file LOCK_JOBSERVER is enough ($out)" "[ \"\$out\" = '$want' ]"
    printf '%s\n' "$js" > "$T/jobserver"
    out=$(LOCK_JOBSERVER=$js lk build bash -c "bash '$L' build env" 2> /dev/null | jobs_env)
    check "jobserver: a build inside a build keeps it ($out)" "[ \"\$out\" = '$want' ]"
    LOCK_JOBSERVER=$js LOCK_LABEL="the token one" lk build sh -c "$(hold_until k)" &
    wait_for "[ -e '$T/k' ]"
    check "jobserver: status says where a holder's jobs come from" \
        "seen status '^ +jobs: 4 \(as many as the jobserver $js gives; the count: 4 CPUs; .*\)\$'"
    out=$(LOCK_JOBSERVER=$js lk build env 2> /dev/null | jobs_env)
    check "jobserver: beside it, whose count is 4, the count is 2, and ctest's level the 4 CPUs all the same ($out)" \
        "[ \"\$out\" = 'CTEST_PARALLEL_LEVEL=4 LOCK_JOBS=2 MAKEFLAGS=--jobserver-auth=fifo:$js' ]"
    go k; wait
    out=$(MAKEFLAGS=-j3 lk build "$T/seen/ninja" 2> "$T/err" | jobs_env)
    check "jobserver: a caller's MAKEFLAGS gets the counts, said ($out; $(cat "$T/err"))" \
        "[ \"\$out\" = 'CMAKE_BUILD_PARALLEL_LEVEL=4 CTEST_PARALLEL_LEVEL=4 LOCK_JOBS=4 MAKEFLAGS=-j3' ] && grep -q \"^lock.sh: MAKEFLAGS='-j3' given: a count, 4, in place of the jobserver's tokens\" '$T/err'"
    out=$(CMAKE_BUILD_PARALLEL_LEVEL=3 lk build env 2> "$T/err" | jobs_env)
    check "jobserver: a caller's CMAKE_BUILD_PARALLEL_LEVEL gets the counts, said ($out; $(cat "$T/err"))" \
        "[ \"\$out\" = 'CMAKE_BUILD_PARALLEL_LEVEL=3 CTEST_PARALLEL_LEVEL=4 LOCK_JOBS=4 MAKEFLAGS=-j4 --jobserver-auth=fifo:$js' ] && grep -q \"^lock.sh: CMAKE_BUILD_PARALLEL_LEVEL='3' given: a count, 4, in place of the jobserver's tokens\" '$T/err'"
    # what a command runs: one that does not show it gets the counts, said, unless LOCK_JOBSERVER vouches for it; a
    # run-tests.py is asked itself, vouched for or not
    printf '#!/usr/bin/env python3\n# no -j beside a jobserver\nimport os\nfor v in os.environ.items(): print("%%s=%%s" %% v)\n' > "$T/new-run-tests.py"
    grep -v jobserver "$T/new-run-tests.py" > "$T/old-run-tests.py"; chmod +x "$T/new-run-tests.py" "$T/old-run-tests.py"
    printf '#!/bin/sh\nenv\n' > "$T/job.sh"; chmod +x "$T/job.sh"
    asks() { # NAME WANTED(tokens, or what is said) CMD...: a build of CMD, which writes its environment
        local name=$1 said=$2 at=$js; shift 2
        case $said in "the jobserver "*) at= ;; esac # it gives no tokens, so nobody is sent there
        out=$(lk build "$@" 2> "$T/err" | jobs_env)
        if [ "$said" = tokens ]; then check "jobserver: $name: the tokens ($out; $(cat "$T/err"))" "[ \"\$out\" = '$want' ] && [ ! -s '$T/err' ]"
        else check "jobserver: $name: the counts, said ($out; $(cat "$T/err"))" \
            "[ \"\$out\" = \"$(jobs_are 4 "$at")\" ] && [ \"\$(cat '$T/err')\" = \"lock.sh: $said: a count, 4, in place of the jobserver's tokens\" ]"; fi
    }
    asks "a run-tests.py that knows it" tokens python3 "$T/new-run-tests.py"
    asks "the same, run by itself behind env and a variable" tokens env A=1 "$T/new-run-tests.py"
    asks "as shared-test.py starts it, by its name in the tree" tokens env -u DISPLAY -u WAYLAND_DISPLAY python3 new-run-tests.py --build x
    asks "an old one started so" "old-run-tests.py does not say that it knows jobservers" env -u DISPLAY python3 old-run-tests.py
    asks "a script behind env -u" "what 'job.sh' runs is not seen from here, and LOCK_JOBSERVER does not vouch for it" env -u DISPLAY "$T/job.sh"
    asks "one that does not" "$T/old-run-tests.py does not say that it knows jobservers" python3 "$T/old-run-tests.py"
    for p in "bash $T/job.sh" "$T/job.sh" "bash -c env"; do
        f=${p%% *}
        asks "'$p'" "what '${f##*/}' runs is not seen from here, and LOCK_JOBSERVER does not vouch for it" $p
        LOCK_JOBSERVER=$js asks "'$p' with LOCK_JOBSERVER" tokens $p
    done
    LOCK_JOBSERVER=$js asks "one that does not, with LOCK_JOBSERVER" "$T/old-run-tests.py does not say that it knows jobservers" python3 "$T/old-run-tests.py"
    mkdir "$T/bin"; printf '#!/bin/sh\n[ "$1" = 2 ] && exit 124\nexec %s "$@"\n' "$(command -v timeout)" > "$T/bin/timeout"; chmod +x "$T/bin/timeout"
    PATH="$T/bin:$PATH" asks "one that stands still" "the jobserver $js does not answer in 2 s" "$T/seen/ninja"
    for p in "$T/none" "relative" "$T/st at"; do
        printf '%s\n' "$p" > "$T/jobserver"
        out=$(lk build env 2> "$T/err" | jobs_env)
        check "jobserver: with '$p' in the file, no jobserver, the counts, said once ($out; $(cat "$T/err"))" \
            "[ \"\$out\" = \"$(jobs_are 4)\" ] && [ \"\$(cat '$T/err')\" = \"lock.sh: there is no jobserver at '$p': a count, 4, in place of the jobserver's tokens\" ]"
    done
    if [ "$(id -u)" != 0 ]; then # root opens it whatever its mode
        chmod 000 "$js"
        out=$(LOCK_JOBSERVER=$js lk build env 2> "$T/err" | jobs_env)
        check "jobserver: one that may not be opened, the counts, said once ($out; $(cat "$T/err"))" \
            "[ \"\$out\" = \"$(jobs_are 4)\" ] && [ \"\$(wc -l < '$T/err')\" = 1 ] && grep -q 'the jobserver $js does not open for ' '$T/err'"
        chmod 600 "$js"
    fi
    out=$(LOCK_JOBSERVER=steve lk build true 2>&1); rc=$?
    check "jobserver: LOCK_JOBSERVER=steve is refused, its value said (exit $rc): $out" \
        "[ $rc = 2 ] && grep -qF \"LOCK_JOBSERVER='steve' is not 1 (/dev/steve), 0 (none) or an absolute path\" <<< \"\$out\""
    # a stall: the run stops as any other, and runs again with half its count, the jobserver for ctil's workers alone
    export LOCK_STALL_WINDOW=3 LOCK_STALL_FOR=2 LOCK_PROC_PRESSURE=$T/psi LOCK_JOBSERVER=$js
    mkdir -p "$T/psi"
    LOCK_LABEL="the stalled one" lkl build sh -c "echo \"\$LOCK_JOBS \$MAKEFLAGS\" >> '$T/s.jobs'; $(hold_until s)" 2> "$T/s.err" &
    wait_for "[ -e '$T/s' ]"; printf 'procs_running 40\n' > "$T/stat"
    wait_for "[ \"\$(wc -l < '$T/s.jobs')\" = 2 ]"; printf 'procs_running 1\n' > "$T/stat"
    go s; wait
    check "jobserver: a run that stalled the machine runs again with half its count ($(paste -sd';' "$T/s.jobs"))" \
        "[ \"\$(paste -sd';' '$T/s.jobs')\" = '4 --jobserver-auth=fifo:$js;2 -j2 --jobserver-auth=fifo:$js' ]"
    check "jobserver: the stop is kept in the file stalls, for a count by day ($(cat "$T/stalls"))" \
        "[ \"\$(wc -l < '$T/stalls')\" = 1 ] && grep -qP '^\\d{4}-\\d\\d-\\d\\d \\d\\d:\\d\\d:\\d\\d\\t4\\tprocs_running = 39, limit 8\\tthe stalled one\$' '$T/stalls'"
}

jrun() { echo "echo \$LOCK_JOBS >> '$T/$1.jobs'; $(hold_until "$1")"; } # NAME: hold_until NAME, its jobs added to T/NAME.jobs
case_stall() { # the stall watch (DraVee, 2026-12-15): a stall that lasts LOCK_STALL_FOR stops the newest build still in
    # its first LOCK_STALL_WINDOW whose jobs lock.sh gave, says so in its output with the measure, its limit and the jobs
    # before and after, and runs it again with half its jobs; a run past its window, one whose caller set its jobs and
    # one with a single job are left alone; a bad value is refused, named
    local out rc p c at rest
    export LOCK_NCPU=8 LOCK_STALL_WINDOW=3 LOCK_STALL_FOR=2 LOCK_PROC_STAT=$T/stat LOCK_PROC_PRESSURE=$T/psi
    mkdir -p "$T/psi"
    printf 'procs_running 1\n' > "$T/stat"
    out=$(LOCK_STALL_WINDOW=x lk build true 2>&1); rc=$?
    check "stall: LOCK_STALL_WINDOW=x is refused, its value said (exit $rc): $out" \
        "[ $rc = 2 ] && grep -qF \"LOCK_STALL_WINDOW='x' is not a number of minutes\" <<< \"\$out\""
    out=$(LOCK_STALL_FOR=0 lk build true 2>&1); rc=$?
    check "stall: LOCK_STALL_FOR=0 is refused, its value said (exit $rc): $out" \
        "[ $rc = 2 ] && grep -qF \"LOCK_STALL_FOR='0' is not whole seconds from 1 to 9999; unset, it is 15\" <<< \"\$out\""
    LOCK_LABEL="the old one" lkl build sh -c "$(jrun old)" 2> "$T/old.err" &
    wait_for "[ -e '$T/old' ]"
    p=$(pid_of 'the old one'); read -r c at rest < "$T/prio/$p.run"
    printf '%s %s\n' "$c" $((at - 600000000)) > "$T/prio/$p.run" # its command started 10 min ago: past its window
    LOCK_JOBS=2 LOCK_LABEL="the given one" lkl build sh -c "$(jrun given)" 2> "$T/given.err" &
    wait_for "[ -e '$T/given' ]"
    printf 'procs_running 99\n' > "$T/stat"
    sleep 5
    printf 'procs_running 1\n' > "$T/stat"
    check "stall: a run past its window and one whose caller set its jobs are left alone, the watch of the young one on" \
        "[ \"\$(cat '$T/old.jobs')\" = 8 ] && [ \"\$(cat '$T/given.jobs')\" = 2 ] && [ ! -e '$T/stall' ] && ! grep -q stalled '$T/old.err' '$T/given.err'"
    LOCK_LABEL="the middle one" lkl build sh -c "$(jrun mid)" 2> "$T/mid.err" &
    wait_for "[ -e '$T/mid' ]"
    LOCK_LABEL="the new one" lkl build sh -c "$(jrun new)" 2> "$T/new.err" &
    wait_for "[ -e '$T/new' ]"
    check "stall: the middle one got 3 jobs, the new one 2" "[ \"\$(cat '$T/mid.jobs')\" = 3 ] && [ \"\$(cat '$T/new.jobs')\" = 2 ]"
    printf 'procs_running 99\n' > "$T/stat"
    wait_for "grep -q stalled '$T/new.err'"
    printf 'procs_running 1\n' > "$T/stat"
    check "stall: the newest young run stops, and says why, its limit and its jobs before and after ($(cat "$T/new.err"))" \
        "grep -qxF 'lock.sh: the machine stalled (procs_running = 98, limit 16, for 2 s); this run stops now and reruns with 1 job (it had 2)' '$T/new.err'"
    check "stall: it runs again with half its jobs" "wait_for \"[ \\\"\\\$(paste -sd' ' '$T/new.jobs')\\\" = '2 1' ]\""
    check "stall: status says the rerun's jobs and why" \
        "seen status '^ +jobs: 1 \(a rerun after a stall, half of 2; the room gave [0-9]+: 8 CPUs; .*\)\$'"
    check "stall: the older young run, the old one and the given one go on" \
        "[ \"\$(cat '$T/mid.jobs')\" = 3 ] && [ \"\$(cat '$T/old.jobs')\" = 8 ] && [ \"\$(cat '$T/given.jobs')\" = 2 ] && ! grep -q stalled '$T/mid.err' '$T/old.err' '$T/given.err'"
    printf 'some avg10=40.00 avg60=0.00 avg300=0.00 total=1\nfull avg10=30.00 avg60=0.00 avg300=0.00 total=1\n' > "$T/psi/memory"
    wait_for "grep -q stalled '$T/mid.err'"
    rm -f "$T/psi/memory"
    check "stall: memory pressure stops the next one; the newest runs a single job and is passed over ($(cat "$T/mid.err"))" \
        "grep -qxF 'lock.sh: the machine stalled (memory pressure (full avg10) = 30.00%, limit 10%, for 2 s); this run stops now and reruns with 1 job (it had 3)' '$T/mid.err' && [ \"\$(paste -sd' ' '$T/new.jobs')\" = '2 1' ]"
    check "stall: and it runs again with 1" "wait_for \"[ \\\"\\\$(paste -sd' ' '$T/mid.jobs')\\\" = '3 1' ]\""
    go old; go given; go mid; go new; wait
    check "stall: one line said in each stopped run, none in the others" \
        "[ \"\$(grep -c stalled '$T/new.err')\" = 1 ] && [ \"\$(grep -c stalled '$T/mid.err')\" = 1 ] && ! grep -q stalled '$T/old.err' '$T/given.err'"
}

case_multiline_line() { # a multiline command (e.g. bash -c $'...\n...') stays a single line in who/, line, status, and statusline.sh
    local out st p f sl_out cmd
    cmd=$(printf 'touch "%s/ml"\nuntil [ -e "%s/ml.go" ]; do\n  sleep 0.05\ndone\n' "$T" "$T")
    lk build bash -c "$cmd" &
    wait_for "[ -e '$T/ml' ]"
    out=$(lk line)
    check "multiline: lock.sh line is a single line" \
        "[ \"\$(wc -l <<<\"\$out\")\" = 1 ] && [[ \$out == 'cpu bash -c touch'*'| builds 1/3 | gpu free' ]]"
    st=$(lk status)
    check "multiline: lock.sh status keeps holder label on one line" \
        "grep -qE '^  HOLDS  shared    medium pid [0-9]+ +bash -c touch ' <<<\"\$st\""
    for f in "$T"/who/*; do p=${f##*/}; break; done
    printf 'legacy\r\nline2\nline3\n' > "$T/who/$p"
    out=$(lk line)
    check "multiline: legacy multiline who file collapses to one line" \
        "[ \"\$(wc -l <<<\"\$out\")\" = 1 ] && [ \"\$out\" = 'cpu legacy line2 line3 | builds 1/3 | gpu free' ]"
    sl_out=$(printf '%s' '{"model":{"display_name":"Opus"},"context_window":{"used_percentage":10}}' | \
        STATUSLINE_DIR="$T/sl_usage" STATUSLINE_USAGE="$T/sl_state/usage.json" \
        STATUSLINE_PROGRESS="$T/sl_prog" STATUSLINE_BOT_LINE="" STATUSLINE_DETAIL=1 \
        STATUSLINE_LOCK="$L" STATUSLINE_LOCK_WAIT=20 bash "$(dirname "$L")/statusline.sh") # with every case at once, line takes over 1 s
    check "multiline: statusline.sh stays 2 lines against live multiline holder" \
        "[ \"\$(wc -l <<<\"\$sl_out\")\" = 2 ] && [[ \$(sed -n 2p <<<\"\$sl_out\") == *'| cpu legacy line2 line3 | builds 1/3 | gpu free' ]]"
    go ml; wait
}

case_measure_requeue() { # automatic measure-starvation / underutilized-holder requeue
    local out rc bpid
    out=$(LOCK_MEASURE_REQUEUE_AFTER=bad lk build true 2>&1); rc=$?
    check "measure_requeue: invalid LOCK_MEASURE_REQUEUE_AFTER refused (exit 2)" \
        "[ $rc = 2 ] && grep -q \"LOCK_MEASURE_REQUEUE_AFTER='bad'\" <<<\"\$out\""

    # (a) Slow shared build runs; measure arrives with LOCK_MEASURE_REQUEUE_AFTER=1 and 2 yielding builds (plus low CPU busy)
    #     -> measure automatically requeues the shared holder, finishes immediately, then holder restarts cleanly (rc=0)
    LOCK_LABEL="slow-build" lk build sh -c "
        n=\$(cat '$T/runs' 2>/dev/null || echo 0); n=\$((n + 1)); echo \$n > '$T/runs'
        touch '$T/b.run'\$n
        if [ \$n = 1 ]; then sleep 20; fi
        $(stamp b.done)
    " > "$T/b.out" 2>&1 & bpid=$!
    wait_for "[ -e '$T/b.run1' ]"
    LOAD_MAX=1000 LOCK_LABEL="quick-meas" LOCK_MEASURE_REQUEUE_AFTER=1 LOCK_MEASURE_REQUEUE_QUEUE=2 LOCK_MEASURE_REQUEUE_UTIL=60 LOCK_MEASURE_CPU_BUSY=1.0 \
        lk measure sh -c "$(stamp m.ran)" > "$T/m.out" 2>&1 & mpid=$!
    wait_for "[ \$(inkernel cpu waits WRITE) = 1 ]"
    LOCK_LABEL="queued-1" lk build true & q1=$!
    LOCK_LABEL="queued-2" lk build true & q2=$!
    wait "$mpid"; mrc=$?
    wait "$bpid"; brc=$?
    wait "$q1" "$q2"
    check "measure_requeue: measure requeued holder and ran immediately (mrc=$mrc, brc=$brc)" \
        "[ $mrc = 0 ] && [ $brc = 0 ] && [ -e '$T/b.run2' ] && before m.ran b.done"
    check "measure_requeue: logged clear requeue notice on stderr" \
        "grep -q 'requeuing shared holder pid ' '$T/m.out'"

    # Even an urgent measurement cannot restart a command past the young-run limit.
    LOCK_LABEL=established lkl build sh -c "$(hold_until old)" > "$T/old.out" 2>&1 & bpid=$!
    wait_for "[ -e '$T/old' ]"
    LOAD_MAX=1000 LOCK_LABEL=protect LOCK_PRIORITY=urgent LOCK_REQUEUE_RUN=0.01 LOCK_MEASURE_REQUEUE_AFTER=1 \
        LOCK_MEASURE_REQUEUE_QUEUE=0 LOCK_MEASURE_REQUEUE_UTIL=100 LOCK_MEASURE_CPU_BUSY=0.1 \
        lkl measure sh -c "$(stamp protected)" > "$T/protect.out" 2>&1 & mpid=$!
    wait_for "is_state protect asks"
    sleep 3 # past both the 0.6 s young-run limit and the 1 s requeue check
    go old; wait "$bpid" "$mpid"
    check "measure_requeue: a long run finishes without a restart" \
        "before old.end protected && ! grep -q 'requeuing shared holder' '$T/protect.out'"

    # (b) Urgent holder (coordinator-build) is NEVER requeued by measure
    LOCK_LABEL="coordinator-build" LOCK_PRIORITY=urgent lk build sh -c "$(hold_until urg)" > "$T/u.out" 2>&1 & upid=$!
    wait_for "[ -e '$T/urg' ]"
    LOAD_MAX=1000 LOCK_LABEL="meas-vs-urg" LOCK_MEASURE_REQUEUE_AFTER=1 LOCK_MEASURE_REQUEUE_QUEUE=0 LOCK_MEASURE_REQUEUE_UTIL=100 LOCK_MEASURE_CPU_BUSY=0.1 \
        lk measure sh -c "$(stamp m2.ran)" > "$T/m2.out" 2>&1 & m2pid=$!
    sleep 2.2
    check "measure_requeue: urgent holder is never requeued" "[ ! -e '$T/m2.ran' ] && ! grep -q 'requeuing shared holder' '$T/m2.out'"
    go urg; wait "$upid" "$m2pid"

    # (c) Holder already requeued twice is NEVER requeued a 3rd time
    LOCK_LABEL="requeued-twice" lk build sh -c "$(hold_until rt)" > "$T/rt.out" 2>&1 & rtpid=$!
    wait_for "[ -e '$T/rt' ]"
    local sf rpid s_rt
    for sf in "$T"/prio/*.slot; do rpid=${sf##*/}; rpid=${rpid%%.*}; s_rt=$(awk '{print $3}' "$sf" 2>/dev/null); break; done
    echo "$s_rt 2" > "$T/prio/$rpid.requeues"
    LOAD_MAX=1000 LOCK_LABEL="meas-vs-rt" LOCK_MEASURE_REQUEUE_AFTER=1 LOCK_MEASURE_REQUEUE_QUEUE=0 LOCK_MEASURE_REQUEUE_UTIL=100 LOCK_MEASURE_CPU_BUSY=0.1 \
        lk measure sh -c "$(stamp m3.ran)" > "$T/m3.out" 2>&1 & m3pid=$!
    sleep 2.2
    check "measure_requeue: holder already requeued twice is never requeued" "[ ! -e '$T/m3.ran' ] && ! grep -q 'requeuing shared holder' '$T/m3.out'"
    go rt; wait "$rtpid" "$m3pid"

    # (d) lock.sh requeue accepts numeric PID directly (both lock.sh PID and running command PID)
    LOCK_LABEL="pid-requeue-target" lk build sh -c "
        n=\$(cat '$T/pruns' 2>/dev/null || echo 0); n=\$((n + 1)); echo \$n > '$T/pruns'
        touch '$T/pr.run'\$n
        if [ \$n = 1 ]; then sleep 20; fi
    " > "$T/pr.out" 2>&1 & prpid=$!
    wait_for "[ -e '$T/pr.run1' ]"
    local pr_cmd_pid
    for sf in "$T"/prio/*.run; do pr_cmd_pid=$(awk '{print $1}' "$sf" 2>/dev/null); break; done
    out=$(lk requeue "$pr_cmd_pid" 2>&1); rc=$?
    wait "$prpid"; pr_rc=$?
    check "requeue accepts running command numeric PID directly ($pr_cmd_pid)" \
        "[ $rc = 0 ] && [ $pr_rc = 0 ] && [ -e '$T/pr.run2' ] && grep -q 'requeued:' <<<\"\$out\""

    # (e) Regression: medium measure preempting an aged medium shared holder (past LOCK_AGE_STEP) MUST NOT suffer
    #     priority inversion (requeued holder must not age to high and jump ahead of the measure that preempted it)
    LOCK_AGE_STEP=0.02 LOCK_LABEL="aged-holder" lk build sh -c "
        n=\$(cat '$T/agruns' 2>/dev/null || echo 0); n=\$((n + 1)); echo \$n > '$T/agruns'
        date +%s.%N > '$T/ag.run'\$n
        if [ \$n = 1 ]; then sleep 20; fi
        $(stamp ag.done)
    " > "$T/ag.out" 2>&1 & agpid=$!
    wait_for "[ -e '$T/ag.run1' ]"
    sleep 2.5 # > 2x LOCK_AGE_STEP (1.2s): would previously jump medium->high upon requeue
    LOAD_MAX=1000 LOCK_AGE_STEP=0.02 LOCK_PRIORITY=medium LOCK_LABEL="med-meas-vs-aged" \
        LOCK_MEASURE_REQUEUE_AFTER=1 LOCK_MEASURE_REQUEUE_QUEUE=0 LOCK_MEASURE_REQUEUE_UTIL=100 LOCK_MEASURE_CPU_BUSY=0.5 \
        lk measure sh -c "$(stamp m_age.start); sleep 0.5; $(stamp m_age.done)" > "$T/m_age.out" 2>&1 & magpid=$!
    wait "$magpid"; mag_rc=$?
    wait "$agpid"; ag_rc=$?
    check "measure_requeue: aged medium holder does not jump ahead of medium measure (mrc=$mag_rc, brc=$ag_rc)" \
        "[ $mag_rc = 0 ] && [ $ag_rc = 0 ] && [ -e '$T/ag.run2' ] && before m_age.done ag.run2"

    # (g) Measurements one behind the other, each asked before the last one ends: a build of their level that has waited past
    #     LOCK_AGE_STEP goes before the next one, and that one does not take its turn back
    LOAD_MAX=1000 LOCK_LABEL="first-meas" lk measure sh -c "$(hold_until fm)" > /dev/null 2>&1 & local fmpid=$!
    wait_for "[ -e '$T/fm' ]"
    LOCK_AGE_STEP=0.02 LOCK_LABEL="patient-build" lk build sh -c "
        echo run >> '$T/pb.runs'; $(hold_until pb)" > "$T/pb.out" 2>&1 & local pbpid=$!
    wait_for "is_state 'patient-build' yields || [ \"\$(cat '$T/prio/'\$(pid_of 'patient-build') 2> /dev/null)\" = high ]"
    wait_for "[ \"\$(cat '$T/prio/'\$(pid_of 'patient-build') 2> /dev/null)\" = high ]"
    LOAD_MAX=1000 LOCK_LABEL="next-meas" LOCK_MEASURE_REQUEUE_AFTER=1 LOCK_MEASURE_REQUEUE_QUEUE=0 LOCK_MEASURE_REQUEUE_UTIL=100 LOCK_MEASURE_CPU_BUSY=0.1 \
        lk measure sh -c "$(stamp nm)" > "$T/nm.out" 2>&1 & local nmpid=$!
    wait_for "is_state 'next-meas' asks || is_state 'next-meas' yields"
    go fm
    wait_for "[ -e '$T/pb' ]"; rc=$?
    check "measure_requeue: a build that waited past LOCK_AGE_STEP goes before the next measurement of its level" "[ $rc = 0 ] && [ ! -e '$T/nm' ]"
    sleep 2.5
    check "measure_requeue: ... and that measurement does not send it back" \
        "[ ! -e '$T/nm' ] && [ \"\$(wc -l < '$T/pb.runs')\" = 1 ] && ! grep -q 'requeuing shared holder' '$T/nm.out'"
    go pb; wait "$fmpid" "$pbpid" "$nmpid"
    check "measure_requeue: ... it runs once the build has ended" "before pb.end nm"

    # (h) A measurement, a build and a measurement, asked in this order behind one that runs, and all of them risen by their
    #     wait: they go in this order. The build gives way to the first, so it does not stand in the kernel's queue yet
    local hpid apid bpid2 name
    risen() { [ "$(cat "$T/prio/$(pid_of "$1")" 2> /dev/null)" = high ]; } # LABEL
    LOAD_MAX=1000 LOCK_LABEL="row-holder" lk measure sh -c "$(hold_until row)" > /dev/null 2>&1 & hpid=$!
    wait_for "[ -e '$T/row' ]"
    LOAD_MAX=1000 LOCK_AGE_STEP=0.02 LOCK_LABEL="row-1" lk measure sh -c "$(stamp row1)" > /dev/null 2>&1 & apid="$!"
    wait_for "is_state 'row-1' asks"
    LOCK_AGE_STEP=0.02 LOCK_LABEL="row-2-build" lk build sh -c "$(stamp row2); sleep 0.3; $(stamp row2.done)" > /dev/null 2>&1 & apid="$apid $!"
    wait_for "is_state 'row-2-build' yields"
    LOAD_MAX=1000 LOCK_AGE_STEP=0.02 LOCK_LABEL="row-3" lk measure sh -c "$(stamp row3)" > /dev/null 2>&1 & apid="$apid $!"
    for name in row-1 row-2-build row-3; do wait_for "risen $name"; done
    go row; wait "$hpid" $apid
    check "measure_requeue: of those that rose by their wait the first asked goes first, a build among measurements too" \
        "before row1 row2 && before row2.done row3"
    # (i) ... but an urgent measurement sends a build back that had risen by its wait
    LOAD_MAX=1000 LOCK_LABEL="third-meas" lk measure sh -c "$(hold_until tm)" > /dev/null 2>&1 & hpid=$!
    wait_for "[ -e '$T/tm' ]"
    LOCK_AGE_STEP=0.02 LOCK_LABEL="long-aged-build" lk build sh -c "
        n=\$(cat '$T/laruns' 2>/dev/null || echo 0); n=\$((n + 1)); echo \$n > '$T/laruns'
        touch '$T/la.run'\$n; if [ \$n = 1 ]; then sleep 20; fi; $(stamp la.done)" > "$T/la.out" 2>&1 & apid=$!
    wait_for "[ \"\$(cat '$T/prio/'\$(pid_of 'long-aged-build') 2> /dev/null)\" = high ]"
    go tm; wait_for "[ -e '$T/la.run1' ]"
    LOAD_MAX=1000 LOCK_LABEL="urgent-meas" LOCK_MEASURE_REQUEUE_AFTER=1 LOCK_MEASURE_REQUEUE_QUEUE=0 LOCK_MEASURE_REQUEUE_UTIL=100 LOCK_MEASURE_CPU_BUSY=0.1 \
        lk measure sh -c "$(stamp um)" > "$T/um.out" 2>&1 & bpid2=$!
    wait_for "is_state 'urgent-meas' asks"; sleep 2.2
    check "measure_requeue: one that is not urgent leaves it alone" "[ ! -e '$T/la.run2' ] && ! grep -q 'requeuing shared holder' '$T/um.out'"
    lk speedup urgent-meas > /dev/null
    wait "$bpid2"; rc=$?
    wait "$hpid" "$apid"
    check "measure_requeue: ... and once it is sped up it sends back a build that had risen by its wait (exit $rc)" "[ $rc = 0 ] && [ -e '$T/la.run2' ] && before um la.done"

    # (f) Regression: high-priority shared holder preempted by high measure (and aged low holder by medium measure)
    #     always waits until the measure finishes before restarting (no priority inversion or mutual yield)
    LOCK_PRIORITY=high LOCK_LABEL="high-holder" lk build sh -c "
        n=\$(cat '$T/hiruns' 2>/dev/null || echo 0); n=\$((n + 1)); echo \$n > '$T/hiruns'
        date +%s.%N > '$T/hi.run'\$n
        if [ \$n = 1 ]; then sleep 20; fi
        $(stamp hi.done)
    " > "$T/hi.out" 2>&1 & hipid=$!
    wait_for "[ -e '$T/hi.run1' ]"
    LOAD_MAX=1000 LOCK_PRIORITY=high LOCK_LABEL="high-meas-vs-high" \
        LOCK_MEASURE_REQUEUE_AFTER=1 LOCK_MEASURE_REQUEUE_QUEUE=0 LOCK_MEASURE_REQUEUE_UTIL=100 LOCK_MEASURE_CPU_BUSY=0.5 \
        lk measure sh -c "$(stamp m_hi.start); sleep 0.5; $(stamp m_hi.done)" > "$T/m_hi.out" 2>&1 & mhipid=$!
    wait "$mhipid"; mhi_rc=$?
    wait "$hipid"; hi_rc=$?
    check "measure_requeue: high holder preempted by high measure waits for measure to finish (mrc=$mhi_rc, brc=$hi_rc)" \
        "[ $mhi_rc = 0 ] && [ $hi_rc = 0 ] && [ -e '$T/hi.run2' ] && before m_hi.done hi.run2"
}

case_mark() { # a run's processes are known by a mark in their environment, whoever their parent is (2026-12-23: two searches
    # whose shell had ended ran on into a timed race). A stop takes them; what a run leaves at its end is named, and
    # stopped once a measurement gets the machine. A process with no mark is never touched, whatever its command line says
    local a m n rc by kid
    # (the sleepers end by themselves after 100 s, whatever fails)
    # NAME: starts a sleeper detached from the command, in its own session, by a shell that ends at once; its pid in T/NAME
    detach() { echo "(setsid sh -c 'echo \$\$ > \"$T/$1.tmp\" && mv \"$T/$1.tmp\" \"$T/$1\"; exec sleep 100' > /dev/null 2>&1 &)"; }
    bystander() { # MARK: a process of nobody's run with the very words of the mark on its command line; its pid in by
        env -u LOCK_RUN_MARK setsid sh -c 'sleep 100; :' sh "LOCK_RUN_MARK=$1" > /dev/null 2>&1 & by=$!
    }
    alive() { kill -0 "$1" 2> /dev/null; }

    # a measurement sends a build back to the queue: the detached one is gone before the measurement's command runs
    LOCK_LABEL="leaves one" lk build sh -c "
        n=\$(cat '$T/runs' 2> /dev/null || echo 0); n=\$((n + 1)); echo \$n > '$T/runs'; echo \"\$LOCK_RUN_MARK\" > '$T/mark'
        [ \$n = 1 ] || exit 0
        $(detach one); touch '$T/up'; sleep 20" > "$T/b.out" 2>&1 & a=$!
    wait_for "[ -e '$T/up' ] && [ -s '$T/one' ]"; kid=$(cat "$T/one"); bystander "$(cat "$T/mark")"
    check "mark: the detached one's parent is not the command, nor anything under it" \
        "! grep -qx \"PPid:.\$(cmd_pid 'leaves one')\" /proc/$kid/status"
    LOAD_MAX=1000 LOCK_LABEL="takes it" LOCK_MEASURE_REQUEUE_AFTER=1 LOCK_MEASURE_REQUEUE_QUEUE=0 LOCK_MEASURE_REQUEUE_UTIL=100 LOCK_MEASURE_CPU_BUSY=0.1 \
        lk measure sh -c "kill -0 $kid 2> /dev/null && echo there > '$T/m1' || echo gone > '$T/m1'" 2> "$T/m1.err"; rc=$?
    check "mark: a requeue for a measurement stops the detached one before the measurement runs ($(cat "$T/m1"), exit $rc)" \
        "[ $rc = 0 ] && [ \"\$(cat '$T/m1')\" = gone ] && ! alive $kid"
    check "mark: ... and not a process that only has the mark on its command line" "alive $by"
    wait "$a"; rc=$?
    check "mark: the build it stopped ran again ($rc)" "[ $rc = 0 ] && [ \"\$(cat '$T/runs')\" = 2 ]"
    kill "$by"

    # the normal end: named, left alone by a build, stopped by the next measurement
    lk build sh -c "$(detach two); echo \"\$LOCK_RUN_MARK\" > '$T/mark'; until [ -s '$T/two' ]; do sleep 0.05; done" 2> "$T/b2.err"; rc=$?
    kid=$(cat "$T/two"); bystander "$(cat "$T/mark")"
    check "mark: what a run left is named at its end, with its pid and command (exit $rc): $(cat "$T/b2.err")" \
        "[ $rc = 0 ] && grep -q \"the command ended and left running: pid $kid 'sleep 100'\" '$T/b2.err'"
    lk build true 2> "$T/b3.err"
    check "mark: another build leaves it alone, and does not name it" "alive $kid && ! grep -q 'left running' '$T/b3.err'"
    LOAD_MAX=1000 lk measure sh -c "kill -0 $kid 2> /dev/null && echo there > '$T/m2' || echo gone > '$T/m2'" 2> "$T/m2.err"; rc=$?
    check "mark: the next measurement stops it before its command runs, said: $(cat "$T/m2.err")" \
        "[ $rc = 0 ] && [ \"\$(cat '$T/m2')\" = gone ] && grep -q \"stopped for this measurement, left by runs that have ended: pid $kid \" '$T/m2.err' && alive $by"
    kill "$by"
    lk build sh -c "sleep 0.2 & exit 3" 2> "$T/b4.err"; rc=$?
    check "mark: one that ends by itself within half a second is not named (exit $rc)" "[ $rc = 3 ] && ! grep -q 'left running' '$T/b4.err'"

    # one signal ends the lock.sh and its command together, as a timeout around both sends it to their whole group, but not
    # what has a session of its own: five times, as the command may be gone by the time its lock.sh looks for it, or not yet
    m=0
    for n in 1 2 3 4 5; do
        rm -f "$T/three" "$T/cmd"
        setsid bash "$L" build sh -c "$(detach three); touch '$T/cmd'; sleep 61" 2>> "$T/b5.err" & a=$!
        wait_for "[ -s '$T/three' ] && [ -e '$T/cmd' ]"; kid=$(cat "$T/three")
        kill -TERM -- "-$a"; wait "$a"
        ! alive "$kid" || { m=$((m + 1)); kill "$kid"; }
    done
    check "mark: a TERM to a lock.sh and its command at once ends what the command had detached (left $m of 5 times)" "[ $m = 0 ]"

    # a lock.sh that a command detached is a request of its own: the measurement that comes between leaves it and its flock
    LOCK_LABEL=outer lk build sh -c "$(hold_until o1); (LOCK_LABEL=own setsid timeout 60 bash '$L' build sh -c \"$(stamp own)\" > '$T/own.out' 2>&1 &); $(hold_until o2)" 2> "$T/o.err" & a=$!
    wait_for "[ -e '$T/o1' ]"
    LOAD_MAX=1000 LOCK_LABEL=between lk measure sh -c "$(hold_until m3)" 2> "$T/m3.err" & m=$!
    wait_for "is_state between yields || is_state between asks || [ \$(inkernel cpu waits WRITE) = 1 ]"
    go o1; wait_for "[ -e '$T/o2' ] && [ -n \"\$(pid_of own)\" ]"; n=$(pid_of own)
    go o2; wait "$a"; wait_for "[ -e '$T/m3' ]"
    check "mark: a lock.sh that an ended command left waiting is neither named nor stopped" \
        "alive $n && ! grep -q 'left running' '$T/o.err' && ! grep -q 'stopped for this' '$T/m3.err'"
    go m3; wait "$m"; wait_for "[ -s '$T/own' ]"
    check "mark: ... and has its turn after the measurement" "before m3.end own"
    wait_for "[ -z \"\$(pid_of own)\" ]"

    # what a device run starts is left alone, one inside a build too: the first adb starts the server that all use
    echo 'phone shared a phone' > "$T/devices"
    lk device-shared phone sh -c "$(detach four); until [ -s '$T/four' ]; do sleep 0.05; done" 2> "$T/d1.err"
    lk build bash "$L" device-shared phone sh -c "$(detach five); until [ -s '$T/five' ]; do sleep 0.05; done" 2> "$T/d2.err"
    LOAD_MAX=1000 lk measure true 2> "$T/m5.err"
    check "mark: what a device run started is neither named nor stopped, one inside a build too: $(cat "$T/d1.err" "$T/d2.err" "$T/m5.err")" \
        "alive $(cat "$T/four") && alive $(cat "$T/five") && ! grep -q 'left running\|stopped for this' '$T/d1.err' '$T/d2.err' '$T/m5.err'"
    kill "$(cat "$T/four")" "$(cat "$T/five")"

    # one that has a terminal is a person's: named, and left
    lk build sh -c "m=\$LOCK_RUN_MARK; env -u LOCK_RUN_MARK setsid script -qec \"env LOCK_RUN_MARK='\$m' sh -c 'echo \\\$\\\$ > $T/tty; exec sleep 100'\" /dev/null < /dev/null > /dev/null 2>&1 &
        until [ -s '$T/tty' ]; do sleep 0.05; done" 2> /dev/null
    kid=$(cat "$T/tty")
    LOAD_MAX=1000 lk measure true 2> "$T/m4.err"
    check "mark: one with a terminal is named and left: $(cat "$T/m4.err")" "alive $kid && grep -q \"left running beside this measurement, as it has a terminal: pid $kid \" '$T/m4.err'"
    kill "$kid"
}

case_device() { # a device: those that share it run together; one that wants it alone waits for them, lets nobody new in while
    # it waits, and runs alone; a device of the devices file only, and one that is "alone" is never shared
    local a b x c rc
    printf '# comment\nphone shared a fast one\nconsole alone\n' > "$T/devices"
    LOCK_LABEL="tests a" lk device-shared phone bash -c "$(hold_until a)" & a=$!
    LOCK_LABEL="tests b" lk device-shared phone bash -c "$(hold_until b)" & b=$!
    wait_for "[ -e '$T/a' ] && [ -e '$T/b' ]"
    check "device: two that share it run at once" "seen devices '^phone shared 2 waits 0'"
    LOCK_PRIORITY=high LOCK_LABEL="a timing" lk device phone bash -c "$(stamp x); $(hold_until x1)" & x=$!
    wait_for "lk devices phone | grep -q 'exclusive 2 waits 1'"
    LOCK_LABEL="tests c" lk device-shared phone bash -c "$(stamp c)" & c=$!
    wait_for "lk devices phone | grep -q 'waits 2'"
    lk status > "$T/st"
    check "device: status has its section: the holders, their commands, the waiters in order, a free one" \
        "grep -qx 'Device phone:' '$T/st' && [ \$(grep -c 'HOLDS  shared    medium pid .* tests [ab]' '$T/st') = 2 ] && grep -A1 'waits  exclusive high   pid .* a timing' '$T/st' | grep -q ', 1st in line' && grep -A1 'waits  shared    medium pid .* tests c' '$T/st' | grep -q ', 2nd in line' && grep -qx 'Device console: free' '$T/st'"
    go a; sleep 0.3
    check "device: one that wants it alone waits for every holder" "[ ! -e '$T/x' ] && [ ! -e '$T/c' ]"
    go b; wait_for "[ -e '$T/x1' ]"
    check "device: ... then runs alone, before the one that asked later" "[ ! -e '$T/c' ] && lk devices phone | grep -q '^phone exclusive 1 waits 1'"
    go x1; wait "$a" "$b" "$x" "$c"
    check "device: the order was shared, alone, shared" "before a.end x && before b.end x && before x1.end c"
    LOCK_LABEL=long lk device phone bash -c 'trap "echo ended > ended; exit 7" TERM; touch up; while :; do sleep 0.05; done' & x=$!
    wait_for "[ -e '$T/up' ]"; b=$(echo "$T"/prio/*.device); b=${b##*/}; kill -TERM "${b%%.*}"; wait "$x"; rc=$?
    check "device: a TERM goes on to the command, whose exit status comes back ($rc)" "[ $rc = 7 ] && [ -e '$T/ended' ] && lk devices phone | grep -q free"
    lk device-shared console true 2> "$T/err"; rc=$?
    check "device: one that is for one at a time is not shared (exit $rc)" "[ $rc = 2 ] && grep -q 'one at a time' '$T/err'"
    lk device fridge true 2> "$T/err"; rc=$?
    check "device: a name with no line is refused, with those there are (exit $rc)" "[ $rc = 2 ] && grep -q 'fridge.*phone console' '$T/err'"
    lk devices phone battery low
    check "device: what was said of one is in its section" "lk status | grep -qx 'Device phone: battery low'"
    touch -d '3 minutes ago' "$T/device-phone.state"
    check "device: ... for two minutes" "lk status | grep -qx 'Device phone: free'"
}

cases="board device nosplit before wait_free share gpu_basic yield disk misc leftover fd superblock comm misread
    linked urgent_reserved refuse low_measure low_load runs running high_measure equal fifo file gpu late race shared stale gpu_kill gpu_shared
    busy notice hold patience measure_line line_priority line_load retry behind minutes gpu_wait gpu_backoff split split_gpu_shared split_whole
    load_wait nice badcpus slots slots_prio slots_kill slots_lane slots_hold slots_measure slots_cpu slots_value slots_live line_slots
    watched watched_split speedup speedup_old pause pause_default pause_refuse pause_measure pause_blocked pause_gpu
    pause_split pause_inner rerun rerun_refuse rerun_old rerun_inner rerun_conflict rerun_all rerun_kill rerun_protocol rerun_gpu_shared
    requeue slots_auto elastic preempt measure_requeue mark stage age urgent_age infra young preempt_limits build_kill option gate io_gate multiline_line jobs jobserver stall"
cases=${LOCK_TEST_CASES:-$cases} # a mutant pass runs the cases it reaches
for c in $cases; do declare -F "case_$c" > /dev/null || { echo "FAIL no case named '$c' (LOCK_TEST_CASES)"; fail=1; }; done
# All 96 at once were 24 a CPU on GitHub's runner: there a check of 110 s failed in one case at most, and one of 160 s, on a
# slower machine, in 4 to 24, all of them requests and waits that ran out of time (30 checks, 2026-12-22 and 23)
at_once=${LOCK_TEST_JOBS:-$((4 * $(getconf _NPROCESSORS_ONLN)))}
R=$(mktemp -d)
for c in $cases; do
    while [ "$(jobs -rp | wc -l)" -ge "$at_once" ]; do wait -n; done
    (
        T=$R/$c; mkdir "$T"; export CLAUDE_LOCK_DIR=$T
        cd "$T" # no request of a case runs in a real repository, which a rerun would rebase
        "case_$c"
        check "$c: no label or mark is left behind" "[ -z \"\$(find '$T/who' '$T/prio' -type f)\" ]"
    ) > "$R/$c.out" 2>&1 &
done
wait
for c in $cases; do cat "$R/$c.out"; done
grep -q '^FAIL' "$R"/*.out && fail=1
rm -rf "$R"
[ "$fail" = 0 ] && echo "machine-lock: passed" || { echo "machine-lock: FAILED"; exit 1; }
