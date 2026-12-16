#!/bin/bash
# Gate test of tools/shared-test.py: the scheduler's pure parts (units from fixtures, the capability filter, the pull,
# the expected assignment, the parsers of cost data, JUnit, the load probe and lock.sh line), then whole runs on one
# local host with a fake xspe (git repo, cmake, ctest, run-tests.py) and a fake lock.sh: a failure, a timeout, a
# fixture kept in one batch, a RUN_SERIAL test under gpu-shared, past times read back, and the refusals.
set -u
export LC_ALL=C.UTF-8
TOOLS=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
T=$(mktemp -d)
trap '[ -n "${KEEP:-}" ] || rm -rf "$T"' EXIT
fail=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; echo "${out:-}" | sed 's/^/     | /' | head -30; fail=1; fi; }
has() { grep -qF -- "$1" <<<"$2"; }

# ---- the pure parts
out=$(python3 -I - "$TOOLS/shared-test.py" <<'PY' 2>&1
import importlib.util, sys
spec = importlib.util.spec_from_file_location('st', sys.argv[1])
st = importlib.util.module_from_spec(spec); spec.loader.exec_module(st)
bad = []
def ok(name, cond):
    print(('ok   ' if cond else 'FAIL ') + name)
    if not cond: bad.append(name)

P = {
    'scope': {'FIXTURES_SETUP': ['gate']},
    'a': {'FIXTURES_REQUIRED': ['gate']},
    'b': {'FIXTURES_REQUIRED': ['gate']},
    's1': {'FIXTURES_SETUP': ['f1'], 'FIXTURES_REQUIRED': ['gate']},
    'c1': {'FIXTURES_CLEANUP': ['f1'], 'FIXTURES_REQUIRED': ['gate']},
    'r1': {'FIXTURES_REQUIRED': ['gate', 'f1']},
    'r2': {'FIXTURES_REQUIRED': ['gate', 'f1']},
    's2': {'FIXTURES_SETUP': ['f2'], 'FIXTURES_REQUIRED': ['gate', 'f1']},
    'r3': {'FIXTURES_REQUIRED': ['gate', 'f2']},
    'g1': {'FIXTURES_REQUIRED': ['gate'], 'RUN_SERIAL': True},
}
W = {'a': 5.0, 's1': 100.0, 'r1': 3.0, 'g1': 40.0}
u = st.group_units(P, ['a', 'b', 'r1', 'r3', 'g1'], {'gate'}, W, 10.0)
names = sorted(sorted(x.names) for x in u)
ok('a gate fixture joins nothing and adds no setup', ['a'] in names and ['b'] in names and not any('scope' in n for n in names))
ok('a fixture chain is one unit: setups, cleanup and the selected requirers, not the unselected r2',
   ['c1', 'r1', 'r3', 's1', 's2'] in names)
big = u[0]
ok('the heaviest unit first, its weight the sum (known and default)', sorted(big.names) == ['c1', 'r1', 'r3', 's1', 's2']
   and big.weight == 100 + 10 + 3 + 10 + 10 and big.known == 2)
ok('the setups lead a unit', big.names[0] in ('s1', 's2') and big.names[1] in ('s1', 's2'))
ok('selected names kept apart from setups', big.selected == ['r1', 'r3'] and big.fixtures == ['f1', 'f2'])
g = [x for x in u if x.names == ['g1']][0]
ok('a RUN_SERIAL test makes a serial unit', g.serial and not big.serial)
try:
    st.group_units(P, ['a', 'nope'], {'gate'}); ok('an unknown name is refused', False)
except st.Refused as e:
    ok('an unknown name is refused, named', 'nope' in str(e))
u2 = st.group_units(P, ['r2'], {'gate'}, {}, 10.0)
ok('one requirer alone takes its setup and cleanup', len(u2) == 1 and sorted(u2[0].names) == ['c1', 'r2', 's1'])

ws = {'name': 'ws', 'gpu': True, 'speed': 1.0, 'lanes': 4, 'registered': None}
fast = {'name': 'fast', 'gpu': False, 'speed': 0.9, 'lanes': 2, 'registered': {'a', 'b', 'c1', 'r1', 'r3', 's1', 's2'}}
slow = {'name': 'slow', 'gpu': False, 'speed': 0.25, 'lanes': 1, 'registered': None}
ok('capable: a serial unit needs a GPU host', st.capable(g, fast, 1800) != '' and st.capable(g, ws, 1800) == '')
ok('capable: a test the host does not register', 'not registered there: g1' in st.capable(g, {**fast, 'gpu': True}, 1800))
ok('capable: unknown registry (still preparing) is no reason', st.capable(big, slow, 1800) == '')
ok('capable: a test that would near the timeout at that speed', 'nears --timeout' in st.capable(big, slow, 300)
   and st.capable(big, fast, 300) == '')
big.excluded.add('fast')
ok('capable: a host that refused the unit before', st.capable(big, fast, 1800) == 'refused it before')
big.excluded.clear()

q = list(u)
H = [ws, fast, slow]
b = st.pick_batch(q, 'ws', 4, H, 1800)
ok('pull: the heaviest unit first', b and b[0] is big)
ok('pull: a batch keeps one kind (no serial beside plain)', all(not x.serial for x in b))
b = st.pick_batch(q, 'fast', 4, H, 1800)
ok('pull: a host takes only what it can run', b and all(not x.serial for x in b))
b = st.pick_batch(q, 'slow', 1, H, 1800)
ok('pull: a slow host leaves a unit that outlasts the queue and takes it twice as long as elsewhere', b and big not in b)
b = st.pick_batch(q, 'slow', 1, [{**ws, 'full': True}, {**fast, 'full': True}, slow], 1800)
ok('pull: ... but not to hosts that had no room at their last look', big in b)
tiny = [x for x in u if x.names == ['b']][0]
b = st.pick_batch([tiny, g], 'slow', 1, H, 1800, min_batch=60.0)
ok('pull: ... never a unit shorter there than --min-batch (40 s at speed 0.25, 10 s on ws)', b == [tiny])
b = st.pick_batch([big], 'slow', 1, [slow], 1800)
ok('pull: ... but takes it when no faster host can run it', b == [big])
b = st.pick_batch(q, 'ws', 4, H, 1800, kinds=(True,))
ok('pull: with room for the GPU only, only serial units', b == [g])
b = st.pick_batch(q, 'fast', 0, H, 1800)
ok('pull: no room, nothing', b == [])
many = st.group_units({'t%02d' % i: {} for i in range(40)}, ['t%02d' % i for i in range(40)], (), {}, 1.0)
b = st.pick_batch(many, 'ws', 4, [ws, fast], 1800, min_batch=5.0)
ok('pull: small units fill the lanes to room x min-batch seconds', len(b) == 20)
b = st.pick_batch(many, 'ws', 4, [ws, fast, {**fast, 'name': 'f2'}, {**fast, 'name': 'f3'}], 1800, min_batch=5.0)
ok('pull: ... and no more than the host\'s share of the queue (40 s x 4 lanes / 9.4 lanes of speed)', len(b) == 17)
b = st.pick_batch(many, 'ws', 4, [ws, fast, {**fast, 'name': 'f2'}, {**fast, 'name': 'f3'}], 1800, min_batch=30.0)
ok('pull: ... but a short queue is not cut finer than --min-batch', len(b) == 30)
def unit(n, w, mx):
    x = st.Unit(['%s_%d' % (n, i) for i in range(5)], [], [n], w, False, 5); x.max_test = mx; return x
u1, u2 = unit('big', 1800.0, 400.0), unit('next', 1500.0, 380.0)
mid = {'name': 'mid', 'gpu': False, 'speed': 0.9, 'lanes': 4, 'registered': None}
b = st.pick_batch([u1, u2], 'mid', 4, [{**ws, 'lanes': 6}, mid], 1800)
ok('pull: a host a little slower takes a big unit rather than leave it behind a busy faster one', b == [u1])

sim, left = st.simulate(list(u), [ws, fast, slow], 1800, 5.0)
placed = [x for _, _, _, bb in sim for x in bb]
ok('simulate: every unit placed once', sorted(id(x) for x in placed) == sorted(id(x) for x in u) and not left)
ok('simulate: the serial unit on the GPU host', [h for h, _, _, bb in sim if g in bb] == ['ws'])
sim, left = st.simulate(list(u), [fast, slow], 1800, 5.0)
ok('simulate: a unit no host can run is left, said', left == [g])
sim, _ = st.simulate([u1, u2], [{**ws, 'lanes': 6}, mid], 1800)
ok('simulate: two big units on two hosts at once', sorted(h for h, s0, _, _ in sim if s0 == 0) == ['mid', 'ws'])
ok('span: the heaviest test, or the work over the lanes', st.span([u1], 1.0, 6) == 400 and st.span([u1], 0.5, 2) == 1800)

ok('cost data: name runs average, up to ---', st.parse_cost_data('a 3 1.5\nb 1 20\n---\nc\n') == {'a': 1.5, 'b': 20.0})
ok('report.tsv read back', st.parse_report_tsv('test\tstatus\thost\tseconds\tbatch\na\tpass\tfar\t4.000\tb1\n')
   == [('a', 'pass', 'far', 4.0)])
ok('weights: the median of the samples', st.merge_weights({'a': [1, 9, 3]}) == {'a': 3})

J = b'''<?xml version="1.0"?><testsuite>
<testcase name="p" time="1.5" status="run"><system-out>fine</system-out></testcase>
<testcase name="f" time="2" status="fail"><failure message="Failed"/><system-out>boom</system-out></testcase>
<testcase name="t" time="30" status="fail"><failure message="Timeout"/></testcase>
<testcase name="s" time="0" status="notrun"><skipped message="SKIP_RETURN_CODE=77"/></testcase>
<testcase name="d" time="0" status="disabled"><skipped message="Disabled"/></testcase>
<testcase name="n" time="0" status="notrun"><skipped message="Fixture dependency failed"/></testcase>
</testsuite>'''
r = {x[0]: x[1] for x in st.parse_junit(J)}
ok('junit: pass, fail, timeout, skipped, disabled as skipped, notrun', r == {
    'p': 'pass', 'f': 'fail', 't': 'timeout', 's': 'skipped', 'd': 'skipped', 'n': 'notrun'})
ok('junit: a notrun says why', 'Fixture dependency failed' in [x for x in st.parse_junit(J) if x[0] == 'n'][0][3])
ok('worst of two results', st.worst('pass', 'fail') == 'fail' and st.worst('timeout', 'skipped') == 'timeout')

pr = st.parse_probe('load 3.02\nrun 3\nncpu 4\n')
ok('room: 4 CPUs, 3 busy', st.room_of(pr, 4) == 1)
ok('room: a cap below the CPUs', st.room_of(st.parse_probe('load 0.06\nrun 0\nncpu 4\n'), 2) == 2)
ok('room: a run that just ended weighs on the load, not on the processes', st.room_of(
    st.parse_probe('load 7.9\nrun 1\nncpu 8\n'), 8) == 7)
ok('room: full', st.room_of(st.parse_probe('load 8.18\nrun 9\nncpu 8\n'), 8) == 0)
try:
    st.parse_probe('load 1\n'); ok('a probe with a line missing is an error', False)
except st.HostError as e:
    ok('a probe with a line missing is an error, named', 'no run line' in str(e))
ok('lock line: builds waiting, no room', st.lock_room('cpu AO55 x s | builds 7/10 +3 | gpu free') == (False, True))
ok('lock line: slots all held', st.lock_room('cpu free | builds 10/10 | gpu free') == (False, True))
ok('lock line: a slot free, GPU held alone', st.lock_room('cpu free | builds 3/10 | gpu ps3 run x') == (True, False))
ok('lock line: GPU shared is room', st.lock_room('cpu free | builds 3/10 | gpu vk tests +1') == (True, True))
ok('lock line: nothing held', st.lock_room('cpu free | gpu free') == (True, True))
ok('names file: blanks and # comments left out', st.resolve_names(['a', '', '# x', ' b ']) == ['a', 'b'])
sys.exit(1 if bad else 0)
PY
)
rc=$?
echo "$out"
[ $rc = 0 ] || fail=1

# ---- a fake xspe and a fake machine
F=$T/fake; mkdir -p "$F/bin" "$T/area/build" "$T/archive"
cat > "$F/tests.json" <<'J'
{"kind": "ctestInfo", "tests": [
 {"name": "scope", "properties": [{"name": "FIXTURES_SETUP", "value": ["gate"]}]},
 {"name": "good1", "properties": [{"name": "FIXTURES_REQUIRED", "value": ["gate"]}]},
 {"name": "good2", "properties": [{"name": "FIXTURES_REQUIRED", "value": ["gate"]}]},
 {"name": "bad1", "properties": [{"name": "FIXTURES_REQUIRED", "value": ["gate"]}]},
 {"name": "slow1", "properties": [{"name": "FIXTURES_REQUIRED", "value": ["gate"]}]},
 {"name": "fsetup", "properties": [{"name": "FIXTURES_SETUP", "value": ["search"]}]},
 {"name": "freq1", "properties": [{"name": "FIXTURES_REQUIRED", "value": ["gate", "search"]}]},
 {"name": "freq2", "properties": [{"name": "FIXTURES_REQUIRED", "value": ["gate", "search"]}]},
 {"name": "gpu1", "properties": [{"name": "RUN_SERIAL", "value": true}]}
]}
J
cat > "$F/bin/cmake" <<'S'
#!/bin/sh
while [ $# -gt 0 ]; do [ "$1" = -B ] && B=$2; shift; done
mkdir -p "$B" && : > "$B/CMakeCache.txt" && : > "$B/CTestTestfile.cmake" && echo "-- Build files have been written to: $B"
S
cat > "$F/bin/ctest" <<'S'
#!/usr/bin/env python3
import json, os, re, sys
a = sys.argv[1:]
d = json.load(open(os.path.join(os.environ['FAKE'], 'tests.json')))
if '-R' in a:
    rx = re.compile(a[a.index('-R') + 1])
    d['tests'] = [t for t in d['tests'] if rx.search(t['name'])]
print(json.dumps(d))
S
cat > "$F/lock.sh" <<'S'
#!/bin/sh
case $1 in
  line) if [ -e "$FAKE/wsfull" ]; then echo "cpu free | builds 10/10 | gpu free"
        else echo "cpu free | builds 1/10 | gpu free"; fi ;;
  build|gpu-shared) echo "$1 $LOCK_LABEL" >> "$FAKE/lock.log"; shift; exec "$@" ;;
esac
S
# a remote host that is this machine through a fake ssh, which can die: at once (all) or on a test run (run, which
# also gives the workstation room: it has none while $FAKE/wsfull is there)
cat > "$F/bin/ssh" <<'S'
#!/bin/bash
script=$(cat)
case ${FAKE_SSH_DIES:-} in
  all) echo "ssh: connect to host far port 22: Connection refused" >&2; exit 255 ;;
  run) grep -q run-tests.py <<<"$script" && { rm -f "$FAKE/wsfull"; echo "ssh: Connection reset by far" >&2; exit 255; } ;;
esac
printf '%s\n' "$script" | sh -s
S
chmod +x "$F/bin/"* "$F/lock.sh"
R=$T/area/xspe; mkdir -p "$R/tools/ci"
cat > "$R/tools/ci/run-tests.py" <<'S'
import os, sys, types
class Refused(Exception): pass
at = types.SimpleNamespace(GATE_FIXTURES={'gate'})
def main(argv):
    b = argv[argv.index('--build') + 1]
    names = [x for x in argv if not x.startswith('-') and x != b and not x.isdigit()]
    out = os.path.join(b, 'Testing', 'run-tests'); os.makedirs(out, exist_ok=True)
    cases, bad = ['<testcase name="scope" time="0.1" status="run"/>'], 0
    for n in names:
        if n.startswith('bad'):
            cases.append('<testcase name="%s" time="2" status="fail"><failure message="Failed"/><system-out>boom in %s\nsecond line</system-out></testcase>' % (n, n)); bad += 1
        elif n.startswith('slow'):
            cases.append('<testcase name="%s" time="9" status="fail"><failure message="Timeout"/></testcase>' % n); bad += 1
        else:
            cases.append('<testcase name="%s" time="1.25" status="run"/>' % n)
    open(os.path.join(out, 'plain.xml'), 'w').write('<testsuite>%s</testsuite>' % ''.join(cases))
    open(os.path.join(os.environ['FAKE'], 'runs.log'), 'a').write(' '.join(names) + '\n')
    return 1 if bad else 0
if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
S
git -C "$R" init -q && git -C "$R" add -A && git -C "$R" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -qm fake
cat > "$T/hosts.json" <<J
{"archive": "$T/archive", "cost_data": [],
 "hosts": {"ws": {"repo": "$R", "src": "$T/area/st-src", "build": "$T/area/build/st-{machine}", "cap": 4,
                  "speed": 1.0, "gpu": true, "lock": "$F/lock.sh", "configure": ["-DX=1"]},
           "far": {"ssh": "far", "repo": "$R", "src": "$T/area/far-src", "build": "$T/area/build/far-{machine}",
                   "cap": 2, "speed": 0.9, "nice": 5}}}
J
echo "0.00 0.00 0.00 1/100 1" > "$F/loadavg"
export FAKE=$F PATH=$F/bin:$PATH SHARED_TEST_HOSTS=$T/hosts.json SHARED_TEST_LOADAVG=$F/loadavg
ST="python3 -I $TOOLS/shared-test.py --hosts ws"

out=$($ST HEAD good1 good2 freq1 freq2 gpu1 --dry-run 2>&1) rc=$?
check "dry run: exit 0, units and the expected assignment, nothing run" '[ $rc = 0 ] && has "expected assignment" "$out" && has "fixture search (3 tests)" "$out" && [ ! -e "$F/runs.log" ]'
check "dry run: the plan file has every unit" '[ "$(grep -c "^u" "$T"/archive/*/*-dry/plan.txt)" = 4 ]'

out=$($ST HEAD good1 bad1 slow1 freq1 freq2 gpu1 2>&1) rc=$?
tsv=$(cat "$T"/archive/*/[0-9]*[0-9a-f]/report.tsv 2>/dev/null)
check "a run with a failure and a timeout exits 1" '[ $rc = 1 ]'
check "the report names the failure, the timeout and the failure's output head" 'has "FAIL     bad1" "$out" && has "TIMEOUT  slow1" "$out" && has "boom in bad1" "$out"'
check "report.tsv: every selected test and the setup, with host and status" 'has "$(printf "good1\tpass\tws")" "$tsv" && has "$(printf "fsetup\tpass\tws")" "$tsv" && [ "$(sed 1d <<<"$tsv" | wc -l)" = 7 ]'
check "the gate setup is not reported as a test of the selection" '! has "$(printf "scope\t")" "$tsv"'
check "a fixture runs whole in one batch, its setup first" 'grep -q "^fsetup freq1 freq2" "$F/runs.log"'
check "the RUN_SERIAL test runs alone under gpu-shared, the rest under build" 'grep -q "^gpu-shared .*1 tests" "$F/lock.log" && grep -q "^build " "$F/lock.log" && grep -qx "gpu1" "$F/runs.log"'
check "JUnit files kept per host and batch" 'ls "$T"/archive/*/*/junit/ws/b*/plain.xml >/dev/null 2>&1'

out=$($ST HEAD good1 good2 --dry-run 2>&1) rc=$?
check "the past run's times are read back as weights" 'has "1 of 2 tests timed before" "$out"'
out=$($ST HEAD good1 good2 2>&1) rc=$?
check "a run where every test passes exits 0" '[ $rc = 0 ] && has "2 pass" "$out"'
printf 'good2\n# a comment\n\nfreq2\n' > "$T/names"
out=$($ST HEAD --tests-from-file "$T/names" --dry-run 2>&1) rc=$?
check "--tests-from-file: names a line, a requirer brings its setup" '[ $rc = 0 ] && has "2 selected tests, 3 with setups, in 2 units (1 fixture groups)" "$out"'
out=$($ST HEAD -R '^good' --dry-run 2>&1) rc=$?
check "-R: the names that match" '[ $rc = 0 ] && has "2 selected tests" "$out"'

FT="python3 -I $TOOLS/shared-test.py --hosts ws,far"
: > "$F/runs.log"
out=$($FT HEAD good1 good2 gpu1 2>&1) rc=$?
check "two hosts, one through ssh: all pass, the GPU test on the GPU host" '[ $rc = 0 ] && has "$(printf "gpu1\tpass\tws")" "$(cat "$T"/archive/*/*/report.tsv)" && has "far: ready" "$out"'
out=$(FAKE_SSH_DIES=all $FT HEAD good1 good2 2>&1) rc=$?
check "an unreachable host is said, its units run elsewhere, exit 3" '[ $rc = 3 ] && has "HOST ERROR far: ssh far failed: ssh: connect to host far port 22: Connection refused" "$out" && has "the other hosts take its share" "$out" && has "2 pass" "$out" && has "host errors:" "$out"'
touch "$F/wsfull"
out=$(FAKE_SSH_DIES=run $FT HEAD good1 good2 2>&1) rc=$?
check "a host lost during a batch: its units go back to the queue and run on the other" '[ $rc = 3 ] && has "far b1:" "$out" && has "units back to the queue, host dropped" "$out" && grep -qE "^ +ws +ready +1 batches, +2 tests" <<<"$out" && has "2 pass" "$out"'

out=$($ST HEAD 2>&1) rc=$?
check "no selection is refused" '[ $rc = 2 ] && has "give one selection" "$out"'
out=$($ST HEAD good1 -R x 2>&1) rc=$?
check "two selections are refused" '[ $rc = 2 ] && has "(got 2)" "$out"'
out=$($ST HEAD nope --dry-run 2>&1) rc=$?
check "a name the tree lacks is refused, named" '[ $rc = 2 ] && has "the tree has no test nope" "$out"'
out=$(python3 -I $TOOLS/shared-test.py HEAD good1 --hosts ws,mars --dry-run 2>&1) rc=$?
check "an unknown host is refused, with the ones there are" '[ $rc = 2 ] && has "--hosts names mars" "$out" && has "(it has ws, far)" "$out"'
out=$($ST nosuchrev good1 --dry-run 2>&1) rc=$?
check "a revision that is no commit is refused, named" '[ $rc = 2 ] && has "nosuchrev is no commit" "$out"'
out=$($ST HEAD good1 --timeout 0 2>&1) rc=$?
check "a timeout of 0 is refused, named" '[ $rc = 2 ] && has "--timeout 0 is not above 0" "$out"'
out=$(SHARED_TEST_HOSTS=$T/none.json $ST HEAD good1 2>&1) rc=$?
check "a missing hosts file is refused with its path" '[ $rc = 2 ] && has "no hosts file at $T/none.json" "$out"'
out=$($ST --help 2>&1) rc=$?
check "--help says the hosts file and the exit statuses" '[ $rc = 0 ] && has "SHARED_TEST_HOSTS" "$out" && has "Exit 0 when" "$out"'

[ "$fail" = 0 ] && echo "test-shared-test: all ok" || { echo "test-shared-test: FAILED"; exit 1; }
