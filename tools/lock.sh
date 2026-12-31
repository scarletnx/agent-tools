#!/bin/bash
# lock.sh: one machine, several sessions and agents. Locks taken in a fixed order, so nobody deadlocks and no run
# lands inside a timing measurement.
#   lock.sh build   CMD...  shared CPU lock at LOCK_NICE (0 unless set): builds, ctest, recompiles, anything that tolerates company. With
#                           the CPUs split (below), the builds' lock instead, on the builds' CPUs: it waits for no
#                           measurement and keeps none out. It does not start while a GPU request labelled
#                           "$LOCK_WATCHED..." holds or waits (a person plays it), and starts by itself once none does
#   lock.sh measure CMD...  exclusive CPU lock, then the builds' lane drained, then waits (LOCK_LOAD_WAIT at most) for
#                           the CPUs busy under LOAD_MAX (default 2), with the CPUs split only the measurement's,
#                           and the command runs on them
#   lock.sh gpu     CMD...  the exclusive GPU lock, then the shared CPU lock: a game, an emulator, a Vulkan run
#   lock.sh gpu-shared CMD... the GPU lock shared, then the shared CPU lock: a correctness test that times nothing (a
#                           headless Vulkan check); several run at once, none beside a gpu or gpu-measure run. With
#                           the CPUs split, the builds' lock in place of the CPU lock, on the builds' CPUs at LOCK_NICE
#                           A gpu or gpu-shared request holds nothing while it waits for the GPU, and with the GPU
#                           it waits GPU_CPU_WAIT seconds (default 10) for the CPU lock, else it gives the GPU back
#                           and asks again: so it never keeps a measurement or a gpu-measure run out while it waits
#   lock.sh gpu-measure CMD... exclusive CPU lock, then the exclusive GPU lock: a timed GPU run
#   lock.sh device NAME CMD...  the device NAME alone (a phone, a console; the names are the lock folder's file devices):
#                           a timed run on it, its camera. It waits until those that have it shared end what they run,
#                           and nobody else gets in while it waits: nobody's work is cut, and nobody starves it
#   lock.sh device-shared NAME CMD...  the device with others that have it shared: tests on its CPUs. No CPU, GPU or slot
#                           of this machine goes with either; a command that needs those too takes the device last
#   lock.sh devices [NAME [TEXT...]]  each device in one line, "NAME free|shared|exclusive N waits M" (exclusive: held or
#                           asked for alone, so a shared request would wait); with TEXT, what status says of NAME for
#                           the next two minutes ("battery low"), from whoever looked at it
#   lock.sh status --json  local Linux queue and utilization for the build board. Labels can contain private text.
#   lock.sh status          who holds, waits and yields for each lock, with the level and label each declared, and
#                           under a holder whether its command runs yet (times to the second)
#   lock.sh line            the same in one short line, for the status bar ("cpu timing x +2 | gpu free")
#   lock.sh watch           status every 2 s (for a terminal left open)
#   lock.sh notice MINUTES  posts, under LOCK_LABEL, that timing work or a game is coming for MINUTES (0 takes it back)
#   lock.sh busy            exit 0, one line each, while a measurement, a game or a timed GPU run holds or waits, or a
#                           notice other than LOCK_LABEL's stands; exit 1 when none does: for a background job to wait
#   lock.sh hold --pid PID  the CPU lock shared, as a build takes it, until PID ends; prints "held" once it has it: for
#                           a job of another user (root's backup) that runs this as this user and its own command itself
#   lock.sh wait-free MINUTES  waits until busy says nothing, MINUTES at most: exit 0 free, 3 still busy (what keeps it
#                           on stderr). An agent waits through this, never longer than its prompt cache lives (an hour)
#   lock.sh slots [N|auto]  how many builds run at once, and where that comes from; with N, sets it for every request
#                           from then on, those that already wait included (they read it again each second); auto takes
#                           it away, so the CPUs give it (0.8 x them, and more while they idle)
#   lock.sh speedup TEXT... the requests whose label contains TEXT (its words joined by spaces), waiting or running, rank
#                           urgent until each ends, from their next look at the queue (within a second): the third way
#                           to urgent, beside the coordinator-build and the watched game. speedup --clear TEXT... takes
#                           the mark back
#   lock.sh pause [TEXT...] the waiting requests whose label contains TEXT stop taking a lock: they hold nothing, keep the
#                           time they asked (their place) and print nothing; with no TEXT, every waiting request but the
#                           urgent ones (a speed-up mark included) and the watched game. Never a holder, a hold, or a
#                           request inside another
#   lock.sh resume [TEXT...] the paused requests whose label contains TEXT go on in their place; with no TEXT, all of them
#   lock.sh rerun TEXT...|--all [--onto REF] [--dry-run]  the running builds and tests (build, gpu-shared) whose label
#                           contains TEXT, every one with --all: each one's git tree (the one its command and folder name)
#                           rebased onto REF (origin/main, fetched, by default) with nothing of it moved until the rebase
#                           is known to apply, its command stopped, then run again in the same request, which keeps its
#                           slot; its agent sees no error, and one line at the end. --dry-run says what it would do
#   lock.sh requeue TEXT...|PID the running builds and tests whose label contains TEXT (or whose lock.sh/command PID is PID)
#                           are stopped and go back to the queue, each in its place, so that an urgent request gets their slot;
#                           the same command then runs again
# LOCK_PRIORITY=urgent|high|medium|low orders the requests that wait. Unset, the file priorities in the lock folder
# gives it, by lines "<label prefix> <level>" (the longest prefix the label starts with wins), else it is medium.
# LOCK_STAGE=final (DraVee, 2026-12-08, after a last check before Ready waited 51 min 5th in line): the request is the
# last check before its PR goes Ready, and it ranks urgent while it waits, as a speed-up does, but never sends a holder
# back to the queue (preemption stays the coordinator-build's and a speed-up's). Unset or empty, it keeps its level;
# any other value stops the call.
# LOCK_AGE_STEP (minutes, default 10, 0 off): a request that waits rises one level for every LOCK_AGE_STEP it has waited
# since it started (low to medium to high), never to urgent; status shows "(aged from LEVEL)".
# Who goes first (DraVee, 2026-12-22: "precisa passar na frente (mesmo que precise requeue outros build) os que melhore o
# tempo de build/teste e os que tao esperando a muito tempo"), for builds and tests (build, gpu-shared):
# LOCK_URGENT_AGE (minutes, default 45, 0 off): one that has waited that long ranks urgent while it waits, whatever its
# level; among the urgent the one that asked first goes first. Never a game or a measurement: an old one would stand
# before the game a person plays.
# LOCK_KIND=infra: work that makes builds or tests faster for everybody ranks urgent and before the other urgents in the
# slots' line; status shows "(infra)". Only for the callers whose AGENT_ID the file infra in the lock folder lists, one a
# line; anybody else, any other kind and any other mode are refused.
# LOCK_REQUEUE_AGE (minutes, default 90, 0 off): an infra request, or one that has waited that long, first in line with
# no slot, sends the youngest low or medium holder back to the queue, one a minute at most: never one whose command has
# run for LOCK_REQUEUE_RUN (minutes, default 5), one requeued twice, or one that had itself waited until it aged.
# LOCK_BUILD_GAP (minutes, default 10): read and checked, with no effect since 2026-12-03 (T748): with the CPUs split
#                           builds never wait for a measurement, and without the split they give way as before
# LOCK_PATIENCE (minutes, default 5): the first exclusive to run out of patience opens the CPU queue to shared
# work until the shared holders it found finish. Then priority applies again, with FIFO among measurements of equal rank.
# LOCK_RETRY (minutes, default 15): still accepted and checked. The last original holder leaving now ends backfill.
# LOCK_DRAIN (minutes, default 2): read and checked, with no effect since 2026-12-03 (T748): a measurement no longer
# waits for the builds' lane to end; it moves the builds onto their CPUs and runs beside them.
# LOCK_LOAD_WAIT (minutes, default 2): a measurement that holds the CPU lock and waits that long for the CPUs busy to fall under LOAD_MAX gives them back, so the builds behind it go on, and asks
# again. The four take whole or decimal minutes; any other value stops the call.
# LOCK_WHOLE=1 on a measure or gpu-measure: the measurement takes the whole machine, as before the split: the builds
# that run when it asks end first, and none starts until it ends (DraVee, 2026-12-05: a price table, such as
# tools/vkcost's, needs the CPU cold too). Unset or 0, it runs beside the builds; any other value stops the call.
# LOCK_DISK_FLOOR_GB (whole gigabytes, default 20; 0 off): build, gpu, gpu-shared, measure and gpu-measure refuse to start
# (exit 3) while a file system LOCK_DISK_PATHS names has less free, saying the path, its free space and the floor: a
# full disk stops every session's commands. LOCK_DISK_PATHS defaults to the harness's CLAUDE_CODE_TMPDIR (else $HOME)
# and the project's BUILD_AREA from the nearest .claude/skills.env above the current folder, when it sets one.
# LOCK_BUILD_SLOTS (a whole number from 1): how many builds run at once (with the CPUs split the gpu-shared tests too;
# a hold takes none); the others wait, the higher level first, then the one that asked first. Unset, the number
# lock.sh slots N wrote in the lock folder's build-slots, else 0.8 x the CPUs, rounded, and up to 1.5 x that while every
# slot is held and the 1-min load stays under 0.7 x the CPUs for LOCK_ELASTIC_IDLE seconds (60); lock.sh slots auto takes
# a written count away. Any other value, in either, stops the call. A request inside one that holds a slot (a lock.sh
# build its command runs) takes none
# LOCK_RUNNABLE_MAX (a whole number, default 1.5 x the CPUs; 0 off), LOCK_CPUS (the request's own processes, a whole
# number from 1, default 1) and LOCK_ADMIT_GAP (seconds, default 10): a build takes a free slot only while the threads
# that run (the mean of the last looks) plus its LOCK_CPUS stay within LOCK_RUNNABLE_MAX,
# and, past half of it, LOCK_ADMIT_GAP seconds after the last build started, so that one's processes count first. The
# CPUs stay full without 5 builds' worth of processes on them. A look is ps's list of the threads in state R, kept in the
# lock folder's running for GATE_LOOK_US, so all who wait share one. A thread niced above the build counts for what it
# takes from it, 1.25 ^ -(the levels between): 0.33 at 5 more, 0.11 at 10 (measured: 0.327 and 0.108). procs_running is
# no such count: since Linux 6.12 it holds sleepers that the scheduler has yet to take off its queue (2026-12-22: 30
# against 21 in state R). LOCK_PROC_THREADS reads a file of "STATE NICE NAME" lines in place of ps;
# LOCK_PROC_STAT, a file in place of /proc/stat, makes its procs_running the look.
# LOCK_URGENT_RUNNABLE_MAX (a whole number, default 2 x LOCK_RUNNABLE_MAX) takes that limit's place for an urgent request
# that has been first in the slots' line for LOCK_URGENT_AFTER (minutes, default 2, 0 off): work that never asks for a
# slot can keep the CPUs busy for hours, and a slot stood free beside it (2026-12-22, an urgent build waited 73 min).
# LOCK_IO_MAX (a whole percent from 0 to 100, default 60; 0 off): no build starts, urgent ones included, while the io
# pressure's some avg10 is over it (processes in disk wait leave the CPUs looking free, and a build more makes a choked
# disk worse), and measure and gpu-measure wait for it as for the load. LOCK_PROC_IO reads a file in place of
# /proc/pressure/io; one that gives no figure is said once, and the gate is open.
# The jobs: as a build, a gpu-shared test or a measurement (measure, gpu-measure) starts its command, lock.sh gives it a
# job count N in LOCK_JOBS, CMAKE_BUILD_PARALLEL_LEVEL, CTEST_PARALLEL_LEVEL and MAKEFLAGS (-jN), so the caller passes no
# -j. For a build or a gpu-shared test, N = the CPUs less what is in use (the larger of what the other requests whose
# command runs count for and the processes running, procs_running), never under an even share of the CPUs with those
# requests (CPUs / (requests + 1), rounded up), 1 to the CPUs; a measurement gets the CPUs it runs on, as it has them
# alone. Each request counts for its LOCK_CPUS, else the jobs its command got (a request of a lock.sh from before
# LOCK_JOBS, which records none, for 1). A variable of the four the caller set (not empty) is kept, said in one line
# with N; LOCK_JOBS so set is the count (a whole number from 1 to 999; any other value stops the call). A request inside
# another keeps what that one gave. status shows each holder's jobs under its command.
# LOCK_JOBSERVER (or the file jobserver in the lock folder, for every request at once: one line, the same values): the jobs
# of a build and of a gpu-shared test come from a GNU make jobserver that the whole machine shares, a token a job, asked for
# as each job starts, in place of a count guessed once. 1 is /dev/steve (Gentoo's dev-build/steve, which takes back the
# tokens of a process that died; a plain fifo loses them), an absolute path another one, 0 or empty none; the variable goes
# before the file, but a 0 in the file is off for everybody, and any other value in the variable stops the call. The command then gets MAKEFLAGS=--jobserver-auth=fifo:PATH,
# which make, ninja, ctest and cargo take, CTEST_PARALLEL_LEVEL = the CPUs (ctest without it runs one test at a time), the
# count N in LOCK_JOBS alone, for what asks no jobserver, and no CMAKE_BUILD_PARALLEL_LEVEL, for a -j takes ninja out of
# it. Each program has one job of its own besides, so up to one more a request runs. The slots, the gates, the stall watch,
# measure, gpu and device are as without it. A request gets its count as ever, and says why in one line, when PATH is no
# jobserver or does not open, when its caller set MAKEFLAGS or CMAKE_BUILD_PARALLEL_LEVEL, when it runs again after a
# stall, and when it could run an xspe run-tests.py from before #4353, which would give ninja every CPU: when it names one,
# and, with the file alone, whenever its command is not cmake, ninja, ctest, make, cargo or a run-tests.py that knows
# jobservers. LOCK_JOBSERVER=1 on a request vouches for its script. Where the count stands in only for the command's sake (a
# rerun, a script, a level that its caller set) and the jobserver itself answers, MAKEFLAGS names it beside -jN: ctil, which
# reads no count, then takes a token for each worker past its first.
# The stall watch (DraVee, 2026-12-15): while a build or a gpu-shared test is in its command's first LOCK_STALL_WINDOW
# (minutes, default 3, 0 off), its lock.sh looks at the machine each second. Once it has stalled for LOCK_STALL_FOR
# seconds (default 15) in a row (procs_running past 2 x the CPUs, the cpu pressure's some avg10 at 90% or more, or the
# memory pressure's full avg10 at 10% or more, from /proc/pressure when it is there; LOCK_PROC_PRESSURE reads another
# folder), the newest build or test still in its first LOCK_STALL_WINDOW whose jobs lock.sh gave (2 or more, none set
# by its caller; never an urgent one or the watched game) stops, says so in its output with the measure, its limit and
# the jobs before and after, and goes back to the queue to run again with half its jobs (the caches keep the work). One
# stop per LOCK_STALL_FOR of stall; a run past its window, a measurement and a timed GPU run are never stopped.
# LOCK_PREEMPT_AFTER (minutes, default 5, 0 off): an urgent build with no slot that long sends one holder back to the
# queue (as lock.sh requeue): the lowest level, then the one that started last; never an urgent one, the watched game,
# or one requeued twice. A request that is urgent by speedup alone sends only the youngest low or medium one back, whose
# command has not run for LOCK_REQUEUE_RUN, as LOCK_REQUEUE_AGE says. LOCK_PROC_LOADAVG and LOCK_NCPU read a file in
# place of /proc/loadavg and a CPU count in place of getconf's (the gate test's)
# LOCK_MEASURE_REQUEUE_AFTER (seconds, default 90, 0 off), LOCK_MEASURE_REQUEUE_QUEUE (builds yielding, default 2, 0 off),
# LOCK_MEASURE_REQUEUE_UTIL (percent of CPUs busy threshold, default 60, 0 off): while an exclusive measure or gpu-measure
# waits past LOCK_MEASURE_REQUEUE_AFTER for shared holders to drain AND either >= LOCK_MEASURE_REQUEUE_QUEUE builds yield
# behind it OR total CPUs busy stay under LOCK_MEASURE_REQUEUE_UTIL% of NCPU, the waiting measure automatically requeues
# eligible shared build holders younger than LOCK_REQUEUE_RUN (never urgent, watched game, or one already requeued twice) so the measure finishes fast
# and unblocks the queue (caches keep completed work).
# LOCK_MEASURE_CPUS and LOCK_BUILD_CPUS (CPU lists, such as 0-3,6-9): the CPUs a measurement runs on and those the
# builds, holds and gpu-shared tests run on, at the same time. Unset, no split (DraVee, 2026-12-05): builds take the CPU
# lock shared on every CPU and give way to measurements, as before the split. LOCK_SPLIT=topology splits by the topology
# (every core but the last two to measurements, from 4 cores up, each with its siblings, and none of the CPUs the lock
# folder's bad-cpus file lists); any other LOCK_SPLIT stops the call. Split, taskset must be on PATH.
# LOCK_WATCHED is the label prefix of a game a person plays, which no build starts beside (default "a person watches").
# LOCK_LABEL names what a command is in status (default: its command line). CLAUDE_LOCK_DIR moves the locks
# (default ~/.local/state/claude-locks). LOCK_PROC_LOCKS reads a file in place of /proc/locks (the gate test's). The
# exit status is the command's. A TERM, INT or HUP to a measure, gpu, gpu-shared or gpu-measure lock.sh whose command
# runs goes on to the command, and the locks stay held until it ends.
# LOCK_RUN_MARK: lock.sh gives it to the command (after an outer request's own), and all that the command starts has it: it
# says which run a process belongs to once its parent is gone (2026-12-23: two searches whose shell had ended ran on into
# a timed race). A stop (requeue, rerun, a preemption, a TERM to a build's lock.sh) takes every process with the run's
# mark besides the command's tree. What a run leaves running at its own end is named in its output and may stay; the next
# measurement stops it as it gets the machine, said, but one that has a terminal (a person's), which it only names, and a
# lock.sh with what runs under it (a request of its own). A process with no mark is never stopped so: a server that is
# meant to stay through measurements is started with env -u LOCK_RUN_MARK, and what a device or device-shared run starts has none.
set -u
# Cross-platform & unified LAN offload hook: delegate non-Linux OSes (FreeBSD, macOS, Windows),
# LOCK_ENGINE=python, remote/spillover offload, transparent `build` auto-spill, play alias,
# and shared-test subcommands to lock.py.
if [ -z "${LOCK_FROM_PY:-}" ] && [ -z "${LOCK_SH_FROM_PY:-}" ]; then
    _lp_go=0
    case "${1:-}" in
        --local|--host|--host=*|--remote|--remote=*|--spillover|--portable|route|measure-plan|remote|test|cache-server|cache-sync|poco-ctil|play) _lp_go=1 ;;
    esac
    if [ "${1:-}" = measure ]; then
        case "${2:-}" in
            --host|--host=*|--local|--multi|--hosts|--hosts=*|--runs|--runs=*|--repeat|--adaptive|--max-runs|--max-runs=*|--budget-sec|--budget-sec=*|--plan-only|--dry-run|--json) _lp_go=1 ;;
        esac
    fi
    [ "${LOCK_ENGINE:-}" = python ] && _lp_go=1
    [ -n "${LOCK_REMOTE:-}" ] && [ "${LOCK_REMOTE:-}" != local ] && [ "${1:-}" = build ] && _lp_go=1
    case "${LOCK_SPILLOVER:-}" in 1|true|yes|on) [ "${1:-}" = build ] && _lp_go=1 ;; esac
    case "${LOCK_AUTO_ROUTE:-}" in 1|true|yes|on) [ "${1:-}" = build ] && _lp_go=1 ;; esac
    case "${OSTYPE:-}" in linux*) ;; *) [ "$(uname -s 2>/dev/null)" = Linux ] || _lp_go=1 ;; esac
    # Transparent LAN auto-spill for `lock.sh build CMD...` (opt-out: LOCK_LOCAL=1, LOCK_REMOTE=local,
    # LOCK_NO_AUTO_SPILL=1, LOCK_AUTO_ROUTE=0, XSPE_ACCEPT=ON, or synthetic test CLAUDE_LOCK_DIR/LOCK_PROC_*).
    if [ "$_lp_go" = 0 ] && [ "${1:-}" = build ] && [ $# -ge 2 ]; then
        _lp_skip=0
        case "${LOCK_LOCAL:-}" in 1|true|yes|on) _lp_skip=1 ;; esac
        case "${LOCK_NO_AUTO_SPILL:-}" in 1|true|yes|on) _lp_skip=1 ;; esac
        case "${LOCK_AUTO_ROUTE:-}" in 0|false|no|off) _lp_skip=1 ;; esac
        [ "${LOCK_REMOTE:-}" = local ] && _lp_skip=1
        case "${XSPE_ACCEPT:-}" in 1|ON|on|true|TRUE|yes|YES) _lp_skip=1 ;; esac
        if [ -n "${CLAUDE_LOCK_DIR:-}" ] && [ "${CLAUDE_LOCK_DIR}" != "$HOME/.local/state/claude-locks" ]; then
            _lp_skip=1
        fi
        [ -n "${LOCK_PROC_LOCKS:-}${LOCK_PROC_LOADAVG:-}${LOCK_PROC_STAT:-}${LOCK_PROC_PRESSURE:-}${LOCK_PROC_IO:-}" ] && _lp_skip=1
        case "${2:-}" in
            -*|true|false|echo|sleep|adb|perf|gdb|lldb|valgrind|strace) _lp_skip=1 ;;
        esac
        [ "$_lp_skip" = 0 ] && _lp_go=1
    fi
    if [ "$_lp_go" = 1 ]; then
        _lp_dir=$(dirname -- "$0")
        [ -f "$_lp_dir/lock.py" ] || _lp_dir=$(dirname -- "$(readlink -f -- "$0" 2>/dev/null || echo "$0")")
        if [ -f "$_lp_dir/lock.py" ]; then
            exec python3 "$_lp_dir/lock.py" "$@"
        fi
    fi
fi
LOCKDIR=${CLAUDE_LOCK_DIR:-$HOME/.local/state/claude-locks}
PROC_LOCKS=${LOCK_PROC_LOCKS:-/proc/locks} # the gate test gives a file of its own
CPU=$LOCKDIR/cpu.lock GPU=$LOCKDIR/gpu.lock BUILDL=$LOCKDIR/build.lock WHO=$LOCKDIR/who P=$LOCKDIR/prio PRIOS=$LOCKDIR/priorities NOTES=$LOCKDIR/notices
DEVICES=$LOCKDIR/devices # "NAME shared|alone [words for people]" a line, # comments: what each allows
SLOTS=$LOCKDIR/slots SLOTN=$LOCKDIR/build-slots ELASTIC=$LOCKDIR/elastic PREEMPTS=$LOCKDIR/preemptions
LOADAVG=${LOCK_PROC_LOADAVG:-/proc/loadavg} # the gate test gives a file of its own
GATE_LOOK_US=2000000 # how long one look of the CPU gate serves everybody; ps takes 0.1 s of a CPU
PSTAT=${LOCK_PROC_STAT:-/proc/stat} ADMITTED=$LOCKDIR/admitted # the gate test gives a stat file of its own
PRESSURE=${LOCK_PROC_PRESSURE:-/proc/pressure} STALLED=$LOCKDIR/stall # the stall watch's: the PSI folder, the last stop
PSI_IO=${LOCK_PROC_IO:-/proc/pressure/io} # the io gate's; the gate test gives a file of its own
LEVELS="urgent, high, medium, low"
gsamp=() gate_said= glast= rat= rby= rall= rniced= rten= # the CPU gate's last looks, and whether an unreadable PSTAT was said
iosaid= iov= # whether an unreadable PSI_IO was said, and the io pressure at the last look
mkdir -p "$WHO" "$P" "$NOTES" "$SLOTS"
[ -e "$CPU" ] || : > "$CPU"
[ -e "$GPU" ] || : > "$GPU"
[ -e "$BUILDL" ] || : > "$BUILDL"

usage() { awk 'NR == 1 { next } !/^#/ { exit } { sub(/^# ?/, ""); print }' "$0"; exit 2; }

lock_dev() { # in LDEV the device /proc/locks names the lock folder's file system by, "MAJ MIN" in decimal; a failure stops
    # the call. It is the superblock's, which findmnt reads from mountinfo; stat's st_dev is not: btrfs gives each
    # subvolume a device of its own (stat 0:58, /proc/locks 0:35 on one machine), so no lock in a folder there was found
    local m
    m=$(findmnt -no MAJ:MIN -T "$LOCKDIR" 2>/dev/null | tr -d ' ')
    [[ $m =~ ^[0-9]+:[0-9]+$ ]] || { echo "lock.sh: findmnt -no MAJ:MIN -T '$LOCKDIR' gave '$m', not the device of its file system" \
        "(findmnt is util-linux)" >&2; exit 2; }
    LDEV="${m%:*} ${m#*:}"
}

key() { # FILE: the device and inode /proc/locks names a file of the lock folder by ("00:24:660878"), as the kernel
    # prints them. A lock file that is a link to another file system (cpu.lock and gpu.lock into the build disk here)
    # is keyed by the device of the file it points to: keyed by the lock folder's, no holder of it was ever found, so
    # status and line said "free", no build gave way to a measurement, and none saw a watched game
    local f m dev=$LDEV
    if [ -L "$1" ]; then
        f=$(readlink -f -- "$1")
        m=$(findmnt -no MAJ:MIN -T "$f" 2>/dev/null | tr -d ' ')
        [[ $m =~ ^[0-9]+:[0-9]+$ ]] || { echo "lock.sh: findmnt -no MAJ:MIN -T '$f' (where $1 points) gave '$m'," \
            "not the device of its file system" >&2; exit 2; }
        dev="${m%:*} ${m#*:}"
    fi
    printf '%02x:%02x:%s' $dev "$(stat -L -c %i "$1")"
}

locks() { # FILE: its lines of /proc/locks, the holders and the waiters ("->")
    local k
    k=$(key "$1") || exit 2
    locks_k "$k"
}

proc_locks() { # the lines of /proc/locks, read two times, each line once, its number made 0. The kernel gives at most
    # a page each read() and starts the next at a count of lines: a lock that comes or goes before it moves the others
    # by one, and the read misses a line or gives one twice. A lock held the whole time was missing from 1 read in 30230
    # beside a test run, and a measurement that saw its blocker gone asked again too early, then deferred to the next
    # build for good. A line one read misses the other has. awk reads each one through, and bash's read, which reads
    # ahead and seeks back, got lines cut short while locks came and went
    { cat "$PROC_LOCKS"; cat "$PROC_LOCKS"; } 2>/dev/null | awk '{ $1 = "0:" } !seen[$0]++'
}

locks_k() { # KEY: the same by its key
    proc_locks | awk -v k="$1" '($2 == "->" ? $7 : $6) == k'
}

cpus_of() { # LIST: the CPUs of a CPU list ("0-3,6-9"), one per line
    local r
    for r in ${1//,/ }; do
        if [[ $r == *-* ]]; then seq "${r%-*}" "${r#*-}"; else echo "$r"; fi
    done
}

stat_sum() { # LIST: the busy and the total ticks of the CPUs of LIST in /proc/stat, of all of them when LIST is empty
    if [ -z "$1" ]; then awk '/^cpu /{print $2+$3+$4+$7+$8+$9, $2+$3+$4+$5+$6+$7+$8+$9}' /proc/stat; return; fi
    awk -v l="$(cpus_of "$1" | paste -sd, -)" 'BEGIN { n = split(l, c, ","); for (i = 1; i <= n; i++) want["cpu" c[i]] = 1 }
        $1 in want { b += $2+$3+$4+$7+$8+$9; t += $2+$3+$4+$5+$6+$7+$8+$9 } END { print b + 0, t + 0 }' /proc/stat
}

cpu_busy() { # [LIST]: the CPUs busy over a second, from /proc/stat, of LIST or of all of them: what runs, never what
    # waits on a disk, which the loadavg counts too (2026-11-12: loadavg 14 with the CPU idle held an exclusive request,
    # and everyone, for 9 min)
    local a b n
    if [ -n "${1:-}" ]; then n=$(cpus_of "$1" | wc -l); else n=$(nproc); fi
    a=$(stat_sum "${1:-}")
    sleep 1 8>&-
    b=$(stat_sum "${1:-}")
    awk -v a="$a" -v b="$b" -v n="$n" 'BEGIN { split(a, x, " "); split(b, y, " "); t = y[2] - x[2]
        printf "%.1f", (t > 0 ? (y[1] - x[1]) / t * n : 0) }'
}
load_ok() { busy=$(cpu_busy "$MC") && [ -n "$busy" ] && awk -v b="$busy" -v m="${LOAD_MAX:-2}" 'BEGIN { exit !(b + 0 < m + 0) }'; }

# The CPUs split: with five agents at work the CPUs were never under
# LOAD_MAX, and a measurement waited for hours. A measurement runs on CPUs of its own, the builds and the tests that time
# nothing on the others at LOCK_NICE, at the same time. On a Ryzen 5 7500F (6 cores, 12 CPUs) that is cores 0 to 3 with
# their siblings (CPUs 0-3 and 6-9) for measurements and cores 4 and 5 (CPUs 4, 5, 10, 11) for the rest: no core shared.
cpu_split() { # in MC and BC the measurement's and the builds' CPU lists, both empty for no split; a wrong value stops
    local v name l core c cores n mc= bc=
    if [ -n "${LOCK_MEASURE_CPUS+set}" ] || [ -n "${LOCK_BUILD_CPUS+set}" ]; then
        MC=${LOCK_MEASURE_CPUS:-} BC=${LOCK_BUILD_CPUS:-}
        for name in LOCK_MEASURE_CPUS LOCK_BUILD_CPUS; do
            v=${!name:-}
            [[ $v =~ ^([0-9]+(-[0-9]+)?(,[0-9]+(-[0-9]+)?)*)?$ ]] && continue
            echo "lock.sh: $name='$v' is not a CPU list (such as 0-3,6-9); unset, no split" >&2
            return 2
        done
        if { [ -z "$MC" ] && [ -n "$BC" ]; } || { [ -n "$MC" ] && [ -z "$BC" ]; }; then
            echo "lock.sh: LOCK_MEASURE_CPUS='$MC' and LOCK_BUILD_CPUS='$BC': both CPU lists, or both empty for no split" >&2
            return 2
        fi
    elif [ -z "${LOCK_SPLIT:-}" ]; then
        # no split unless asked (DraVee, 2026-12-05, a measurement beside four builds pinned to 4 CPUs of 12, the machine
        # at 35%: "eu nao quero esse negocio de alocacao em threads nao sei pq temos isso"): builds take every CPU and
        # a measurement takes the CPU lock exclusive, after the builds that run
        MC= BC=
    elif [ "$LOCK_SPLIT" != topology ]; then
        echo "lock.sh: LOCK_SPLIT='$LOCK_SPLIT' is not 'topology' (the split from the CPU topology); unset, no split" >&2
        return 2
    else
        # every core but the last two to measurements, from 4 cores up; a core's CPUs are its siblings. A CPU the lock
        # folder's bad-cpus file lists (a comma list) is in neither: a core that faults kills what runs on it (2026-11-24,
        # core 2; on 2026-11-26 a measurement the default had put on it died there)
        local bad=
        if [ -s "$LOCKDIR/bad-cpus" ]; then
            bad=$(tr -d ' \n' < "$LOCKDIR/bad-cpus")
            [[ $bad =~ ^[0-9]+(,[0-9]+)*$ ]] || { echo "lock.sh: $LOCKDIR/bad-cpus holds '$bad', not a comma list of CPUs (such as 2,8)" >&2; return 2; }
        fi
        cores=$(lscpu -p=CPU,CORE 2>/dev/null | awk -F, '!/^#/ { print $2 }' | sort -nu)
        n=$(printf '%s\n' "$cores" | grep -c .)
        if [ "$n" -ge 4 ]; then
            while IFS=, read -r c core; do
                case $c in '#'*|'') continue ;; esac
                case ",$bad," in *",$c,"*) continue ;; esac
                if [ "$core" -lt "$(printf '%s\n' "$cores" | sed -n "$((n - 1))p")" ]; then mc="$mc${mc:+,}$c"; else bc="$bc${bc:+,}$c"; fi
            done < <(lscpu -p=CPU,CORE 2>/dev/null)
        fi
        MC=$mc BC=$bc
    fi
    if [ -n "$MC" ] && ! command -v taskset > /dev/null; then
        echo "lock.sh: the CPUs split (measurements on $MC, builds on $BC) needs taskset (util-linux), not on PATH" >&2
        return 2
    fi
    ALLC= # the CPUs the builds get back when no measurement holds: both lists (a bad CPU in neither)
    [ -z "$MC" ] || ALLC="$MC,$BC"
    return 0
}

rank() { # LEVEL: its order in r, urgent 4 to low 1. A request from before levels has none, and counts as medium
    case $1 in urgent) r=4 ;; high) r=3 ;; low) r=1 ;; *) r=2 ;; esac
}

# Speed-up and pause (DraVee, 2026-12-07: "Qualquer coisa que faca o tempo de build ou teste diminuir e pra ser urgente
# ... seria bom um comando na fila pra fazer o rerun ou pause do waiting sem precisar chamar cada agente e sem sair
# alertando eles"): marks in the lock folder, P/PID.speedup and P/PID.pause, "<the request's start> <when, us> <who>",
# which a request reads at every turn of its wait. A mark holds for the request it was left for, never for a pid
# taken since; the request's exit takes it, and status drops one whose request is gone.
sped() { # PID: does request PID carry the speed-up mark
    local s rest
    read -r s rest 2>/dev/null < "$P/$1.speedup" || return 1
    started "$1"; [ "$since" = "$s" ]
}
why_tag() { # PID: in tg, " (WHY)" when request PID carries a why mark of its own (LOCK_STAGE, an age), else empty
    local s w
    tg=
    read -r s w 2>/dev/null < "$P/$1.why" || return 0
    started "$1"; [ "$since" = "$s" ] && [ -n "$w" ] && tg=" ($w)"
    return 0
}
prank() { # PID LEVEL: in r the rank of request PID, urgent while it carries the speed-up mark, else LEVEL's. A request
    # of the lock.sh from before the mark never raises itself, so the others raise it
    if sped "$1"; then r=4; else rank "$2"; fi
}
look() { # at each turn of a wait: this request's level again, urgent while it carries the speed-up mark or LOCK_STAGE
    # is final, for infra work or past LOCK_URGENT_AGE, its own raised a level for each LOCK_AGE_STEP waited (to high at
    # most) otherwise, written where the
    # others read it (P/PID now, its marks as they are next written), and why in P/PID.why for status; lvchg=1 on a
    # change. nopre=1 while only the stage, the kind or its age makes it urgent: such a one sends no holder back but as
    # preempt_one young does
    local lv=$level0 why= r0 n
    lvchg= nopre=
    if [ -e "$P/$$.speedup" ] && sped $$; then lv=urgent
    elif [ -n "$infra" ]; then lv=urgent why=infra nopre=1
    elif [ -n "$stage_final" ]; then lv=urgent why=final nopre=1
    elif [ "${uage:-0}" -gt 0 ] && [ -n "$asked0" ] && [ "$level0" != urgent ] && [ -n "$shareable" ] &&
        [ $((${EPOCHREALTIME/[.,]/} - asked0)) -ge "$uage" ]; then lv=urgent why="aged from $level0" nopre=1
    elif [ "${age:-0}" -gt 0 ] && [ -n "$asked0" ]; then
        rank "$level0"; r0=$r
        if [ "$r0" -lt 3 ]; then
            n=$((r0 + (${EPOCHREALTIME/[.,]/} - asked0) / age)); [ "$n" -le 3 ] || n=3
            if [ "$n" -gt "$r0" ]; then
                case $n in 2) lv=medium ;; 3) lv=high ;; esac
                why="aged from $level0"
            fi
        fi
    fi
    # run_mark takes an age back once the command runs (both marks), so a request waiting again (requeued) writes them anew
    if [ -z "$inner" ] && { [ "$why" != "$lwhy" ] || { [ -n "$why" ] && [ ! -e "$P/$$.why" ]; }; }; then
        if [ -n "$why" ]; then printf '%s %s\n' "$since0" "$why" > "$P/$$.why.tmp" && mv -f "$P/$$.why.tmp" "$P/$$.why"
        else rm -f "$P/$$.why"; fi
        lwhy=$why
        [ "$lv" = "$level" ] && printf '%s\n' "$level" > "$P/$$.lvl.tmp" && mv -f "$P/$$.lvl.tmp" "$P/$$"
    fi
    [ "$lv" = "$level" ] && return 0
    level=$lv lvchg=1; rank "$level"; mine=$r
    printf '%s\n' "$level" > "$P/$$.lvl.tmp" && mv -f "$P/$$.lvl.tmp" "$P/$$"
}
paused() { # is this request paused (lock.sh pause); one inside another request never is
    local s rest
    [ -z "$inner" ] && read -r s rest 2>/dev/null < "$P/$$.pause" && [ "$s" = "$since0" ]
}
pause_wait() { # while paused, holding nothing: no mark on a lock, so no request gives way to it (the lock.sh from before
    # this included), and its slot mark says paused with the time it first asked for a slot, so it goes on in its place
    # once resumed. Nothing is printed: its agent goes on waiting as it did
    rm -f "$P/$$.cpu" "$P/$$.gpu"; marked=
    [ -z "$slot_at" ] || smark paused "$slot_at"
    while paused; do sleep 1 7>&- 8>&- 9>&-; look; done
    rm -f "$P/$$.slot"; smarked=
}

priorities() { # MODE LABEL: "level" prints the level the priorities file gives LABEL (medium when no line matches),
    # "list" its lines. A line without a known level stops both, with exit 2.
    awk -v mode="$1" -v label="$2" -v file="$PRIOS" -v levels="$LEVELS" -v q="'" '
        /^[ \t]*(#|$)/ { next }
        {
            sub(/[ \t\r]+$/, "")
            if (NF < 2) err = sprintf("%s%s%s needs a label prefix and a level", q, $0, q)
            else if ($NF !~ /^(urgent|high|medium|low)$/)
                err = sprintf("%s%s%s is not a level; the levels are %s", q, $NF, q, levels)
            if (err != "") { printf "lock.sh: %s line %d: %s\n", file, NR, err > "/dev/stderr"; bad = 1; exit 2 }
            p = $0; sub(/[ \t]+[^ \t]+$/, "", p); sub(/^[ \t]+/, "", p)
            list = list (list == "" ? "" : "; ") "\"" p "\" " $NF
            if (index(label, p) == 1 && length(p) > best) { best = length(p); level = $NF }
        }
        END { if (bad) exit 2; if (mode == "list") print list; else print (level == "" ? "medium" : level) }
    ' "$PRIOS"
}

choose_level() { # the command: this request's level, from LOCK_PRIORITY, else the priorities file, else medium.
    # urgent is the coordinator's integration build's and the game a person watches (DraVee, 2026-12-03: "Chama isso
    # de coordinator-build e tem prioridade urgente sempre e exclusiva"); any other request asking it runs at high
    local lv label=${LOCK_LABEL:-$*}
    if [ -n "${LOCK_PRIORITY+set}" ]; then
        case $LOCK_PRIORITY in
            urgent|high|medium|low) lv=$LOCK_PRIORITY ;;
            *) echo "lock.sh: LOCK_PRIORITY='$LOCK_PRIORITY' is not a level; the levels are $LEVELS" >&2; return 2 ;;
        esac
    elif [ -e "$PRIOS" ]; then lv=$(priorities level "$label") || return 2
    else lv=medium; fi
    if [ "$lv" = urgent ] && [[ $label != coordinator-build* ]] && [[ $label != "$WATCHED"* ]]; then
        echo "lock.sh: urgent is the coordinator-build's and the watched game's; '$label' runs at high" >&2
        lv=high
    fi
    echo "$lv"
}

minutes() { # NAME DEFAULT: in mins the minutes the variable NAME gives, DEFAULT when it is unset, and in us the same
    # in microseconds. Anything but whole or decimal minutes stops the call (exit 2), with the value given
    if [ -n "${!1+set}" ]; then mins=${!1}; else mins=$2; fi
    if ! [[ $mins =~ ^[0-9]{1,6}([.][0-9]{1,6})?$ ]]; then
        echo "lock.sh: $1='$mins' is not a number of minutes from 0 to 999999 (such as 10 or 0.5); unset, it is $2" >&2
        return 2
    fi
    us=$(LC_ALL=C awk -v m="$mins" 'BEGIN { printf "%.0f", m * 60000000 }')
}

waits_given() { # the patience of an exclusive request (LOCK_PATIENCE, LOCK_RETRY, LOCK_DRAIN), read by every request
    # that takes a lock, so that a wrong value shows on the first call that has it
    minutes LOCK_PATIENCE 5 || return 2
    patience=$us patience_min=$mins
    minutes LOCK_RETRY 15 || return 2
    retry_min=$mins # retain the CPU mark layout for older readers
    minutes LOCK_DRAIN 2 || return 2
    drain=$us drain_min=$mins
    minutes LOCK_LOAD_WAIT 2 || return 2
    loadwait=$us loadwait_min=$mins
    preempt_given || return 2
    measure_requeue_given || return 2
    gate_given || return 2
    stall_given || return 2
    case ${LOCK_STAGE-} in
        '') stage_final= ;;
        final) stage_final=1 ;;
        *) echo "lock.sh: LOCK_STAGE='$LOCK_STAGE' is not a stage; the one stage is final (the last check before a PR goes" \
               "Ready: urgent in line, sending no holder back); unset or empty, the request keeps its level" >&2
           return 2 ;;
    esac
    # 10: at 45 the measurements of one night, each asking as the last one ended, kept ten builds of their level out for
    # 24 minutes, the kits of the next measurements among them (2026-12-29)
    minutes LOCK_AGE_STEP 10 || return 2
    age=$us age_min=$mins
    minutes LOCK_URGENT_AGE 45 || return 2
    uage=$us
    minutes LOCK_REQUEUE_AGE 90 || return 2
    rage=$us
    minutes LOCK_REQUEUE_RUN 5 || return 2
    rrun=$us
    case $mode in build|gpu-shared) shareable=1 ;; *) shareable= ;; esac
    case ${LOCK_KIND-} in
        '') infra= ;;
        infra)
            if [ -z "$shareable" ]; then
                echo "lock.sh: LOCK_KIND=infra is for builds and tests (build, gpu-shared), not for '$mode'" >&2; return 2
            fi
            if [ -z "${AGENT_ID:-}" ] || ! awk -v id="${AGENT_ID:-}" '$1 == id { ok = 1 } END { exit !ok }' "$LOCKDIR/infra" 2> /dev/null; then
                echo "lock.sh: LOCK_KIND=infra is not for AGENT_ID='${AGENT_ID-}': $LOCKDIR/infra lists who may set it, one AGENT_ID a line" >&2
                return 2
            fi
            infra=1 ;;
        *) echo "lock.sh: LOCK_KIND='$LOCK_KIND' is not a kind; the one kind is infra (work that makes builds or tests faster" \
               "for everybody)" >&2
           return 2 ;;
    esac
    case ${LOCK_WHOLE-0} in
        0|1) ;;
        *) echo "lock.sh: LOCK_WHOLE='$LOCK_WHOLE' is not 1 or 0; unset, it is 0: a measurement runs beside the builds" >&2
           return 2 ;;
    esac
    slots_given
}

# The count by default (DraVee, 2026-12-07, 12 threads and 10 builds at once: "acho que ate deixar o 10 e o ideal ... E so
# um calculo assim automatizado, nao precisa ser deixar travado nisso"): 0.8 x the CPUs, rounded, and more while the CPUs
# idle (elastic, below). LOCK_BUILD_SLOTS or lock.sh slots N still set a count, which nothing then passes.
slots_auto() { # in nauto the count the CPUs give, 0.8 x them rounded (1 at least), and in nauto_how how; 2, said, when
    # the CPU count cannot be read. LOCK_NCPU stands for the CPU count (the gate test's)
    if [ -z "$ncpu" ]; then
        ncpu=${LOCK_NCPU:-$(getconf _NPROCESSORS_ONLN 2> /dev/null)}
        if ! [[ $ncpu =~ ^[1-9][0-9]{0,4}$ ]]; then
            echo "lock.sh: the CPU count is '$ncpu' (getconf _NPROCESSORS_ONLN, or LOCK_NCPU), not a whole number from 1:" \
                "no build slot count comes from it; LOCK_BUILD_SLOTS or lock.sh slots N sets one" >&2
            ncpu=; return 2
        fi
    fi
    nauto=$(((ncpu * 8 + 5) / 10)); [ "$nauto" -ge 1 ] || nauto=1
    nauto_how="0.8 x $ncpu CPUs"
}
preempt_given() { # LOCK_PREEMPT_AFTER (minutes, 5 unset, 0 off) in preempt (us) and preempt_min, and LOCK_ELASTIC_IDLE
    # (whole seconds from 1, 60 unset) in eidle; anything else stops the call, named
    minutes LOCK_PREEMPT_AFTER 5 || return 2
    preempt=$us preempt_min=$mins
    eidle=${LOCK_ELASTIC_IDLE-60}
    [[ $eidle =~ ^[1-9][0-9]{0,5}$ ]] && return 0
    echo "lock.sh: LOCK_ELASTIC_IDLE='$eidle' is not whole seconds from 1 to 999999; unset, it is 60" >&2
    return 2
}
measure_requeue_given() { # LOCK_MEASURE_REQUEUE_AFTER (seconds, 90 unset, 0 off), LOCK_MEASURE_REQUEUE_QUEUE (default 2),
    # LOCK_MEASURE_REQUEUE_UTIL (percent of NCPU, default 60): auto-requeue underutilized/starving shared holders for measure
    mreq_after=${LOCK_MEASURE_REQUEUE_AFTER-90}
    if ! [[ $mreq_after =~ ^[0-9]{1,5}$ ]] || [ "$mreq_after" -gt 86400 ]; then
        echo "lock.sh: LOCK_MEASURE_REQUEUE_AFTER='$mreq_after' is not whole seconds from 0 (off) to 86400; unset, it is 90" >&2
        return 2
    fi
    mreq_after_us=$((mreq_after * 1000000))
    mreq_queue=${LOCK_MEASURE_REQUEUE_QUEUE-2}
    if ! [[ $mreq_queue =~ ^[0-9]{1,3}$ ]]; then
        echo "lock.sh: LOCK_MEASURE_REQUEUE_QUEUE='$mreq_queue' is not a whole number from 0 (off) to 999; unset, it is 2" >&2
        return 2
    fi
    mreq_util=${LOCK_MEASURE_REQUEUE_UTIL-60}
    if ! [[ $mreq_util =~ ^[0-9]{1,3}$ ]] || [ "$mreq_util" -gt 100 ]; then
        echo "lock.sh: LOCK_MEASURE_REQUEUE_UTIL='$mreq_util' is not a whole percent from 0 (off) to 100; unset, it is 60" >&2
        return 2
    fi
}
slots_file() { # the count lock.sh slots N wrote in nfile, the CPUs' (slots_auto) when there is none; nfsrc says which
    # (file, computed). 2 when the file holds anything but a whole number from 1 (nfile then holds what it read)
    if [ ! -e "$SLOTN" ]; then slots_auto || exit 2; nfile=$nauto nfsrc=computed; return 0; fi
    nfile=; read -r nfile 2>/dev/null < "$SLOTN"; nfsrc=file
    [[ $nfile =~ ^[1-9][0-9]{0,5}$ ]]
}

slots_given() { # nslots: LOCK_BUILD_SLOTS when set, else slots_file's; nsrc says which (env, file, default). Anything
    # but a whole number from 1 stops the call (exit 2)
    local unset_is
    if [ -n "${LOCK_BUILD_SLOTS+set}" ]; then
        nslots=$LOCK_BUILD_SLOTS nsrc=env
        [[ $nslots =~ ^[1-9][0-9]{0,5}$ ]] && return 0
        if ! slots_file; then unset_is="'$nfile' in $SLOTN, which stops the call too"
        elif [ "$nfsrc" = file ]; then unset_is="$nfile, set by lock.sh slots"; else unset_is="$nfile, $nauto_how"; fi
        echo "lock.sh: LOCK_BUILD_SLOTS='$nslots' is not a whole number from 1 to 999999 (such as 3); unset, it is $unset_is" >&2
        return 2
    fi
    if slots_file; then nslots=$nfile nsrc=$nfsrc; return 0; fi
    slots_auto || exit 2
    echo "lock.sh: $SLOTN holds '$nfile', not a whole number from 1 to 999999: lock.sh slots N sets it (lock.sh slots auto" \
        "takes it away: $nauto, $nauto_how)" >&2
    return 2
}

slots_set() { # [N | auto]: says the count in effect and where it comes from; with N, writes it for every request from
    # then on; auto takes it away, so the CPUs give it again
    local was
    if [ $# -eq 0 ]; then
        slots_given || return 2
        case $nsrc in
            env) slots_file && was="$nfile without it" || was="'$nfile' in $SLOTN without it, which stops every call"
                echo "build slots: $nslots, from LOCK_BUILD_SLOTS in this shell ($was)" ;;
            file) slots_auto || return 2
                echo "build slots: $nslots, set by lock.sh slots (lock.sh slots auto gives $nauto, $nauto_how, and more while the CPUs idle)" ;;
            *) echo "build slots: $nslots, $nauto_how, and up to $((nslots * 3 / 2)) while the CPUs idle" ;;
        esac
        return 0
    fi
    if slots_file; then [ "$nfsrc" = file ] && was="$nfile, set by lock.sh slots" || was="$nfile, $nauto_how"; else was="'$nfile', which no call took"; fi
    if [ "$1" = auto ]; then
        slots_auto || return 2
        if [ ! -e "$SLOTN" ]; then echo "lock.sh: build slots are the CPUs' already: $nauto, $nauto_how"; return 0; fi
        rm -f "$SLOTN" || return 2
        echo "lock.sh: build slots $nauto, $nauto_how, and more while the CPUs idle (was $was); the requests that wait take it within a second"
        [ -z "${LOCK_BUILD_SLOTS+set}" ] ||
            echo "lock.sh: LOCK_BUILD_SLOTS='$LOCK_BUILD_SLOTS' in this shell still sets this shell's requests, not $nauto" >&2
        return 0
    fi
    if ! [[ $1 =~ ^[1-9][0-9]{0,5}$ ]]; then
        echo "lock.sh: slots takes a whole number from 1 to 999999, or auto, not '$1': it stays $was" >&2
        return 2
    fi
    mkdir -p "$LOCKDIR" && printf '%s\n' "$1" > "$SLOTN.$$" && mv -f "$SLOTN.$$" "$SLOTN" || return 2
    echo "lock.sh: build slots $1 (was $was); the requests that wait take it within a second"
    [ -z "${LOCK_BUILD_SLOTS+set}" ] ||
        echo "lock.sh: LOCK_BUILD_SLOTS='$LOCK_BUILD_SLOTS' in this shell still sets this shell's requests, not $1" >&2
    return 0
}

ppid_of() { # PID: its parent in pp, empty once it is gone
    local s; pp=
    read -r s 2>/dev/null < "/proc/$1/stat" || return 0
    s=${s##*) }; s=${s#* }; pp=${s%% *}
}

is_infra() { # PID: is request PID infra work (LOCK_KIND), by its why mark
    local s w
    read -r s w 2>/dev/null < "$P/$1.why" && [ "$w" = infra ] || return 1
    started "$1"; [ "$since" = "$s" ]
}
started() { # PID: in since, when it started (clock ticks after boot), empty once it is gone. A mark whose pid
    # started at another time was left by a process that was killed, its pid taken since by another
    local s; since=
    read -r s 2>/dev/null < "/proc/$1/stat" || return 0
    set -- ${s##*) }; since=${20:-}
}

lockid=${LOCKDIR//[!A-Za-z0-9]/_} # what names this lock folder in a run's mark: its path, with nothing a pattern reads
mark_of() { # PID: in rmark the mark of request PID's runs, "PID:START:FOLDER" (empty once PID is gone), which the command
    # and all it starts carry in LOCK_RUN_MARK, after the marks of the requests that this one runs inside: whoever its
    # parent is by then, a process says so which run it belongs to
    started "$1"
    rmark=${since:+$1:$since:$lockid}
}
mark_env() { # PID: LOCK_RUN_MARK for the command of request PID's run, in this shell's environment
    local rmark
    mark_of "$1"
    [ -z "$rmark" ] || export LOCK_RUN_MARK="${LOCK_RUN_MARK:+$LOCK_RUN_MARK }$rmark"
}
carriers() { # REGEX: the pids of the processes with a mark that matches REGEX, a line each: from their environment, never
    # from their command line, and never this lock.sh nor one it runs under
    local f p up found
    [ -n "$1" ] || return 0
    found=$(LC_ALL=C exec grep -lszE "^LOCK_RUN_MARK=([^ ]+ )*$1( |\$)" /proc/[0-9]*/environ 2> /dev/null)
    [ -n "$found" ] || return 0 # nearly always: one grep is all that the end of a command costs
    up=" $(ancestors $$) $BASHPID "
    for f in $found; do
        p=${f#/proc/}; p=${p%/environ}
        case $up in *" $p "*) ;; *) echo "$p" ;; esac
    done
}
marked() { # MARK: the processes that carry it, "PID START" a line; none for an empty MARK
    local p since
    [ -n "${1:-}" ] || return 0
    while read -r p; do started "$p"; [ -z "$since" ] || echo "$p $since"; done < <(carriers "$1")
}
left_by_runs() { # [MARK]: what runs that have ended left running, "PID REQUEST TTY" a line: the processes that carry MARK
    # (with none, any mark of this lock folder) and belong to no request that lives. REQUEST is the pid of the request that
    # started it, TTY 0 or the terminal it has
    local p q m s own tok live keep since found reqs=()
    found=$(carriers "${1:-[0-9]+:[0-9]+:$lockid}")
    [ -n "$found" ] || return 0
    for p in "$WHO"/*; do # a request that lives, what runs under it and what it runs under: a lock.sh that a command
        # started and left is a request of its own, and its flock and its sleep carry that command's mark
        q=${p##*/}
        [ -e "$P/$q" ] || continue
        started "$q"; [ -z "$since" ] || reqs+=("$q")
    done
    keep=" $(for q in "${reqs[@]}"; do ancestors "$q"; done | tr '\n' ' ') $(proc_tree "${reqs[@]}" | cut -d' ' -f1 | tr '\n' ' ') "
    while read -r p; do
        case $keep in *" $p "*) continue ;; esac
        m=$(LC_ALL=C grep -aszE '^LOCK_RUN_MARK=' "/proc/$p/environ" 2> /dev/null | tr -d '\0'); m=${m#LOCK_RUN_MARK=}
        own= live=
        for tok in $m; do
            [ "${tok#*:*:}" = "$lockid" ] || continue
            own=${tok%%:*}
            [ "$tok" = "${1:-}" ] && continue # the run that ends now: its request lives yet
            started "$own"; s=${tok#*:}; [ "$since" != "${s%%:*}" ] || { live=1; break; }
        done
        [ -n "$own" ] && [ -z "$live" ] || continue
        read -r s 2> /dev/null < "/proc/$p/stat" || continue
        set -- "${1:-}" ${s##*) }
        [ "$2" != Z ] && echo "$p $own ${6:-0}"
    done <<< "$found"
}
what_runs() { # PID...: "pid 12 'sleep 60' (for 5 s), pid 13 ..."
    local p a at out=
    for p in "$@"; do
        a=$(tr '\0\n' '  ' 2> /dev/null < "/proc/$p/cmdline"); a=${a% }
        at=$(ps -o etimes= -p "$p" 2> /dev/null) || continue
        [ "${#a}" -le 80 ] || a=${a:0:77}...
        out="$out${out:+, }pid $p '${a:-?}' (for $(span "$((at))"))"
    done
    echo "$out"
}
say_left() { # once this request's command has ended: what it left running, said. It may stay (a server, a daemon): it holds
    # no lock. What ends within half a second (the last of a pipe) is no leftover
    local rmark l
    mark_of $$
    [ -n "$(carriers "$rmark")" ] || return 0
    sleep 0.5 7>&- 8>&- 9>&-
    l=$(left_by_runs "$rmark" | cut -d' ' -f1)
    [ -n "$l" ] || return 0
    l=$(what_runs $l)
    [ -z "$l" ] || echo "lock.sh: the command ended and left running: $l. The next measurement stops what is left then" >&2
}
stop_left() { # as a measurement gets the machine: what runs that have ended left running is stopped, said. One with a
    # terminal is a person's: said, and left
    local p q tty pids=() ttys=() what
    while read -r p q tty; do
        if [ "$tty" = 0 ]; then pids+=("$p"); else ttys+=("$p"); fi
    done < <(left_by_runs)
    [ "${#ttys[@]}" = 0 ] || echo "lock.sh: left running beside this measurement, as it has a terminal: $(what_runs "${ttys[@]}")" >&2
    [ "${#pids[@]}" -gt 0 ] || return 0
    what=$(what_runs "${pids[@]}")
    [ -n "$what" ] || return 0
    echo "lock.sh: stopped for this measurement, left by runs that have ended: $what" >&2
    stop_tree "${pids[*]}" 7>&- 8>&- 9>&- || echo "lock.sh: pids $left outlived a KILL" >&2
}

outer_of() { # PID: the pid of the request PID runs inside (its nearest ancestor that registered), empty for none
    local p
    ppid_of "$1"; p=$pp
    while [ -n "$p" ] && [ "$p" != 0 ] && [ "$p" != 1 ]; do
        [ -s "$WHO/$p" ] && { echo "$p"; return 0; }
        ppid_of "$p"; p=$pp
    done
}

oneline() { # [MAX]: collapse CR/LF/tabs and repeated spaces into one trimmed line of at most MAX chars (100 default)
    local s max=${1:-100}
    s=$(tr '\r\n\t' '   ' | tr -s ' ')
    s=${s# }; s=${s% }
    s=${s:0:$max}
    printf '%s\n' "${s% }"
}

register() { # CAN COMMAND...: the label and level of this request, for status and the others, and in P/PID.can what of
    # pause and rerun it honours (CAN, a comma list, "none" for nothing), which a lock.sh from before them never writes;
    # removed when it ends
    trap '[ -z "$going" ] || end_run; rm -f "$WHO/$$" "$P/$$" "$P/$$.device" "$P/$$.device.tmp" "$P/$$.cpu" "$P/$$.cpu.tmp" "$P/$$.gpu" "$P/$$.gpu.tmp" "$P/$$.slot" "$P/$$.slot.tmp" "$P/$$.bwait" "$P/$$.watch" "$P/$$.watch.tmp" "$P/$$.run" "$P/$$.run.tmp" "$P/$$.can" "$P/$$.lvl.tmp" "$P/$$.speedup" "$P/$$.pause" "$P/$$.rerun" "$P/$$.rerun.tmp" "$P/$$.requeues" "$P/$$.why" "$P/$$.why.tmp" "$P/$$.aged" "$P/$$.jobs" "$P/$$.jobs.tmp" "$P/$$.jobcap" "$P/$$.jobcap.tmp"' EXIT
    local can=$1; shift
    started $$; since0=$since level0=$level asked0=${EPOCHREALTIME/[.,]/}
    inner=$(outer_of $$)
    printf '%s\n' "$level" > "$P/$$"
    printf '%s %s\n' "$since0" "$can" > "$P/$$.can"
    printf '%s' "${LOCK_LABEL:-$*}" | oneline 100 > "$WHO/$$"
    look
}

level_of() { # PID: in lv, the level of the request PID belongs to (its nearest ancestor with a label), and in rq that
    # request's pid; medium and no rq for a request from before levels and for a process outside lock.sh
    local p=$1; lv=medium; rq=
    while [ -n "$p" ] && [ "$p" != 0 ] && [ "$p" != 1 ]; do
        if [ -s "$WHO/$p" ]; then rq=$p; read -r lv 2>/dev/null < "$P/$p" || lv=medium; return 0; fi
        ppid_of "$p"; p=$pp
    done
}

# Who waits goes by level. flock hands a shared lock at once to whoever asks while an exclusive one waits, so with
# builds always coming a measurement never ran (2026-11-03: two waited over two hours behind 18 shared holders): a
# shared request gives way to an exclusive one that waits at its level or higher. Shared requests never wait for
# each other, so that is all a shared one gives way to. An exclusive request gives way to any request of a higher
# level, and so does a low measurement to the builds that outrank it. Of two of one level, one a build that rose there by
# its wait (LOCK_AGE_STEP), the one that asked first goes first, whatever its kind: with a row of measurements waiting,
# each of them rose as well, and six builds stood for over half an hour behind them (2026-12-29).
aged_wait() { # PID: does request PID wait at a level that its wait gave it (its why mark says so)
    local s w
    read -r s w 2>/dev/null < "$P/$1.why" && [[ $w == "aged from "* ]] || return 1
    started "$1"; [ "$since" = "$s" ]
}
asked_before() { [ "$1" -lt "$since0" ] || { [ "$1" = "$since0" ] && [ "$2" -lt "$$" ]; }; } # SINCE PID: before this one
gives_way() { # MINE THEIRS RANK [SINCE PID]: does this request, of kind MINE, give way to one of kind THEIRS at
    # rank RANK? A shared one gives way to an exclusive one of its rank or higher; an exclusive one to a higher rank, and
    # to an exclusive one of its own rank that asked first (SINCE, then PID). The kernel hands a freed
    # lock to any of its waiters, so without that an urgent amberlith waited from 13:50 behind urgent jobs that asked
    # after it (2026-11-18): the one the kernel picks gives the lock back to the first, which takes it
    if [ "$1" = shared ]; then
        [ "$2" = exclusive ] && [ "$3" -ge "$mine" ] || return 1
        [ "$3" = "$mine" ] && [[ ${lwhy:-} == "aged from "* ]] && [ -n "${4:-}" ] || return 0
        asked_before "$4" "$5"; return
    fi
    [ "$3" -gt "$mine" ] && return 0
    [ "$3" = "$mine" ] && [ -n "${4:-}" ] || return 1
    [ "$2" = exclusive ] || aged_wait "$5" || return 1
    asked_before "$4" "$5"
}

defers() { # PID LOCK: does request PID wait for LOCK deferring, its LOCK_PATIENCE run out (its mark says so)
    local k l s state rest
    read -r k l s state rest 2>/dev/null < "$P/$1.$2" && [ "$state" = defers ] || return 1
    started "$1"; [ "$since" = "$s" ]
}

# Share the existing two-second retry delay with every measurement. Publish before
# releasing the exclusive lock so even the next kernel waiter observes the gap.
load_gap=2
load_backoff() {
    local at now
    read -r at 2>/dev/null < "$LOCKDIR/load-backoff" || return 1
    [[ $at =~ ^[0-9]+$ ]] || return 1
    now=${EPOCHREALTIME/[.,]/}
    (( now >= at && now - at < load_gap * 1000000 ))
}

outranked() { # LOCK KIND: should this request yield to a waiter?
    local lock=$1 kind=$2 f p k l s state rest fk
    if [ "$lock" = cpu ]; then
        if load_backoff; then [ "$kind" = exclusive ]; return; fi
        if [ "$kind" = shared ] && measurement_line; then
            cpu_holders
            blocked "$line_holders" && return 1
        fi
    fi
    # Once the original holders leave, even marks still saying defers compete
    # by level and arrival time. Their owners may not have woken up yet.
    for f in "$P"/*."$lock"; do
        p=${f##*/}; p=${p%%.*}
        [ "$p" = "$$" ] && continue
        read -r k l s state rest 2>/dev/null < "$f" || continue
        started "$p"; [ "$since" = "$s" ] || continue
        prank "$p" "$l"; gives_way "$kind" "$k" "$r" "$s" "$p" && return 0
    done
    if [ "$lock" = cpu ]; then
        fk=$CPUK
        for f in "$WHO"/*.yield; do # a build from before levels that yields
            [ -e "$f" ] || continue
            p=${f##*/}; kill -0 "${p%.yield}" 2>/dev/null || continue
            gives_way "$kind" shared 2 && return 0
        done
    else
        fk=$GPUK
    fi
    while read -r s; do
        set -- $s
        [ "$2" = "->" ] || continue
        if [ "$5" = WRITE ]; then k=exclusive; else k=shared; fi
        [ "$kind$k" = sharedshared ] && continue
        level_of "$6"
        if [ -n "$rq" ]; then
            prank "$rq" "$lv"; started "$rq"
            if [ "$kind" = shared ]; then gives_way "$kind" "$k" "$r" "$since" "$rq" && return 0; continue; fi
        else rank "$lv"; fi
        gives_way "$kind" "$k" "$r" && return 0
    done < <(locks_k "$fk")
    return 1
}

mark() { # LOCK KIND STATE: this request waits for LOCK as KIND, yielding or asking the kernel, for the others to see
    printf '%s %s %s %s\n' "$2" "$level" "$since0" "$3" > "$P/$$.$1.tmp" && mv -f "$P/$$.$1.tmp" "$P/$$.$1"
}

give_way() { # LOCK KIND: wait, marked as yielding, while a request this one gives way to waits for LOCK; then mark
    # it as asking the kernel. 1, its mark gone, once this request is paused
    look
    if paused; then rm -f "$P/$$.$1"; return 1; fi
    if outranked "$1" "$2"; then
        mark "$1" "$2" yields
        while outranked "$1" "$2"; do
            sleep 1 8>&- 9>&-
            look
            if paused; then rm -f "$P/$$.$1"; return 1; fi
            [ -z "$lvchg" ] || mark "$1" "$2" yields
        done
    fi
    mark "$1" "$2" asks
}

# All measurements share the first expired wait's snapshot. Each publishes it in its own mark, so pausing
# or cancelling one cannot strand the rest. Backfill never extends the snapshot. Once the original holders
# leave, close admission until the waiting cohort runs, even if some of the backfill is still running.
xmark() { # STATE: this exclusive request's mark on the CPU lock, with what status shows of its wait; written on a change
    local m="exclusive $level $since0 $1 $waited $asked $deferred $asks_at $patience $patience_min $retry_min ${blockers:--}"
    [ "$m" = "$marked" ] && return 0
    printf '%s\n' "$m" > "$P/$$.cpu.tmp" && mv -f "$P/$$.cpu.tmp" "$P/$$.cpu" && marked=$m
}

cpu_holders() { # in hs the pids that hold the CPU lock, as /proc/locks lists them, and in hx 1 when one holds it exclusive
    local k p
    hs= hx=0
    while read -r k p; do
        hs="$hs${hs:+,}$p"; [ "$k" = WRITE ] && hx=1
    done < <(proc_locks | awk -v k="$CPUK" '$2 != "->" && $6 == k { print $4, $5 }')
    return 0
}


lane_kept() { # HELD: does a pid of HELD (a comma list, as /proc/locks named them) still hold the builds' lock? In lh, the
    # pids that hold it now
    local b p
    lh=
    while read -r p; do lh="$lh${lh:+,}$p"; done < <(proc_locks | awk -v k="$BUILDK" '$2 != "->" && $6 == k { print $5 }')
    for b in ${1//,/ }; do
        case ",$lh," in *",$b,"*) return 0 ;; esac
    done
    return 1
}

blocked() { # SNAPSHOT: is any original holder still in cpu_holders' list?
    local b
    for b in ${1//,/ }; do
        case ",$hs," in *",$b,"*) return 0 ;; esac
    done
    return 1
}

measurement_line() { # Count live requests and find the earliest snapshot, from atomic CPU marks (see xmark).
    local f p k l s state w a d next pat pm rm holders
    line_at= line_holders= line_count=0
    for f in "$P"/*.cpu; do
        read -r k l s state w a d next pat pm rm holders 2>/dev/null < "$f" || continue
        [ "$k" = exclusive ] || continue
        p=${f##*/}; p=${p%.cpu}
        started "$p"; [ "$since" = "$s" ] || continue
        line_count=$((line_count + 1))
        [ -n "$holders" ] && [ "$holders" != - ] && [ "$d" -gt 0 ] || continue
        if [ -z "$line_at" ] || [ "$d" -lt "$line_at" ]; then
            line_at=$d line_holders=$holders
        fi
    done
    [ -n "$line_at" ]
}

# A gpu request once took the CPU lock shared and then waited for the GPU holding it: five game A/Bs waiting their
# turn on the GPU kept a measurement and a ctest A/B out for over an hour. Now it waits for the GPU holding nothing and takes the CPU lock after it, for a
# bounded time: a gpu-measure run takes the CPU lock first, so a gpu request that held the GPU and waited for the CPU
# without a bound would deadlock with it; giving the GPU back after GPU_CPU_WAIT seconds lets that one through.
gpu_take() { # KIND: the GPU lock on descriptor 9 as KIND (exclusive or shared), giving way by level; 1, holding
    # nothing, once this request is paused
    exec 9> "$GPU"
    if [ "$1" = exclusive ]; then
        while :; do
            give_way gpu exclusive || return 1
            kernel_wait gpu exclusive -x 9 || return 1
            rm -f "$P/$$.gpu"
            look
            if paused; then flock -u 9; return 1; fi
            outranked gpu exclusive || return 0 # not started yet: one of a higher level that waits goes first
            flock -u 9
        done
    fi
    give_way gpu shared || return 1
    kernel_wait gpu shared -s 9
}

kernel_wait() { # LOCK KIND HOW FD: flock HOW (-x, -s) on descriptor FD, in the kernel's queue until it has the lock as it
    # always was, but asked a second at a time so that a pause takes it out within one (1, its mark on LOCK gone); a
    # speed-up mark's new level is written into its mark as it waits
    until LC_ALL=C flock -w 1 "$3" "$4"; do
        look
        if paused; then rm -f "$P/$$.$1"; return 1; fi
        [ -z "$lvchg" ] || mark "$1" "$2" asks
    done
}

cpu_shared_within() { # SECONDS: the CPU lock shared on descriptor 8 within SECONDS, giving way as a build does; 1 if not
    local end=$((SECONDS + $1)) left
    exec 8> "$CPU"
    if outranked cpu shared; then
        mark cpu shared yields
        while outranked cpu shared; do
            [ "$SECONDS" -lt "$end" ] || return 1
            sleep 1 8>&- 9>&-
            look
            if paused; then rm -f "$P/$$.cpu"; return 1; fi
            [ -z "$lvchg" ] || mark cpu shared yields
        done
    fi
    mark cpu shared asks
    left=$((end - SECONDS)); [ "$left" -ge 1 ] || left=1
    LC_ALL=C flock -w "$left" -s 8
}

gpu_then_cpu() { # KIND: the GPU lock as KIND, then the CPU lock shared; the GPU given back while the CPU lock is not had.
    # A shared one with the CPUs split takes the builds' lock instead. A measurement holds that one exclusive, and a
    # gpu-measure run holds it while it waits for the GPU, so the GPU is given back here too after GPU_CPU_WAIT seconds
    # (2026-11-23, a gpu-shared ctest and a gpu-measure game A/B each held what the other waited for, 6 minutes)
    local wait=${GPU_CPU_WAIT:-10}
    [[ $wait =~ ^[1-9][0-9]*$ ]] || { echo "lock.sh: GPU_CPU_WAIT=$wait is not a whole number of seconds from 1: it stops here" >&2; exit 2; }
    # It is one of the builds' lane, so it takes a build slot with the GPU held, within GPU_CPU_WAIT seconds too: waiting
    # for one without a bound while it holds the GPU would keep a game out for as long as the builds run
    if [ "$1" = shared ] && [ -n "$BC" ]; then
        while :; do
            look; ! paused || pause_wait # holding nothing here
            gpu_take shared || continue
            if slot_take "$wait"; then
                exec 8> "$BUILDL"
                if [ -n "$slotfd" ]; then LC_ALL=C flock -w "$wait" -s 8 9>&- {slotfd}>&- && return 0
                else LC_ALL=C flock -w "$wait" -s 8 9>&- && return 0; fi
                flock -u 8
                slot_drop
            fi
            flock -u 9
            paused && continue
            sleep 2 8>&- 9>&- # a gpu-measure run blocked on the GPU lock takes it now
        done
    fi
    while :; do
        look; ! paused || pause_wait # holding nothing here
        gpu_take "$1" || continue
        cpu_shared_within "$wait" && return 0
        flock -u 9; flock -u 8; rm -f "$P/$$.cpu"
        paused && continue
        sleep 2 8>&- 9>&- # a request blocked on the GPU lock, a gpu-measure run, takes it now
    done
}


# The CPU gate (DraVee, 2026-12-08, 64 ctil processes on 12 threads, load 47: "e pra agilizar tudo, faca o melhor"):
# ten slots of builds that each run six processes left every process a quarter of a CPU, so every build took about four
# times as long and the line moved no faster. A slot counts builds, not what they run; the gate counts the processes.
gate_given() { # LOCK_RUNNABLE_MAX in rmax (default 1.5 x the CPUs, 0 off), LOCK_CPUS in width, LOCK_ADMIT_GAP in
    # agap (seconds) and LOCK_IO_MAX in iomax (percent, 0 off); anything else stops the call, named
    iomax=${LOCK_IO_MAX-60}
    if ! [[ $iomax =~ ^(0|[1-9][0-9]?|100)$ ]]; then
        echo "lock.sh: LOCK_IO_MAX='$iomax' is not a whole percent from 0 (off) to 100; unset, it is 60" >&2
        return 2
    fi
    width=${LOCK_CPUS-1}
    if ! [[ $width =~ ^[1-9][0-9]{0,2}$ ]]; then
        echo "lock.sh: LOCK_CPUS='$width' is not a whole number of processes from 1 to 999 (what the command runs at once," \
            "such as 6 for ctest -j6); unset, it is 1" >&2
        return 2
    fi
    if [ -n "${LOCK_JOBS:-}" ] && ! [[ $LOCK_JOBS =~ ^[1-9][0-9]{0,2}$ ]]; then
        echo "lock.sh: LOCK_JOBS='$LOCK_JOBS' is not a whole number of jobs from 1 to 999; unset, lock.sh computes it" \
            "from the CPUs free as the command starts" >&2
        return 2
    fi
    jobserver_given || return 2
    agap=${LOCK_ADMIT_GAP-10}
    if ! [[ $agap =~ ^[0-9]{1,4}$ ]]; then
        echo "lock.sh: LOCK_ADMIT_GAP='$agap' is not whole seconds from 0 to 9999; unset, it is 10" >&2
        return 2
    fi
    if [ -n "${LOCK_RUNNABLE_MAX+set}" ]; then
        rmax=$LOCK_RUNNABLE_MAX rmax_how="LOCK_RUNNABLE_MAX=$LOCK_RUNNABLE_MAX"
        if ! [[ $rmax =~ ^(0|[1-9][0-9]{0,4})$ ]]; then
            echo "lock.sh: LOCK_RUNNABLE_MAX='$rmax' is not a whole number of running processes from 0 (off) to 99999;" \
                "unset, it is 1.5 x the CPUs" >&2
            return 2
        fi
    else
        slots_auto || return 2
        rmax=$(((ncpu * 3 + 1) / 2)) rmax_how="1.5 x $ncpu CPUs"
    fi
    minutes LOCK_URGENT_AFTER 2 || return 2
    uafter=$us uafter_min=$mins
    umax=${LOCK_URGENT_RUNNABLE_MAX-$((2 * rmax))}
    if ! [[ $umax =~ ^(0|[1-9][0-9]{0,5})$ ]] || [ "$umax" -lt "$rmax" ]; then
        echo "lock.sh: LOCK_URGENT_RUNNABLE_MAX='$umax' is not a whole number of running processes from LOCK_RUNNABLE_MAX" \
            "($rmax) to 999999; unset, it is twice that" >&2
        return 2
    fi
}
io_look() { # the io pressure's some avg10 in iov; 1 when PSI_IO gives none (said once)
    local k v rest
    iov=
    { read -r k v rest; } 2> /dev/null < "$PSI_IO"
    if [ "${k:-}" = some ] && [[ ${v:-} =~ ^avg10=([0-9]+(\.[0-9]+)?)$ ]]; then iov=${BASH_REMATCH[1]}; return 0; fi
    [ -n "$iosaid" ] || echo "lock.sh: $PSI_IO gives no io pressure: the io gate lets builds start" >&2
    iosaid=1; return 1
}
io_room() { # is the disk free enough to start more: off (LOCK_IO_MAX=0), unreadable, or some avg10 not over it
    [ "$iomax" != 0 ] && io_look || return 0
    LC_ALL=C awk -v v="$iov" -v m="$iomax" 'BEGIN { exit !(v + 0 <= m + 0) }'
}
running_look() { # the threads in state R by nice, "NICE:COUNT ..." in rby, and when they were looked at in rat; 1 when
    # ps gives nothing. A look younger than GATE_LOOK_US is taken from the lock folder, with no lock: two that look at
    # once write the same thing
    local now=${EPOCHREALTIME/[.,]/}
    if [ -z "${LOCK_PROC_THREADS:-}" ] && read -r rat rby 2> /dev/null < "$LOCKDIR/running" &&
        [[ $rat =~ ^[0-9]+$ ]] && [ "$rat" -le "$now" ] && [ $((now - rat)) -lt "$GATE_LOOK_US" ]; then return 0; fi
    rat=$now
    # ps runs while it looks, and is not of the machine's work
    rby=$({ if [ -n "${LOCK_PROC_THREADS:-}" ]; then cat "$LOCK_PROC_THREADS"; else ps -eLo stat=,ni=,comm=; fi; } 2> /dev/null |
        awk '{ all++ } $1 ~ /^R/ && $3 != "ps" { n[$2 ~ /^-?[0-9]+$/ ? $2 : 0]++ }
            END { if (!all) exit; printf "looked"; for (k in n) printf " %s:%d", k, n[k] }')
    [ -n "$rby" ] || return 1
    [ -n "${LOCK_PROC_THREADS:-}" ] || { printf '%s %s\n' "$rat" "$rby" > "$LOCKDIR/running.$$" && mv -f "$LOCKDIR/running.$$" "$LOCKDIR/running"; }
}
gate_count() { # what runs now, for a build at LOCK_NICE: in rall the threads, in rniced those niced above it, in rten the
    # tenths they count for; 1 when neither ps nor PSTAT gives them (said once)
    local run
    if [ -z "${LOCK_PROC_STAT:-}" ] || [ -n "${LOCK_PROC_THREADS:-}" ]; then
        if running_look; then
            read -r rall rniced rten <<< "$(LC_ALL=C awk -v by="$rby" -v m="${LOCK_NICE-0}" 'BEGIN {
                k = split(by, a, " ")
                for (i = 2; i <= k; i++) { split(a[i], x, ":"); d = x[1] - m; all += x[2]
                    if (d > 0) { niced += x[2]; sum += x[2] / 1.25 ^ d } else sum += x[2] }
                printf "%d %d %.0f", all, niced, sum * 10 }')"
            return 0
        fi
        [ -n "$gate_said" ] || echo "lock.sh: ps gives no threads: the CPU gate counts by procs_running, which is higher" >&2
        gate_said=1
    fi
    run=$(awk '$1 == "procs_running" { print $2; exit }' "$PSTAT" 2> /dev/null)
    if ! [[ $run =~ ^[0-9]+$ ]]; then
        [ "$gate_said" = 2 ] || echo "lock.sh: $PSTAT gives no procs_running ('$run'): the CPU gate lets builds start on the slots alone" >&2
        gate_said=2; return 1
    fi
    [ "$run" -gt 0 ] && run=$((run - 1)) # less this look's own
    rall=$run rniced=0 rten=$((run * 10))
}
gate_look() { # what runs now, in tenths, into gsamp (the last 5 looks, each of them once); 1 when nothing gives it
    rat=
    gate_count || return 1
    [ -z "$rat" ] || [ "$rat" != "$glast" ] || return 0 # the look it has already
    glast=$rat
    gsamp+=("$rten")
    [ "${#gsamp[@]}" -le 5 ] || gsamp=("${gsamp[@]:1}")
}
first_in_line() { # since when this request has had nobody before it in the slots' line, in first_at
    [ -n "$first_at" ] || first_at=${EPOCHREALTIME/[.,]/}
}
cpu_room() { # may a build start now for the CPUs (LOCK_RUNNABLE_MAX): the mean of the last looks plus LOCK_CPUS within
    # it; near it (past half), 3 looks at least and LOCK_ADMIT_GAP seconds since the last build started. An urgent request
    # first in line since first_at, LOCK_URGENT_AFTER ago or more, has LOCK_URGENT_RUNNABLE_MAX for a limit
    local n sum=0 mean last rest now rmax=$rmax
    [ "$rmax" = 0 ] && return 0
    gate_look || return 0
    if [ "$mine" = 4 ] && [ "$uafter" -gt 0 ] && [ -n "$first_at" ] &&
        [ $((${EPOCHREALTIME/[.,]/} - first_at)) -ge "$uafter" ]; then rmax=$umax; fi
    for n in "${gsamp[@]}"; do sum=$((sum + n)); done
    mean=$(((sum + ${#gsamp[@]} / 2) / ${#gsamp[@]})) # tenths
    [ $((mean + 10 * width)) -le $((10 * rmax)) ] || return 1
    [ $((2 * (mean + 10 * width))) -gt $((10 * rmax)) ] || return 0 # well under: no wait
    [ "${#gsamp[@]}" -ge 3 ] || return 1
    read -r last rest 2> /dev/null < "$ADMITTED" || return 0
    now=${EPOCHREALTIME/[.,]/}
    [ $((now - last)) -ge $((agap * 1000000)) ]
}
admitted() { # a build started: the time, for the next one's LOCK_ADMIT_GAP
    printf '%s\n' "${EPOCHREALTIME/[.,]/}" > "$ADMITTED.$$" && mv -f "$ADMITTED.$$" "$ADMITTED"
}

# The jobs (DraVee, 2026-12-15: "I want lock.sh to adapt the number of jobs itself, instead of you (agents) setting -j
# and making things slow"): a fixed -j6 left half the CPUs idle with nothing else running, and a -j12 beside four other
# builds left each process a fraction of a CPU. A request's jobs mark, P/PID.jobs, "<its start> <jobs> <width> <given>
# <how>", says what its command got, what it counts for in the next grants (its width) and which of the four variables
# its caller set ("-" for none); status shows it.
jobs_used() { # REQ: in jused what the other requests whose command runs count for, and in jheld how many: each its width
    # from its jobs mark, 1 for one with none (a lock.sh from before LOCK_JOBS). REQ, the requests inside another (their
    # outer one's count covers them) and the holds (no CPU work) are left out
    local f p c s j w rest
    jused=0 jheld=0
    for f in "$WHO"/*; do
        p=${f##*/}
        case $p in ''|*[!0-9]*) continue ;; esac
        [ "$p" != "$1" ] || continue
        read -r c rest 2>/dev/null < "$P/$p.run" && kill -0 "$c" 2>/dev/null || continue
        [ -z "$(outer_of "$p")" ] || continue
        gpu_mode "$p"; [ "$gm" != hold ] || continue
        started "$p"
        if ! read -r s j w rest 2>/dev/null < "$P/$p.jobs" || [ "$s" != "$since" ] || ! [[ $w =~ ^[0-9]+$ ]]; then w=1; fi
        jused=$((jused + w)) jheld=$((jheld + 1))
    done
}
jobserver_given() { # in js the jobserver's path from LOCK_JOBSERVER, else from the file jobserver; empty for none. 2 when the
    # variable is no such value, named; what the file says is looked at as each command starts (jobserver_not), so that a
    # slip of the pen in it stops nobody's build
    # A 0 in the file is off for everybody, those that vouch with the variable too
    js=
    [ ! -e "$LOCKDIR/jobserver" ] || read -r js < "$LOCKDIR/jobserver"
    if [ "$js" != 0 ] && [ -n "${LOCK_JOBSERVER+set}" ]; then js=$LOCK_JOBSERVER; fi
    case $js in
        ''|0) js= ;;
        1) js=/dev/steve ;;
        *[[:space:]]*|[!/]*)
            [ -n "${LOCK_JOBSERVER+set}" ] || return 0
            echo "lock.sh: LOCK_JOBSERVER='$js' is not 1 (/dev/steve), 0 (none) or an absolute path with no blank; unset," \
                "the file $LOCKDIR/jobserver says it, and without one there is no jobserver" >&2
            return 2 ;;
    esac
}
jobserver_shut() { # is there nobody who gives tokens at $js? In jshut why, empty when there is
    jshut=
    if ! [[ $js =~ ^/[^[:space:]]*$ ]] || ! { [ -c "$js" ] || [ -p "$js" ]; }; then jshut="there is no jobserver at '$js'"; return 0; fi
    # with a time limit: one that stands still would hold every build here
    timeout 2 "$BASH" -c ': <> "$1"' - "$js" 2>/dev/null && return 1
    if [ $? = 124 ]; then jshut="the jobserver $js does not answer in 2 s"; else jshut="the jobserver $js does not open for $(id -un)"; fi
}
jobserver_not() { # CMD...: in jnot why this request's jobs do not come from the jobserver $js, empty when they do
    local f
    jnot=
    jobserver_shut && { jnot=$jshut; return; }
    [ -z "${MAKEFLAGS:-}" ] || { jnot="MAKEFLAGS='$MAKEFLAGS' given"; return; }
    [ -z "${CMAKE_BUILD_PARALLEL_LEVEL:-}" ] || { jnot="CMAKE_BUILD_PARALLEL_LEVEL='$CMAKE_BUILD_PARALLEL_LEVEL' given"; return; }
    # an xspe run-tests.py from before #4353 finds no level and gives ninja every CPU. So the file jobserver is for a command
    # that shows what it runs; for a script, or anything else, its caller vouches with LOCK_JOBSERVER
    # env with its -u NAME too: how shared-test.py, and every test that must open no window, starts
    while :; do case ${1-} in env|[A-Za-z_]*=*) shift ;; -u) shift "$(($# > 1 ? 2 : 1))" ;; *) break ;; esac; done
    f=${1-}
    case ${f##*/} in
        cmake|ninja|ctest|make|cargo) return ;;
        python|python3) [[ ${2-} != *run-tests.py ]] || f=$2 ;;
    esac
    if [[ $f == *run-tests.py ]]; then
        grep -q jobserver "$f" 2>/dev/null || jnot="$f does not say that it knows jobservers"
    elif [ -z "${LOCK_JOBSERVER:-}" ]; then jnot="what '${f##*/}' runs is not seen from here, and LOCK_JOBSERVER does not vouch for it"; fi
}
jobs_grant() { # REQ MODE [CMD...]: in jenv the assignments that give request REQ's command its jobs (those the caller set left
    # out, said in one line beside the count computed), and REQ's jobs mark written. 2 when the CPU count cannot be read
    local v given= gnames= n j w how run used room share s c o js= jnot= jshut= jauth=
    jenv=()
    slots_auto || return 2
    case $2 in
        measure|gpu-measure) # it has its CPUs alone, as ever
            if [ -n "$MC" ]; then n=$(cpus_of "$MC" | grep -c .) how="the measurement's CPUs $MC"
            else n=$ncpu how="the measurement's: all $ncpu CPUs"; fi ;;
        *)
            jobs_used "$1"
            run=$(awk '$1 == "procs_running" { print $2; exit }' "$PSTAT" 2>/dev/null)
            if [[ $run =~ ^[0-9]+$ ]]; then
                [ "$run" -gt 0 ] && run=$((run - 1)) # less this look's own
            else
                echo "lock.sh: $PSTAT gives no procs_running ('$run'): the jobs come from the running requests' count alone" >&2
                run=0
            fi
            used=$jused; [ "$run" -le "$used" ] || used=$run
            room=$((ncpu - used)) share=$(((ncpu + jheld) / (jheld + 1)))
            n=$room; [ "$n" -ge "$share" ] || n=$share
            [ "$n" -le "$ncpu" ] || n=$ncpu
            [ "$n" -ge 1 ] || n=1
            how="$ncpu CPUs; $jheld other requests run, counted $jused; $run processes running"
            # stopped by the stall watch: it runs again with the half it was given, whatever the room
            started "$1"
            if read -r s c o 2>/dev/null < "$P/$1.jobcap" && [ -n "$since" ] && [ "$s" = "$since" ]; then
                how="a rerun after a stall, half of $o; the room gave $n: $how" n=$c jnot="a rerun after a stall"
            fi
            jobserver_given || return 2
            if [ -n "$js" ]; then
                if [ -n "$jnot" ]; then jobserver_shut; else jobserver_not "${@:3}"; fi
                if [ -n "$jnot" ]; then
                    echo "lock.sh: $jnot: a count, $n, in place of the jobserver's tokens" >&2
                    # the count holds cmake, ninja and ctest; a ctil in one of those jobs reads none and forks as many workers as
                    # its --workers says (2026-12-31: 14 and 16 in a slot of 1 and one of 2, load 49). It asks a jobserver for each
                    [ -n "$jshut" ] || jauth=" --jobserver-auth=fifo:$js"
                    js=
                else how="as many as the jobserver $js gives; the count: $how"; fi
            fi ;;
    esac
    for v in LOCK_JOBS CMAKE_BUILD_PARALLEL_LEVEL CTEST_PARALLEL_LEVEL MAKEFLAGS; do
        if [ -n "${!v:-}" ]; then given="$given${given:+, }$v='${!v}'" gnames="$gnames${gnames:+,}$v"; continue; fi
        case ${js:+js-}$v in
            js-MAKEFLAGS) jenv+=("MAKEFLAGS=--jobserver-auth=fifo:$js") ;;
            js-CTEST_PARALLEL_LEVEL) jenv+=("$v=$ncpu") ;;
            js-CMAKE_BUILD_PARALLEL_LEVEL) ;;
            MAKEFLAGS) jenv+=("MAKEFLAGS=-j$n$jauth") ;;
            *) jenv+=("$v=$n") ;;
        esac
    done
    [ -z "$given" ] || echo "lock.sh: $given given, kept over the computed $n jobs ($how)" >&2
    j=${LOCK_JOBS:-$n}
    [ -z "$gnames" ] || how="$gnames given; computed $n: $how"
    w=${LOCK_CPUS:-$j}
    started "$1"
    [ -z "$since" ] || { printf '%s %s %s %s %s\n' "$since" "$j" "$w" "${gnames:--}" "$how" > "$P/$1.jobs.tmp" && mv -f "$P/$1.jobs.tmp" "$P/$1.jobs"; }
    return 0
}

# The stall watch (DraVee, 2026-12-15: on top of the jobs, a run that stalls the machine is stopped while it is young and
# runs again with fewer jobs; a long build is never thrown away). The watch is a child of the request's lock.sh, and
# each request in its command's first LOCK_STALL_WINDOW runs one, so a stall is seen while a run that can be stopped runs
stall_given() { # LOCK_STALL_WINDOW (minutes, 3 unset, 0 off) in swin (us) and swin_min, LOCK_STALL_FOR (whole seconds
    # from 1, 15 unset) in sfor; anything else stops the call, named
    minutes LOCK_STALL_WINDOW 3 || return 2
    swin=$us swin_min=$mins
    sfor=${LOCK_STALL_FOR-15}
    [[ $sfor =~ ^[1-9][0-9]{0,3}$ ]] && return 0
    echo "lock.sh: LOCK_STALL_FOR='$sfor' is not whole seconds from 1 to 9999; unset, it is 15" >&2
    return 2
}
stall_look() { # has the machine stalled at this look: procs_running (less this look) past 2 x the CPUs, the cpu
    # pressure's some avg10 at 90% or more, or the memory pressure's full avg10 at 10% or more (PRESSURE, when it is
    # there). In sw the measure, its value and its limit
    local k v rest
    sw=
    { while read -r k v rest; do [ "$k" = procs_running ] && break; done; } 2>/dev/null < "$PSTAT"
    if [ "$k" = procs_running ] && [[ $v =~ ^[0-9]+$ ]] && [ $((v - 1)) -gt $((2 * ncpu)) ]; then
        sw="procs_running = $((v - 1)), limit $((2 * ncpu))"; return 0
    fi
    { while read -r k v rest; do [ "$k" = some ] && break; done; } 2>/dev/null < "$PRESSURE/cpu"
    v=${v#avg10=}
    if [ "$k" = some ] && [[ $v =~ ^[0-9]+(\.[0-9]+)?$ ]] && [ "${v%.*}" -ge 90 ]; then
        sw="cpu pressure (some avg10) = $v%, limit 90%"; return 0
    fi
    { while read -r k v rest; do [ "$k" = full ] && break; done; } 2>/dev/null < "$PRESSURE/memory"
    v=${v#avg10=}
    if [ "$k" = full ] && [[ $v =~ ^[0-9]+(\.[0-9]+)?$ ]] && [ "${v%.*}" -ge 10 ]; then
        sw="memory pressure (full avg10) = $v%, limit 10%"; return 0
    fi
    return 1
}
jobs_word() { if [ "$1" = 1 ]; then echo "1 job"; else echo "$1 jobs"; fi; } # N: "1 job", "N jobs"
stall_stop() { # STREAK: the stall has lasted since STREAK (us): under the stall lock, and LOCK_STALL_FOR after the last
    # stop, the newest build or test in its command's first LOCK_STALL_WINDOW whose jobs lock.sh gave (2 or more, none
    # set by its caller), never an urgent one or the watched game, stops and goes back to the queue, to run again with half
    # its jobs. 0 when one stopped
    local sfd last rest f p s l lv k j w g cw q c m o now best= bat= bl= bj= bs= n note
    exec {sfd}> "$LOCKDIR/stall.lock"
    flock -n "$sfd" || { exec {sfd}>&-; return 1; }
    now=${EPOCHREALTIME/[.,]/}
    read -r last rest 2>/dev/null < "$STALLED" && [[ $last =~ ^[0-9]+$ ]] || last=0
    [ "$last" -gt "$1" ] || last=$1
    if [ $((now - last)) -lt $((sfor * 1000000)) ]; then exec {sfd}>&-; return 1; fi
    for f in "$WHO"/*; do
        p=${f##*/}
        case $p in ''|*[!0-9]*) continue ;; esac
        started "$p"; s=$since; [ -n "$s" ] || continue
        read -r k j w g rest 2>/dev/null < "$P/$p.jobs" && [ "$k" = "$s" ] && [ "$g" = - ] && [[ $j =~ ^[0-9]+$ ]] && [ "$j" -ge 2 ] || continue
        read -r l 2>/dev/null < "$f" || continue
        [[ $l != "$WATCHED"* ]] || continue
        read -r lv 2>/dev/null < "$P/$p" || lv=medium
        prank "$p" "$lv"; [ "$r" -lt 4 ] || continue
        gpu_mode "$p"; m=$gm
        cw=-; if read -r q c rest 2>/dev/null < "$P/$p.can" && [ "$q" = "$s" ]; then cw=$c; fi
        o=$(outer_of "$p")
        restartable "$p" "$m" "${o:--}" "$cw" || continue # in jc and jat its command and since when
        [ $((now - jat)) -lt "$swin" ] || continue
        if [ -z "$best" ] || [ "$jat" -gt "$bat" ]; then best=$p bat=$jat bl=$l bj=$j bs=$s; fi
    done
    if [ -z "$best" ]; then exec {sfd}>&-; return 1; fi
    n=$((bj / 2))
    note="lock.sh: the machine stalled ($sw, for $sfor s); this run stops now and reruns with $(jobs_word "$n") (it had $bj)"
    printf '%s %s %s\n' "$bs" "$n" "$bj" > "$P/$best.jobcap.tmp" && mv -f "$P/$best.jobcap.tmp" "$P/$best.jobcap"
    mys=$since0
    if requeue_one "$best" "$bl" "the machine stalled" "$note" > /dev/null 2>&1; then
        printf '%s %s %s\n' "${EPOCHREALTIME/[.,]/}" "$best" "$bl" > "$STALLED.$$" && mv -f "$STALLED.$$" "$STALLED"
        printf '%(%F %T)T\t%s\t%s\t%s\n' -1 "$bj" "$sw" "$bl" >> "$LOCKDIR/stalls" # kept, to count them by day
        exec {sfd}>&-; return 0
    fi
    rm -f "$P/$best.jobcap"
    exec {sfd}>&-; return 1
}
stall_watch() { # the watch, in the background: a look each second while this request's command runs in its first
    # LOCK_STALL_WINDOW; a stall that lasts LOCK_STALL_FOR seconds stops a run (stall_stop). It holds none of the
    # request's locks, and ends once a TERM is seen (stall_off: never in the middle of a stop) or the request is gone
    local c at rest now streak= quit=
    slots_auto || return 0 # the CPU count, in ncpu (said when it cannot be read)
    exec 6>&- 7>&- 8>&- 9>&-
    [ -z "$slotfd" ] || exec {slotfd}>&-
    trap - EXIT INT HUP
    trap 'quit=1' TERM
    while [ -z "$quit" ]; do
        sleep 1 & wait $! # a wait the TERM ends at once, so the run's end waits for no look
        [ -z "$quit" ] || break
        started $$; [ "$since" = "$since0" ] || break
        read -r c at rest 2>/dev/null < "$P/$$.run" || { streak=; continue; } # its command does not run (yet)
        now=${EPOCHREALTIME/[.,]/}
        [ $((now - at)) -lt "$swin" ] || break
        if stall_look; then
            [ -n "$streak" ] || streak=$now
            [ $((now - streak)) -ge $((sfor * 1000000)) ] && stall_stop "$streak" && streak=
        else
            streak=
        fi
    done
}
stall_on() { # the watch started for this run, unless it is off (LOCK_STALL_WINDOW=0) or this request is inside another
    [ "$swin" -gt 0 ] && [ -z "$inner" ] && [ -z "$swpid" ] || return 0
    stall_watch & swpid=$!
}
stall_off() { # the watch ended, a stop it makes finished first
    [ -n "$swpid" ] || return 0
    kill -TERM "$swpid" 2>/dev/null
    wait "$swpid" 2>/dev/null
    swpid=
}

# The build slots: about 7 builds ran at once on 10 CPUs (load 63 to 71), each wanting
# every core, so each one crawled, and a level only ordered the requests that waited. Now at most LOCK_BUILD_SLOTS run:
# a build (or a gpu-shared test, with the CPUs split) holds one of the lock files slots/1.lock to slots/N.lock on
# descriptor slotfd, in this script and in the flock that runs its command (never in the command, so what it leaves
# running keeps none), and without a free one it waits: the higher level first, then the one that asked first, as
# gives_way orders exclusive requests. A holder keeps its slot to its end. A hold takes none.
smark() { # STATE AT [SLOT]: this request's mark for the slots: waiting since AT (waits: none of those it gives way to
    # waits; yields: one does) or holding SLOT since AT (holds); written on a change
    local m="slot $level $since0 $1 $2 ${3:--}"
    [ "$m" = "$smarked" ] && return 0
    printf '%s\n' "$m" > "$P/$$.slot.tmp" && mv -f "$P/$$.slot.tmp" "$P/$$.slot" && smarked=$m
}

slot_outranked() { # does a request this one gives way to wait for a slot: a higher level, or its own and asked first
    local f p k l s state rest
    for f in "$P"/*.slot; do
        p=${f##*/}; p=${p%%.*}
        [ "$p" = "$$" ] && continue
        read -r k l s state rest 2>/dev/null < "$f" || continue
        case $state in waits|yields) ;; *) continue ;; esac
        started "$p"; [ "$since" = "$s" ] || continue
        prank "$p" "$l"
        if [ "$r" = 4 ] && [ "$mine" = 4 ]; then
            if is_infra "$p"; then [ -n "$infra" ] || return 0
            elif [ -n "$infra" ]; then continue; fi
        fi
        gives_way exclusive exclusive "$r" "$s" "$p" && return 0
    done
    return 1
}

# Elastic slots (DraVee, 2026-12-07: "mesmo que a fila esteja com 10 vagas, elas nao vao entrar para fazer nada ... se a
# gente deixar uma fila pequena, a gente acaba afogando ... deixando muitas builds sem terminar de executar, sendo que
# elas poderiam so entrar, fazer o hit no cache ali, acabar em 1 minuto"): with the count computed, while every slot is
# held and the 1-min load stays under 0.7 x the CPUs for LOCK_ELASTIC_IDLE seconds (60), the first in line takes one past
# the count, up to 1.5 x it; each one past it starts a new idle window, and a load at or over that line starts none.
# Nothing running is stopped for the load. P/../elastic holds since when the load has been under the line.
elastic_try() { # a slot past the computed count, on descriptor slotfd, when the CPUs idle as above; its number in slot
    local sl hp held=0 load rest since now k emax
    [ "$nsrc" = computed ] || return 1
    emax=$((nslots * 3 / 2))
    while read -r sl hp; do [ -z "$sl" ] || held=$((held + 1)); done < <(slots_held)
    [ "$held" -ge "$nslots" ] && [ "$held" -lt "$emax" ] || return 1
    read -r load rest 2> /dev/null < "$LOADAVG" || return 1
    now=${EPOCHREALTIME/[.,]/}
    if ! LC_ALL=C awk -v l="$load" -v n="$ncpu" 'BEGIN { exit !(l + 0 < 0.7 * n) }'; then rm -f "$ELASTIC"; return 1; fi
    if ! read -r since rest 2> /dev/null < "$ELASTIC"; then
        printf '%s\n' "$now" > "$ELASTIC.$$" && mv -f "$ELASTIC.$$" "$ELASTIC"; return 1
    fi
    [ $((now - since)) -ge $((eidle * 1000000)) ] || return 1
    for ((k = 1; k <= emax; k++)); do # a slot of the count freed while one past it is held counts as one past it
        exec {slotfd}> "$SLOTS/$k.lock"
        if flock -n -x "$slotfd" 8>&- 9>&-; then
            slot=$k
            printf '%s\n' "$now" > "$ELASTIC.$$" && mv -f "$ELASTIC.$$" "$ELASTIC" # the next one waits a new window
            return 0
        fi
        exec {slotfd}>&-
    done
    slotfd=
    return 1
}

# Preemption (DraVee, 2026-12-07: "voce estar com um build ja rodando e voce ve que ele esta ha muito tempo e tem mais
# outros na frente, e ... a prioridade dele tipo for media ou baixa, ou ate mesmo alta ... E tenha um urgente na fila,
# entao tipo, cancelar ele e mandar ele de volta para a fila"; on by default, the coordinator's defaults, "os padroes pode
# deixar o que voce achar melhor"): an urgent build with no slot for LOCK_PREEMPT_AFTER minutes (5; 0 off) sends one holder
# back to the queue (requeue), the one that loses least: the lowest level, then the one whose command started last; one
# that had waited until it aged only when there is no other.
# Never an urgent one, the watched game, a measurement (it holds no slot), or one requeued twice. One at a time on the
# machine (P/../preempt.lock), and the next one by this request a full LOCK_PREEMPT_AFTER later; each is logged for status.
# preempt_one young (DraVee, 2026-12-22): for an infra request or one that waited past LOCK_REQUEUE_AGE, only the youngest
# low or medium holder whose command has run less than LOCK_REQUEUE_RUN and that had not waited until it aged.
# That is for a request that asked for urgent. One that is urgent by speedup alone (preempt_one sped) chooses as
# preempt_one young does, since 2026-12-22: a speed-up had sent back a high run 7 minutes in, the last check before eight
# pull requests landed.
preempt_one() { # [young|sped]
    local pfd f p k l s state at n rest best= bk= ba= bl= blv= q c label m cw now=${EPOCHREALTIME/[.,]/} top=4
    [ -z "${1:-}" ] || top=3
    exec {pfd}> "$LOCKDIR/preempt.lock"
    flock -n "$pfd" 8>&- 9>&- || { exec {pfd}>&-; return 1; }
    for f in "$P"/*.slot; do
        p=${f##*/}; p=${p%%.*}
        [ "$p" != "$$" ] || continue
        read -r k l s state at n rest 2> /dev/null < "$f" || continue
        [ "$state" = holds ] || continue
        started "$p"; [ "$since" = "$s" ] || continue
        prank "$p" "$l"; [ "$r" -lt "$top" ] || continue
        if read -r q rest 2> /dev/null < "$P/$p.aged" && [ "$q" = "$s" ]; then
            [ -z "${1:-}" ] || continue
            r=4 # it waited long for its slot: the last to lose it
        fi
        read -r label 2> /dev/null < "$WHO/$p" || continue
        [[ $label != "$WATCHED"* ]] || continue
        if read -r q c rest 2> /dev/null < "$P/$p.requeues" && [ "$q" = "$s" ] && [ "$c" -ge 2 ]; then continue; fi
        gpu_mode "$p"; m=$gm
        cw=-; if read -r q c rest 2> /dev/null < "$P/$p.can" && [ "$q" = "$s" ]; then cw=$c; fi
        restartable "$p" "$m" - "$cw" || continue
        if [ -n "${1:-}" ]; then [ $((now - jat)) -lt "$rrun" ] || continue; r=1; fi # the youngest, of either level
        if [ -z "$best" ] || [ "$r" -lt "$bk" ] || { [ "$r" = "$bk" ] && [ "$jat" -gt "$ba" ]; }; then
            best=$p bk=$r ba=$jat bl=$label blv=$l
        fi
    done
    if [ -n "$best" ]; then
        mys=$since0 now=${EPOCHREALTIME/[.,]/}
        local forwhat="'$(cat "$WHO/$$")' (urgent, no slot for $(span_us "$pwait"))"
        if [ "${1:-}" = young ]; then
            forwhat="'$(cat "$WHO/$$")' (${infra:+infra, }waiting for $(span_us "$asked0"))"
            echo "lock.sh: pid $best '$bl' ($blv, its command ran for $(span_us "$ba")) goes back to the queue for this request" >&2
        fi
        if requeue_one "$best" "$bl" "$forwhat" > /dev/null 2>&1; then
            printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$now" "$best" "$blv" "$(span_us "$ba")" "$bl" "$forwhat" >> "$PREEMPTS"
            tail -n 20 "$PREEMPTS" > "$PREEMPTS.$$" && mv -f "$PREEMPTS.$$" "$PREEMPTS"
        fi
    fi
    exec {pfd}>&-
}

measure_yielding_count() { # count of live shared requests currently yielding on CPU behind a waiting measure
    local f p k l s st rest n=0
    for f in "$P"/*.cpu; do
        [ -e "$f" ] || break
        p=${f##*/}; p=${p%%.*}
        [ "$p" != "$$" ] || continue
        read -r k l s st rest 2> /dev/null < "$f" || continue
        [ "$k" = shared ] && [ "$st" = yields ] || continue
        started "$p"; [ "$since" = "$s" ] || continue
        n=$((n + 1))
    done
    echo "$n"
}

measure_requeue_check() { # PREV_STAT_SUM: if this waiting measure has waited >= LOCK_MEASURE_REQUEUE_AFTER behind
    # shared holders and either >= LOCK_MEASURE_REQUEUE_QUEUE builds yield or CPUs busy < LOCK_MEASURE_REQUEUE_UTIL% of NCPU,
    # requeue only young shared builds. Leave urgent and watched runs, twice-requeued runs and (unless the
    # measurement is urgent) builds that aged in the queue alone.
    local prev_stat=${1:-} cur_stat busy_s nq underutil=0 trig_q=0 pfd f p k l s state at n rest q c label m cw now waited_s did=0
    [ "$mreq_after" -gt 0 ] || return 1
    [ "$deferred" = 0 ] || return 1
    load_backoff && return 1
    measurement_line && return 1
    cpu_holders
    [ -n "$hs" ] && [ "$hx" = 0 ] || return 1
    now=${EPOCHREALTIME/[.,]/}
    [ $((now - asked)) -ge "$mreq_after_us" ] || return 1
    [ -z "${mreq_last:-}" ] || [ $((now - mreq_last)) -ge "$mreq_after_us" ] || return 1

    slots_auto || return 1
    nq=$(measure_yielding_count)
    if [ -n "${LOCK_MEASURE_CPU_BUSY:-}" ]; then
        busy_s=$LOCK_MEASURE_CPU_BUSY
    elif [ -n "$prev_stat" ]; then
        cur_stat=$(stat_sum "")
        busy_s=$(awk -v a="$prev_stat" -v b="$cur_stat" -v n="$ncpu" 'BEGIN {
            split(a, x, " "); split(b, y, " "); t = y[2] - x[2];
            printf "%.1f", (t > 0 ? (y[1] - x[1]) / t * n : 0) }')
    else
        busy_s=$(cpu_busy "")
    fi
    [ "$mreq_queue" -gt 0 ] && [ "$nq" -ge "$mreq_queue" ] && trig_q=1
    if [ "$mreq_util" -gt 0 ] && [ -n "$busy_s" ]; then
        awk -v b="$busy_s" -v u="$mreq_util" -v n="$ncpu" 'BEGIN { exit !(b + 0 < (u * n) / 100.0) }' && underutil=1
    fi
    [ "$trig_q" = 1 ] || [ "$underutil" = 1 ] || return 1

    exec {pfd}> "$LOCKDIR/preempt.lock"
    flock -n "$pfd" 8>&- 9>&- || { exec {pfd}>&-; return 1; }
    waited_s=$(((now - asked) / 1000000))
    mys=$since0
    for f in "$P"/*.slot; do
        [ -e "$f" ] || break
        p=${f##*/}; p=${p%%.*}
        [ "$p" != "$$" ] || continue
        read -r k l s state at n rest 2> /dev/null < "$f" || continue
        [ "$state" = holds ] || continue
        started "$p"; [ "$since" = "$s" ] || continue
        prank "$p" "$l"; [ "$r" -lt 4 ] && [ "$r" -le "$mine" ] || continue
        read -r label 2> /dev/null < "$WHO/$p" || continue
        [[ $label != "$WATCHED"* ]] || continue
        # it waited until it aged, behind measurements most often: this is its turn, and a measurement does not take it back
        # (but for an urgent one: one build of 25 minutes kept two of them out, 2026-12-29)
        if [ "$mine" -lt 4 ] && read -r q rest 2> /dev/null < "$P/$p.aged" && [ "$q" = "$s" ]; then continue; fi
        if read -r q c rest 2> /dev/null < "$P/$p.requeues" && [ "$q" = "$s" ] && [ "$c" -ge 2 ]; then continue; fi
        gpu_mode "$p"; m=$gm
        cw=-; if read -r q c rest 2> /dev/null < "$P/$p.can" && [ "$q" = "$s" ]; then cw=$c; fi
        restartable "$p" "$m" - "$cw" || continue
        [ $(( ${EPOCHREALTIME/[.,]/} - jat )) -lt "$rrun" ] || continue
        local forwhat="measure '$(cat "$WHO/$$" 2>/dev/null)' (waiting ${waited_s}s, ${nq} queued, ${busy_s}/${ncpu} CPUs busy)"
        echo "lock.sh: measure waiting ${waited_s}s with ${nq} queued and ${busy_s}/${ncpu} CPUs busy; requeuing shared holder pid $p '$label' so measure can finish" >&2
        if requeue_one "$p" "$label" "$forwhat" "" requeue-measure > /dev/null 2>&1; then
            printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$now" "$p" "$l" "$(span_us "$jat")" "$label" "$forwhat" >> "$PREEMPTS"
            tail -n 20 "$PREEMPTS" > "$PREEMPTS.$$" && mv -f "$PREEMPTS.$$" "$PREEMPTS"
            did=$((did + 1))
        fi
    done
    mreq_last=${EPOCHREALTIME/[.,]/}
    exec {pfd}>&-
    [ "$did" -gt 0 ]
}

slot_try() { # the first free of slots 1 to nslots, on descriptor slotfd and its number in slot; 1 when all are held,
    # and when nslots or more are held in all: after lock.sh slots lowered the count, the builds on the slots above it
    # end and none starts until fewer hold
    local k sl hp held=0
    if [ -e "$SLOTS/$((nslots + 1)).lock" ]; then
        while read -r sl hp; do [ -z "$sl" ] || held=$((held + 1)); done < <(slots_held)
        [ "$held" -lt "$nslots" ] || { slotfd=; return 1; }
    fi
    for ((k = 1; k <= nslots; k++)); do
        exec {slotfd}> "$SLOTS/$k.lock"
        flock -n -x "$slotfd" 8>&- 9>&- && { slot=$k; return 0; }
        exec {slotfd}>&-
    done
    slotfd=
    return 1
}

in_slot() { # is this request inside one that holds a slot (a lock.sh that a build's command runs)? It takes none then:
    # the outer one's covers it, and waiting for another while every slot is held by such outer requests never ends
    local p=$PPID k l s state rest
    while [ -n "$p" ] && [ "$p" != 0 ] && [ "$p" != 1 ]; do
        if read -r k l s state rest 2>/dev/null < "$P/$p.slot" && [ "$state" = holds ]; then
            started "$p"; [ "$since" = "$s" ] && return 0
        fi
        ppid_of "$p"; p=$pp
    done
    return 1
}

# The game a person plays (agents' builds once ran beside a game someone watched): a build that has not started waits while a request whose label starts with WATCHED holds,
# waits or yields for the GPU, and starts by itself once none does. A build that runs goes on: a recompile stopped
# mid-way dies, so nothing that runs is stopped. A lock.sh build inside a build that runs waits for nothing either
WATCHED=${LOCK_WATCHED:-a person watches} # the label prefix of a game a person plays: no build starts beside it
gpu_mode() { # PID: in gm the mode its lock.sh was asked for (gpu, build...), from its command line; empty when PID is no
    # lock.sh any more. The command line serves the requests of a lock.sh from before this as well
    local a=()
    gm=
    mapfile -d '' a 2>/dev/null < "/proc/$1/cmdline" || return 0
    (( ${#a[@]} )) || return 0
    case ${a[0]##*/} in bash|sh) gm=${a[2]:-} ;; *) gm=${a[1]:-} ;; esac
}
watched() { # in wp and wl the pid and the label of a request labelled WATCHED... that asked for the GPU (gpu, gpu-shared
    # or gpu-measure) and has not ended: it holds, waits or yields for the GPU from its start to its end
    local f p l
    wp= wl=
    for f in "$WHO"/*; do
        p=${f##*/}
        case $p in ''|*[!0-9]*) continue ;; esac
        [ "$p" != "$$" ] || continue
        read -r l 2>/dev/null < "$f" || continue
        [[ $l == "$WATCHED"* ]] || continue
        gpu_mode "$p"
        case $gm in gpu|gpu-shared|gpu-measure) wp=$p wl=$l; return 0 ;; esac
    done
    return 1
}
watch_stopped() { # SIGNAL STATUS: the caller's timeout (or a person) ended the wait: said with how long and for whom
    echo "lock.sh: $1 after $(span $(((${EPOCHREALTIME/[.,]/} - at) / 1000000))) waiting for '$wl' (pid $wp) to end:" \
        "the build did not start (exit $2)" >&2
    exit "$2"
}
wait_watched() { # a build that has not started: while watched says yes, it waits out of the slots' line, holding nothing,
    # marked (P/PID.watch: since when, for whom) for status; a signal (the caller's timeout) ends it, said with the wait
    local at m now was=
    watched || return 0
    at=${EPOCHREALTIME/[.,]/}
    trap 'watch_stopped TERM 143' TERM
    trap 'watch_stopped INT 130' INT
    trap 'watch_stopped HUP 129' HUP
    while watched; do
        if [ "$wp" != "$was" ]; then
            echo "lock.sh: the build waits for '$wl' (pid $wp, lock.sh $gm) to end: no build starts while a GPU request labelled '$WATCHED...' holds or waits" >&2
            m="$at $wp $wl"
            printf '%s
' "$m" > "$P/$$.watch.tmp" && mv -f "$P/$$.watch.tmp" "$P/$$.watch"
            was=$wp
        fi
        sleep 1 8>&- 9>&-
    done
    trap - TERM INT HUP
    rm -f "$P/$$.watch"
    now=${EPOCHREALTIME/[.,]/}
    echo "lock.sh: no GPU request labelled '$WATCHED...' left after $(span $(((now - at) / 1000000))): the build goes on" >&2
}

slot_take() { # [SECONDS]: a slot, waiting while every one is held or a request it gives way to waits for one; within
    # SECONDS when given, else 1 and its place in line left. With the CPUs split a build takes one beside a measurement
    # (it runs on the builds' CPUs); with the CPUs not split a build gives way to a measurement that
    # waits, as before slots, marked on the CPU lock as asking while it waits for a slot (a lower measurement gives way
    # to it as it does to the builds that run)
    local end= cm=
    slotfd= slot=
    [ -z "${1:-}" ] || end=$((SECONDS + $1))
    if in_slot; then
        [ -n "$BC" ] || give_way cpu shared
        return 0
    fi
    [ -n "$slot_at" ] || slot_at=${EPOCHREALTIME/[.,]/}
    [ -n "$end" ] || smark waits "$slot_at"
    while :; do
        slots_given || exit 2 # lock.sh slots N changes it while this waits
        look
        [ -z "$lvchg" ] || cm= # its CPU mark written again with the new level
        if paused; then
            # a gpu-shared test, which holds the GPU here, gives it back first; a build waits here, holding nothing
            [ -z "$end" ] || { rm -f "$P/$$.slot" "$P/$$.cpu"; smarked=; return 1; }
            pause_wait; cm=
            continue
        fi
        if [ -n "$watch_on" ] && watched; then # out of the line and with no CPU mark while the watched game runs
            rm -f "$P/$$.slot" "$P/$$.cpu"; smarked= cm=
            wait_watched
            continue
        fi
        if [ -z "$BC" ]; then
            if outranked cpu shared; then
                [ "$cm" = yields ] || { mark cpu shared yields; cm=yields; }
                sleep 1 8>&- 9>&-; continue
            fi
            [ "$cm" = asks ] || { mark cpu shared asks; cm=asks; }
        fi
        if slot_outranked; then
            first_at=
            smark yields "$slot_at"
        elif first_in_line && io_room && cpu_room && { slot_try || elastic_try; }; then
            admitted
            smark holds "${EPOCHREALTIME/[.,]/}" "$slot"
            return 0
        else
            smark waits "$slot_at"
            # an urgent build first in line with no slot for LOCK_PREEMPT_AFTER sends a holder back to the queue
            # not while the disk is choked: a holder sent back would not let it start
            if [ "$mine" = 4 ] && [ "$rage" -gt 0 ] && [ -n "$shareable" ] && [ -z "$end" ] &&
                { [ -n "$infra" ] || [ $((${EPOCHREALTIME/[.,]/} - asked0)) -ge "$rage" ]; } &&
                [ $((${EPOCHREALTIME/[.,]/} - ylast)) -ge 60000000 ] && ! slot_free && io_room; then
                ylast=${EPOCHREALTIME/[.,]/}; preempt_one young
            fi
            if [ "$mine" = 4 ] && [ -z "$nopre" ] && [ "$preempt" -gt 0 ] && [ -z "$end" ] && io_room; then
                [ -n "$pwait" ] || pwait=$slot_at
                if [ $((${EPOCHREALTIME/[.,]/} - pwait)) -ge "$preempt" ]; then
                    if [ "$level0" = urgent ]; then preempt_one; else preempt_one sped; fi
                    pwait=${EPOCHREALTIME/[.,]/}
                fi
            fi
        fi
        if [ -n "$end" ] && [ "$SECONDS" -ge "$end" ]; then rm -f "$P/$$.slot"; smarked=; return 1; fi
        sleep 1 8>&- 9>&-
    done
}

slot_drop() { # gives the slot back before the command runs (a gpu-shared test that could not take the builds' lock)
    [ -z "$slotfd" ] || exec {slotfd}>&-
    slotfd= slot= smarked=
    rm -f "$P/$$.slot"
}

slot_close() { # in _lane and _cmd, under the flock that holds the slot with the request: its descriptor
    # (LOCK_SLOT_FD) closed, so the command and what it leaves running keep no slot
    local fd=${LOCK_SLOT_FD:-}
    unset LOCK_SLOT_FD
    if [[ $fd =~ ^[0-9]+$ ]]; then exec {fd}>&-; fi
    return 0
}

slots_held() { # each slot held now, from the kernel, by number: "SLOT PID", the pid /proc/locks names (the flock that
    # took it, gone by then)
    local files=("$SLOTS"/*.lock) keys
    [ -e "${files[0]}" ] || return 0
    keys=$(stat -L -c '%i %n' "${files[@]}" 2>/dev/null)
    awk -v keys="$keys" -v dev="$LDEV" 'BEGIN { n = split(keys, a, "\n"); split(dev, d, " ")
            for (i = 1; i <= n; i++) {
                split(a[i], f, " "); s = a[i]; sub(/^[^ ]+ /, "", s); sub(/.*\//, "", s); sub(/[.]lock$/, "", s)
                if (s ~ /^[0-9]+$/) key[sprintf("%02x:%02x:%s", d[1], d[2], f[1])] = s
            } }
        $2 != "->" && ($6 in key) { print key[$6], $5 }' <(proc_locks) | sort -n -k1,1 -u
}
slot_free() { # is a build slot free: fewer than nslots held in all, the count read again (lock.sh slots N)
    local sl hp held=0
    slots_given || exit 2
    while read -r sl hp; do [ -z "$sl" ] || held=$((held + 1)); done < <(slots_held)
    [ "$held" -lt "$nslots" ]
}
take_cpu() { # the CPU lock exclusive on descriptor 8, with no request this one gives way to waiting
    local now rc secs left mreq_last= prev_st=
    minutes LOCK_BUILD_GAP 10 || exit 2 # still checked; no effect since 2026-12-03 (said once by the caller)
    exec 8> "$CPU"
    marked= deferred=0 asks_at=0 blockers=
    waited=${EPOCHREALTIME/[.,]/}; asked=$waited
    while :; do
        look
        if paused; then
            # out of the kernel's queue; with the CPUs split, the builds get back the CPUs an earlier turn of this
            # measurement moved them off. Resumed, its patience starts again: a pause is no wait
            if [ -n "$BC" ]; then cpu_holders; [ "$hx" = 1 ] || repin_lane "$ALLC"; fi
            pause_wait
            deferred=0 asks_at=0 blockers= mreq_last= asked=${EPOCHREALTIME/[.,]/}
            continue
        fi
        now=${EPOCHREALTIME/[.,]/}
        cpu_holders
        if measurement_line; then
            if blocked "$line_holders"; then
                deferred=$line_at blockers=$line_holders
                xmark defers
            elif [ "$deferred" != 0 ]; then
                # Retain the snapshot through the drain. No second patience window.
                xmark asks
            else
                xmark yields
            fi
            if outranked cpu exclusive; then sleep 1 8>&- 9>&-; continue; fi
        elif [ "$now" -ge $((asked + patience)) ] && [ -n "$hs" ] && [ "$hx" = 0 ]; then
            deferred=$now blockers=$hs
            xmark defers
        elif outranked cpu exclusive; then
            xmark yields; sleep 1 8>&- 9>&-; continue
        else
            xmark asks
        fi
        # Recheck the whole line after each flock, even if our own deadline is far away.
        left=$((asked + patience - now))
        if [ "$deferred" != 0 ] || [ "$left" -le 0 ] || [ "$left" -gt 1000000 ]; then left=1000000; fi
        [ "$left" -ge 10000 ] || left=10000
        printf -v secs '%d.%06d' $((left / 1000000)) $((left % 1000000))
        [ "$mreq_after" -gt 0 ] && [ "$deferred" = 0 ] && prev_st=$(stat_sum "") || prev_st=
        LC_ALL=C flock -w "$secs" -x 8; rc=$?
        if [ "$rc" = 1 ] && [ "$deferred" = 0 ] && [ "${EPOCHREALTIME/[.,]/}" -lt $((asked + patience)) ]; then
            look
            if ! paused && [ -z "$lvchg" ]; then measure_requeue_check "$prev_st"; fi
        fi
        case $rc in
            0) ;;
            1) continue ;;
            *) echo "lock.sh: flock -w $secs -x on $CPU ended with exit $rc" >&2; exit 2 ;;
        esac
        # The command has not started, so a request of a higher level that waits by now (one the kernel woke with
        # this one) gets the lock back, and so does a pause. Once the command runs it keeps the lock: a holder is never
        # preempted.
        look
        if ! paused && ! outranked cpu exclusive; then
            rm -f "$P/$$.cpu"; marked=
            return 0
        fi
        flock -u 8
    done
}

repin_lane() { # CPUS: every process of the builds' lane (the holders of the builds' lock and all their descendants,
    # threads too) moved onto CPUS. A measurement moves them onto the builds' CPUs as it starts and gives them every
    # CPU back as it ends, so builds use the whole machine except while a measurement runs (DraVee, 2026-12-03, T748)
    local p q i=0 out pids=()
    lane_kept ""
    for p in ${lh//,/ }; do pids+=("$p"); done
    while [ "$i" -lt "${#pids[@]}" ]; do
        for q in $(pgrep -P "${pids[$i]}" 2>/dev/null); do pids+=("$q"); done
        i=$((i + 1))
    done
    for p in "${pids[@]}"; do
        out=$(taskset -a -p -c "$1" "$p" 2>&1 > /dev/null) && continue
        [ -e "/proc/$p" ] || continue # it ended between the listing and the move
        echo "lock.sh: taskset -a -p -c $1 $p (a process of the builds' lane) failed: $out" >&2
    done
}

load_wait() { # with the CPU lock held (and the lane drained): 0 once the CPUs busy fall under LOAD_MAX; 1 when a request
    # of a higher level waits by now (one that came while the load fell); 2 once LOCK_LOAD_WAIT passed, the CPUs still busy
    local end=$((${EPOCHREALTIME/[.,]/} + loadwait))
    while ! outranked cpu exclusive; do
        look; paused && return 1
        io_room && load_ok && return 0
        [ "${EPOCHREALTIME/[.,]/}" -lt "$end" ] || return 2
        sleep 1 8>&- 7>&-
    done
    return 1
}

run_mark() { # PID REQ: P/REQ.run, that request REQ's command runs as PID since now, for status: holding the locks is
    # not running the command. REQ is the lock.sh that registered; a build's _lane or _cmd and a hold's _hold, under
    # the flock it started, get it as LOCK_RUN_FOR. An age (LOCK_AGE_STEP) is for waiting: once the command runs, REQ
    # is at the level it asked with again (P/REQ), its why mark gone
    local s w k l rest
    printf '%s %s\n' "$1" "${EPOCHREALTIME/[.,]/}" > "$P/$2.run.tmp" && mv -f "$P/$2.run.tmp" "$P/$2.run" || return 1
    read -r s w 2>/dev/null < "$P/$2.why" && [[ $w == "aged from "* ]] || return 0
    started "$2"; [ "$since" = "$s" ] || return 0
    printf '%s\n' "${w#aged from }" > "$P/$2.lvl.tmp.$$" && mv -f "$P/$2.lvl.tmp.$$" "$P/$2"
    mv -f "$P/$2.why" "$P/$2.aged" # it waited long: preempt_one takes it last, or not at all
    # its slot mark, which the others rank it by, has the level it got the slot with
    if read -r k l rest 2>/dev/null < "$P/$2.slot"; then
        printf '%s %s %s\n' "$k" "${w#aged from }" "$rest" > "$P/$2.slot.tmp" && mv -f "$P/$2.slot.tmp" "$P/$2.slot"
    fi
    return 0
}
run_for() { # in _lane, _cmd and _hold, as their command starts: the mark for the request that started their flock;
    # 1, said, when it cannot be written (a build's request reads it to know that its command ran)
    local r=${LOCK_RUN_FOR:-}
    unset LOCK_RUN_FOR
    [ -n "$r" ] || return 0
    run_mark $$ "$r" && return 0
    echo "lock.sh: the run mark $P/$r.run could not be written: the command does not run" >&2
    return 1
}

# rerun and requeue (DraVee, 2026-12-07): a holder's command is stopped from outside, by lock.sh rerun (which rebases
# its branch first) or requeue (back to the queue, for an urgent request), and runs again in the same request: its agent
# sees no error, only the last run's output and status, and one line at the end that says what happened. The stopper
# leaves P/PID.rerun, "<the request's start> <state> <stopper pid> <stopper start>" and a line of note, before it stops
# the command, so the request finds it as its command ends.
restart_after() { # once the command ended: 0 when a rerun stopped it and said go (it runs again now, keeping its slot and
    # locks), 2 when a requeue did (back to the queue, in its place), 1 when neither did (the command's own end). What
    # happened is kept in notes, said at the very end
    local s state sp ss note
    while :; do
        { read -r s state sp ss; IFS= read -r note; } 2>/dev/null < "$P/$$.rerun" || return 1
        [ "$s" = "$since0" ] || { rm -f "$P/$$.rerun"; return 1; }
        case $state in
            go)
                notes+=("$note")
                # taken: its stopper is done, another may stop the next run, and it holds while it starts again
                printf '%s runs %s %s\n%s\n' "$since0" "$sp" "$ss" "$note" > "$P/$$.rerun.tmp" && mv -f "$P/$$.rerun.tmp" "$P/$$.rerun"
                return 0 ;;
            requeue|requeue-measure)
                # the stall watch's stop is said at once, in the run it stopped; any other at the very end
                if [[ $note == "lock.sh: the machine stalled"* ]]; then echo "$note" >&2; else notes+=("$note"); fi
                rm -f "$P/$$.rerun" # it waits in the queue as any request does
                requeues=$((requeues + 1))
                printf '%s %s\n' "$since0" "$requeues" > "$P/$$.requeues"
                if [ "$state" = requeue-measure ]; then
                    # Measure-triggered requeue: do NOT let LOCK_AGE_STEP promote this build above the measure that
                    # just preempted it, and wait for that measure to claim CPU before re-entering the queue.
                    mwait_pid=$sp mwait_since=$ss
                    asked0=${EPOCHREALTIME/[.,]/}
                    level=$level0; rank "$level"; mine=$r; lwhy=
                    rm -f "$P/$$.why"
                    printf '%s\n' "$level" > "$P/$$.lvl.tmp" && mv -f "$P/$$.lvl.tmp" "$P/$$"
                else
                    mwait_pid= mwait_since=
                fi
                return 2 ;;
            stop) ;;
            fail) rm -f "$P/$$.rerun"; echo "$note" >&2; return 1 ;;
            *) rm -f "$P/$$.rerun"; return 1 ;; # cancel: it ended before it was stopped; runs: the last run's own end
        esac
        started "$sp"
        if [ "$since" != "$ss" ]; then
            rm -f "$P/$$.rerun"
            echo "lock.sh: the rerun asked by pid $sp stopped the command and ended before it said go: the command does" \
                "not run again; that run ended with exit $brc" >&2
            return 1
        fi
        sleep 0.2 7>&- 8>&- 9>&-
    done
}
say_notes() { # the notes of the reruns and requeues, at the end of the output its agent reads
    local n
    for n in "${notes[@]}"; do printf '%s\n' "$n" >&2; done
}

wait_for_measure_claim() { # after a measure-triggered requeue, hold back (with no slot or CPU mark) until the
    # preempting measure has started its command (P/<mpid>.run exists), deferred, paused, or exited. This guarantees
    # a requeued holder never jumps ahead of or outranks the waiting measure that just preempted it (even if high
    # priority or older than LOCK_AGE_STEP).
    [ -n "$mwait_pid" ] || return 0
    local k l s st rest
    while :; do
        paused && break
        started "$mwait_pid"; [ "$since" = "$mwait_since" ] || break
        [ -e "$P/$mwait_pid.run" ] && break
        pmarked "$mwait_pid" && break
        if read -r k l s st rest 2>/dev/null < "$P/$mwait_pid.cpu" && [ "$s" = "$mwait_since" ] && [ "$st" = defers ]; then
            break
        fi
        sleep 0.2 8>&- 9>&-
    done
    asked0=${EPOCHREALTIME/[.,]/}
    mwait_pid= mwait_since=
}

end_run() { # this lock.sh ends while its build's flock runs: a TERM or HUP to it alone, which bash obeys at once. What the
    # build runs ends too, and first: its flock holds the slot until then. Else it ran on with no label and kept the slot
    # (2026-12-22, a ctest after a kill of its lock.sh). Only a KILL leaves no time for this
    local p rmark
    trap '' TERM INT HUP
    mark_of $$
    if cmd_of $$; then
        echo "lock.sh: stopped: its command (pid $jc) and all it started end with it" >&2
        stop_tree "$jc" "$rmark" || echo "lock.sh: pids $left outlived a KILL" >&2
    elif [ -n "$(carriers "$rmark")" ]; then # the same signal ended the command first, not what it had started
        echo "lock.sh: stopped: its command has ended, and all it started ends with it" >&2
        stop_tree "" "$rmark" || echo "lock.sh: pids $left outlived a KILL" >&2
    fi
    # and a flock that waits for its lock yet, or whose command has not said that it runs
    for p in $(ps -o pid= -o comm= --ppid $$ | awk '$2 == "flock" { print $1 }'); do stop_tree "$p"; done
}
build_go() { # CMD...: the build's lock and its command, the lock asked for a second at a time, so that a pause finds the
    # request out of the kernel's queue: 0 once the command ran, its exit status in brc; 1 when this request is paused
    # first (its slot still held: the caller gives it back). That the command ran is its run mark, which _cmd and _lane
    # write before anything else: flock's own exit 1 on a timeout is told from a command's 1 that way
    local f=$CPU sub=_cmd wpid
    [ -z "$BC" ] || { f=$BUILDL; sub=_lane; }
    while :; do
        look
        paused && return 1
        # a whole-machine measurement (LOCK_WHOLE=1) holds the CPU lock and waits for the builds' lock exclusive: a
        # build that asks meanwhile waits for the CPU lock, so builds that keep coming never starve it
        # (not a build inside a build: its outer one holds the builds' lock that the measurement waits for)
        if [ -n "$BC" ] && ! in_slot; then
            wpid=$(cat "$LOCKDIR/whole" 2>/dev/null)
            if [ -n "$wpid" ] && kill -0 "$wpid" 2>/dev/null; then flock -w 1 -s "$CPU" true || continue; fi
        fi
        rm -f "$P/$$.run"
        going=1
        LOCK_RUN_FOR=$$ LOCK_SLOT_FD=$slotfd flock -o -w 1 -s "$f" "$BASH" "$0" "$sub" "$@"; brc=$?
        going=
        if [ -e "$P/$$.run" ]; then rm -f "$P/$$.run"; return 0; fi
        [ "$brc" = 1 ] && continue
        echo "lock.sh: flock -o -w 1 -s $f ended with exit $brc before the build's command ran" >&2
        exit 2
    done
}

fwd_child= # the pid of the command run_fwd runs
fwd() { [ -z "$fwd_child" ] || kill -"$1" "$fwd_child" 2>/dev/null; } # SIGNAL: passed on to the command
run_fwd() { # CMD...: runs CMD, with descriptors 7, 8, 9 and the slot's closed and jenv (its jobs) exported, and returns
    # its exit status once it has ended. This process holds the locks, and `pkill -f lock.sh` finds it: a TERM, INT or HUP to it goes on to the
    # command, and the locks stay held until the command has ended. Bash runs a trap only once its foreground command
    # returns, so the command runs in the background, its standard input kept, with INT and QUIT, which bash ignores
    # in a background job, set back
    local rc
    trap 'fwd TERM' TERM; trap 'fwd INT' INT; trap 'fwd HUP' HUP
    (
        trap - INT QUIT
        [ -z "$slotfd" ] || exec {slotfd}>&-
        [ "${#jenv[@]}" = 0 ] || export "${jenv[@]}" # the jobs (jobs_grant), in the command's environment alone
        # and its mark; none for a device run, nor an outer one's: it holds no CPU, and what it leaves is often everybody's. The
        # first adb of the day starts the server that all use, and a measurement that stopped it broke another's phone run
        case $mode in device|device-shared) unset LOCK_RUN_MARK ;; *) mark_env $$ ;; esac
        exec "$@" 7>&- 8>&- 9>&-
    ) <&0 &
    fwd_child=$!
    run_mark "$fwd_child" $$
    while :; do
        wait "$fwd_child"; rc=$?
        kill -0 "$fwd_child" 2>/dev/null || break # a trap ended the wait, not the command
    done
    rm -f "$P/$$.run"
    trap - TERM INT HUP
    fwd_child=
    return "$rc"
}

hide_dri() { # in nodri the command words that hide the GPUs' render nodes from the ctils of a build's command (nodri.c, which says why; from
    # them alone: cmake must see the GPU that it writes limits for), when the file hide-dri is in the lock folder, else empty. The
    # library is made at need, for 64 bits and, where cc can, for 32; the loader puts lib64 or lib for $LIB. qemu's guests do not get it
    local src so=$LOCKDIR/nodri
    nodri=()
    [ -e "$LOCKDIR/hide-dri" ] || return 0
    src=$(dirname "$(readlink -f "$0")")/nodri.c
    if ! [ "$so/lib64/nodri.so" -nt "$src" ]; then
        mkdir -p "$so/lib64" "$so/lib"
        "${CC:-cc}" -m32 -O2 -shared -fPIC -o "$so/lib/nodri.$$" "$src" -ldl 2> /dev/null && mv -f "$so/lib/nodri.$$" "$so/lib/nodri.so"
        "${CC:-cc}" -O2 -shared -fPIC -o "$so/lib64/nodri.$$" "$src" -ldl && mv -f "$so/lib64/nodri.$$" "$so/lib64/nodri.so" ||
            { echo "lock.sh: $LOCKDIR/hide-dri hides the GPUs from ctil, and $src does not compile: not started" >&2; exit 2; }
    fi
    nodri=(env "LD_PRELOAD=$so/\$LIB/nodri.so${LD_PRELOAD:+:$LD_PRELOAD}" "QEMU_UNSET_ENV=LD_PRELOAD${QEMU_UNSET_ENV:+,$QEMU_UNSET_ENV}"
        "ASAN_OPTIONS=${ASAN_OPTIONS:+$ASAN_OPTIONS:}verify_asan_link_order=0")
}

nice19() { # in nice19 the command words that run a build at LOCK_NICE (0 when unset): nice -n adds to the niceness of
    # this process, so the step is the difference, and a niceness below this process's cannot be asked without root
    local n want=${LOCK_NICE-0}
    [[ $want =~ ^[0-9]+$ ]] && [ "$want" -le 19 ] ||
        { echo "lock.sh: LOCK_NICE='$want' is not a niceness from 0 to 19; unset, builds run at 0" >&2; exit 2; }
    n=$(nice) && [[ $n =~ ^-?[0-9]+$ ]] || { echo "lock.sh: nice gave '$n', not this process's niceness" >&2; exit 2; }
    if [ "$want" -lt "$n" ]; then
        echo "lock.sh: LOCK_NICE=$want is below this process's niceness $n, which only root can lower: the build runs at $n" >&2
        nice19=(nice -n 0)
    else
        nice19=(nice -n $((want - n)))
    fi
}

label() { # PID: the label its lock.sh registered, else its command line
    local p=$1
    while [ -n "$p" ] && [ "$p" != 1 ]; do
        [ -s "$WHO/$p" ] && { oneline 100 < "$WHO/$p"; return; }
        ppid_of "$p"; p=$pp # read past the comm, which can hold a space
    done
    tr '\0' ' ' 2> /dev/null < "/proc/$1/cmdline" | oneline 100
}

owner() { # PID FILE: PID while it lives. A lock taken on a descriptor (`exec 8>F; flock 8`) is listed under the
    # flock that took it, gone by then: the holder is the process whose descriptor of FILE has that lock in its
    # fdinfo (the others that have FILE open only wait for it)
    local fd k l
    if [ -e "/proc/$1" ]; then echo "$1"; return; fi
    k=$(key "$2") || exit 2
    for fd in $(find /proc/[0-9]*/fd -maxdepth 1 -lname "$(readlink -f "$2")" 2>/dev/null); do
        while read -r l; do
            case $l in "lock:"*" $1 $k "*) fd=${fd#/proc/}; echo "${fd%%/*}"; return ;; esac
        done 2>/dev/null < "${fd%/fd/*}/fdinfo/${fd##*/}"
    done
    echo "$1"
}

short() { # PID: a label for the status bar, at most 18 characters: the declared label, else the program it runs
    local p=$1 t s prev=""
    [ -e "/proc/$p" ] || { echo "?"; return; }
    while [ -n "$p" ] && [ "$p" != 1 ]; do
        if [ -s "$WHO/$p" ]; then
            s=$(oneline 18 < "$WHO/$p")
            [ -n "$s" ] && { printf '%s\n' "$s"; return; }
        fi
        ppid_of "$p"; p=$pp
    done
    # The first word that is not the lock wrapper, an option, a lock file or a launcher in front of the program
    while IFS= read -r -d '' t; do
        case $t in
            flock|nice|env|timeout|unshare|-*|*.lock|[0-9]*|*=*) prev=$t; continue ;;
            bash|sh) prev=$t; continue ;;
        esac
        t=$(printf '%s' "$t" | oneline 100)
        [ -n "$t" ] || { prev=$t; continue; }
        [ "$prev" = -c ] && t=${t%% *}
        basename -- "${t%% *}" | oneline 18; return
    done < "/proc/$1/cmdline" 2>/dev/null
    echo "?"
}

slot_counts() { # in sh and sw, the build slots held now (from the kernel) and the requests that wait or yield for one
    local f p k l s state rest
    sh=0 sw=0
    while read -r k rest; do [ -z "$k" ] || sh=$((sh + 1)); done < <(slots_held)
    for f in "$P"/*.slot; do
        p=${f##*/}; p=${p%%.*}
        read -r k l s state rest 2>/dev/null < "$f" || continue
        started "$p"; [ "$since" = "$s" ] || continue
        case $state in waits|yields) sw=$((sw + 1)) ;; esac
    done
}

line() { # one line for the status bar: who holds each lock, and how many wait; the build slots between them while a
    # build holds or waits for one, since the builds' lane takes no CPU lock with the CPUs split
    local f name holder kind waits out="" sh sw
    for f in "$CPU:cpu" "$GPU:gpu"; do
        if [ "$f" = "$GPU:gpu" ]; then
            slots_given || exit 2
            slot_counts
            if [ $((sh + sw)) -gt 0 ]; then
                out="$out builds $sh/$nslots"
                [ "$sw" -gt 0 ] && out="$out +$sw"
                out="$out |"
            fi
        fi
        name=${f##*:}; f=${f%:*}
        holder="" kind="" waits=0
        while read -r l; do
            set -- $l
            if [ "$2" = "->" ]; then waits=$((waits + 1))
            elif [ -z "$holder" ]; then holder=$(short "$(owner "$5" "$f")"); [ "$4" = WRITE ] && kind=" x" || kind=""
            fi
        done < <(locks "$f")
        if [ -z "$holder" ]; then out="$out $name free"
        else out="$out $name $holder$kind"; fi
        [ "$waits" -gt 0 ] && out="$out +$waits"
        out="$out |"
    done
    out=$(printf '%s' "${out# }" | tr '\r\n\t' '   ' | tr -s ' ')
    out=${out# }; out=${out% }; out=${out% |}
    printf '%s\n' "$out"
}

clock() { printf '%(%H:%M:%S)T' $(($1 / 1000000)); } # US: the time of day of an epoch in microseconds, to the second

span() { # SECONDS: how long, as "45 s", "12 min" or "2 h 05 min"
    if [ "$1" -lt 60 ]; then echo "$1 s"
    elif [ "$1" -lt 3600 ]; then echo "$(($1 / 60)) min"
    else printf '%d h %02d min\n' $(($1 / 3600)) $(($1 % 3600 / 60)); fi
}

detail() { # PID: the wait of exclusive request PID on the CPU lock, from its mark, under its status line: how long it has
    # waited, when it defers or deferred and who keeps it out since when
    local k l s state waited asked deferred asks_at pat pmin rmin blockers now b o t boot tick at
    read -r k l s state waited asked deferred asks_at pat pmin rmin blockers 2>/dev/null < "$P/$1.cpu" || return 0
    [ -n "$blockers" ] || return 0 # a shared request's mark, or one from before LOCK_PATIENCE
    now=${EPOCHREALTIME/[.,]/}
    printf '         waiting since %s (%s)' "$(clock "$waited")" "$(span $(((now - waited) / 1000000)))"
    [ "$asked" = "$waited" ] || printf ', asked again at %s' "$(clock "$asked")"
    if [ "$state" != defers ] && [ "$deferred" != 0 ]; then
        printf ', waiting for admitted builds to finish, new builds are held back\n'
        return
    fi
    if [ "$state" != defers ]; then
        if [ "$now" -lt $((asked + pat)) ]; then
            printf '; defers at %s (LOCK_PATIENCE=%s min) if shared holders still keep it out\n' \
                "$(clock $((asked + pat)))" "$pmin"
        else
            printf '; LOCK_PATIENCE=%s min ran out at %s, and it keeps its place behind an exclusive holder\n' \
                "$pmin" "$(clock $((asked + pat)))"
        fi
        return 0
    fi
    printf ', deferred at %s (LOCK_PATIENCE=%s min): shared requests no longer give way to it\n' \
        "$(clock "$deferred")" "$pmin"
    boot=$(awk '/^btime/ { print $2 }' /proc/stat) tick=$(getconf CLK_TCK)
    cpu_holders
    for b in ${blockers//,/ }; do
        case ",$hs," in *",$b,"*) ;; *) continue ;; esac
        o=$(owner "$b" "$CPU"); started "$o"
        if [ -n "$since" ]; then t=$((boot + since / tick)); at="since $(clock $((t * 1000000))) ($(span $((now / 1000000 - t))))"
        else at="since a time this process cannot read"; fi
        printf '         kept out by pid %s (%s), holding %s\n' "$o" "$(label "$o")" "$at"
    done
    printf '         new builds stop entering once the original holders leave\n'
    printf '         it gets the lock as soon as the CPU lock is free\n'
}

runs() { # PID: under a holder, whether its command runs, from the mark its request writes as the command starts
    # (run_mark), read for the lock.sh that registered: PID or the parent that did (a build's flock, a fork of lock.sh
    # holding its descriptor), and the jobs it got. Nothing while it holds locks and its command has not started (a
    # gpu-measure run waiting for quiet CPUs)
    local p=$1 c at s j w g how
    while [ -n "$p" ] && [ "$p" != 1 ] && [ ! -s "$WHO/$p" ]; do ppid_of "$p"; p=$pp; done
    [ -n "$p" ] && [ "$p" != 1 ] && read -r c at 2>/dev/null < "$P/$p.run" || return 0
    printf '         its command runs since %s (%s), pid %s\n' "$(clock "$at")" \
        "$(span $(((${EPOCHREALTIME/[.,]/} - at) / 1000000)))" "$c"
    # its jobs on a line of their own: agent-board reads the line above to its end
    read -r s j w g how 2>/dev/null < "$P/$p.jobs" || return 0
    started "$p"; [ "$since" = "$s" ] || return 0
    printf '         jobs: %s (%s)' "$j" "$how"
    [ "$w" = "$j" ] || printf ', counted as %s (LOCK_CPUS)' "$w"
    printf '\n'
}

queued() { # KIND STATE LOCK EXCL: does a mark of KIND in STATE say that its request waits in LOCK's queue, which EXCL (1: a
    # request holds it exclusive)? A shared one says "asks" also while it holds the GPU, and on the CPU lock while it waits
    # for a build slot
    [ "$2" = asks ] || return 1
    [ "$1" = exclusive ] || { [ "$3" = gpu ] && [ "$4" = 1 ]; }
}

show() { # FILE NAME LOCK: who holds FILE, from the kernel, then who waits for it, yields or defers, from the marks. A
    # request waits with a flock that asks for a second and then a new one, and on a busy machine the one that the kernel
    # named was gone before this looked at it: a waiting run was missing, or stood there at another level with no label
    # (2026-12-23, half a second is enough). The kernel says who waits only for a request with no such mark
    local file=$1 lock=$3 f p kind l s state rest tg excl=0 held=" "
    echo "$2:"
    while read -r f; do
        set -- $f # the fields of the /proc/locks line; the lock file is $file from here on
        if [ "$2" = "->" ]; then state=waits; kind=$5; p=$6; else state=HOLDS; kind=$4; p=$5; fi
        [ "$kind" = WRITE ] && kind=exclusive || kind=shared
        [ "$state" = HOLDS ] && p=$(owner "$p" "$file")
        level_of "$p"
        if [ "$state" = HOLDS ]; then
            held="$held$rq "; [ "$kind" = exclusive ] && excl=1
        elif [ -n "$rq" ]; then
            defers "$rq" "$lock" && continue # listed below, as it defers
            read -r _ _ _ rest 2>/dev/null < "$P/$rq.$lock" && queued "$kind" "${rest%% *}" "$lock" "$excl" && continue # and as it waits
            p=$rq
        elif [ ! -e "/proc/$p" ]; then continue; fi # it asked for its second: its request is listed below
        tg=; if [ -n "$rq" ] && sped "$rq"; then lv=urgent tg=" (speed-up)"; fi
        [ -n "$tg" ] || [ -z "$rq" ] || why_tag "$rq"
        printf '  %-6s %-9s %-6s pid %-8s %s%s\n' "$state" "$kind" "$lv" "$p" "$(label "$p")" "$tg"
        [ "$state" = HOLDS ] && runs "$p"
        [ "$state$lock" = waitscpu ] && [ -n "$rq" ] && detail "$rq"
    done < <(locks "$file")
    for f in "$P"/*."$lock"; do
        read -r kind l s state rest 2>/dev/null < "$f" || continue
        p=${f##*/}; p=${p%%.*}
        case $state in
            yields|defers) ;;
            *) queued "$kind" "$state" "$lock" "$excl" || continue
                case $held in *" $p "*) continue ;; esac # it has the lock by now, and its mark goes
                state=waits ;;
        esac
        started "$p"; [ "$since" = "$s" ] || continue
        tg=; if sped "$p"; then l=urgent tg=" (speed-up)"; fi
        [ -n "$tg" ] || why_tag "$p"
        printf '  %-6s %-9s %-6s pid %-8s %s%s\n' "$state" "$kind" "$l" "$p" "$(label "$p")" "$tg"
        [ "$lock" = cpu ] && detail "$p"
    done
    [ "$lock" = cpu ] || return 0
    for f in "$WHO"/*.yield; do # a build from before levels that yields
        [ -e "$f" ] || continue
        printf '  %-6s %-9s %-6s pid %-8s %s\n' yields shared medium "$(basename "$f" .yield)" "$(cat "$f")"
    done
}

nth() { # N: "1st", "2nd", "3rd", "4th"...
    case $(($1 % 100)) in 11|12|13) echo "${1}th"; return ;; esac
    case $(($1 % 10)) in 1) echo "${1}st" ;; 2) echo "${1}nd" ;; 3) echo "${1}rd" ;; *) echo "${1}th" ;; esac
}

show_slots() { # the build slots: how many are held and by whom (from the kernel), and who waits for one in the order
    # they get one, each with its level and since when: the first in line waits, those behind it yield
    local f p k l s state at n rest now sl hp line src tg i=0 waiting=() held=()
    local -A by=()
    now=${EPOCHREALTIME/[.,]/}
    for f in "$P"/*.slot; do
        p=${f##*/}; p=${p%%.*}
        read -r k l s state at n rest 2>/dev/null < "$f" || continue
        started "$p"; [ "$since" = "$s" ] || continue
        case $state in
            holds) by[$n]="$p $l $at" ;;
            waits|yields) sped "$p" && l=urgent; rank "$l"; is_infra "$p" && r=5; waiting+=("$r $s $p $l $at") ;;
        esac
    done
    while read -r sl hp; do
        [ -n "$sl" ] || continue
        held+=("$sl $hp")
    done < <(slots_held)
    case $nsrc in env) src="LOCK_BUILD_SLOTS=$nslots" ;; file) src="lock.sh slots $nslots" ;; *) src="$nslots, $nauto_how" ;; esac
    printf 'Build slots (%s): %s held, %s free, %s waiting\n' "$src" "${#held[@]}" \
        $((nslots > ${#held[@]} ? nslots - ${#held[@]} : 0)) "${#waiting[@]}"
    for line in "${held[@]}"; do
        set -- $line; sl=$1
        if [ -n "${by[$sl]:-}" ]; then set -- ${by[$sl]}; p=$1 l=$2 at=$3
        else p=$(owner "$2" "$SLOTS/$sl.lock"); level_of "$p"; l=$lv at=; fi # its lock.sh is gone, its flock holds it
        tg=; if sped "$p"; then l=urgent tg=" (speed-up)"; fi
        [ -n "$tg" ] || why_tag "$p"
        printf '  %-6s %-9s %-6s pid %-8s %s%s\n' HOLDS "slot $sl" "$l" "$p" "$(label "$p")" "$tg"
        [ -z "$at" ] || printf '         holding since %s (%s)\n' "$(clock "$at")" "$(span $(((now - at) / 1000000)))"
        runs "$p"
    done
    [ "${#waiting[@]}" -gt 0 ] || return 0
    while read -r r s p l at; do
        i=$((i + 1)); state=yields; [ "$i" = 1 ] && state=waits
        tg=; sped "$p" && tg=" (speed-up)"
        [ -n "$tg" ] || why_tag "$p"
        printf '  %-6s %-9s %-6s pid %-8s %s%s\n' "$state" slot "$l" "$p" "$(label "$p")" "$tg"
        printf '         waiting since %s (%s), %s in line\n' "$(clock "$at")" "$(span $(((now - at) / 1000000)))" "$(nth "$i")"
    done < <(printf '%s\n' "${waiting[@]}" | sort -k1,1nr -k2,2n -k3,3n)
    if [ -n "$BC" ]; then cpu_holders; [ "$hx" = 0 ] || echo "         none takes a slot while the measurement holds the CPU lock"; fi
    return 0
}
show_elastic() { # one line under the slots: the slots past the computed count in use, and whether one more may start
    local sl hp held=0 extra=0 load rest since now emax limit
    case $nsrc in
        env) echo "  elastic: off: the count is set (LOCK_BUILD_SLOTS=$nslots), and no build starts past it"; return 0 ;;
        file) echo "  elastic: off: the count is set (lock.sh slots $nslots), and no build starts past it"; return 0 ;;
    esac
    emax=$((nslots * 3 / 2))
    while read -r sl hp; do [ -n "$sl" ] || continue; held=$((held + 1)); [ "$sl" -le "$nslots" ] || extra=$((extra + 1)); done < <(slots_held)
    if ! read -r load rest 2> /dev/null < "$LOADAVG"; then echo "  elastic: $LOADAVG cannot be read: none starts past the count"; return 0; fi
    limit=$(LC_ALL=C awk -v n="$ncpu" 'BEGIN { printf "%.1f", 0.7 * n }')
    now=${EPOCHREALTIME/[.,]/}
    printf '  elastic: %s of %s past the %s in use; the 1-min load %s' "$extra" "$((emax - nslots))" "$nslots" "$load"
    if ! LC_ALL=C awk -v l="$load" -v m="$limit" 'BEGIN { exit !(l + 0 < m + 0) }'; then
        printf ' is not under %s (0.7 x %s CPUs): none starts past the count\n' "$limit" "$ncpu"
    elif ! read -r since rest 2> /dev/null < "$ELASTIC"; then
        printf ' is under %s (0.7 x %s CPUs) from the next look on\n' "$limit" "$ncpu"
    else
        printf ' has been under %s (0.7 x %s CPUs) for %s s; one more may start at %s s (LOCK_ELASTIC_IDLE) while every slot is held, up to %s\n' \
            "$limit" "$ncpu" "$(((now - since) / 1000000))" "$eidle" "$emax"
    fi
}
show_io_gate() { # the io gate's line, beside the CPU gate's
    if [ "$iomax" = 0 ]; then echo "  io gate: off (LOCK_IO_MAX=0)"
    elif ! io_look 2> /dev/null; then echo "  io gate: open: $PSI_IO gives no io pressure"
    elif io_room; then echo "  io gate: open: some avg10 $iov, a build starts while it is not over LOCK_IO_MAX=$iomax"
    else echo "  io gate: SHUT: some avg10 $iov is over LOCK_IO_MAX=$iomax: no build or measurement starts"; fi
}
show_gate() { # one line under the slots: the CPU gate, the processes running now and when the last build started
    local run last rest now ago=
    if [ "$rmax" = 0 ]; then echo "  CPU gate: off (LOCK_RUNNABLE_MAX=0): builds start on the slots alone"; return 0; fi
    if read -r last rest 2> /dev/null < "$ADMITTED"; then
        now=${EPOCHREALTIME/[.,]/}; ago="; the last build started $(((now - last) / 1000000)) s ago"
    fi
    if gate_count 2> /dev/null; then run="$rall running"; else run="? running"; fi
    [ "${rniced:-0}" = 0 ] || run="$run, $rniced of them niced (they count as $((rten / 10)).$((rten % 10)) in all)"
    echo "  CPU gate: $run; a build starts while they and its LOCK_CPUS stay within $rmax ($rmax_how)$ago"
    [ "$uafter" = 0 ] || echo "            an urgent one that has been first in line for $uafter_min min (LOCK_URGENT_AFTER) starts within $umax (LOCK_URGENT_RUNNABLE_MAX)"
}
show_preempt() { # the preemptions of the last hour, from their log, and the rule in effect for this shell
    local at vp vl ran vlab ulab now line=
    now=${EPOCHREALTIME/[.,]/}
    if [ "$preempt" = 0 ]; then echo "preemption: off here (LOCK_PREEMPT_AFTER=0)"
    else echo "preemption: an urgent request with no build slot for $preempt_min min (LOCK_PREEMPT_AFTER) sends one holder back to the queue; one that a speedup made urgent only a low or medium one that has just begun (LOCK_REQUEUE_RUN)"; fi
    [ -s "$PREEMPTS" ] || return 0
    while IFS=$'\t' read -r at vp vl ran vlab ulab; do
        [ $((now - at)) -lt 3600000000 ] || continue
        printf "  preempted at %s: '%s' (pid %s, %s, after %s) for %s\n" "$(clock "$at")" "$vlab" "$vp" "$vl" "$ran" "$ulab"
    done < "$PREEMPTS"
}

show_watched() { # the builds that wait for a GPU request labelled WATCHED... to end, from their marks: since when, for whom
    local f p at wpid wlab now
    now=${EPOCHREALTIME/[.,]/}
    for f in "$P"/*.watch; do
        [ -e "$f" ] || continue
        p=${f##*/}; p=${p%%.*}
        read -r at wpid wlab 2>/dev/null < "$f" || continue
        kill -0 "$p" 2>/dev/null || continue
        level_of "$p"
        sped "$p" && lv=urgent
        printf '  %-6s %-9s %-6s pid %-8s %s\n' waits build "$lv" "$p" "$(label "$p")"
        printf "         waits for '%s' (pid %s) to end, since %s (%s)\n" "$wlab" "$wpid" "$(clock "$at")" \
            "$(span $(((now - at) / 1000000)))"
    done
    return 0
}

notice() { # MINUTES: post this caller's notice, named by LOCK_LABEL, for MINUTES; 0 takes it back. A session that
    # will time something soon (a person playing while a game is profiled) says so ahead, and busy counts it
    local f m=${1:-}
    case $m in ''|*[!0-9]*) echo "lock.sh: notice takes whole minutes, not '$m'" >&2; return 2 ;; esac
    [ -n "${LOCK_LABEL:-}" ] || { echo "lock.sh: notice needs LOCK_LABEL, the name it is posted under" >&2; return 2; }
    f=$NOTES/$(printf '%s' "$LOCK_LABEL" | md5sum | cut -c1-16)
    if [ "$m" = 0 ]; then rm -f "$f"; return 0; fi
    printf '%s %s\n' "$(( $(date +%s) + m * 60 ))" "$(printf '%s' "$LOCK_LABEL" | head -n 1 | cut -c1-100)" > "$f.tmp"
    mv -f "$f.tmp" "$f"
}

notices() { # each notice that stands, "<until HH:MM:SS> <label>", but the one posted under SKIP; expired ones removed
    local f e l now
    now=$(date +%s)
    for f in "$NOTES"/*; do
        [ -f "$f" ] || continue
        case $f in *.tmp) continue ;; esac
        read -r e l 2>/dev/null < "$f" || continue
        if [ "${e:-0}" -le "$now" ] 2>/dev/null; then rm -f "$f"; continue; fi
        [ "$l" = "${1:-}" ] && continue
        printf '%s %s\n' "$(date -d "@$e" +%H:%M:%S)" "$l"  # to the second, as every time status prints
    done
}

xmarked() { # PID LOCK: does request PID wait for LOCK as an exclusive request (its mark says so)
    local k l s state rest
    read -r k l s state rest 2>/dev/null < "$P/$1.$2" && [ "$k" = exclusive ] || return 1
    case $state in asks|yields|defers) ;; *) return 1 ;; esac
    started "$1"; [ "$since" = "$s" ]
}

busy() { # what keeps the machine for timing work or a game, one line each: the CPU lock held, asked for, yielded or
    # deferred for as exclusive (a measurement), the GPU lock the same (a game, a timed GPU run; not gpu-shared, which times
    # nothing), and the notices but the caller's own. Returns 1 when nothing does
    local l f p k lv s state rest n="" what
    for what in "$CPU:measure:cpu" "$GPU:gpu:gpu"; do
        f=${what%%:*}; what=${what#*:}
        while read -r l; do
            set -- $l
            if [ "$2" = "->" ]; then
                [ "$5" = WRITE ] || continue; state=waits; p=$6
                level_of "$p"; [ -n "$rq" ] && xmarked "$rq" "${what#*:}" && continue # said below, from its mark
                [ -n "$rq" ] || [ -e "/proc/$p" ] || continue # its second is over: its request is said below
            else [ "$4" = WRITE ] || continue; state=holds; p=$(owner "$5" "$f"); fi
            n="$n${what%:*} $state: $(label "$p")"$'\n'
        done < <(locks "$f")
        for l in "$P"/*."${what#*:}"; do
            read -r k lv s state rest 2>/dev/null < "$l" && [ "$k" = exclusive ] || continue
            # asks: it waits in the kernel's queue, which it leaves a moment each second to look for a pause
            case $state in yields|defers) ;; asks) state=waits ;; *) continue ;; esac
            p=${l##*/}; p=${p%%.*}
            started "$p"; [ "$since" = "$s" ] || continue
            n="$n${what%:*} $state: $(label "$p")"$'\n'
        done
    done
    while read -r l; do
        [ -n "$l" ] && n="${n}notice until $l"$'\n'
    done < <(notices "${LOCK_LABEL:-}")
    [ -n "$n" ] || return 1
    printf '%s' "$n"
}

show_paused() { # the paused requests (lock.sh pause), from their marks: what each is, its level, since when and by whom
    local f p s at by lv tg now n=0
    now=${EPOCHREALTIME/[.,]/}
    for f in "$P"/*.pause; do
        [ -e "$f" ] || continue
        p=${f##*/}; p=${p%%.*}
        read -r s at by 2>/dev/null < "$f" || continue
        started "$p"; [ "$since" = "$s" ] || continue
        [ "$n" -gt 0 ] || echo "Paused (lock.sh resume [TEXT] lets them go on, each in its place):"
        n=$((n + 1))
        read -r lv 2>/dev/null < "$P/$p" || lv=medium
        tg=; if sped "$p"; then lv=urgent tg=" (speed-up)"; fi
        [ -n "$tg" ] || why_tag "$p"
        gpu_mode "$p"
        printf '  %-6s %-9s %-6s pid %-8s %s%s\n' paused "${gm:-?}" "$lv" "$p" "$(label "$p")" "$tg"
        printf '         paused since %s (%s) by %s\n' "$(clock "$at")" "$(span $(((now - at) / 1000000)))" "$by"
    done
    return 0
}

speedups() { # the requests that carry the speed-up mark, "'label' (pid N, since HH:MM:SS by WHO)" joined by "; "
    local f p s at by l out=
    for f in "$P"/*.speedup; do
        [ -e "$f" ] || continue
        p=${f##*/}; p=${p%%.*}
        read -r s at by 2>/dev/null < "$f" || continue
        started "$p"; [ "$since" = "$s" ] || continue
        read -r l 2>/dev/null < "$WHO/$p" || l=?
        out="$out${out:+; }'$l' (pid $p, since $(clock "$at") by $by)"
    done
    printf '%s' "$out"
}

# speedup, pause and resume find requests by label, from what the lock folder says of each
req_scan() { # each registered request alive, one line each: PID STATE MODE LEVEL OUTER CAN LABEL. STATE is holds (its
    # command runs) or waits; MODE what its lock.sh was asked for; LEVEL the one in effect in its level file; OUTER the
    # request it runs inside, - for none; CAN what of pause and rerun it honours, - for a lock.sh from before them
    local f p l st c rest lv s cw inn
    for f in "$WHO"/*; do
        p=${f##*/}; case $p in ''|*[!0-9]*) continue ;; esac
        read -r l 2>/dev/null < "$f" || continue
        started "$p"; [ -n "$since" ] || continue
        s=$since st=waits
        if read -r c rest 2>/dev/null < "$P/$p.run" && kill -0 "$c" 2>/dev/null; then st=holds; fi
        # stopped by a rerun or requeue and not yet asking again: still a holder, which nothing pauses
        if read -r c cw rest 2>/dev/null < "$P/$p.rerun" && [ "$c" = "$s" ]; then
            case $cw in stop|go|requeue|requeue-measure|runs) st=holds ;; esac
        fi
        read -r lv 2>/dev/null < "$P/$p" || lv=medium
        gpu_mode "$p"
        inn=$(outer_of "$p")
        cw=-; if read -r c rest 2>/dev/null < "$P/$p.can" && [ "$c" = "$s" ]; then cw=${rest:--}; fi
        printf '%s %s %s %s %s %s %s\n' "$p" "$st" "${gm:-?}" "$lv" "${inn:--}" "$cw" "$l"
    done
}

pmarked() { # PID: is request PID paused: a pause mark left for it, not for a pid taken since
    local s rest
    read -r s rest 2>/dev/null < "$P/$1.pause" || return 1
    started "$1"; [ "$since" = "$s" ]
}

asker() { # who leaves a mark: LOCK_LABEL, else the calling process's pid and name
    local c
    if [ -n "${LOCK_LABEL:-}" ]; then printf '%s' "$LOCK_LABEL"; return 0; fi
    read -r c 2>/dev/null < "/proc/$PPID/comm" || c=?
    printf 'pid %s (%s)' "$PPID" "$c"
}

put_mark() { # PID KIND: the mark KIND (speedup, pause) for request PID, "<its start> <now, us> <who>", written whole
    started "$1"
    printf '%s %s %s\n' "$since" "${EPOCHREALTIME/[.,]/}" "$(asker)" > "$P/$$.mark.tmp" && mv -f "$P/$$.mark.tmp" "$P/$1.$2"
}

speedup_cmd() { # [--clear] TEXT...: the speed-up mark on every request whose label contains TEXT, or taken back
    local clear= text p st m lv inn cw l n=0 all=
    if [ "${1:-}" = --clear ]; then clear=1; shift; fi
    text="$*"
    if [ -z "$text" ] && [ -n "$clear" ]; then
        echo "lock.sh: speedup --clear takes the text of a label: the requests whose label contains it lose the speed-up mark" >&2
        return 2
    elif [ -z "$text" ]; then
        echo "lock.sh: speedup takes the text of a label: the requests whose label contains it rank urgent until each ends" >&2
        return 2
    fi
    while read -r p st m lv inn cw l; do
        if [ -n "$clear" ]; then sped "$p" || continue; fi
        all="$all${all:+, }'$l' (pid $p, $st)"
        [[ $l == *"$text"* ]] || continue
        n=$((n + 1))
        if [ -n "$clear" ]; then
            rm -f "$P/$p.speedup"
            echo "lock.sh: speedup --clear: pid $p ($m, $st) '$l' ranks at its own level again from its next look"
            continue
        fi
        if sped "$p"; then echo "lock.sh: speedup: pid $p ($m, $st) '$l' ranks urgent already, until it ends"; continue; fi
        put_mark "$p" speedup || return 2
        echo "lock.sh: speedup: pid $p ($m, $st) '$l' ranks urgent until it ends"
        [ "$cw" != - ] || echo "lock.sh: speedup: pid $p was started by the lock.sh from before speedup: the others rank it" \
            "urgent, while it still gives way as $lv itself" >&2
    done < <(req_scan)
    [ "$n" = 0 ] || return 0
    if [ -n "$clear" ]; then
        echo "lock.sh: speedup --clear '$text' matches no request with the speed-up mark; marked: ${all:-none}" >&2
    else
        echo "lock.sh: speedup '$text' matches no request's label; the requests: ${all:-none}" >&2
    fi
    return 2
}

pause_cmd() { # [TEXT...]: the pause mark on every waiting request whose label contains TEXT; with no TEXT, on every
    # waiting request but the urgent ones and the watched game. 2 when TEXT matches no waiting request, 1 when one it
    # matches cannot be paused (each said), else 0
    local text="$*" p st m lv inn cw l n=0 bad=0 waiting= held= why
    while read -r p st m lv inn cw l; do
        [ "$st" = holds ] || waiting="$waiting${waiting:+, }'$l' (pid $p)"
        [ -z "$text" ] || [[ $l == *"$text"* ]] || continue
        if [ "$st" = holds ]; then held="$held${held:+, }'$l' (pid $p)"; continue; fi
        why=
        if [ "$inn" != - ]; then why="runs inside request pid $inn ('$(label "$inn")'), whose command runs"
        elif [ "$m" = hold ]; then why="is a hold: it guards a process that runs anyway"
        fi
        if [ -n "$why" ]; then
            if [ -n "$text" ]; then echo "lock.sh: pause: pid $p ($m, $lv) '$l' $why: never paused" >&2; bad=1
            else echo "lock.sh: pause: pid $p ($m, $lv) '$l' $why: not paused"; fi
            continue
        fi
        if [ -z "$text" ] && { [ "$lv" = urgent ] || sped "$p" || [[ $l == "$WATCHED"* ]]; }; then
            echo "lock.sh: pause: pid $p ($m, urgent) '$l' goes on: with no TEXT an urgent request (a speed-up mark included)" \
                "and the watched game are left to run"
            continue
        fi
        case ,$cw, in
            *,pause,*) ;;
            *) echo "lock.sh: pause: pid $p ($m, $lv) '$l' was started by the lock.sh from before pause: it cannot be" \
                   "paused, and takes the lock in its turn" >&2
               bad=1; continue ;;
        esac
        n=$((n + 1))
        if pmarked "$p"; then echo "lock.sh: pause: pid $p ($m, $lv) '$l' is paused already"; continue; fi
        put_mark "$p" pause || return 2
        echo "lock.sh: paused: pid $p ($m, $lv) '$l': it keeps its place and takes no lock until lock.sh resume"
    done < <(req_scan)
    if [ -n "$text" ] && [ "$n" = 0 ] && [ "$bad" = 0 ]; then
        echo "lock.sh: pause '$text' matches no waiting request's label${held:+ (it matches requests that hold, which are never paused: $held)};" \
            "waiting: ${waiting:-none}" >&2
        return 2
    fi
    [ -n "$text" ] || [ "$n" != 0 ] || echo "lock.sh: pause: no request was paused; waiting: ${waiting:-none}"
    return "$bad"
}

resume_cmd() { # [TEXT...]: the pause mark taken from every paused request whose label contains TEXT, from all with no
    # TEXT; 2 when TEXT matches no paused request
    local text="$*" f p s at by l n=0 all=
    for f in "$P"/*.pause; do
        [ -e "$f" ] || continue
        p=${f##*/}; p=${p%%.*}
        read -r s at by 2>/dev/null < "$f" || continue
        started "$p"; [ "$since" = "$s" ] || { rm -f "$f"; continue; } # its request is gone
        read -r l 2>/dev/null < "$WHO/$p" || l=?
        all="$all${all:+, }'$l' (pid $p)"
        [ -z "$text" ] || [[ $l == *"$text"* ]] || continue
        rm -f "$f"; n=$((n + 1))
        echo "lock.sh: resumed: pid $p '$l', paused since $(clock "$at") by $by: it goes on in its place within a second"
    done
    [ "$n" = 0 ] || return 0
    if [ -n "$text" ]; then echo "lock.sh: resume '$text' matches no paused request's label; paused: ${all:-none}" >&2; return 2; fi
    echo "lock.sh: resume: no request is paused"
}

# The stopper's side of rerun and requeue: which holder can be stopped, how its command is stopped, and its tree rebased
cmd_of() { # PID: in jc the pid of the command request PID runs now (its run mark), and in jat since when (us); 1 when it
    # runs none, or the pid is no longer under PID
    local c at p n=0
    jc= jat=
    read -r c at 2>/dev/null < "$P/$1.run" || return 1
    p=$c
    while [ "$n" -lt 8 ]; do
        ppid_of "$p"; p=$pp
        [ -n "$p" ] && [ "$p" != 0 ] && [ "$p" != 1 ] || return 1
        [ "$p" = "$1" ] && { jc=$c jat=$at; return 0; }
        n=$((n + 1))
    done
    return 1
}
stopping() { # PID: is request PID being stopped (a stop, go or requeue it has not taken yet); its stopper's pid in rsp
    local s state sp ss
    read -r s state sp ss 2>/dev/null < "$P/$1.rerun" || return 1
    started "$1"; [ "$since" = "$s" ] || return 1
    case $state in stop|go|requeue|requeue-measure) rsp=$sp; return 0 ;; esac
    return 1
}
restartable() { # PID MODE OUTER CAN: in why the reason request PID cannot be stopped and run again (empty when it can)
    why=
    if [ "$3" != - ]; then why="runs inside request pid $3 ('$(label "$3")'): stop that one"
    elif [ "$2" != build ] && [ "$2" != gpu-shared ]; then
        why="is a $2 run: only builds and tests (build, gpu-shared) are stopped and run again, never a game, a measurement or a hold"
    else
        case ,$4, in *,rerun,*) ;; *) why="was started by the lock.sh from before rerun: it cannot be stopped and run again from here" ;; esac
    fi
    [ -z "$why" ] || return 1
    if stopping "$1"; then why="is being stopped already, by pid $rsp"; return 1; fi
    cmd_of "$1" || { why="runs no command now"; return 1; }
}
put_restart() { # PID STATE [NOTE]: the mark that tells request PID what to do once its command ends, written whole
    started "$1"
    printf '%s %s %s %s\n%s\n' "$since" "$2" "$$" "$mys" "${3:-}" > "$P/$$.rr.tmp" && mv -f "$P/$$.rr.tmp" "$P/$1.rerun"
}
alive_as() { # PID SINCE: does PID live, not a zombie, as the process that started at SINCE
    local s
    read -r s 2>/dev/null < "/proc/$1/stat" || return 1
    set -- "$2" ${s##*) }
    [ "$2" != Z ] && [ "${21:-}" = "$1" ]
}
proc_tree() { # PID...: each of them and every process under them, "PID START" a line
    local p
    ps -e -o pid= -o ppid= 2>/dev/null | awk -v roots="$*" '
        { kids[$2] = kids[$2] " " $1 }
        END { n = split(roots, q, " ")
              for (i = 1; i <= n; i++) { p = q[i]; if (seen[p]++) continue; print p
                  m = split(kids[p], k, " "); for (j = 1; j <= m; j++) q[++n] = k[j] } }' |
        while read -r p; do started "$p"; [ -z "$since" ] || echo "$p $since"; done
}
ancestors() { # PID: PID and the processes above it, space separated
    local p=$1 out=$1
    while :; do
        ppid_of "$p"; p=$pp
        [ -n "$p" ] && [ "$p" != 0 ] || break
        out="$out $p"
    done
    echo "$out"
}
stop_tree() { # PIDS [MARK]: TERM to PIDS (a command), every process under them and every one that carries MARK, whoever its
    # parent is by now (and what they start meanwhile), KILL 10 s later to those left; 0 once all are gone, 1 when one
    # outlives the KILL by 5 s (in left)
    local list p s sig=TERM end=$((SECONDS + 10)) alive more
    list=$( { proc_tree "$1"; marked "${2:-}"; } | sort -u)
    while read -r p s; do [ -z "$p" ] || kill -TERM "$p" 2> /dev/null; done <<< "$list"
    while :; do
        alive=()
        while read -r p s; do [ -n "$p" ] && alive_as "$p" "$s" && alive+=("$p"); done <<< "$list"
        more=$( { [ "${#alive[@]}" = 0 ] || proc_tree "${alive[@]}"; marked "${2:-}"; } | sort -u)
        [ "${#alive[@]}" -gt 0 ] || [ -n "$(comm -13 <(sort <<< "$list") - <<< "$more")" ] || return 0
        while read -r p s; do
            [ -n "$p" ] || continue
            grep -qx "$p $s" <<< "$list" && continue
            list="$list"$'\n'"$p $s"; kill -"$sig" "$p" 2> /dev/null
        done <<< "$more"
        if [ "$SECONDS" -ge "$end" ]; then
            if [ "$sig" = KILL ]; then left="${alive[*]}"; return 1; fi
            sig=KILL end=$((SECONDS + 5))
            for p in "${alive[@]}"; do kill -KILL "$p" 2> /dev/null; done
        fi
        sleep 0.2
    done
}
span_us() { span $(((${EPOCHREALTIME/[.,]/} - $1) / 1000000)); } # US: how long since that time

# git with no prompt, no editor and no outer repository's variables
GITENV=(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u GIT_OBJECT_DIRECTORY -u GIT_COMMON_DIR -u GIT_PREFIX -u SSH_ASKPASS
    GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/bin/false GIT_EDITOR=false GIT_SEQUENCE_EDITOR=false
    "GIT_SSH_COMMAND=${GIT_SSH_COMMAND:-ssh -o BatchMode=yes}")
gitc() { "${GITENV[@]}" git "$@"; }
job_tree() { # PID: in jt the git work tree request PID's command works in: the one its command's words (a path, or what
    # follows a '=') and its folder name, when they name exactly one; else jt empty and why in jterr
    local a=() w t d top cwd parts=() tops=()
    jt= jterr=
    cwd=$(readlink "/proc/$1/cwd" 2> /dev/null) || { jterr="its folder cannot be read"; return 1; }
    mapfile -d '' a 2> /dev/null < "/proc/$1/cmdline"
    case ${a[0]##*/} in bash|sh) a=("${a[@]:3}") ;; *) a=("${a[@]:2}") ;; esac
    for w in "${a[@]}" .; do
        IFS=$' \t\n' read -r -d '' -a parts <<< "$w"
        for t in "${parts[@]}"; do
            t=${t#*=}; t=${t//[\'\"]/}
            [ -n "$t" ] || continue
            case $t in '~/'*) t=$HOME/${t#'~/'} ;; /*) ;; *) t=$cwd/$t ;; esac
            [ -e "$t" ] || continue
            if [ -d "$t" ]; then d=$t; else d=${t%/*}; fi
            top=$(gitc -C "$d" rev-parse --show-toplevel 2> /dev/null) || continue
            case " ${tops[*]-} " in *" $top "*) ;; *) tops+=("$top") ;; esac
        done
    done
    case ${#tops[@]} in
        0) jterr="neither its command nor its folder ($cwd) is in a git work tree" ;;
        1) jt=${tops[0]} ;;
        *) jterr="its command and folder name ${#tops[@]} git work trees ($(printf "'%s' " "${tops[@]}" | sed 's/ $//')): which one it builds is not known" ;;
    esac
    [ -n "$jt" ]
}
declare -A fetched=()
tree_plan() { # TREE: in why the reason TREE's branch is not rebased onto ref (empty when it is); else in branch, old,
    # refsha and nsha its branch, its tip, ref's commit and the tip a rebase gives, made in memory a commit at a time
    # with git merge-tree, so that a conflict is found with nothing of the tree moved
    local t=$1 gd x out remote= rb= key c base tr over rc
    why= branch= old= refsha= nsha=
    branch=$(gitc -C "$t" symbolic-ref -q --short HEAD) ||
        { why="its tree $t is on a detached HEAD at $(gitc -C "$t" rev-parse --short HEAD 2> /dev/null)"; return 1; }
    old=$(gitc -C "$t" rev-parse HEAD) || { why="git rev-parse HEAD failed in $t"; return 1; }
    if [[ $ref == */* ]] && gitc -C "$t" remote | grep -qxF -- "${ref%%/*}"; then remote=${ref%%/*} rb=${ref#*/}; fi
    if [ -n "$rb" ] && [ "$branch" = "$rb" ]; then
        why="its tree $t is on $branch, the branch $ref follows: a rerun rebases a task's branch, never the base"; return 1
    fi
    gd=$(gitc -C "$t" rev-parse --absolute-git-dir) || { why="git rev-parse --absolute-git-dir failed in $t"; return 1; }
    for x in rebase-merge rebase-apply MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD BISECT_LOG index.lock; do
        [ ! -e "$gd/$x" ] || { why="$t has a git operation under way ($gd/$x)"; return 1; }
    done
    out=$(gitc -C "$t" status --porcelain --untracked-files=no 2>&1) || { why="git status failed in $t: ${out%%$'\n'*}"; return 1; }
    if [ -n "$out" ]; then
        why="$t has uncommitted changes ($(sed 's/^...//' <<< "$out" | head -3 | paste -sd' ')$( [ "$(wc -l <<< "$out")" -le 3 ] || echo ' ...'))"
        return 1
    fi
    if [ -n "$remote" ]; then
        key="$(gitc -C "$t" rev-parse --path-format=absolute --git-common-dir) $remote $rb"
        if [ -z "${fetched[$key]+set}" ]; then
            out=$(timeout 120 "${GITENV[@]}" git -C "$t" fetch --quiet --no-write-fetch-head --no-recurse-submodules \
                --no-auto-gc "$remote" "$rb" 2>&1 < /dev/null); rc=$?
            fetched[$key]="$rc ${out%%$'\n'*}"
        fi
        set -- ${fetched[$key]}
        [ "$1" = 0 ] || { shift; why="git fetch $remote $rb failed in $t (exit ${fetched[$key]%% *}): $*"; return 1; }
    fi
    refsha=$(gitc -C "$t" rev-parse -q --verify "$ref^{commit}") || { why="$ref is no commit in $t"; return 1; }
    if gitc -C "$t" merge-base --is-ancestor "$old" "$refsha"; then
        why="$ref (${refsha:0:12}) already contains $branch at ${old:0:12}: nothing to rebase"; return 1
    fi
    if gitc -C "$t" merge-base --is-ancestor "$refsha" "$old"; then
        why="$branch at ${old:0:12} is on $ref (${refsha:0:12}) already: nothing to rebase"; return 1
    fi
    [ -z "$(gitc -C "$t" rev-list --merges "$refsha..$old")" ] ||
        { why="$branch has merge commits after $ref, which a rebase would drop"; return 1; }
    rident=("$(gitc -C "$t" log -1 --format=%cn "$old")" "$(gitc -C "$t" log -1 --format=%ce "$old")")
    base=$refsha
    for c in $(gitc -C "$t" rev-list --reverse "$refsha..$old"); do
        out=$(gitc -C "$t" merge-tree --write-tree --merge-base="$c^" "$base" "$c" 2>&1); rc=$?
        if [ "$rc" != 0 ]; then
            if [ "$rc" = 1 ]; then why="$branch's commit ${c:0:12} conflicts with $ref (${refsha:0:12}): $(sed -n 's/^CONFLICT/CONFLICT/p' <<< "$out" | head -1)"
            else why="git merge-tree failed in $t (exit $rc): ${out%%$'\n'*}"; fi
            return 1
        fi
        tr=${out%%$'\n'*}
        base=$(gitc -C "$t" -c user.name="${rident[0]}" -c user.email="${rident[1]}" -c commit.gpgsign=false \
            commit-tree "$tr" -p "$base" -m "lock.sh rerun: the rebase made in memory") || { why="git commit-tree failed in $t"; return 1; }
    done
    nsha=$base
    over=$(comm -12 <(gitc -C "$t" ls-files -o --exclude-standard | sort) <(gitc -C "$t" diff --name-only "$old" "$nsha" | sort) | head -3 | paste -sd' ')
    [ -z "$over" ] || { why="untracked files in $t that the rebase would overwrite: $over"; return 1; }
}
writers() { # TREE EXCL...: in wr the processes but EXCL that have a file of TREE open for writing, or run git with their
    # folder in it ("pid N (name) writes F", joined by "; "); 0 when there is none
    local t=$1 f p fd fl c l ex
    shift; ex=" $* "
    wr=
    while IFS= read -r f; do
        p=${f#/proc/}; p=${p%%/*}; fd=${f##*/}
        case $ex in *" $p "*) continue ;; esac
        fl=$(awk '/^flags:/ { print $2 }' "/proc/$p/fdinfo/$fd" 2> /dev/null)
        [ -n "$fl" ] && [ $((8#$fl & 3)) -ne 0 ] || continue
        c=?; read -r c 2> /dev/null < "/proc/$p/comm"; l=$(readlink "$f" 2> /dev/null)
        wr="$wr${wr:+; }pid $p ($c) writes $l"
    done < <(find /proc/[0-9]*/fd -maxdepth 1 -lname "$t/*" 2> /dev/null)
    while IFS= read -r f; do
        p=${f#/proc/}; p=${p%%/*}
        case $ex in *" $p "*) continue ;; esac
        c=; read -r c 2> /dev/null < "/proc/$p/comm"
        [ "$c" = git ] && wr="$wr${wr:+; }pid $p (git) runs in it"
    done < <(find /proc/[0-9]*/cwd -maxdepth 0 \( -lname "$t" -o -lname "$t/*" \) 2> /dev/null)
    [ -z "$wr" ]
}

rerun_cmd() { # TEXT... | --all, [--onto REF] [--dry-run]: the running builds and tests whose label contains TEXT (every one
    # with --all), each tree's branch rebased onto REF (origin/main, fetched) and each command run again in its request.
    # 2 for a call that names nothing, 1 when one of them was refused (each said), else 0
    local all= dry= onto= words=() text p st m lv inn cw l n=0 bad=0 t g q okg rc
    local -A jtree=() jlab=() jcmd=() jat2=()
    local cands=() running=() trees=() group excl stopped note state cur
    while [ $# -gt 0 ]; do
        case $1 in
            --all) all=1; shift ;;
            --dry-run) dry=1; shift ;;
            --onto) [ $# -ge 2 ] && [ -n "$2" ] || { echo "lock.sh: rerun --onto takes a commit, such as origin/main" >&2; return 2; }
                    onto=$2; shift 2 ;;
            --onto=*) onto=${1#--onto=}; [ -n "$onto" ] || { echo "lock.sh: rerun --onto takes a commit, such as origin/main" >&2; return 2; }; shift ;;
            --) shift; words+=("$@"); break ;;
            -*) echo "lock.sh: rerun takes TEXT... or --all, then --onto REF and --dry-run, not '$1' (a label that starts with - goes after --)" >&2; return 2 ;;
            *) words+=("$1"); shift ;;
        esac
    done
    text="${words[*]-}"
    if [ -n "$all" ] && [ -n "$text" ]; then echo "lock.sh: rerun takes TEXT or --all, not both ('$text' and --all)" >&2; return 2; fi
    if [ -z "$all" ] && [ -z "$text" ]; then echo "lock.sh: rerun takes the text of a label, or --all for every running build and test" >&2; return 2; fi
    ref=${onto:-origin/main}
    started $$; mys=$since
    who=$(asker)
    while read -r p st m lv inn cw l; do
        [ "$st" = holds ] && [ "$inn" = - ] && running+=("$p")
        if [ -n "$all" ]; then
            [ "$st" = holds ] && [ "$inn" = - ] && { [ "$m" = build ] || [ "$m" = gpu-shared ]; } || continue
        else
            [[ $l == *"$text"* ]] || continue
        fi
        n=$((n + 1))
        if [ "$st" = waits ]; then echo "lock.sh: rerun: pid $p ($m) '$l' waits: nothing runs to rerun; it builds its tree as it is when it starts"; continue; fi
        if ! restartable "$p" "$m" "$inn" "$cw"; then echo "lock.sh: rerun refused: pid $p ($m) '$l' $why; left as it is" >&2; bad=1; continue; fi
        if ! job_tree "$p"; then echo "lock.sh: rerun refused: pid $p ($m) '$l': $jterr; left running" >&2; bad=1; continue; fi
        jtree[$p]=$jt jlab[$p]=$l jcmd[$p]=$jc jat2[$p]=$jat
        cands+=("$p")
        case " ${trees[*]-} " in *" $jt "*) ;; *) trees+=("$jt") ;; esac
    done < <(req_scan)
    if [ "$n" = 0 ]; then
        if [ -n "$all" ]; then echo "lock.sh: rerun --all: no build or test runs"; return 0; fi
        echo "lock.sh: rerun '$text' matches no request's label; the requests: $(req_scan | awk '{ l = $0; for (i = 1; i <= 6; i++) sub(/^[^ ]+ /, "", l); printf "%s'"'"'%s'"'"' (pid %s, %s)", (NR > 1 ? ", " : ""), l, $1, $2 } END { if (!NR) printf "none" }')" >&2
        return 2
    fi
    for t in "${trees[@]-}"; do
        [ -n "$t" ] || continue
        group=(); for p in "${cands[@]}"; do [ "${jtree[$p]}" = "$t" ] && group+=("$p"); done
        why=
        for q in "${running[@]-}"; do
            [ -n "$q" ] || continue
            case " ${group[*]} " in *" $q "*) continue ;; esac
            if job_tree "$q" && [ "$jt" = "$t" ]; then why="pid $q ('$(label "$q")') runs in the same tree and is not rerun with it"; break; fi
        done
        [ -n "$why" ] || tree_plan "$t" || :
        if [ -z "$why" ]; then
            excl="$(ancestors $$)"
            for g in "${group[@]}"; do excl="$excl $(ancestors "$g") $(proc_tree "$g" | cut -d' ' -f1 | paste -sd' ')"; done
            writers "$t" $excl || why="a process outside the job writes in $t: $wr"
        fi
        if [ -n "$why" ]; then
            for g in "${group[@]}"; do echo "lock.sh: rerun refused: pid $g '${jlab[$g]}': $why; left running" >&2; done
            bad=1; continue
        fi
        if [ -n "$dry" ]; then
            for g in "${group[@]}"; do
                echo "lock.sh: rerun --dry-run: would rebase $branch in $t from ${old:0:12} onto $ref (${refsha:0:12}) and rerun pid $g '${jlab[$g]}'"
            done
            continue
        fi
        stopped=()
        for g in "${group[@]}"; do
            put_restart "$g" stop
            if cmd_of "$g"; then stopped+=("$g")
            else put_restart "$g" cancel; echo "lock.sh: rerun: pid $g '${jlab[$g]}' ended before it was stopped: not rerun"; fi
        done
        [ "${#stopped[@]}" -gt 0 ] || continue
        for g in "${stopped[@]}"; do mark_of "$g"; stop_tree "${jcmd[$g]}" "$rmark" || why="pids $left outlived a KILL"; done
        # the tree again, now that nothing of the jobs runs in it
        if [ -z "$why" ]; then
            cur=$(gitc -C "$t" symbolic-ref -q --short HEAD)
            if [ "$cur" != "$branch" ] || [ "$(gitc -C "$t" rev-parse HEAD)" != "$old" ]; then why="$t moved to ${cur:-a detached HEAD} at $(gitc -C "$t" rev-parse --short HEAD) meanwhile"
            elif [ -n "$(gitc -C "$t" status --porcelain --untracked-files=no)" ]; then why="$t has uncommitted changes now"
            else excl="$(ancestors $$)"; for g in "${stopped[@]}"; do excl="$excl $(ancestors "$g")"; done
                writers "$t" $excl || why="a process writes in $t now: $wr"; fi
        fi
        state=go
        if [ -n "$why" ]; then
            note="lock.sh rerun: not rebased ($why); reran $branch at ${old:0:12} as it was (requested by $who)"
        elif out=$(gitc -C "$t" -c user.name="${rident[0]}" -c user.email="${rident[1]}" -c commit.gpgsign=false \
                rebase --quiet --no-autostash --no-update-refs --no-autosquash "$refsha" 2>&1) &&
             [ "$(gitc -C "$t" symbolic-ref -q --short HEAD)" = "$branch" ] && gitc -C "$t" merge-base --is-ancestor "$refsha" HEAD; then
            note="lock.sh rerun: rebased $branch from ${old:0:12} onto $ref ${refsha:0:12} and reran (requested by $who)"
        else
            gd=$(gitc -C "$t" rev-parse --absolute-git-dir)
            if [ -e "$gd/rebase-merge" ] || [ -e "$gd/rebase-apply" ]; then gitc -C "$t" rebase --abort > /dev/null 2>&1; fi
            if [ "$(gitc -C "$t" symbolic-ref -q --short HEAD)" = "$branch" ] && [ "$(gitc -C "$t" rev-parse HEAD)" = "$old" ] &&
               [ ! -e "$gd/rebase-merge" ] && [ ! -e "$gd/rebase-apply" ]; then
                note="lock.sh rerun: the rebase of $branch onto $ref ${refsha:0:12} failed (${out%%$'\n'*}) and was undone; reran $branch at ${old:0:12} as it was (requested by $who)"
            else
                state=fail
                note="lock.sh rerun: the rebase of $branch onto $ref ${refsha:0:12} failed (${out%%$'\n'*}) and could not be undone: $t needs a person; the command did not run again (requested by $who)"
            fi
        fi
        for g in "${stopped[@]}"; do
            started "$g"
            if [ -z "$since" ]; then echo "lock.sh: rerun: pid $g '${jlab[$g]}' ended while its tree was rebased: nothing reran" >&2; bad=1; continue; fi
            put_restart "$g" "$state" "$note"
            echo "lock.sh: rerun: pid $g '${jlab[$g]}', stopped after $(span_us "${jat2[$g]}"): ${note#lock.sh rerun: }"
            [ "$state" = go ] || bad=1
        done
    done
    return "$bad"
}

urgent_waiter() { # in uw the label of an urgent request that waits for a build slot, empty when none does
    local f p k l s state rest
    uw=
    for f in "$P"/*.slot; do
        p=${f##*/}; p=${p%%.*}
        read -r k l s state rest 2> /dev/null < "$f" || continue
        case $state in waits|yields) ;; *) continue ;; esac
        started "$p"; [ "$since" = "$s" ] || continue
        prank "$p" "$l"; [ "$r" = 4 ] || continue
        read -r uw 2> /dev/null < "$WHO/$p" && return 0
    done
    return 1
}
requeue_one() { # PID LABEL FOR [NOTE] [STATE]: stops request PID's command and puts it back in the queue, in its place,
    # for FOR (what it makes way for); 0 when it did, said. NOTE, when given, is what the request says (else one made
    # here). STATE defaults to requeue; measure_requeue_check passes requeue-measure so the holder does not age above or
    # outrank the waiting measure that preempted it.
    local note=${4:-} rstate=${5:-requeue}
    cmd_of "$1" || return 1
    put_restart "$1" stop
    if ! cmd_of "$1"; then put_restart "$1" cancel; echo "lock.sh: requeue: pid $1 '$2' ended before it was stopped: not requeued"; return 1; fi
    [ -n "$note" ] || note="lock.sh requeue: stopped after $(span_us "$jat") for $3, rerun"
    mark_of "$1"
    stop_tree "$jc" "$rmark" || echo "lock.sh: requeue: pids $left of pid $1 '$2' outlived a KILL" >&2
    [ "$rstate" != requeue-measure ] || rm -f "$P/$1.cpu"
    put_restart "$1" "$rstate" "$note"
    echo "lock.sh: requeued: pid $1 '$2', stopped after $(span_us "$jat") for $3: it waits in its place and runs again"
}
requeue_cmd() { # TEXT...|PID: the running builds and tests whose label contains TEXT (or whose lock.sh/command PID is PID)
    # stopped and put back in the queue, each in its place, so that an urgent request gets their slot; 2 when none matches, 1 when refused
    local text="$*" p st m lv inn cw l n=0 bad=0 forwhat is_pid=0
    [ -n "$text" ] || { echo "lock.sh: requeue takes the text of a label (or a numeric PID): the running builds and tests that match go back to the queue" >&2; return 2; }
    [[ $text =~ ^[0-9]+$ ]] && is_pid=1
    started $$; mys=$since
    if urgent_waiter; then forwhat="'$uw'"; else forwhat="$(asker) (no urgent request waited for a slot)"; fi
    while read -r p st m lv inn cw l; do
        if [ "$is_pid" = 1 ]; then
            if [ "$p" != "$text" ]; then
                if ! { cmd_of "$p" && [ "$jc" = "$text" ]; } && [[ $l != *"$text"* ]]; then continue; fi
            fi
        else
            [[ $l == *"$text"* ]] || continue
        fi
        n=$((n + 1))
        if [ "$st" = waits ]; then echo "lock.sh: requeue: pid $p ($m) '$l' waits already: left in its place"; continue; fi
        if ! restartable "$p" "$m" "$inn" "$cw"; then echo "lock.sh: requeue refused: pid $p ($m) '$l' $why; left as it is" >&2; bad=1; continue; fi
        requeue_one "$p" "$l" "$forwhat" || bad=1
    done < <(req_scan)
    if [ "$n" = 0 ]; then
        echo "lock.sh: requeue '$text' matches no request's label; the requests: $(req_scan | awk '{ l = $0; for (i = 1; i <= 6; i++) sub(/^[^ ]+ /, "", l); printf "%s'"'"'%s'"'"' (pid %s, %s)", (NR > 1 ? ", " : ""), l, $1, $2 } END { if (!NR) printf "none" }')" >&2
        return 2
    fi
    return "$bad"
}

device_how() { # NAME: in dhow what the devices file lets NAME be, shared or alone; refused, with the names there are
    local n h rest all=
    dhow=
    if [ -e "$DEVICES" ]; then
        while read -r n h rest; do
            case $n in ''|'#'*) continue ;; esac
            case $h in shared|alone) ;; *) echo "lock.sh: $DEVICES: '$n $h' says neither shared nor alone" >&2; return 2 ;; esac
            all="$all $n"
            [ "$n" != "$1" ] || dhow=$h
        done < "$DEVICES"
    fi
    [ -n "$dhow" ] || { echo "lock.sh: no device '$1'; the ones in $DEVICES:${all:- none}" >&2; return 2; }
}
device_mark() { # KIND STATE: this request's mark for its device: waits or HOLDS, since now
    printf '%s %s %s %s %s\n' "$since0" "$dname" "$1" "$2" "${EPOCHREALTIME/[.,]/}" > "$P/$$.device.tmp" &&
        mv -f "$P/$$.device.tmp" "$P/$$.device"
}
device_take() { # KIND: the device's lock on descriptor 8. Everybody goes through its gate (descriptor 7) first, one at a
    # time, and leaves it with the lock: while one that wants the device alone waits for the shared ones to end, it
    # stands in the gate, so no new one gets past it
    exec 7> "$LOCKDIR/device-$dname.gate" 8> "$LOCKDIR/device-$dname.lock"
    device_mark "$1" waits
    flock -x 7
    if [ "$1" = exclusive ]; then flock -x 8; else flock -s 8; fi
    exec 7>&-
    device_mark "$1" HOLDS
}
device_rows() { # NAME: "HOLDS|waits US PID KIND" of each live request for it, the holders first, then by the time they asked
    local f s n k st at p
    for f in "$P"/*.device; do
        read -r s n k st at 2>/dev/null < "$f" && [ "$n" = "$1" ] || continue
        p=${f##*/}; p=${p%%.*}
        started "$p"; [ "$since" = "$s" ] || continue
        echo "$st $at $p $k"
    done | LC_ALL=C sort -k1,1 -k2,2n
}
device_names() { [ ! -e "$DEVICES" ] || awk '$1 != "" && $1 !~ /^#/ { print $1 }' "$DEVICES"; }
devices_cmd() { # [NAME [TEXT...]]
    local n rows
    if [ $# -ge 1 ]; then device_how "$1" || return 2; fi
    if [ $# -ge 2 ]; then n=$1; shift; printf '%s\n' "$*" | oneline 60 > "$LOCKDIR/device-$n.state"; return 0; fi
    for n in ${1:-$(device_names)}; do
        rows=$(device_rows "$n")
        awk -v n="$n" '/exclusive$/ { x = 1 } $1 == "HOLDS" { h++ } $1 == "waits" { w++ }
            END { print n, x ? "exclusive" : h ? "shared" : "free", h + 0, "waits", w + 0 }' <<< "$rows"
    done
}
show_devices() { # a section for each device: what was last said of it, who has it and who waits, from their marks
    local n rows st at p k say i
    for n in $(device_names); do
        rows=$(device_rows "$n") say=
        [ -z "$(find "$LOCKDIR/device-$n.state" -newermt '-120 seconds' 2>/dev/null)" ] || say=$(oneline 60 < "$LOCKDIR/device-$n.state")
        [ -n "$rows$say" ] || say=free
        echo "Device $n:${say:+ $say}"
        [ -n "$rows" ] || continue
        i=0
        while read -r st at p k; do
            printf '  %-6s %-9s %-6s pid %-8s %s\n' "$st" "$k" "$(cat "$P/$p" 2>/dev/null)" "$p" "$(label "$p")"
            if [ "$st" = HOLDS ]; then runs "$p"
            else
                i=$((i + 1))
                printf '         waiting since %s (%s), %s in line\n' "$(clock "$at")" "$(span $(((${EPOCHREALTIME/[.,]/} - at) / 1000000)))" "$(nth $i)"
            fi
        done <<< "$rows"
    done
}

status() {
    local f b l
    date +%H:%M:%S
    show "$CPU" CPU cpu
    if load_backoff; then
        printf '  Measurements retrying after high load; builds continue\n'
    elif measurement_line; then
        cpu_holders
        local names= b noun=measurements
        [ "$line_count" != 1 ] || noun=measurement
        for b in ${line_holders//,/ }; do
            blocked "$b" || continue
            names="$names${names:+, }$(label "$(owner "$b" "$CPU")")"
        done
        if [ -n "$names" ]; then
            printf '  %s %s waiting for %s to finish; builds continue\n' "$line_count" "$noun" "$names"
        else
            printf '  %s %s waiting for admitted work to finish; builds of equal or lower priority wait\n' "$line_count" "$noun"
        fi
    fi
    show "$GPU" GPU gpu
    [ -z "$BC" ] || show "$BUILDL" "Builds and tests (CPUs $BC, nice ${LOCK_NICE-0}; measurements on CPUs $MC)" build
    show_devices
    show_slots
    show_elastic
    show_gate
    show_io_gate
    show_watched
    show_paused
    show_preempt
    if [ -n "$BC" ]; then
        printf 'load %s (cpus busy %s; of the measurement'"'"'s %s)\n' "$(cut -d' ' -f1-3 /proc/loadavg)" "$(cpu_busy)" "$(cpu_busy "$MC")"
    else
        printf 'load %s (cpus busy %s)\n' "$(cut -d' ' -f1-3 /proc/loadavg)" "$(cpu_busy)"
    fi
    if [ -e "$PRIOS" ]; then l=$(priorities list "") && printf 'priorities: %s\n' "${l:-none}"; fi
    l=$(notices "" | paste -sd';' - | sed 's/;/; /g')
    [ -z "$l" ] || printf 'notices: %s\n' "$l"
    l=$(speedups)
    [ -z "$l" ] || printf 'speed-up (urgent until each ends; lock.sh speedup --clear TEXT takes it back): %s\n' "$l"
    for f in "$WHO"/* "$P"/*; do # what a process that is gone left behind
        [ -e "$f" ] || continue
        b=${f##*/}; b=${b%%.*}
        kill -0 "$b" 2>/dev/null || rm -f "$f"
    done
    return 0
}

[ $# -ge 1 ] || usage
mode=$1; shift
lock_dev
CPUK=$(key "$CPU") || exit 2
GPUK=$(key "$GPU") || exit 2
BUILDK=$(key "$BUILDL") || exit 2
MC= BC=
going= slotfd= slot= slot_at= first_at= smarked= wm_said= nslots=3 nsrc=default watch_on= inner= level0= lvchg= marked= brc= requeues=0 mwait_pid= mwait_since=
stage_final= infra= shareable= age=0 age_min= uage=0 rage=0 rrun=0 asked0= lwhy= nopre= ylast=0
notes=() ncpu= pwait= preempt=0 preempt_min=0 eidle=60 jenv=() swin=0 sfor=15 swpid=
case $mode in build|hold|gpu|gpu-shared|measure|gpu-measure|status|watch|_lane) cpu_split || exit 2 ;; esac
if [ -n "$BC" ]; then
    case $mode in
        measure|gpu-measure) [ -z "${LOCK_DRAIN+set}" ] || echo "lock.sh: LOCK_DRAIN=$LOCK_DRAIN has no effect since" \
            "2026-12-03: the measurement runs beside the builds, which move to CPUs $BC" >&2 ;;
        build|hold|gpu-shared) [ -z "${LOCK_BUILD_GAP+set}" ] || echo "lock.sh: LOCK_BUILD_GAP=$LOCK_BUILD_GAP has no" \
            "effect since 2026-12-03: with the CPUs split builds never wait for a measurement" >&2 ;;
    esac
fi
case $mode in status|watch) slots_given || exit 2; preempt_given || exit 2; gate_given || exit 2 ;; esac
wait_free() { # MINUTES: busy, again every 30 s, until it says nothing (0) or MINUTES pass (3, what keeps it said)
    local m=${1:-} until n
    case $m in ''|*[!0-9]*) echo "lock.sh: wait-free takes whole minutes, not '$m'" >&2; return 2 ;; esac
    until=$(( $(date +%s) + m * 60 ))
    while n=$(busy); do
        if [ "$(date +%s)" -ge "$until" ]; then
            printf 'lock.sh: still busy after %s min:\n%s\n' "$m" "$n" >&2
            return 3
        fi
        sleep "${LOCK_WAIT_STEP:-30}"
    done
    return 0
}

# A full disk stops every session's commands, not one job (2026-12-02: the disk the harness writes its command output
# to filled overnight with kept outputs, and every agent's Bash stopped): a new job does not start while a file system
# LOCK_DISK_PATHS names has under LOCK_DISK_FLOOR_GB free (20 when unset, DraVee 2026-12-05, T770; 0 turns it off).
# The paths when unset: the harness's CLAUDE_CODE_TMPDIR (else $HOME), on the disk its command output goes to, and the
# project's BUILD_AREA (the build disk), from the nearest .claude/skills.env above the current folder. Says the free
# space, the floor and the path.
build_area() { # the BUILD_AREA line of the nearest .claude/skills.env above the current folder, ~/ expanded
    local d=$PWD v
    while [ "$d" != / ] && [ ! -f "$d/.claude/skills.env" ]; do d=$(dirname "$d"); done
    [ -f "$d/.claude/skills.env" ] || return 0
    v=$(sed -n 's/^BUILD_AREA=//p' "$d/.claude/skills.env" | tail -1)
    case $v in '~/'*) v=$HOME/${v#'~/'} ;; esac
    [ -z "$v" ] || echo "$v"
}
disk_floor() {
    local floor=${LOCK_DISK_FLOOR_GB-20} p free paths
    case $floor in ''|*[!0-9]*) echo "lock.sh: LOCK_DISK_FLOOR_GB='$floor' is not whole gigabytes; unset, it is 20" >&2; return 2 ;; esac
    [ "$floor" = 0 ] && return 0
    paths=${LOCK_DISK_PATHS:-"${CLAUDE_CODE_TMPDIR:-$HOME} $(build_area)"}
    for p in $paths; do
        [ -e "$p" ] || { echo "lock.sh: LOCK_DISK_PATHS names $p, which is not there" >&2; return 2; }
        free=$(df -P -k "$p" 2>/dev/null | awk 'NR == 2 { print int($4 / 1048576) }')
        [ -n "$free" ] || { echo "lock.sh: df gave no free space for $p" >&2; return 2; }
        if [ "$free" -lt "$floor" ]; then
            echo "lock.sh: refused: $p has $free GB free, under the floor of $floor GB (LOCK_DISK_FLOOR_GB): a full disk" \
                "stops every session's commands; free space first (outputs hashed and deleted, one reference kept)" >&2
            return 3
        fi
    done
}

case $mode in
    build|gpu|gpu-shared|measure|gpu-measure)
        [ $# -ge 1 ] || usage
        # the command comes right after the mode: an option there would reach nice as its own and end the job only
        # once its turn came
        case $1 in -*) echo "lock.sh: $mode '$1': no option goes after the mode, the command comes first (a label is" \
            "LOCK_LABEL, a level LOCK_PRIORITY, a stage LOCK_STAGE)" >&2; exit 2 ;; esac
        disk_floor || exit $?
        waits_given || exit 2
        level=$(choose_level "$@") || exit 2
        rank "$level"; mine=$r
        # builds and tests can be stopped and run again from outside (lock.sh rerun, requeue); a game, a measurement
        # and a timed GPU run never are
        case $mode in build|gpu-shared) register pause,rerun "$@" ;; *) register pause "$@" ;; esac ;;
    hold) # --pid PID: the process to hold the lock for, and when it started, so its pid taken by another ends it too
        [ $# -eq 2 ] && [ "$1" = --pid ] && [ -n "$2" ] && [ -z "${2//[0-9]/}" ] || usage
        hpid=$2; started "$hpid"; hsince=$since
        [ -n "$hsince" ] || { echo "lock.sh: hold --pid $hpid: no such process" >&2; exit 2; }
        set -- hold --pid "$hpid"
        waits_given || exit 2
        level=$(choose_level "$@") || exit 2
        rank "$level"; mine=$r
        register none "$@" ;;
    device|device-shared)
        [ $# -ge 2 ] || usage
        dname=$1; shift
        device_how "$dname" || exit 2
        [ "$mode$dhow" != device-sharedalone ] || { echo "lock.sh: $DEVICES gives '$dname' to one at a time (alone):" \
            "lock.sh device $dname, not device-shared" >&2; exit 2; }
        level=$(choose_level "$@") || exit 2
        rank "$level"; mine=$r
        register none "$@" ;;
    _hold) [ $# -eq 2 ] || usage ;;
    _cmd) [ $# -ge 1 ] || usage ;;
    _gpu|_gpus) # the GPU half of gpu (gpu-shared), run by flock under the shared CPU lock: LEVEL CMD...
        [ $# -ge 2 ] || usage
        level=$1; shift
        case $level in
            urgent|high|medium|low) ;;
            *) echo "lock.sh: _gpu '$level' is not a level; the levels are $LEVELS" >&2; exit 2 ;;
        esac
        rank "$level"; mine=$r level0=$level
        trap 'rm -f "$P/$$.gpu" "$P/$$.gpu.tmp"' EXIT
        started $$; since0=$since ;;
esac
# The command learns which lock it runs under, so a tool that must never run bare (a build script)
# can check MACHINE_LOCK_MODE and stop; an outer lock's mode is kept.
case $mode in build|gpu|gpu-shared|measure|gpu-measure) export MACHINE_LOCK_MODE=${MACHINE_LOCK_MODE:-$mode} ;; esac
# The lock lives as long as any descriptor of it is open, so a command that leaves something running (a server it
# started, a daemon) would hand the lock to that and keep it after it returns. flock -o holds the lock in flock and
# closes it in the command, and 8>&- and 9>&- do the same for the descriptors this script holds.
case $mode in
    build)
        # A measurement runs with no build beside it (two A/Bs measured beside other agents' builds once gave a false
        # regression and a false 23%): a build waits while one holds the CPU lock, so a measurement that waits for the builds' lane
        # to empty is never starved by builds that keep coming
        # A build slot first (slot_take): at most LOCK_BUILD_SLOTS builds at once, the rest by level. The flock that runs
        # the command holds the slot with this script, and _lane or _cmd closes it before the command runs
        watch_on=1
        slot_take
        while :; do
            # paused before its lock: the slot goes back, and it waits in its place (slot_at kept) until resumed
            stall_on
            until build_go "$@"; do stall_off; slot_drop; pause_wait; slot_take; stall_on; done
            stall_off
            restart_after; rc=$?
            [ "$rc" = 1 ] && break
            [ "$rc" = 2 ] && { slot_drop; rm -f "$P/$$.cpu"; wait_for_measure_claim; slot_take; } # requeued: the slot to the urgent one or measure, then its turn again
        done
        say_left
        say_notes
        exit "$brc" ;;
    _cmd) # a build's command with no CPUs split, under the CPU lock, at LOCK_NICE: its slot's descriptor closed, its
        # jobs computed now that it has its lock (none for a request inside another: that one's stand)
        slot_close
        req=${LOCK_RUN_FOR:-}
        run_for || exit 2
        nice19
        if [ -n "$req" ] && [ -z "$(outer_of "$req")" ]; then jobs_grant "$req" build "$@" || exit 2; fi
        [ "${#jenv[@]}" = 0 ] || export "${jenv[@]}"
        [ -z "$req" ] || mark_env "$req"
        hide_dri
        exec "${nodri[@]}" "${nice19[@]}" "$@" ;;
    # The builds' lane once its lock is held, at LOCK_NICE: on the builds' CPUs while a measurement holds the CPU lock,
    # else on every CPU it was given. A measurement that asks later lets it end on those CPUs: it waits for the
    # whole lane (the builds' lock exclusive), and moving the lane to the builds' CPUs only made that wait longer
    # (2026-11-20: five builds on 4 of 12 CPUs, the machine 58% idle, the measurement waiting for them)
    _lane)
        slot_close
        req=${LOCK_RUN_FOR:-}
        run_for || exit 2
        cpu_holders
        nice19
        if [ -n "$req" ] && [ -z "$(outer_of "$req")" ]; then jobs_grant "$req" build "$@" || exit 2; fi
        [ "${#jenv[@]}" = 0 ] || export "${jenv[@]}"
        [ -z "$req" ] || mark_env "$req"
        hide_dri
        if [ "$hx" = 1 ]; then exec "${nodri[@]}" taskset -c "$BC" "${nice19[@]}" "$@"; else exec "${nodri[@]}" "${nice19[@]}" "$@"; fi ;;
    # A hold takes no build slot: it guards a process from measurements and runs no CPU work, and waiting in the slots'
    # line would leave root's zfs pull unguarded while the builds run
    hold)
        if [ -n "$BC" ]; then LOCK_RUN_FOR=$$ flock -o -s "$BUILDL" "$BASH" "$0" _hold "$hpid" "$hsince"
        else give_way cpu shared; LOCK_RUN_FOR=$$ flock -o -s "$CPU" "$BASH" "$0" _hold "$hpid" "$hsince"; fi ;;
    # The process held for is read from /proc, not signalled: it belongs to another user (root) as a rule
    _hold)
        run_for
        echo held
        while started "$1"; [ "$since" = "$2" ]; do sleep 1; done ;;
    # The GPU half is a second lock.sh under the shared CPU lock, so that it gives way on the GPU lock as well
    gpu|gpu-shared)
        if [ "$mode" = gpu ]; then gpu_then_cpu exclusive; else gpu_then_cpu shared; fi
        while :; do
            # This process holds both locks: a signal goes on to the command, and the GPU stays locked until it ends.
            # The slot stays with this process, never with the command
            if [ "$mode" = gpu-shared ] && [ -z "$inner" ]; then jobs_grant $$ gpu-shared "$@" || exit 2; fi
            if [ "$mode" = gpu-shared ] && [ -n "$BC" ]; then
                cpu_holders
                nice19
                pin=("${nice19[@]}"); [ "$hx" = 1 ] && pin=(taskset -c "$BC" "${nice19[@]}")
                [ "$mode" != gpu-shared ] || stall_on
                run_fwd "${pin[@]}" "$@"
            else [ "$mode" != gpu-shared ] || stall_on; run_fwd "$@"; fi
            brc=$?
            stall_off
            [ "$mode" = gpu-shared ] || break
            restart_after; rc=$?
            [ "$rc" = 1 ] && break
            if [ "$rc" = 2 ]; then # requeued: every lock back, then asked again in its place
                flock -u 9; flock -u 8 2> /dev/null; rm -f "$P/$$.cpu"; slot_drop
                wait_for_measure_claim
                gpu_then_cpu shared
            fi
        done
        say_left
        say_notes
        exit "$brc" ;;
    # _gpu and _gpus: the GPU half of gpu and gpu-shared as a lock.sh from before 2026-11-18 asks for it, under the CPU
    # lock it took first; kept while requests of that version still run
    _gpu)
        exec 9> "$GPU"
        while :; do
            give_way gpu exclusive
            flock -x 9
            rm -f "$P/$$.gpu"
            outranked gpu exclusive || break # not started yet: one of a higher level that waits goes first
            flock -u 9
        done
        # This process holds the GPU lock: a signal goes on to the command, and the GPU stays locked until it ends
        run_fwd "$@" ;;
    # Correctness tests share the GPU with each other (agents queued behind one another for runs that time nothing),
    # never with a game or a timed run: as a shared build gives way to a waiting measurement
    _gpus)
        exec 9> "$GPU"
        give_way gpu shared
        flock -s 9
        run_fwd "$@" ;;
    measure|gpu-measure)
        # With the CPUs split the measurement runs beside the builds: it moves the builds' lane onto the builds' CPUs
        # and waits only for its own CPUs to quieten (LOCK_LOAD_WAIT at most), and gives the builds every CPU back as
        # it ends. Holding the whole lane for a timed run kept 3/4 of the machine idle for half an hour at a time
        # (DraVee, 2026-12-03, T748)
        whole=; [ -n "$BC" ] && [ "${LOCK_WHOLE-0}" = 1 ] && whole=1
        while :; do
            take_cpu
            rc=0
            stop_left
            # each lock it waits for with the CPU lock held is asked a second at a time: paused (rc 1), it gives back what
            # it holds, and take_cpu waits out the pause
            if [ -n "$whole" ]; then
                # the whole machine: the builds that run end, and the mark keeps new ones waiting for the CPU lock
                echo $$ > "$LOCKDIR/whole"
                exec 6> "$BUILDL"
                until LC_ALL=C flock -w 1 -x 6 7>&- 9>&-; do look; if paused; then rc=1; break; fi; done
            elif [ -n "$BC" ]; then repin_lane "$BC"; fi
            [ "$rc" != 0 ] || { load_wait; rc=$?; }
            # The GPU lock of a gpu-measure run on descriptor 9 of this process, as the CPU lock: a signal goes on to the
            # command, and both stay locked until it ends (a flock that ran it died of the TERM, and let the GPU go)
            if [ "$rc" = 0 ] && [ "$mode" = gpu-measure ]; then
                exec 9> "$GPU"
                until LC_ALL=C flock -w 1 -x 9 7>&- 8>&-; do look; if paused; then rc=1; exec 9>&-; break; fi; done
            fi
            [ "$rc" = 0 ] && break
            # said before the lock goes, so a build that gets in at once finds the reason already written
            if [ "$rc" = 2 ] && ! io_room; then
                echo "lock.sh: the io pressure stayed over LOCK_IO_MAX=$iomax (some avg10 $iov) for" \
                    "LOCK_LOAD_WAIT=$loadwait_min min: the measurement gives the CPU lock back and asks again" >&2
            elif [ "$rc" = 2 ]; then
                echo "lock.sh: the measurement's CPUs stayed busy ($busy, LOAD_MAX=${LOAD_MAX:-2}) for" \
                    "LOCK_LOAD_WAIT=$loadwait_min min: it gives the CPU lock back and asks again" >&2
            fi
            exec 7>&-
            [ -z "$whole" ] || { rm -f "$LOCKDIR/whole"; exec 6>&-; }
            if [ "$rc" = 2 ]; then
                printf '%s\n' "${EPOCHREALTIME/[.,]/}" > "$LOCKDIR/load-backoff.$$" &&
                    mv -f "$LOCKDIR/load-backoff.$$" "$LOCKDIR/load-backoff"
            fi
            flock -u 8
            [ "$rc" = 2 ] || continue
            sleep "$load_gap" 8>&- 9>&- # the builds that waited for it go first
        done
        pin=(); [ -n "$MC" ] && pin=(taskset -c "$MC")
        [ -n "$inner" ] || jobs_grant $$ "$mode" || exit 2
        export LOCK_MEASURE_RUNS="${LOCK_MEASURE_RUNS:-3}"
        run_fwd "${pin[@]}" "$@"; rc=$?
        say_left
        if [ -n "$whole" ]; then rm -f "$LOCKDIR/whole"; exec 6>&-; fi
        if [ -n "$BC" ]; then
            exec 9>&- 8>&- # the locks go first, so a measurement that waits takes the CPUs before the builds widen
            cpu_holders; [ "$hx" = 1 ] || repin_lane "$ALLC"
        fi
        exit "$rc" ;;
    device|device-shared)
        if [ "$mode" = device ]; then device_take exclusive; else device_take shared; fi
        run_fwd "$@"; exit $? ;;
    devices) devices_cmd "$@" ;;
    status)
        if [ "${1:-}" = --json ]; then
            set -o pipefail
            clock() { printf '%s' "$(($1 / 1000000))"; }
            { status && devices_cmd; } | python3 "$(dirname "$(readlink -f "$0")")/lock-board.py"
        else status; fi ;;
    notice)  [ $# -eq 1 ] || usage; notice "$1" ;;
    busy)    [ $# -eq 0 ] || usage; busy ;;
    wait-free) [ $# -eq 1 ] || usage; wait_free "$1" ;;
    line)    line ;;
    slots)   [ $# -le 1 ] || usage; slots_set "$@" ;;
    speedup) speedup_cmd "$@" ;;
    rerun)   rerun_cmd "$@" ;;
    requeue) requeue_cmd "$@" ;;
    pause)   pause_cmd "$@" ;;
    resume)  resume_cmd "$@" ;;
    watch)   while :; do clear; status; sleep 2; done ;;
    *)       usage ;;
esac
