#!/bin/bash
# Gate test of tools/lock.py: cross-platform pure-Python lock engine (Linux/FreeBSD/macOS/Windows),
# lock.sh thin delegation, play alias, leftover fd isolation, priority/slots/disk-floor/signals,
# and unified shared-test.py dispatch + LAN spillover detection.
set -u
export LC_ALL=C.UTF-8
TOOLS=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
T=$(mktemp -d)
export XDG_STATE_HOME="$T/state"
export AGENT_BOARD_FILE="$T/state/agent-board/board.jsonl"
printf 'procs_running 1\n' > "$T/idle-stat"
export LOCK_PROC_STAT="$T/idle-stat"
export LOCK_IO_MAX=0 # the machine's disk is not the cases'
trap 'kill $(jobs -p) 2>/dev/null; sleep 0.2; [ -n "${KEEP:-}" ] || rm -rf "$T"' EXIT
fail=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; [ -n "${out:-}" ] && echo "$out" | sed 's/^/     | /' | head -20; fail=1; fi; }
has() { grep -qF -- "$1" <<<"$2"; }

LP() {
    CLAUDE_LOCK_DIR="$T/locks" LOCK_ENGINE=python LOCK_NCPU=4 LOCK_DISK_FLOOR_GB=0 \
        timeout 20 python3 "$TOOLS/lock.py" "$@"
}
LS() {
    CLAUDE_LOCK_DIR="$T/locks" LOCK_ENGINE=python LOCK_NCPU=4 LOCK_DISK_FLOOR_GB=0 \
        timeout 20 bash "$TOOLS/lock.sh" "$@"
}
wait_for() {
    local end=$((SECONDS + 15))
    until eval "$1"; do [ "$SECONDS" -lt "$end" ] || return 1; sleep 0.05; done
}

# 1. Pure helpers: spillover detection, flag parsing, command classification, smart host scoring
out=$(python3 -I - "$TOOLS/lock.py" "$T" <<'PY' 2>&1
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location('lk', sys.argv[1])
lk = importlib.util.module_from_spec(spec); spec.loader.exec_module(lk)
tmp = sys.argv[2]
bad = []
def ok(name, cond):
    print(('ok   ' if cond else 'FAIL ') + name)
    if not cond: bad.append(name)

ok('local_build_saturated: free machine is not saturated',
   not lk.local_build_saturated('cpu free | gpu free')
   and not lk.local_build_saturated('cpu b1 | builds 1/3 | gpu free'))
ok('local_build_saturated: full build slots or waiting queue is saturated',
   lk.local_build_saturated('cpu 3 shared | builds 3/3 | gpu free')
   and lk.local_build_saturated('cpu 2 shared | builds 2/3 +1 | gpu free'))
ok('local_build_saturated: exclusive CPU measure or watched GPU is saturated',
   lk.local_build_saturated('cpu bench x | gpu free')
   and lk.local_build_saturated('cpu free | gpu a person watches: game x'))

r, sp, po, rest = lk.parse_global_flags(['--remote=popola', '--spillover', '--portable', 'build', 'ninja', 'ctil'])
ok('parse_global_flags peels --remote, --spillover, --portable before mode',
   r == 'popola' and sp and po and rest == ['build', 'ninja', 'ctil'])
r2, _, _, rest2 = lk.parse_global_flags(['--local', 'build', 'true'])
r3, _, _, rest3 = lk.parse_global_flags(['--host', 'zero', 'build', 'true'])
r4, _, _, rest4 = lk.parse_global_flags(['--host=auto', 'build', 'true'])
ok('parse_global_flags handles --local, --host zero, --host=auto',
   r2 == 'local' and rest2 == ['build', 'true']
   and r3 == 'zero' and rest3 == ['build', 'true']
   and r4 is None and rest4 == ['build', 'true'])

rargs = lk._build_cmd_to_remote_args('devola', ['ninja', '-C', 'b', 'ctil'])
ok('_build_cmd_to_remote_args builds shared-test.py build command',
   rargs[:4] == ['build', '--host', 'devola', '--cmd'] and 'ninja' in rargs[4])

# Command offloadability classification on a mock xspe tree + build dir
mock_src = os.path.join(tmp, 'mock-xspe')
mock_bld = os.path.join(tmp, 'mock-build')
os.makedirs(os.path.join(mock_src, 'tools', 'ci'), exist_ok=True)
os.makedirs(os.path.join(mock_src, 'src', 'core'), exist_ok=True)
os.makedirs(mock_bld, exist_ok=True)
open(os.path.join(mock_src, 'tools', 'ci', 'run-tests.py'), 'w').write('# mock\n')
open(os.path.join(mock_src, 'src', 'core', 'a.lisp'), 'w').write('()\n')
open(os.path.join(mock_bld, 'CMakeCache.txt'), 'w').write(
    'CMAKE_HOME_DIRECTORY:INTERNAL=%s\nXSPE_MACHINE:STRING=ps3\n' % mock_src)

c_ctest = lk.classify_build_cmd(['ctest', '--test-dir', mock_bld, '-R', '^ctil_value$'], cwd=tmp)
ok('classify_build_cmd marks xspe ctest -R as offloadable',
   c_ctest['offloadable'] and c_ctest['kind'] == 'ctest' and c_ctest['src'] == mock_src and c_ctest['ctest_regex'] == '^ctil_value$')

c_ctil = lk.classify_build_cmd(['ctil', '--eval', 'src/core/a.lisp'], cwd=mock_src)
c_emit = lk.classify_build_cmd(['ctil', '--emit', '/tmp/out.c', 'src/core/a.lisp'], cwd=mock_src)
ok('classify_build_cmd marks pure ctil --eval offloadable and ctil --emit local-only',
   c_ctil['offloadable'] and c_ctil['kind'] == 'ctil' and not c_emit['offloadable'])

c_rt = lk.classify_build_cmd(['python3', 'tools/ci/run-tests.py', '--build', mock_bld, 'foo'], cwd=mock_src)
c_acc = lk.classify_build_cmd(['python3', 'tools/ci/run-tests.py', '--build', mock_bld, '--accept', 'foo'], cwd=mock_src)
ok('classify_build_cmd marks run-tests.py offloadable and --accept local-only',
   c_rt['offloadable'] and c_rt['kind'] == 'run-tests' and not c_acc['offloadable'])

c_art = lk.classify_build_cmd(['ninja', '-C', mock_bld, 'kit.ps3.cell.hle'], cwd=tmp)
c_chk = lk.classify_build_cmd(['ninja', '-C', mock_bld, 'check_all'], cwd=tmp)
c_sh = lk.classify_build_cmd(['echo', 'hi'], cwd=tmp)
c_wrap = lk.classify_build_cmd(['bash', '-c', 'ninja -C %s ctil_value_test && ctest --test-dir %s -R ^ctil_value$' % (mock_bld, mock_bld)], cwd=tmp)
c_wrap_unsafe = lk.classify_build_cmd(['bash', '-c', 'echo hi > /tmp/x && ctest --test-dir %s -R ^ctil_value$' % mock_bld], cwd=tmp)
ok('classify_build_cmd keeps local artifact builds & shell cmds local, allows check targets & clean build&&ctest wrappers',
   not c_art['offloadable'] and c_chk['offloadable'] and not c_sh['offloadable']
   and c_wrap['offloadable'] and c_wrap['kind'] == 'ctest' and not c_wrap_unsafe['offloadable'])

# New safety guards + env unwrapping + set -e shell wrappers
c_env_ok = lk.classify_build_cmd(['env', 'XSPE_ACCEPT=OFF', 'XSPE_CTIL_WORKERS=4', 'XSPE_ISEL_SUPEROPT=OFF',
                                  'ctest', '--test-dir', mock_bld, '-R', '^core_uarch$'], cwd=tmp)
rargs_env = lk._build_cmd_to_remote_args('devola', ['ctest'], cmd_info=c_env_ok)
c_env_acc = lk.classify_build_cmd(['env', 'XSPE_ACCEPT=ON', 'ctest', '--test-dir', mock_bld, '-R', '^a$'], cwd=tmp)
c_env_disp = lk.classify_build_cmd(['env', 'DISPLAY=:0', 'ctest', '--test-dir', mock_bld, '-R', '^a$'], cwd=tmp)
c_sete = lk.classify_build_cmd(['bash', '-c', 'set -e; cmake --build %s --target foo && ctest --test-dir %s -R ^foo$' % (mock_bld, mock_bld)], cwd=tmp)
c_tmp_ext = lk.classify_build_cmd(['ctest', '--test-dir', mock_bld, '-R', '^a$', '-S', '/tmp/unrelated_scratch.cmake'], cwd=tmp)
c_gemini = lk.classify_build_cmd(['ctest', '--test-dir', mock_bld, '-R', '^a$', '/home/dravee/.gemini/brain/x'], cwd=tmp)
c_adb = lk.classify_build_cmd(['adb', 'shell', 'ls'], cwd=tmp)
c_perf = lk.classify_build_cmd(['perf', 'stat', 'ctest', '--test-dir', mock_bld, '-R', '^a$'], cwd=tmp)
ok('classify_build_cmd unwraps env/set -e safely and rejects XSPE_ACCEPT=ON, DISPLAY, /tmp scratch, .gemini, adb, perf',
   c_env_ok['offloadable'] and c_env_ok['kind'] == 'ctest'
   and any('XSPE_ISEL_SUPEROPT=OFF' in x for x in rargs_env)
   and not any('XSPE_CTIL_WORKERS' in x for x in rargs_env)
   and c_sete['offloadable'] and c_sete['targets'] == ['foo'] and c_sete['ctest_regex'] == '^foo$'
   and not c_env_acc['offloadable'] and not c_env_disp['offloadable']
   and not c_tmp_ext['offloadable'] and not c_gemini['offloadable']
   and not c_adb['offloadable'] and not c_perf['offloadable'])

# CPU gate & high-load threshold checks
loc_gate = lk.score_local_host('cpu b1 | builds 3/10 | gpu free', 12, 2.0, {'cap': 12, 'speed': 1.0}, procs_running=18)
loc_busy8 = lk.score_local_host('cpu b1 | builds 4/10 | gpu free', 12, 8.5, {'cap': 12, 'speed': 1.0}, procs_running=4)
ok('score_local_host marks CPU gate saturated (procs_running >= 1.5*ncpu) as blocked score 0.0',
   loc_gate['blocked'] and loc_gate['score'] == 0.0 and loc_gate['status'] == 'cpu-gate')

# Smart host scoring & auto-routing decisions
rem = [
    lk.score_remote_host('devola', {'cap': 8, 'speed': 0.9}, {'ok': True, 'probe': {'os': 'freebsd', 'ncpu': 8, 'load': 0.5, 'free_mb': 80000}}),
    lk.score_remote_host('popola', {'cap': 4, 'speed': 0.5}, {'ok': True, 'probe': {'os': 'linux', 'ncpu': 4, 'load': 0.1, 'free_mb': 7800}}),
    lk.score_remote_host('zero', {'cap': 2, 'speed': 0.45}, {'ok': True, 'probe': {'os': 'linux', 'ncpu': 4, 'load': 0.0, 'free_mb': 50000}}),
]
# (a) Local idle (12c, load 0.5 -> score 11.5) beats devola (6.75) -> picks local
loc_idle = lk.score_local_host('cpu free | gpu free', 12, 0.5, {'cap': 12, 'speed': 1.0})
ch_a, _, _ = lk.choose_optimal_host(loc_idle, rem, c_ctest)
ok('auto-route (a): idle local machine beats LAN and stays local', ch_a == 'local')

# (b1) Local blocked by exclusive measure -> drops to 0 -> spills to best free LAN (devola)
loc_meas = lk.score_local_host('cpu bench x | gpu free', 12, 1.0, {'cap': 12, 'speed': 1.0})
ch_b1, _, _ = lk.choose_optimal_host(loc_meas, rem, c_ctest)
ok('auto-route (b1): local blocked by measure spills to best free LAN host (devola)',
   loc_meas['score'] == 0.0 and ch_b1 == 'devola')

# (b2) Local overloaded (load 8.5 on 12c -> 3.5 free, bonus dropped) -> spills to devola (6.75)
ch_b2, _, _ = lk.choose_optimal_host(loc_busy8, rem, c_ctest)
ok('auto-route (b2): heavily loaded local (>=67% cap) spills automatically to best LAN host (devola)', ch_b2 == 'devola')

# (b3) Pure-Lisp ctil with Poco F8 available -> routes to poco (8c * 1.1 = 8.8) when local busy
rem_poco = rem + [lk.score_remote_host('poco', {'cap': 8, 'speed': 1.1}, {'ok': True, 'probe': {'os': 'android-arm64', 'ncpu': 8, 'load': 0.0, 'free_mb': 40000}})]
ch_b3, _, _ = lk.choose_optimal_host(loc_meas, rem_poco, c_ctil)
ok('auto-route (b3): pure-Lisp ctil --eval spills to Poco F8 Pro (8c Oryon)', ch_b3 == 'poco')

# (e) Un-offloadable local-only command stays local even when local is blocked
ch_e, why_e, _ = lk.choose_optimal_host(loc_meas, rem, c_sh)
ok('auto-route (e): un-offloadable local-only command safely stays local',
   ch_e == 'local' and 'local-only' in why_e)

# (f) Remote host with offload_busy=True or active_jobs>0 is penalized to 0.0 -> spreads to popola
r_dev_busy = lk.score_remote_host('devola', {'cap': 8, 'speed': 0.9},
                                  {'ok': True, 'probe': {'os': 'freebsd', 'ncpu': 8, 'load': 1.0, 'free_mb': 80000, 'offload_busy': True}})
r_pop_free = lk.score_remote_host('popola', {'cap': 4, 'speed': 0.5},
                                  {'ok': True, 'probe': {'os': 'linux', 'ncpu': 4, 'load': 0.1, 'free_mb': 7800, 'offload_busy': False}})
r_zero_act = lk.score_remote_host('zero', {'cap': 2, 'speed': 0.45},
                                  {'ok': True, 'probe': {'os': 'linux', 'ncpu': 4, 'load': 0.0, 'free_mb': 50000}}, active_jobs=1)
ch_f, _, _ = lk.choose_optimal_host(loc_meas, [r_dev_busy, r_pop_free, r_zero_act], c_ctest)
ok('auto-route (f): offload-locked devola & active zero score 0.0 -> spreads to free popola',
   r_dev_busy['score'] == 0.0 and 'offload-locked' in r_dev_busy['status']
   and r_zero_act['score'] == 0.0 and 'active=1' in r_zero_act['status']
   and ch_f == 'popola')

# (g) should_pullback pure logic + live run_remote_with_pullback cancellation test
ok('should_pullback: False before threshold or when local blocked; True when elapsed & local free',
   not lk.should_pullback(50, 120, loc_idle, 6.0)
   and not lk.should_pullback(150, 120, loc_meas, 6.0)
   and not lk.should_pullback(150, 0, loc_idle, 6.0)
   and lk.should_pullback(125, 120, loc_idle, 6.0))

fake_st = os.path.join(tmp, 'fake-slow-st.py')
open(fake_st, 'w').write('import time; time.sleep(20)\n')
orig_st = lk.SHARED_TEST_PY
orig_load = lk.loadavg_1m
orig_pr = lk.procs_running_now
lk.SHARED_TEST_PY = fake_st
lk.loadavg_1m = lambda: 0.2
lk.procs_running_now = lambda: 1
os.environ['LOCK_REMOTE_PULLBACK_AFTER'] = '1'
os.environ['LOCK_REMOTE_PULLBACK_POLL'] = '1'
os.environ['CLAUDE_LOCK_DIR'] = os.path.join(tmp, 'pb-locks')
os.environ['LOCK_NCPU'] = '4'
try:
    t0 = lk.time.time()
    pb_rc = lk.run_remote_with_pullback('devola', ['build'], 2.0, True)
    pb_dt = lk.time.time() - t0
    ok('run_remote_with_pullback cancels slow remote child after threshold and returns None for local fallback',
       pb_rc is None and pb_dt < 6.0)
finally:
    lk.SHARED_TEST_PY = orig_st
    lk.loadavg_1m = orig_load
    lk.procs_running_now = orig_pr
    os.environ.pop('LOCK_REMOTE_PULLBACK_AFTER', None)
    os.environ.pop('LOCK_REMOTE_PULLBACK_POLL', None)

sys.exit(1 if bad else 0)
PY
)
echo "$out"
grep -q "^FAIL " <<<"$out" && fail=1

# 2. Empty state: status, line, busy, slots
out=$(LP line 2>&1) rc=$?
check "portable line when free" '[ $rc = 0 ] && [ "$out" = "cpu free | gpu free" ]'
out=$(LS line 2>&1) rc=$?
check "lock.sh delegates LOCK_ENGINE=python to lock.py" '[ $rc = 0 ] && [ "$out" = "cpu free | gpu free" ]'
out=$(LP status 2>&1) rc=$?
check "portable status prints engine: python and free sections" '[ $rc = 0 ] && has "engine: python" "$out" && has "CPU:" "$out" && has "GPU:" "$out"'
LP busy >/dev/null 2>&1; rc=$?
check "portable busy exits 1 when free" '[ $rc = 1 ]'

# 3. Shared builds overlap; exclusive measure excludes builds
LP build sh -c "touch '$T/b1.started'; until [ -e '$T/b1.go' ]; do sleep 0.05; done; date +%s.%N > '$T/b1.end'" & pb1=$!
wait_for "[ -e '$T/b1.started' ]"
LP build sh -c "date +%s.%N > '$T/b2.ran'"; rc2=$?
out=$(LP line 2>&1)
check "two shared builds overlap while first holds slot" '[ $rc2 = 0 ] && [ -s "$T/b2.ran" ] && has "builds 1/3" "$out"'
touch "$T/b1.go"; wait $pb1

LP measure sh -c "touch '$T/m1.started'; until [ -e '$T/m1.go' ]; do sleep 0.05; done; touch '$T/m1.done'" & pm1=$!
wait_for "[ -e '$T/m1.started' ]"
out=$(LP busy 2>&1) rc=$?
check "busy exits 0 while measure holds CPU" '[ $rc = 0 ] && has "measure" "$out"'
LP build sh -c "touch '$T/after_m1'" & pb3=$!
sleep 0.25
check "build waits behind exclusive measure" '[ ! -e "$T/after_m1" ]'
touch "$T/m1.go"; wait $pm1 $pb3
check "build runs once measure ends" '[ -e "$T/m1.done" ] && [ -e "$T/after_m1" ]'

# 4. play alias sets watched-game prefix and holds back builds
LP play sh -c "touch '$T/play.started'; until [ -e '$T/play.go' ]; do sleep 0.05; done" & pplay=$!
wait_for "[ -e '$T/play.started' ]"
out=$(LP line 2>&1)
check "play alias marks GPU exclusive with watched prefix" 'has "gpu a person watches:" "$out" && has " x" "$out"'
LP build sh -c "touch '$T/after_play'" & pb4=$!
sleep 0.25
check "build waits while play holds watched GPU" '[ ! -e "$T/after_play" ]'
touch "$T/play.go"; wait $pplay $pb4
check "build runs after play ends" '[ -e "$T/after_play" ]'

# 5. Build slots + priority ordering
LOCK_BUILD_SLOTS=1 LP build sh -c "touch '$T/s1.started'; until [ -e '$T/s1.go' ]; do sleep 0.05; done" & ps1=$!
wait_for "[ -e '$T/s1.started' ]"
LOCK_BUILD_SLOTS=1 LOCK_PRIORITY=low LP build sh -c "echo low >> '$T/order.log'" & pslo=$!
wait_for "LP status 2>/dev/null | grep -q 'low.*echo low'"
LOCK_BUILD_SLOTS=1 LOCK_PRIORITY=high LP build sh -c "echo high >> '$T/order.log'" & pshi=$!
wait_for "LP status 2>/dev/null | grep -q 'high.*echo high'"
touch "$T/s1.go"; wait $ps1 $pslo $pshi
out=$(tr '\n' ' ' < "$T/order.log")
check "priority ordering: high build runs before low build" '[ "$out" = "high low " ]'

# 6. Leftover daemon does NOT inherit lock fd (FD_CLOEXEC)
LP build bash -c "(sleep 10) >/dev/null 2>&1 & echo \$! > '$T/left.pid'"
LP measure true; rc=$?
check "leftover daemon does not hold CPU lock after build exits" '[ $rc = 0 ]'
kill "$(cat "$T/left.pid")" 2>/dev/null || true

# 7. Jobs env vars & MACHINE_LOCK_MODE
out=$(env -u LOCK_JOBS -u CMAKE_BUILD_PARALLEL_LEVEL -u CTEST_PARALLEL_LEVEL -u MAKEFLAGS -u MACHINE_LOCK_MODE \
    CLAUDE_LOCK_DIR="$T/locks" LOCK_ENGINE=python LOCK_NCPU=4 LOCK_DISK_FLOOR_GB=0 \
    python3 "$TOOLS/lock.py" build sh -c 'echo "$MACHINE_LOCK_MODE $LOCK_JOBS $CMAKE_BUILD_PARALLEL_LEVEL $CTEST_PARALLEL_LEVEL $MAKEFLAGS"')
check "build exports MACHINE_LOCK_MODE, LOCK_JOBS, CMAKE/CTEST/MAKEFLAGS" '[ "$out" = "build 4 4 4 -j4" ]'

# 8. Notice, wait-free, slots, hold --pid
LOCK_LABEL="bench-user" LP notice 1
out=$(LOCK_LABEL="other-user" LP busy 2>&1) rc=$?
check "notice makes busy exit 0 for other callers" '[ $rc = 0 ] && has "bench-user" "$out"'
LOCK_LABEL="bench-user" LP busy >/dev/null 2>&1; rc=$?
check "notice is ignored by its own poster" '[ $rc = 1 ]'
LOCK_LABEL="bench-user" LP notice 0
LP wait-free 0.05; rc=$?
check "wait-free exits 0 once notice cleared" '[ $rc = 0 ]'

LP slots 5 >/dev/null
out=$(LP slots)
check "slots N persists to build-slots file" 'has "5 (file" "$out"'
LP slots auto >/dev/null
out=$(LP slots)
check "slots auto restores CPU-derived default" 'has "3 (default" "$out"'

sleep 15 & hpid=$!
LP hold --pid "$hpid" > "$T/hold.out" 2>&1 & hproc=$!
wait_for "grep -q '^held$' '$T/hold.out'"
check "hold --pid prints held" 'grep -q "^held$" "$T/hold.out"'
kill "$hpid" 2>/dev/null; wait "$hpid" 2>/dev/null; wait "$hproc"; rc=$?
check "hold --pid exits 0 once target pid exits" '[ $rc = 0 ]'

# 9. Disk floor & refusals
out=$(CLAUDE_LOCK_DIR="$T/locks" LOCK_ENGINE=python LOCK_DISK_FLOOR_GB=999999999 LOCK_DISK_PATHS="$T" \
    python3 "$TOOLS/lock.py" build true 2>&1); rc=$?
check "portable disk floor refuses with exit 3" '[ $rc = 3 ] && has "under the floor of 999999999 GB" "$out"'
out=$(LP build --badflag 2>&1); rc=$?
check "option after mode refused with exit 2" '[ $rc = 2 ] && has "no option goes after the mode" "$out"'
out=$(LP nope 2>&1); rc=$?
check "unknown mode refused with exit 2" '[ $rc = 2 ] && has "unknown mode" "$out"'

# 10. Unified shared-test.py subcommand dispatch via lock.py AND lock.sh
out=$(python3 "$TOOLS/lock.py" remote --host nope --src "$T" 2>&1); rc=$?
check "lock.py remote dispatches to shared-test.py build" '[ $rc = 2 ] && has "shared-test build: refused" "$out"'
out=$(bash "$TOOLS/lock.sh" remote --host nope --src "$T" 2>&1); rc=$?
check "lock.sh remote dispatches via lock.py to shared-test.py build" '[ $rc = 2 ] && has "shared-test build: refused" "$out"'
out=$(bash "$TOOLS/lock.sh" --remote=nope build true 2>&1); rc=$?
check "lock.sh --remote=HOST build dispatches to shared-test.py build" '[ $rc = 2 ] && has "shared-test build: refused" "$out"'
out=$(bash "$TOOLS/lock.sh" poco-ctil 2>&1); rc=$?
check "lock.sh poco-ctil dispatches to shared-test.py poco-ctil" '[ $rc = 2 ] && has "pass ctil arguments after --" "$out"'
out=$(bash "$TOOLS/lock.sh" cache-sync nope 2>&1); rc=$?
check "lock.sh cache-sync dispatches to shared-test.py cache-sync" '[ $rc = 2 ] && has "shared-test cache-sync: refused" "$out"'

# 11. --local forces local even with LOCK_REMOTE_SRC; --host pins specific host; route prints table
out=$(CLAUDE_LOCK_DIR="$T/locks" LOCK_ENGINE=python LOCK_DISK_FLOOR_GB=0 LOCK_REMOTE_SRC="$T" \
    python3 "$TOOLS/lock.py" --local build echo PINNED_LOCAL_OK 2>&1); rc=$?
check "(c) --local forces local execution even when LOCK_REMOTE_SRC is set" '[ $rc = 0 ] && [ "$out" = "PINNED_LOCAL_OK" ]'
out=$(CLAUDE_LOCK_DIR="$T/locks" LOCK_ENGINE=python LOCK_DISK_FLOOR_GB=0 \
    python3 "$TOOLS/lock.py" --host nope build true 2>&1); rc=$?
check "(d) --host HOST pins specific remote host (unknown host refused)" '[ $rc = 2 ] && has "shared-test build: refused" "$out"'
out=$(CLAUDE_LOCK_DIR="$T/locks" LOCK_ENGINE=python LOCK_DISK_FLOOR_GB=0 \
    python3 "$TOOLS/lock.py" route echo hi 2>&1); rc=$?
check "lock.py route prints host scoring table and local-only decision" '[ $rc = 0 ] && has "HOST" "$out" && has "decision: local" "$out"'
out=$(CLAUDE_LOCK_DIR="$T/locks" LOCK_ENGINE=python LOCK_DISK_FLOOR_GB=0 \
    python3 "$TOOLS/lock.py" --spillover build echo LOCAL_OK 2>&1); rc=$?
check "--spillover runs locally when machine is free" '[ $rc = 0 ] && [ "$out" = "LOCAL_OK" ]'

# 12. Symlinked lock.py on Linux delegates status/line to real lock.sh (matching live Linux queue)
if [ "$(uname -s)" = Linux ]; then
    mkdir -p "$T/symdir" "$T/linux-locks"
    ln -sfn "$TOOLS/lock.py" "$T/symdir/lock.py"
    CLAUDE_LOCK_DIR="$T/linux-locks" LOCK_DISK_FLOOR_GB=0 LOCK_RUNNABLE_MAX=0 LOCK_STALL_WINDOW=0 \
        LOCK_LABEL="sym-holder" bash "$TOOLS/lock.sh" build sh -c "touch '$T/sym.held'; until [ -e '$T/sym.go' ]; do sleep 0.05; done" & psym=$!
    wait_for "[ -e '$T/sym.held' ]"
    out_sh=$(CLAUDE_LOCK_DIR="$T/linux-locks" bash "$TOOLS/lock.sh" line 2>&1)
    out_py=$(CLAUDE_LOCK_DIR="$T/linux-locks" python3 "$T/symdir/lock.py" line 2>&1)
    out_st=$(CLAUDE_LOCK_DIR="$T/linux-locks" python3 "$T/symdir/lock.py" status 2>&1)
    touch "$T/sym.go"; wait $psym 2>/dev/null
    out="$out_sh || $out_py"
    check "symlinked lock.py on Linux matches lock.sh line on live Linux holder" '[ "$out_py" = "$out_sh" ] && has "sym-holder" "$out_py"'
    out="$out_st"
    check "symlinked lock.py status on Linux delegates to lock.sh (not py-state)" 'has "sym-holder" "$out_st" && ! has "engine: python" "$out_st"'
fi

# 13. PortableLockEngine automatic measure-starvation requeue (trigger + urgent protection)
CLAUDE_LOCK_DIR="$T/mreq-locks" LOCK_ENGINE=python LOCK_NCPU=4 LOCK_DISK_FLOOR_GB=0 LOCK_LOCAL=1 \
    python3 "$TOOLS/lock.py" build sh -c "
        n=\$(cat '$T/py-runs' 2>/dev/null || echo 0); n=\$((n + 1)); echo \$n > '$T/py-runs'
        touch '$T/py-b.run'\$n
        if [ \$n = 1 ]; then sleep 15; fi
        date +%s.%N > '$T/py-b.done'
    " > "$T/py-b.out" 2>&1 & pyb=$!
wait_for "[ -e '$T/py-b.run1' ]"
CLAUDE_LOCK_DIR="$T/mreq-locks" LOCK_ENGINE=python LOCK_NCPU=4 LOCK_DISK_FLOOR_GB=0 \
    LOCK_MEASURE_REQUEUE_AFTER=1 LOCK_MEASURE_REQUEUE_QUEUE=0 LOCK_MEASURE_REQUEUE_UTIL=60 LOCK_MEASURE_CPU_BUSY=1.0 \
    python3 "$TOOLS/lock.py" measure sh -c "date +%s.%N > '$T/py-m.ran'" > "$T/py-m.out" 2>&1 & pym=$!
wait "$pym"; pmrc=$?
wait "$pyb"; pbrc=$?
out=$(cat "$T/py-m.out" "$T/py-b.out")
check "portable measure_requeue: requeues underutilized holder, runs measure, restarts holder cleanly" \
    '[ $pmrc = 0 ] && [ $pbrc = 0 ] && [ -e "$T/py-b.run2" ] && has "requeuing shared holder pid" "$out"'

CLAUDE_LOCK_DIR="$T/mreq-locks" LOCK_ENGINE=python LOCK_NCPU=4 LOCK_DISK_FLOOR_GB=0 LOCK_LOCAL=1 \
    LOCK_PRIORITY=urgent LOCK_LABEL="coordinator-build" \
    python3 "$TOOLS/lock.py" build sh -c "touch '$T/py-u.started'; until [ -e '$T/py-u.go' ]; do sleep 0.05; done" & pyu=$!
wait_for "[ -e '$T/py-u.started' ]"
CLAUDE_LOCK_DIR="$T/mreq-locks" LOCK_ENGINE=python LOCK_NCPU=4 LOCK_DISK_FLOOR_GB=0 \
    LOCK_MEASURE_REQUEUE_AFTER=1 LOCK_MEASURE_REQUEUE_QUEUE=0 LOCK_MEASURE_REQUEUE_UTIL=100 LOCK_MEASURE_CPU_BUSY=0.1 \
    python3 "$TOOLS/lock.py" measure sh -c "touch '$T/py-m2.ran'" > "$T/py-m2.out" 2>&1 & pym2=$!
sleep 1.6
check "portable measure_requeue: urgent holder is never requeued" '[ ! -e "$T/py-m2.ran" ]'
touch "$T/py-u.go"; wait "$pyu" "$pym2"

# Regression: high-priority shared holder preempted by medium measure must NOT jump ahead of measure
CLAUDE_LOCK_DIR="$T/mreq-locks" LOCK_ENGINE=python LOCK_NCPU=4 LOCK_DISK_FLOOR_GB=0 LOCK_LOCAL=1 \
    LOCK_PRIORITY=high LOCK_LABEL="py-high-holder" \
    python3 "$TOOLS/lock.py" build sh -c "
        n=\$(cat '$T/py-hruns' 2>/dev/null || echo 0); n=\$((n + 1)); echo \$n > '$T/py-hruns'
        date +%s.%N > '$T/py-h.run'\$n
        if [ \$n = 1 ]; then sleep 15; fi
    " > "$T/py-h.out" 2>&1 & pyh=$!
wait_for "[ -e '$T/py-h.run1' ]"
CLAUDE_LOCK_DIR="$T/mreq-locks" LOCK_ENGINE=python LOCK_NCPU=4 LOCK_DISK_FLOOR_GB=0 \
    LOCK_PRIORITY=medium LOCK_LABEL="py-med-meas" \
    LOCK_MEASURE_REQUEUE_AFTER=1 LOCK_MEASURE_REQUEUE_QUEUE=0 LOCK_MEASURE_REQUEUE_UTIL=100 LOCK_MEASURE_CPU_BUSY=0.5 \
    python3 "$TOOLS/lock.py" measure sh -c "sleep 0.4; date +%s.%N > '$T/py-mh.done'" > "$T/py-mh.out" 2>&1 & pymh=$!
wait "$pymh"; pmh_rc=$?
wait "$pyh"; ph_rc=$?
py_ordered=$(python3 -c "
a = float(open('$T/py-mh.done').read().strip())
b = float(open('$T/py-h.run2').read().strip())
print('ok' if a < b else 'bad')
" 2>/dev/null || echo bad)
check "portable measure_requeue: high holder preempted by medium measure waits until measure finishes" \
    '[ $pmh_rc = 0 ] && [ $ph_rc = 0 ] && [ "$py_ordered" = ok ]'

# 14. Portable LOCK_PATIENCE defaults to 5 min (300s) and defers so shared builds proceed
out=$(python3 - "$TOOLS/lock.py" "$T/pat-locks" <<'PY' 2>&1
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location('lk', sys.argv[1])
lk = importlib.util.module_from_spec(spec); spec.loader.exec_module(lk)
os.environ.pop('LOCK_PATIENCE', None)
eng = lk.PortableLockEngine(sys.argv[2])
assert eng._patience_seconds() == 300.0, eng._patience_seconds()
print('ok')
PY
); rc=$?
check "portable LOCK_PATIENCE defaults to 5 min (300s)" '[ $rc = 0 ] && has "ok" "$out"'

CLAUDE_LOCK_DIR="$T/pat-locks" LOCK_ENGINE=python LOCK_NCPU=4 LOCK_DISK_FLOOR_GB=0 LOCK_LOCAL=1 \
    LOCK_PRIORITY=urgent LOCK_LABEL="coordinator-build" \
    python3 "$TOOLS/lock.py" build sh -c "touch '$T/pat-u.started'; until [ -e '$T/pat-u.go' ]; do sleep 0.05; done" & patu=$!
wait_for "[ -e '$T/pat-u.started' ]"
CLAUDE_LOCK_DIR="$T/pat-locks" LOCK_ENGINE=python LOCK_NCPU=4 LOCK_DISK_FLOOR_GB=0 \
    LOCK_MEASURE_REQUEUE_AFTER=0 LOCK_PATIENCE=0.01 \
    python3 "$TOOLS/lock.py" measure sh -c "touch '$T/pat-m.ran'" & patm=$!
sleep 0.9
CLAUDE_LOCK_DIR="$T/pat-locks" LOCK_ENGINE=python LOCK_NCPU=4 LOCK_DISK_FLOOR_GB=0 LOCK_LOCAL=1 \
    python3 "$TOOLS/lock.py" build sh -c "touch '$T/pat-b.ran'"
bpat_rc=$?
check "portable LOCK_PATIENCE defer lets shared build run while urgent holder blocks measure" \
    '[ $bpat_rc = 0 ] && [ -e "$T/pat-b.ran" ] && [ ! -e "$T/pat-m.ran" ]'
touch "$T/pat-u.go"; wait "$patu" "$patm"

# 15. lock.sh build transparent delegation to lock.py auto-spill + opt-out guards + infra fallback
mkdir -p "$T/spill-src/tools/ci" "$T/spill-bld" "$T/spill-bin" "$T/spill-locks"
echo '# mock' > "$T/spill-src/tools/ci/run-tests.py"
printf 'CMAKE_HOME_DIRECTORY:INTERNAL=%s\nXSPE_MACHINE:STRING=ps3\n' "$T/spill-src" > "$T/spill-bld/CMakeCache.txt"
cat > "$T/spill-hosts.json" <<'EOS'
{"archive": "/tmp/spill-arch",
 "hosts": {"ws": {"local": true, "repo": "/tmp/r", "build": "/tmp/b", "cap": 4, "speed": 1.0},
           "farbox": {"ssh": "farbox", "repo": "/tmp/fb/repo", "build": "/tmp/fb/build", "cap": 8, "speed": 1.0}}}
EOS
cat > "$T/spill-bin/ssh" <<'EOS'
#!/bin/sh
case "$*" in
  *"sh -s"*)
    body=; while IFS= read -r l; do body="$body$l
"; [ "$l" = "# the end" ] && break; done # what follows is the line that shared-test holds open
    case "$body" in
      *"offload_busy"*)
        printf 'os Linux\nncpu 8\nmem_mb 16384\nfree_mb 50000\nload 0.1\nrun 0\nhas_rsync 1\nhas_crsh 0\nhas_ccache 0\noffload_busy 0\n'
        exit 0 ;;
      *)
        case "$body" in *"echo @@LOCKED"*) echo @@LOCKED; exec cat > /dev/null 2>&1 ;; esac
        if [ -e "__FAIL_INFRA__" ]; then exit 255; fi
        echo "REMOTE_RAN_ON_FARBOX"
        exit 0 ;;
    esac ;;
  *"python3 - "*) cat > /dev/null; echo '[false, {}]' ;; # the copy asks what is there: nothing
  *"tar -xmf - "*) cat > /dev/null; exit 0 ;;
  *) exit 0 ;;
esac
EOS
sed -i "s|__FAIL_INFRA__|$T/fail-infra|g" "$T/spill-bin/ssh"
chmod +x "$T/spill-bin/ssh"
printf '#!/bin/sh\nexit 0\n' > "$T/spill-bin/rsync"
chmod +x "$T/spill-bin/rsync"
cat > "$T/spill-bin/ctest" <<'EOS'
#!/bin/sh
echo "LOCAL_CTEST_RAN"
exit 0
EOS
chmod +x "$T/spill-bin/ctest"

# (a) Local busy (measure holding CPU) + LOCK_AUTO_ROUTE=1 -> lock.sh build spills transparently to farbox!
CLAUDE_LOCK_DIR="$T/spill-locks" LOCK_ENGINE=python LOCK_NCPU=4 LOCK_DISK_FLOOR_GB=0 LOCK_MEASURE_REQUEUE_AFTER=0 \
    python3 "$TOOLS/lock.py" measure sh -c "touch '$T/sp-m.on'; until [ -e '$T/sp-m.go' ]; do sleep 0.05; done" & spm=$!
wait_for "[ -e '$T/sp-m.on' ]"
out=$(PATH="$T/spill-bin:$PATH" CLAUDE_LOCK_DIR="$T/spill-locks" LOCK_ENGINE=python LOCK_NCPU=4 LOCK_DISK_FLOOR_GB=0 \
    LOCK_AUTO_ROUTE=1 SHARED_TEST_HOSTS="$T/spill-hosts.json" \
    bash "$TOOLS/lock.sh" build ctest --test-dir "$T/spill-bld" -R '^ctil_value$' 2>&1); rc=$?
check "lock.sh build transparently delegates to lock.py auto-spill when local is busy" \
    '[ $rc = 0 ] && has "auto-routing ctest to farbox" "$out" && has "REMOTE_RAN_ON_FARBOX" "$out"'

# (b) LOCK_LOCAL=1, LOCK_NO_AUTO_SPILL=1, LOCK_REMOTE=local, XSPE_ACCEPT=ON, LOCK_SH_FROM_PY=1 stay local (no recursion)
touch "$T/sp-m.go"; wait "$spm"
for flag in "LOCK_LOCAL=1" "LOCK_NO_AUTO_SPILL=1" "LOCK_REMOTE=local" "XSPE_ACCEPT=ON" "LOCK_SH_FROM_PY=1"; do
    out=$(eval "$flag" PATH="\$T/spill-bin:\$PATH" CLAUDE_LOCK_DIR="\$T/spill-locks" LOCK_NCPU=4 LOCK_DISK_FLOOR_GB=0 \
        SHARED_TEST_HOSTS="\$T/spill-hosts.json" \
        bash "\$TOOLS/lock.sh" build ctest --test-dir "\$T/spill-bld" -R '^ctil_value$' 2>&1); rc=$?
    check "lock.sh build stays local with $flag (no auto-spill, no recursion)" \
        '[ $rc = 0 ] && has "LOCAL_CTEST_RAN" "$out" && ! has "auto-routing" "$out"'
done

# (c) Remote infrastructure failure (ssh exit 255) falls back cleanly to local lock.sh build
touch "$T/fail-infra"
out=$(PATH="$T/spill-bin:$PATH" CLAUDE_LOCK_DIR="$T/spill-locks" LOCK_ENGINE=python LOCK_NCPU=4 LOCK_DISK_FLOOR_GB=0 \
    LOCK_AUTO_ROUTE=1 SHARED_TEST_HOSTS="$T/spill-hosts.json" LOCK_PROC_STAT="$T/spill-stat" \
    bash -c "printf 'procs_running 99\n' > '$T/spill-stat'; bash '$TOOLS/lock.sh' build ctest --test-dir '$T/spill-bld' -R '^ctil_value$'" 2>&1); rc=$?
check "remote infra failure (exit 255) gracefully falls back to local build" \
    '[ $rc = 0 ] && has "falling back to local" "$out" && has "LOCAL_CTEST_RAN" "$out"'

# 16. Smart measurement planner & runner (lock.py measure / measure-plan / lock.sh measure)
out=$(python3 - "$TOOLS/lock.py" "$T" <<'PY' 2>&1
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location('lk', sys.argv[1])
lk = importlib.util.module_from_spec(spec); spec.loader.exec_module(lk)
tmp = sys.argv[2]
bad = []
def ok(name, cond):
    print(('ok   ' if cond else 'FAIL ') + name)
    if not cond: bad.append(name)

# (a) parse_measure_args defaults, flags, and unknown-flag refusal
o1, c1 = lk.parse_measure_args(['--multi', '--runs', '4', '--repeat', '--adaptive', '--max-runs', '5', '--budget-sec', '120', '--json', '--', 'echo', 'hi'])
ok('parse_measure_args parses all measure options cleanly',
   o1['multi'] and o1['runs'] == 4 and o1['repeat'] and o1['adaptive'] and o1['max_runs'] == 5 and o1['budget_sec'] == 120.0 and o1['as_json'] and c1 == ['echo', 'hi'])
try:
    lk.parse_measure_args(['--unknown-flag', 'true'])
    ok('parse_measure_args refuses unknown flag', False)
except lk.Refused as e:
    ok('parse_measure_args refuses unknown flag with exit-2 contract', 'no option goes after the mode' in str(e))

# (b) classify_measure_cmd: GPU/perf/adb/scratch/local-bin stay local; ctil/ctest offloadable
mock_src = os.path.join(tmp, 'spill-src')
mock_bld = os.path.join(tmp, 'spill-bld')
os.makedirs(os.path.join(mock_src, 'src'), exist_ok=True)
open(os.path.join(mock_src, 'src', 'b.lisp'), 'w').write('()\n')
m_gpu = lk.classify_measure_cmd(['amberlith', '--fps-limit=0'], cwd=tmp)
m_perf = lk.classify_measure_cmd(['perf', 'stat', 'ctest', '--test-dir', mock_bld, '-R', '^a$'], cwd=tmp)
m_adb = lk.classify_measure_cmd(['adb', 'shell', 'true'], cwd=tmp)
m_disp = lk.classify_measure_cmd(['env', 'DISPLAY=:0', 'ctest', '--test-dir', mock_bld, '-R', '^a$'], cwd=tmp)
m_ctil = lk.classify_measure_cmd(['ctil', '--eval', 'src/b.lisp'], cwd=mock_src)
m_ctest = lk.classify_measure_cmd(['ctest', '--test-dir', mock_bld, '-R', '^bench_a$'], cwd=tmp)
ok('classify_measure_cmd keeps GPU/perf/adb/DISPLAY local and marks portable ctil/ctest multi-capable',
   not m_gpu['offloadable'] and not m_perf['offloadable'] and not m_adb['offloadable'] and not m_disp['offloadable']
   and m_ctil['offloadable'] and m_ctil['multi_capable'] and m_ctil['kind'] == 'ctil'
   and m_ctest['offloadable'] and m_ctest['multi_capable'] and m_ctest['kind'] == 'ctest')

# (c) plan_measure: single-host auto, local-only, multi-system distinct architectures, --hosts all, explicit list
loc_free = lk.score_local_host('cpu free | gpu free', 12, 0.5, {'cap': 12, 'speed': 1.0})
loc_busy = lk.score_local_host('cpu bench x | gpu free', 12, 1.0, {'cap': 12, 'speed': 1.0})
rems = [
    lk.score_remote_host('devola', {'cap': 8, 'speed': 0.9}, {'ok': True, 'probe': {'os': 'freebsd', 'ncpu': 8, 'load': 0.2, 'free_mb': 80000}}),
    lk.score_remote_host('popola', {'cap': 4, 'speed': 0.5}, {'ok': True, 'probe': {'os': 'linux', 'ncpu': 4, 'load': 0.1, 'free_mb': 7800}}),
    lk.score_remote_host('zero', {'cap': 2, 'speed': 0.45}, {'ok': True, 'probe': {'os': 'linux', 'ncpu': 4, 'load': 0.0, 'free_mb': 50000}}),
    lk.score_remote_host('poco', {'cap': 8, 'speed': 1.1}, {'ok': True, 'probe': {'os': 'android-arm64', 'ncpu': 8, 'load': 0.0, 'free_mb': 40000}}),
]
base_opts, _ = lk.parse_measure_args([])
p_idle = lk.plan_measure(base_opts, loc_free, rems, m_ctest)
p_busy = lk.plan_measure(base_opts, loc_busy, rems, m_ctest)
p_gpu_m = lk.plan_measure(dict(base_opts, multi=True), loc_busy, rems, m_gpu)
p_multi_ctil = lk.plan_measure(dict(base_opts, multi=True), loc_free, rems, m_ctil)
p_all_ctest = lk.plan_measure(dict(base_opts, multi=True, hosts='all'), loc_free, rems, m_ctest)
p_exp = lk.plan_measure(dict(base_opts, multi=True, hosts='local,devola'), loc_free, rems, m_ctest)
ok('plan_measure: single-host prefers free local, spills blocked local to devola, keeps GPU local',
   p_idle['hosts'] == ['local'] and p_idle['runs'] == 3
   and p_busy['hosts'] == ['devola']
   and p_gpu_m['hosts'] == ['local'] and not p_gpu_m['multi'])
ok('plan_measure: --multi picks distinct architectures (linux/x86_64, android/arm64, freebsd/x86_64) & --hosts all skips poco for ctest',
   p_multi_ctil['hosts'] == ['local', 'poco', 'devola'] and p_multi_ctil['multi']
   and 'poco' not in p_all_ctest['hosts'] and set(p_all_ctest['hosts']) == {'local', 'devola', 'popola', 'zero'}
   and p_exp['hosts'] == ['local', 'devola'])

# (d) Automatic run-count calculation (default 3, adaptive fast/noisy vs slow/stable, budget cap)
ok('decide_next_measure_run: default strictly caps at 3 runs',
   lk.decide_next_measure_run([1.0, 1.0], 3, False)[0] is True
   and lk.decide_next_measure_run([1.0, 1.0, 1.0], 3, False)[0] is False)
ok('decide_next_measure_run: adaptive extends fast noisy (<10s, CV>5%) up to max_runs=5, caps slow (>=30s) & stable (CV<=5%) at 3',
   lk.decide_next_measure_run([1.0, 1.6, 0.8], 3, True, max_runs=5)[0] is True
   and lk.decide_next_measure_run([1.0, 1.6, 0.8, 1.2, 0.9], 3, True, max_runs=5)[0] is False
   and lk.decide_next_measure_run([35.0, 48.0, 31.0], 3, True, max_runs=5)[0] is False
   and lk.decide_next_measure_run([1.00, 1.01, 0.99], 3, True, max_runs=5)[0] is False)
ok('decide_next_measure_run: budget_sec stops >10min cold run after 1 run',
   lk.decide_next_measure_run([650.0], 3, False, budget_sec=900.0)[0] is False)

sys.exit(1 if bad else 0)
PY
)
echo "$out"
grep -q "^FAIL " <<<"$out" && fail=1

# (e) CLI measure-plan --json + --repeat stats + LOCK_MEASURE_RUNS + {runs} + lock.sh measure delegation + multi-host
out=$(CLAUDE_LOCK_DIR="$T/locks" LOCK_ENGINE=python LOCK_NCPU=4 LOCK_DISK_FLOOR_GB=0 LOCK_LOCAL=1 \
    python3 "$TOOLS/lock.py" measure-plan --json echo hi 2>&1); rc=$?
check "lock.py measure-plan --json outputs valid plan with default 3 runs" \
    '[ $rc = 0 ] && python3 -c "import json,sys; d=json.loads(sys.argv[1]); assert d[\"hosts\"]==[\"local\"] and d[\"runs\"]==3" "$out"'

out=$(CLAUDE_LOCK_DIR="$T/locks" LOCK_ENGINE=python LOCK_NCPU=4 LOCK_DISK_FLOOR_GB=0 LOCK_LOCAL=1 \
    python3 "$TOOLS/lock.py" measure --repeat --json -- sh -c 'test "$LOCK_MEASURE_RUNS" = "3" && echo "{runs}" >/dev/null && sleep 0.01' 2>/dev/null); rc=$?
check "lock.py measure --repeat --json runs 3 times under exclusive lock with LOCK_MEASURE_RUNS=3 and stats" \
    '[ $rc = 0 ] && python3 -c "import json,sys; d=json.loads(sys.argv[1]); r=d[\"results\"][0]; assert r[\"runs\"]==3 and r[\"rc\"]==0 and r[\"median_s\"]>0 and len(r[\"durations_s\"])==3" "$out"'

out=$(CLAUDE_LOCK_DIR="$T/locks" LOCK_NCPU=4 LOCK_DISK_FLOOR_GB=0 LOAD_MAX=1000 \
    bash "$TOOLS/lock.sh" measure sh -c 'echo "RUNS=$LOCK_MEASURE_RUNS"' 2>&1); rc=$?
check "lock.sh measure exports LOCK_MEASURE_RUNS=3 natively" '[ $rc = 0 ] && has "RUNS=3" "$out"'

out=$(CLAUDE_LOCK_DIR="$T/locks" LOCK_ENGINE=python LOCK_NCPU=4 LOCK_DISK_FLOOR_GB=0 LOCK_LOCAL=1 \
    bash "$TOOLS/lock.sh" measure --runs 2 --repeat --json -- sh -c 'test "$LOCK_MEASURE_RUNS" = "2" && test "{runs}" = "2"' 2>/dev/null); rc=$?
check "lock.sh measure delegates --runs/--repeat/--json transparently to lock.py" \
    '[ $rc = 0 ] && python3 -c "import json,sys; d=json.loads(sys.argv[1]); assert d[\"results\"][0][\"runs\"]==2 and d[\"results\"][0][\"rc\"]==0" "$out"'

rm -f "$T/fail-infra"
out=$(PATH="$T/spill-bin:$PATH" CLAUDE_LOCK_DIR="$T/spill-locks" LOCK_ENGINE=python LOCK_NCPU=4 LOCK_DISK_FLOOR_GB=0 \
    SHARED_TEST_HOSTS="$T/spill-hosts.json" \
    python3 "$TOOLS/lock.py" measure --hosts local,farbox --runs 2 --repeat --json -- ctest --test-dir "$T/spill-bld" -R '^ctil_value$' 2>/dev/null); rc=$?
check "lock.py measure --hosts local,farbox fans out across multiple systems and aggregates JSON" \
    '[ $rc = 0 ] && python3 -c "import json,sys; d=json.loads(sys.argv[1]); rs={r[\"host\"]:r for r in d[\"results\"]}; assert set(rs)=={\"local\",\"farbox\"} and rs[\"local\"][\"runs\"]==2 and rs[\"farbox\"][\"runs\"]==2 and rs[\"local\"][\"rc\"]==0 and rs[\"farbox\"][\"rc\"]==0" "$out"'

# 17. Automatic GitHub Actions (gh) routing: clean public commit -> shared-test.py, dirty/unpushed -> far_gh,
#     measured startup latency vs local queue wait, @@LATER backoff, and strict safety refusals.
mkdir -p "$T/gh-origin.git" "$T/gh-work" "$T/gh-bld" "$T/gh-locks" "$T/gh-bin"
git init -q --bare "$T/gh-origin.git"
git init -q "$T/gh-work"
git -C "$T/gh-work" config user.name test
git -C "$T/gh-work" config user.email test@example.invalid
git -C "$T/gh-work" config commit.gpgsign false
mkdir -p "$T/gh-work/tools/ci" "$T/gh-work/src/core"
printf '#!/usr/bin/env python3\n' > "$T/gh-work/tools/ci/run-tests.py"
printf '(defun sample () 1)\n' > "$T/gh-work/src/core/sample.lisp"
git -C "$T/gh-work" add -A
git -C "$T/gh-work" commit -q -m "initial"
git -C "$T/gh-work" remote add origin "$T/gh-origin.git"
git -C "$T/gh-work" push -q -u origin HEAD:main
git -C "$T/gh-work" fetch -q origin
GH_PUB_SHA=$(git -C "$T/gh-work" rev-parse HEAD)
printf 'CMAKE_HOME_DIRECTORY:INTERNAL=%s\nXSPE_MACHINE:STRING=ps3\n' "$T/gh-work" > "$T/gh-bld/CMakeCache.txt"

cat > "$T/gh-not-there.txt" <<'EOS'
# tests requiring physical GPU card, audio hardware, or console kit
.*_gpu_card.* needs a physical GPU card
.*_audio_hw.* needs audio hardware
kit_.* needs full console kit
EOS

cat > "$T/gh-bin/far.sh" <<'EOS'
#!/bin/sh
if [ -e "__LATER_FLAG__" ]; then
    echo "@@LATER $(($(date +%s) + 600))"
    exit 4
fi
echo "FAR_GH_DISPATCHED $*"
exit 0
EOS
sed -i "s|__LATER_FLAG__|$T/gh-later.flag|g" "$T/gh-bin/far.sh"
chmod +x "$T/gh-bin/far.sh"

cat > "$T/gh-bin/far_gh.py" <<'EOS'
#!/usr/bin/env python3
import sys
print("FAR_GH_PY", *sys.argv[1:])
EOS
chmod +x "$T/gh-bin/far_gh.py"

cat > "$T/gh-hosts.json" <<EOS
{"archive": "$T/gh-arch",
 "hosts": {
   "ws": {"repo": "$T/gh-work", "src": "$T/gh-work", "build": "$T/gh-bld", "cap": 4, "speed": 1.0, "gpu": true},
   "lanbox": {"ssh": "lanbox", "repo": "/tmp/lan/repo", "src": "/tmp/lan/src", "build": "/tmp/lan/build", "cap": 8, "speed": 1.0},
   "gh": {"github": "owner/xspe-ci", "build": "$T/gh-results", "jobs": 10, "speed": 1.0, "min_work": 60}
 }}
EOS

out=$(python3 -I - "$TOOLS/lock.py" "$T" "$GH_PUB_SHA" <<'PY' 2>&1
import importlib.util, io, json, os, subprocess, sys, time
from contextlib import redirect_stderr

spec = importlib.util.spec_from_file_location('lk', sys.argv[1])
lk = importlib.util.module_from_spec(spec); spec.loader.exec_module(lk)
tmp, pub_sha = sys.argv[2], sys.argv[3]
src = os.path.join(tmp, 'gh-work')
bld = os.path.join(tmp, 'gh-bld')
far_sh = os.path.join(tmp, 'gh-bin', 'far.sh')
far_py = os.path.join(tmp, 'gh-bin', 'far_gh.py')
rules = lk.load_gh_tests_not_there(gh_cfg={'tests_not_there': os.path.join(tmp, 'gh-not-there.txt')})
gh_cfg = {'github': 'owner/xspe-ci', 'build': os.path.join(tmp, 'gh-results'), 'jobs': 10, 'speed': 1.0}
state_file = os.path.join(tmp, 'gh-unit-state.json')
bad = []

def ok(name, cond):
    print(('ok   ' if cond else 'FAIL ') + name)
    if not cond:
        bad.append(name)

# (a) Clean public commit: ctest -R and run-tests.py route to shared-test.py <SHA> --machine ps3 --hosts gh ...
gs_clean = lk.inspect_git_worktree(src, 'owner/xspe-ci')
ok('inspect_git_worktree detects clean public commit without network',
   gs_clean['ok'] and gs_clean['sha'] == pub_sha and not gs_clean['dirty'] and gs_clean['public'])

c_ctest = lk.classify_build_cmd(['ctest', '--test-dir', bld, '-R', '^ctil_value$'], cwd=tmp)
c_rt_re = lk.classify_build_cmd(['python3', 'tools/ci/run-tests.py', '--build', bld, '-R', '^cell_spu$'], cwd=src)
c_rt_nm = lk.classify_build_cmd(['python3', 'tools/ci/run-tests.py', '--build', bld, 'test_a', 'test_b'], cwd=src)

m1, cmd1, e1 = lk.build_gh_dispatch_cmd('gh', gh_cfg, c_ctest, gs_clean)
m2, cmd2, e2 = lk.build_gh_dispatch_cmd('gh', gh_cfg, c_rt_re, gs_clean)
m3, cmd3, e3 = lk.build_gh_dispatch_cmd('gh', gh_cfg, c_rt_nm, gs_clean)
ok('clean public commit ctest -R translates to shared-test.py SHA --machine ps3 --hosts gh -R',
   e1 is None and m1 == 'shared-test' and cmd1[1].endswith('shared-test.py')
   and cmd1[2:] == [pub_sha, '--machine', 'ps3', '--hosts', 'gh', '-R', '^ctil_value$'])
ok('clean public commit run-tests.py (-R and explicit names) translates to shared-test.py --hosts gh',
   e2 is None and m2 == 'shared-test' and cmd2[2:] == [pub_sha, '--machine', 'ps3', '--hosts', 'gh', '-R', '^cell_spu$']
   and e3 is None and m3 == 'shared-test' and cmd3[2:] == [pub_sha, '--machine', 'ps3', '--hosts', 'gh', 'test_a', 'test_b'])

# (b) Dirty worktree & unpushed commit translate to far_gh (both far.sh and far_gh.py)
sample_p = os.path.join(src, 'src', 'core', 'sample.lisp')
orig_sample = open(sample_p).read()
open(sample_p, 'w').write(orig_sample + '; local edit\n')
try:
    gs_dirty = lk.inspect_git_worktree(src, 'owner/xspe-ci')
    md1, dcmd1, de1 = lk.build_gh_dispatch_cmd('gh', gh_cfg, c_ctest, gs_dirty, far_gh_path=far_sh)
    md2, dcmd2, de2 = lk.build_gh_dispatch_cmd('gh', gh_cfg, c_ctest, gs_dirty, far_gh_path=far_py)
    md3, dcmd3, de3 = lk.build_gh_dispatch_cmd('gh', gh_cfg, c_rt_nm, gs_dirty, far_gh_path=far_sh)
    ok('dirty worktree routes via far_gh (far.sh --host gh and far_gh.py)',
       gs_dirty['dirty'] and de1 is None and md1 == 'far_gh'
       and dcmd1 == [far_sh, '--host', 'gh', '-C', src, '--repo', 'owner/xspe-ci', '--tests', '^ctil_value$', '--machine', 'ps3']
       and de2 is None and md2 == 'far_gh' and '--host' not in dcmd2
       and dcmd2[1:] == [far_py, '-C', src, '--repo', 'owner/xspe-ci', '--tests', '^ctil_value$', '--machine', 'ps3']
       and de3 is None and md3 == 'far_gh' and '^(?:test_a|test_b)$' in dcmd3)

    # Dirty-tree safety refusals: binary file, key/dump file, oversized file, home-path leak
    bin_f = os.path.join(src, 'untracked.dat')
    open(bin_f, 'wb').write(b'\x00\x01\x02\x03')
    gs_bin = lk.inspect_git_worktree(src, 'owner/xspe-ci')
    ok_bin, why_bin = lk.check_gh_safety('build', ['ctest', '--test-dir', bld, '-R', '^ctil_value$'], c_ctest, gh_cfg, git_state=gs_bin, tests_not_there_rules=rules)
    os.unlink(bin_f)

    key_f = os.path.join(src, 'prod.keys')
    open(key_f, 'w').write('secret=1\n')
    gs_key = lk.inspect_git_worktree(src, 'owner/xspe-ci')
    ok_key, why_key = lk.check_gh_safety('build', ['ctest', '--test-dir', bld, '-R', '^ctil_value$'], c_ctest, gh_cfg, git_state=gs_key, tests_not_there_rules=rules)
    os.unlink(key_f)

    big_f = os.path.join(src, 'huge.txt')
    open(big_f, 'w').write('a' * (lk.GH_MAX_DIRTY_FILE_BYTES + 100))
    gs_big = lk.inspect_git_worktree(src, 'owner/xspe-ci')
    ok_big, why_big = lk.check_gh_safety('build', ['ctest', '--test-dir', bld, '-R', '^ctil_value$'], c_ctest, gh_cfg, git_state=gs_big, tests_not_there_rules=rules)
    os.unlink(big_f)

    leak_f = os.path.join(src, 'leak.txt')
    open(leak_f, 'w').write('path=' + os.path.expanduser('~') + '/secret\n')
    gs_leak = lk.inspect_git_worktree(src, 'owner/xspe-ci')
    ok_leak, why_leak = lk.check_gh_safety('build', ['ctest', '--test-dir', bld, '-R', '^ctil_value$'], c_ctest, gh_cfg, git_state=gs_leak, tests_not_there_rules=rules)
    os.unlink(leak_f)

    ok('dirty-tree safety refuses binary, key/dump, oversized (>400KB), and home-path leaking files',
       not ok_bin and 'binary' in why_bin
       and not ok_key and 'forbidden' in why_key
       and not ok_big and 'safe source-patch limit' in why_big
       and not ok_leak and 'home path' in why_leak)
finally:
    open(sample_p, 'w').write(orig_sample)

# (c) Measured gh startup latency vs observed local queue wait & LAN preference (NO hardcoded score)
s0, n0, src0 = lk.measure_gh_startup_s(path=state_file, far_state_dir=os.path.join(tmp, 'no-far'))
buf = io.StringIO()
with redirect_stderr(buf):
    row_fb = lk.score_gh_host('gh', gh_cfg, 'build', ['ctest', '--test-dir', bld, '-R', '^ctil_value$'],
                              c_ctest, local_wait_s=180.0, git_state=gs_clean, tests_not_there_rules=rules,
                              state_path=state_file, far_state_dir=os.path.join(tmp, 'no-far'))
ok('0 recorded runs uses logged fallback latency',
   src0 == 'fallback' and n0 == 0 and s0 == lk.GH_STARTUP_FALLBACK_S
   and 'using fallback' in buf.getvalue() and row_fb['eligible'])

# Record measured runs (40s, 50s, 60s -> median 50.0s)
for s_val in (40.0, 50.0, 60.0):
    lk.record_gh_run(s_val, s_val + 20.0, 'shared-test', 0, path=state_file)
sm, nm, srcm = lk.measure_gh_startup_s(path=state_file, far_state_dir=os.path.join(tmp, 'no-far'))
ok('measure_gh_startup_s computes median of recorded runs (50.0s)',
   srcm == 'measured' and nm == 3 and sm == 50.0)

# Compare local vs LAN vs gh using measured 50s startup:
loc_free = lk.score_local_host('cpu free | gpu free', 4, 0.2, {'cap': 4, 'speed': 1.0})
loc_free['queue_wait_s'] = 0.0
loc_short_wait = lk.score_local_host('cpu bench x | gpu free', 4, 1.0, {'cap': 4, 'speed': 1.0})
loc_short_wait['queue_wait_s'] = 25.0
loc_long_wait = lk.score_local_host('cpu bench x | gpu free', 4, 1.0, {'cap': 4, 'speed': 1.0})
loc_long_wait['queue_wait_s'] = 120.0

lan_free = lk.score_remote_host('lanbox', {'cap': 8, 'speed': 1.0}, {'ok': True, 'probe': {'os': 'linux', 'ncpu': 8, 'load': 0.2, 'free_mb': 50000}})
lan_busy = lk.score_remote_host('lanbox', {'cap': 8, 'speed': 1.0}, {'ok': True, 'probe': {'os': 'linux', 'ncpu': 8, 'load': 1.0, 'free_mb': 50000, 'offload_busy': True}})

gh_row_0 = lk.score_gh_host('gh', gh_cfg, 'build', ['ctest', '--test-dir', bld, '-R', '^ctil_value$'],
                            c_ctest, local_wait_s=0.0, git_state=gs_clean, tests_not_there_rules=rules, state_path=state_file)
gh_row_25 = lk.score_gh_host('gh', gh_cfg, 'build', ['ctest', '--test-dir', bld, '-R', '^ctil_value$'],
                             c_ctest, local_wait_s=25.0, git_state=gs_clean, tests_not_there_rules=rules, state_path=state_file)
gh_row_120 = lk.score_gh_host('gh', gh_cfg, 'build', ['ctest', '--test-dir', bld, '-R', '^ctil_value$'],
                              c_ctest, local_wait_s=120.0, git_state=gs_clean, tests_not_there_rules=rules, state_path=state_file)

ch1, _, _ = lk.choose_optimal_host(loc_free, [lan_busy, gh_row_0], c_ctest)
ch2, _, _ = lk.choose_optimal_host(loc_long_wait, [lan_free, gh_row_120], c_ctest)
ch3, why3, _ = lk.choose_optimal_host(loc_short_wait, [lan_busy, gh_row_25], c_ctest)
ch4, why4, _ = lk.choose_optimal_host(loc_long_wait, [lan_busy, gh_row_120], c_ctest)
ok('scoring: prefers local when free, LAN when free, local when local_wait(25s) < gh_startup(50s), gh when local_wait(120s) >= gh_startup(50s)',
   ch1 == 'local' and ch2 == 'lanbox'
   and ch3 == 'local' and '25s < gh startup 50s' in why3
   and ch4 == 'gh' and '120s >= gh startup 50s' in why4)

# Span parser & local queue wait estimator
ok('_parse_span_s handles lock.py and lock.sh duration formats',
   lk._parse_span_s('45s') == 45.0 and lk._parse_span_s('3m12s') == 192.0
   and lk._parse_span_s('45 s') == 45.0 and lk._parse_span_s('12 min') == 720.0
   and lk._parse_span_s('2 h 05 min') == 7500.0)
w_est, _ = lk.estimate_local_queue_wait(
    {'blocked': True, 'free': 0.0, 'load': 4.0, 'cap': 4, 'line': 'cpu bench x | gpu free'},
    lock_entries=[{'holds': {'cpu': 'exclusive'}, 'waiting_for': '', 'slot': 0, 'age_s': 140.0}])
ok('estimate_local_queue_wait derives wait from observed live holder age', w_est == 140.0)

# (d) @@LATER protocol parsing & backoff suppression
future_ts = int(time.time()) + 600
ok('parse_gh_later_from_text parses @@LATER epoch and shared-test HH:MM:SS',
   lk.parse_gh_later_from_text('log\n@@LATER %d\n' % future_ts) == float(future_ts)
   and lk.parse_gh_later_from_text('gh b1: GitHub takes no request till 23:59:59: 2 tests') is not None)

later_state = os.path.join(tmp, 'gh-later-state.json')
lk.record_gh_run(30.0, 40.0, 'shared-test', 0, path=later_state)
lk.record_gh_later(future_ts, 'rate limit', path=later_state)
gh_backoff = lk.score_gh_host('gh', gh_cfg, 'build', ['ctest', '--test-dir', bld, '-R', '^ctil_value$'],
                              c_ctest, local_wait_s=300.0, git_state=gs_clean, tests_not_there_rules=rules, state_path=later_state)
ch_bo, why_bo, _ = lk.choose_optimal_host(loc_long_wait, [lan_busy, gh_backoff], c_ctest)
ok('@@LATER backoff suppresses gh even when local queue wait is high',
   not gh_backoff['eligible'] and 'backoff(@@LATER' in gh_backoff['status']
   and ch_bo == 'local' and '@@LATER' in why_bo)

# (e) Strict safety refusals: forbidden modes, private/dump/key/firmware/XDG_DATA_HOME/Arquivo, tests-not-there
for fmode in ('gpu', 'gpu-shared', 'gpu-measure', 'device', 'device-shared', 'measure', 'play'):
    allowed, why = lk.check_gh_safety(fmode, ['ctest', '--test-dir', bld, '-R', '^ctil_value$'], c_ctest, gh_cfg, git_state=gs_clean, tests_not_there_rules=rules)
    ok('safety refuses mode %s' % fmode, not allowed and fmode in why)

refusal_cases = [
    ('~/Arquivo path', ['ctest', '--test-dir', bld, '-R', '^ctil_value$', '~/Arquivo/dump.iso'], c_ctest),
    ('XDG_DATA_HOME env', ['ctest', '--test-dir', bld, '-R', '^ctil_value$'], dict(c_ctest, extra_env={'XDG_DATA_HOME': '/var/data'})),
    ('.nsp image', ['ctest', '--test-dir', bld, '-R', '^ctil_value$', '/data/title.nsp'], c_ctest),
    ('.xci image', ['ctest', '--test-dir', bld, '-R', '^ctil_value$', '/data/cart.xci'], c_ctest),
    ('.pkg image', ['ctest', '--test-dir', bld, '-R', '^ctil_value$', '/data/update.pkg'], c_ctest),
    ('.rvz image', ['ctest', '--test-dir', bld, '-R', '^ctil_value$', '/data/disc.rvz'], c_ctest),
    ('.chd image', ['ctest', '--test-dir', bld, '-R', '^ctil_value$', '/data/disc.chd'], c_ctest),
    ('external .bin', ['ctest', '--test-dir', bld, '-R', '^ctil_value$', '/data/bios.bin'], c_ctest),
    ('external .elf', ['ctest', '--test-dir', bld, '-R', '^ctil_value$', '/data/boot.elf'], c_ctest),
    ('external .self', ['ctest', '--test-dir', bld, '-R', '^ctil_value$', '/data/eboot.self'], c_ctest),
    ('firmware PUP', ['ctest', '--test-dir', bld, '-R', '^ctil_value$', '/data/firmware/PS3UPDAT.PUP'], c_ctest),
    ('prod.keys', ['ctest', '--test-dir', bld, '-R', '^ctil_value$', '/data/prod.keys'], c_ctest),
]
for label, rcmd, rinfo in refusal_cases:
    buf = io.StringIO()
    with redirect_stderr(buf):
        rrow = lk.score_gh_host('gh', gh_cfg, 'build', rcmd, rinfo, local_wait_s=300.0,
                                git_state=gs_clean, tests_not_there_rules=rules, state_path=state_file)
    ok('safety refuses %s and logs gh skipped:' % label,
       not rrow['eligible'] and 'gh skipped:' in buf.getvalue())

c_tnt_rt = lk.classify_build_cmd(['python3', 'tools/ci/run-tests.py', '--build', bld, 'ps3_gpu_card_smoke'], cwd=src)
c_tnt_ct = lk.classify_build_cmd(['ctest', '--test-dir', bld, '-R', '^kit_ps3_smoke$'], cwd=tmp)
ok_tnt1, why_tnt1 = lk.check_gh_safety('build', ['python3', 'tools/ci/run-tests.py', '--build', bld, 'ps3_gpu_card_smoke'], c_tnt_rt, gh_cfg, git_state=gs_clean, tests_not_there_rules=rules)
ok_tnt2, why_tnt2 = lk.check_gh_safety('build', ['ctest', '--test-dir', bld, '-R', '^kit_ps3_smoke$'], c_tnt_ct, gh_cfg, git_state=gs_clean, tests_not_there_rules=rules)
ok('safety refuses tests-not-there (GPU card & kit tests)',
   not ok_tnt1 and 'tests-not-there' in why_tnt1 and 'GPU card' in why_tnt1
   and not ok_tnt2 and 'tests-not-there' in why_tnt2 and 'console kit' in why_tnt2)

sys.exit(1 if bad else 0)
PY
)
echo "$out"
grep -q "^FAIL " <<<"$out" && fail=1

# (f) End-to-end CLI tests: route table, dirty auto-route -> far_gh + measured recording,
#     @@LATER fallback -> local + subsequent suppression, and CLI safety refusals.
# Make lanbox ssh fail fast so only local & gh compete; hold local exclusive measure aged 180s
cat > "$T/gh-bin/ssh" <<'EOS'
#!/bin/sh
exit 255
EOS
chmod +x "$T/gh-bin/ssh"
cat > "$T/gh-bin/ctest" <<'EOS'
#!/bin/sh
echo "LOCAL_CTEST_FALLBACK_RAN"
exit 0
EOS
chmod +x "$T/gh-bin/ctest"

# Seed a measured gh startup of 40s in $T/gh-locks/gh-route.json
python3 -c "
import json, time
json.dump({'runs': [{'ts': time.time(), 'mode': 'far_gh', 'startup_s': 40.0, 'total_s': 60.0, 'rc': 0}], 'later_until': 0.0, 'later_reason': ''}, open('$T/gh-locks/gh-route.json', 'w'))
"

# Start an exclusive local measure and age its py-state timestamp by 180s (> 40s measured gh startup)
CLAUDE_LOCK_DIR="$T/gh-locks" LOCK_ENGINE=python LOCK_NCPU=4 LOCK_DISK_FLOOR_GB=0 LOCK_MEASURE_REQUEUE_AFTER=0 \
    python3 "$TOOLS/lock.py" measure sh -c "touch '$T/gh-m.on'; until [ -e '$T/gh-m.go' ]; do sleep 0.05; done" & ghm=$!
wait_for "[ -e '$T/gh-m.on' ]"
python3 -c "
import glob, json, time
for p in glob.glob('$T/gh-locks/py-state/*.json'):
    d = json.load(open(p))
    d['asked'] = time.time() - 180.0
    json.dump(d, open(p, 'w'))
"

# Clean public commit -> lock.py route chooses gh via shared-test
out=$(PATH="$T/gh-bin:$PATH" CLAUDE_LOCK_DIR="$T/gh-locks" LOCK_ENGINE=python LOCK_NCPU=4 LOCK_DISK_FLOOR_GB=0 \
    SHARED_TEST_HOSTS="$T/gh-hosts.json" LOCK_GH_TESTS_NOT_THERE="$T/gh-not-there.txt" \
    python3 "$TOOLS/lock.py" route ctest --test-dir "$T/gh-bld" -R '^ctil_value$' 2>&1); rc=$?
check "CLI route chooses gh via shared-test on clean public commit when local wait (180s) >= measured gh startup (40s)" \
    '[ $rc = 0 ] && has "decision: gh" "$out" && has "via shared-test" "$out"'

# Dirty worktree -> lock.py build auto-routes to far_gh and records measured run
printf '; dirty edit\n' >> "$T/gh-work/src/core/sample.lisp"
out=$(PATH="$T/gh-bin:$PATH" CLAUDE_LOCK_DIR="$T/gh-locks" LOCK_ENGINE=python LOCK_NCPU=4 LOCK_DISK_FLOOR_GB=0 \
    SHARED_TEST_HOSTS="$T/gh-hosts.json" LOCK_FAR_GH="$T/gh-bin/far.sh" LOCK_GH_TESTS_NOT_THERE="$T/gh-not-there.txt" \
    python3 "$TOOLS/lock.py" build ctest --test-dir "$T/gh-bld" -R '^ctil_value$' 2>&1); rc=$?
check "CLI build auto-routes dirty worktree to far_gh and records latency sample" \
    '[ $rc = 0 ] && has "auto-routing ctest to gh" "$out" && has "FAR_GH_DISPATCHED --host gh -C" "$out" && python3 -c "import json; d=json.load(open(\"$T/gh-locks/gh-route.json\")); assert len(d[\"runs\"])==2"'

# @@LATER from far_gh -> persists backoff, falls back to local ctest, and subsequent route suppresses gh
touch "$T/gh-later.flag"
touch "$T/gh-m.go"; wait "$ghm"
# Re-block local briefly via measure aged 180s, then release once far_gh returns @@LATER so local fallback completes
CLAUDE_LOCK_DIR="$T/gh-locks" LOCK_ENGINE=python LOCK_NCPU=4 LOCK_DISK_FLOOR_GB=0 LOCK_MEASURE_REQUEUE_AFTER=0 \
    python3 "$TOOLS/lock.py" measure sh -c "touch '$T/gh-m2.on'; sleep 1.2" & ghm2=$!
wait_for "[ -e '$T/gh-m2.on' ]"
python3 -c "
import glob, json, time
for p in glob.glob('$T/gh-locks/py-state/*.json'):
    d = json.load(open(p))
    d['asked'] = time.time() - 180.0
    json.dump(d, open(p, 'w'))
"
out=$(PATH="$T/gh-bin:$PATH" CLAUDE_LOCK_DIR="$T/gh-locks" LOCK_ENGINE=python LOCK_NCPU=4 LOCK_DISK_FLOOR_GB=0 \
    SHARED_TEST_HOSTS="$T/gh-hosts.json" LOCK_FAR_GH="$T/gh-bin/far.sh" LOCK_GH_TESTS_NOT_THERE="$T/gh-not-there.txt" \
    python3 "$TOOLS/lock.py" build ctest --test-dir "$T/gh-bld" -R '^ctil_value$' 2>&1); rc=$?
wait "$ghm2" 2>/dev/null || true
check "CLI build records @@LATER backoff on exit 4 and falls back cleanly to local ctest" \
    '[ $rc = 0 ] && has "reported @@LATER backoff" "$out" && has "falling back to local" "$out" && has "LOCAL_CTEST_FALLBACK_RAN" "$out"'

out=$(PATH="$T/gh-bin:$PATH" CLAUDE_LOCK_DIR="$T/gh-locks" LOCK_ENGINE=python LOCK_NCPU=4 LOCK_DISK_FLOOR_GB=0 \
    SHARED_TEST_HOSTS="$T/gh-hosts.json" LOCK_FAR_GH="$T/gh-bin/far.sh" LOCK_GH_TESTS_NOT_THERE="$T/gh-not-there.txt" \
    python3 "$TOOLS/lock.py" route ctest --test-dir "$T/gh-bld" -R '^ctil_value$' 2>&1); rc=$?
check "CLI route suppresses gh while @@LATER backoff is active" \
    '[ $rc = 0 ] && has "backoff(@@LATER" "$out" && has "decision: local" "$out"'

# Clear backoff and verify CLI --host gh strict safety refusals (gpu, measure, private file)
rm -f "$T/gh-later.flag" "$T/gh-locks/gh-route.json"
out=$(CLAUDE_LOCK_DIR="$T/gh-locks" LOCK_ENGINE=python LOCK_NCPU=4 LOCK_DISK_FLOOR_GB=0 \
    SHARED_TEST_HOSTS="$T/gh-hosts.json" \
    python3 "$TOOLS/lock.py" --host gh gpu true 2>&1); rc=$?
check "CLI --host gh gpu is strictly refused with exit 2 and gh skipped reason" \
    '[ $rc = 2 ] && has "gh skipped:" "$out" && has "gpu" "$out"'

out=$(CLAUDE_LOCK_DIR="$T/gh-locks" LOCK_ENGINE=python LOCK_NCPU=4 LOCK_DISK_FLOOR_GB=0 \
    SHARED_TEST_HOSTS="$T/gh-hosts.json" \
    python3 "$TOOLS/lock.py" measure --host gh true 2>&1); rc=$?
check "CLI measure --host gh is strictly refused with exit 2 and gh skipped reason" \
    '[ $rc = 2 ] && has "gh skipped:" "$out" && has "measure" "$out"'

out=$(CLAUDE_LOCK_DIR="$T/gh-locks" LOCK_ENGINE=python LOCK_NCPU=4 LOCK_DISK_FLOOR_GB=0 \
    SHARED_TEST_HOSTS="$T/gh-hosts.json" LOCK_FAR_GH="$T/gh-bin/far.sh" \
    python3 "$TOOLS/lock.py" --host gh build ctest --test-dir "$T/gh-bld" -R '^ctil_value$' ~/Arquivo/dump.iso 2>&1); rc=$?
check "CLI --host gh build with ~/Arquivo/dump.iso is strictly refused with exit 2 and gh skipped reason" \
    '[ $rc = 2 ] && has "gh skipped:" "$out"'

git -C "$T/gh-work" checkout -q -- src/core/sample.lisp

[ "$fail" = 0 ] && echo "test-lock-py: all ok" || { echo "test-lock-py: FAILED"; exit 1; }
