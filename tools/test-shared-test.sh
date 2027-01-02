#!/bin/bash
# Gate test of tools/shared-test.py: the scheduler's pure parts (units from fixtures, the capability filter, the pull,
# the expected assignment, the parsers of cost data, JUnit, the load probe and lock.sh line), then whole runs on one
# local host with a fake xspe (git repo, cmake, ctest, run-tests.py) and a fake lock.sh: a failure, a timeout, a
# fixture kept in one batch, a RUN_SERIAL test under gpu-shared, past times read back, and the refusals. Then runs at
# once: two in two slots with their own trees, a third waiting in line, --no-wait refusing, a one-run version's
# ARCHIVE/.lock respected, a host's cap held by one run and left alone by the other, SIGTERM, and --accept.
set -u
export LC_ALL=C.UTF-8
TOOLS=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
T=$(mktemp -d)
export XDG_STATE_HOME="$T/state"
export AGENT_BOARD_FILE="$T/state/agent-board/board.jsonl"
export CLAUDE_LOCK_DIR="$T/locks"
# two cases read what shared-test.py notes on the board, and a fresh checkout has no board program yet
[ -x "$TOOLS/agent-board" ] || make -C "$TOOLS" agent-board > /dev/null || exit 1
# a batch the test holds (FAKE_HOLD) is let go at the end, whatever happened
trap 'touch "$T/fake/release-all" 2>/dev/null; kill $(jobs -p) 2>/dev/null; sleep 0.3; [ -n "${KEEP:-}" ] || rm -rf "$T"' EXIT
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
T = st.Unit(['t1'], ['t1'], [], 600.0, False, 1); T.max_test = 600.0
F = st.Unit(['f1'], ['f1'], [], 50.0, False, 1); F.max_test = 50.0
zero = {'name': 'zero', 'gpu': False, 'speed': 0.45, 'lanes': 1, 'registered': None}
got = {'t1': ('timeout', 1800.0, ''), 'f1': ('fail', 10.0, '')}
again = st.timed_out_again([T, F], got, zero, [ws, fast, zero], 1800)
ok('timeout on a slow host: the unit runs again elsewhere, a real fail stays', again == [T] and 'zero' in T.excluded)
ok('timeout on a slow host: its heaviest test raised to what the timeout showed', T.max_test == 1800 * 0.45
   and 'nears --timeout' in st.capable(T, {**slow, 'speed': 0.5}, 1800) and st.capable(T, ws, 1800) == '')
T2 = st.Unit(['t2'], ['t2'], [], 600.0, False, 1)
ok('timeout on the fastest host: a result, not sent back',
   st.timed_out_again([T2], {'t2': ('timeout', 1800.0, '')}, ws, [ws, fast, zero], 1800) == [])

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
alone = {'name': 'alone', 'gpu': False, 'speed': 1.0, 'lanes': 40, 'registered': None}
short = 0
for k in range(300):
    many = [st.Unit(['m%d' % i], ['m%d' % i], [], 3.0 + (i * 7919 + k * 104729) % 1000 / 7.0, False, 1) for i in range(60)]
    many.sort(key=lambda x: -x.weight)  # as the queue is
    short += len(st.pick_batch(many, 'alone', 40, [alone], 1800)) != len(many)
ok('pull: a host alone takes the whole queue at once: no last test left by a rounding (%d of 300)' % short, short == 0)
ok('pull: no more tests than "most" in a batch', len(st.pick_batch(many, 'alone', 40, [{**alone, 'most': 7}], 1800)) == 7)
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
gh = {'name': 'gh', 'gpu': False, 'mixed': True, 'speed': 1.0, 'lanes': 20, 'registered': None}
b = st.pick_batch(many, 'gh', 5, [gh], 1800, min_batch=1.0)
ok('pull: GitHub alone takes the whole queue at once, whatever lanes others hold there', len(b) == 40)
for x in many[:30]:
    x.excluded.add('ws')
b = st.pick_batch(many, 'gh', 10, [gh, {**ws, 'lanes': 20}], 1800, min_batch=1.0)
ok('pull: ... and beside another host all that only it can run (30), its share being 10 of the 40', [x in b for x in many] == [True] * 30 + [False] * 10)
for x in many[:30]:
    x.excluded.clear()
b = st.pick_batch(many, 'gh', 10, [gh, {**ws, 'lanes': 20}], 1800, min_batch=0.1)
ok('pull: ... or else its share, not a few of the length of the first', len(b) == 10)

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
ok('room: a cap over the CPUs, for runs that hold lanes and still configure', st.room_of(
    st.parse_probe('load 5\nrun 5\nncpu 8\n'), 10, held=8) == 2)
ok('room: ... but not once the load is there', st.room_of(st.parse_probe('load 10.2\nrun 11\nncpu 8\n'), 10, held=8) == 0)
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

ok('room: the lanes other runs hold count before the load shows them', st.room_of(
    st.parse_probe('load 0.5\nrun 1\nncpu 8\n'), 4, held=3) == 1)
ok('room: ... and are not counted twice once it does', st.room_of(st.parse_probe('load 3\nrun 3\nncpu 8\n'), 4, 3) == 1)
ok('room: held past the cap is no room', st.room_of(st.parse_probe('load 0\nrun 0\nncpu 8\n'), 2, held=4) == 0)
import types
far = types.SimpleNamespace(cap=2, runs=0, gpu=False, github='')
lanes, kinds, why = st.host_room(far, st.parse_probe('load 0\nrun 0\nncpu 4\n'), None, 2, ['slot 1: 2'])
ok('host room: a host whose cap other runs hold has none, said', lanes == 0 and kinds == (False,)
   and '2 lanes held by other runs (slot 1: 2)' in why)
weak = types.SimpleNamespace(cap=4, runs=1, gpu=False, github='')
idle = st.parse_probe('load 0\nrun 0\nncpu 4\n')
ok('host room: "runs" 1, nobody there: every lane', st.host_room(weak, idle, None)[0] == 4)
lanes, kinds, why = st.host_room(weak, idle, None, 1, ['slot 3: 1'])
ok('host room: "runs" 1, one run there with one lane of four: no room, said', lanes == 0
   and '1 lanes held by other runs (slot 3: 1), "runs" 1' in why)
weak.runs = 2
ok('host room: "runs" 2, one run there: the lanes it leaves', st.host_room(weak, idle, None, 1, ['slot 3: 1'])[0] == 3)
weak.runs = 0
ok('host room: no "runs": as many as have room', st.host_room(weak, idle, None, 3, ['slot 1: 1', 'slot 2: 1', 'slot 3: 1'])[0] == 1)
wsh = types.SimpleNamespace(cap=6, runs=0, gpu=True, github='')
lanes, kinds, why = st.host_room(wsh, st.parse_probe('load 0\nrun 0\nncpu 12\n'), 'cpu free | builds 1/10 | gpu free', 6)
ok('host room: under lock.sh, a free build slot is one lane at least (lock.sh gives the jobs)', lanes == 1
   and kinds == (False, True))
gh = types.SimpleNamespace(cap=10, runs=0, gpu=False, github='o/n')
ok("host room: GitHub's machines draw on their CPUs: the tests that want the GPU go there too",
   st.host_room(gh, st.parse_probe('load 0\nrun 0\nncpu 10\n'), None)[1] == (False, True))
ok('slot paths: {slot} replaced', st.slot_path('/w/st-src-{slot}', 1) == '/w/st-src-1'
   and st.slot_path('/w/b-{slot}-x', 3) == '/w/b-3-x')
ok('slot paths: slot 1 keeps the configured path, the others get -sK', st.slot_path('/w/st-src', 1) == '/w/st-src'
   and st.slot_path('/w/st-build-ps3/', 2) == '/w/st-build-ps3-s2')
d = {'pid': 42, 'who': 'AO55', 'cwd': '/w/xspe-topic/', 'sha': 'abcdef0123456789', 'what': '3 tests', 'since': 1000.0}
w = st.describe(d, now=1000.0 + 25 * 60)
ok('a slot holder in words: pid, label, folder, commit, selection, since when', w.startswith(
    'pid 42 AO55 in xspe-topic: abcdef01 3 tests, since ') and w.endswith('(25 min)'))
ok('a slot holder with no info is said unknown', 'holder unknown' in st.describe({}))
ok('place in line', [st.ordinal(n) for n in (1, 2, 3, 4, 11, 12, 13, 21, 22)] ==
   ['1st', '2nd', '3rd', '4th', '11th', '12th', '13th', '21st', '22nd'])
sys.exit(1 if bad else 0)
PY
)
rc=$?
echo "$out"
[ $rc = 0 ] || fail=1

# ---- learned speeds, ends counted, a second copy: made-up hosts and times, offline
out=$(python3 -I - "$TOOLS/shared-test.py" "$T" <<'PY' 2>&1
import importlib.util, os, sys, threading, time, types
spec = importlib.util.spec_from_file_location('st', sys.argv[1])
st = importlib.util.module_from_spec(spec); spec.loader.exec_module(st)
T, bad = sys.argv[2], []
def ok(name, cond):
    print(('ok   ' if cond else 'FAIL ') + name)
    if not cond: bad.append(name)
def unit(n, w): 
    u = st.Unit([n], [n], [], w, False, 1); u.max_test = w; return u
def host(n, **kw):
    return dict({'name': n, 'gpu': False, 'speed': 1.0, 'lanes': 1, 'registered': None}, **kw)

# the state
L = st.Learned(os.path.join(T, 'learned', 'speed-state.json'))
s, o, words = L.numbers('tiny', 0.45)
ok('learned: nothing measured, the hosts file\'s speed, and said', (s, o) == (0.45, 0.0) and 'nothing measured' in words)
for v in (0.3, 0.31, 9.0):
    L.add('tiny', v, 100.0)
ok('learned: the median of what was measured', L.numbers('tiny', 0.45)[:2] == (0.31, 100.0))
ok('learned: the reference machine keeps its hand speed', L.numbers('tiny', 1.0, True)[0] == 1.0)
ts = [threading.Thread(target=lambda: [st.Learned(L.path).add('many', 1.0) for _ in range(5)]) for _ in range(6)]
[t.start() for t in ts]; [t.join() for t in ts]
ok('learned: writers at once lose nothing', len(L.read()['many']['speed']) == 30 and L.read()['tiny']['speed'] == [0.3, 0.31, 9.0])
got = {'a': ('pass', 20.0, ''), 'b': ('pass', 10.0, ''), 'c': ('fail', 1.0, '')}
ok('learned: speed from the reference\'s weights only, the rest of the batch time beside the tests',
   st.samples(got, {'a': 10.0, 'b': 99.0, 'c': 5.0}, {'a', 'c'}, 70.0, 1) == (0.5, 39.0))
ref = set()
os.makedirs(os.path.join(T, 'arch', 'd', 'r'))
open(os.path.join(T, 'arch', 'd', 'r', 'report.tsv'), 'w').write('a\tpass\tws\t10\na\tpass\ttiny\t90\nb\tpass\ttiny\t90\n')
w = st.past_weights({'archive': os.path.join(T, 'arch')}, {'ws': 1.0, 'tiny': 0.5}, {'ws'}, ref)
ok('learned: a test this machine timed takes that weight alone', w == {'a': 10.0, 'b': 45.0} and ref == {'a'})
arch = os.path.join(T, 'arch'); rep = os.path.join(arch, 'd', 'r', 'report.tsv')
os.makedirs(os.path.join(arch, 'd', 'dry'))
open(rep, 'w').write('a\tpass\tws\t999\n')
ok('past: a report is read once, the next run takes what is kept of it', sorted(st.past_reports(arch)) == [
   ('a', 'tiny', 90.0), ('a', 'ws', 10.0), ('b', 'tiny', 90.0)])
os.makedirs(os.path.join(arch, 'e', 'r2')); open(os.path.join(arch, 'e', 'r2', 'report.tsv'), 'w').write('c\tpass\tws\t5\nd\tfail\tws\t6\n')
ok('past: ... with the new reports, passed tests only', ('c', 'ws', 5.0) in st.past_reports(arch) and len(st.past_reports(arch)) == 4)
open(os.path.join(arch, 'd', 'dry', 'report.tsv'), 'w').write('g\tpass\tws\t7\n')
ok('past: ... and one that had no report yet, once it is there', ('g', 'ws', 7.0) in st.past_reports(arch))
open(os.path.join(arch, st.PAST), 'w').write('{"d/r": 3')
ok('past: a broken file is made again from the reports', ('a', 'ws', 999.0) in st.past_reports(arch))
import shutil; shutil.rmtree(os.path.join(arch, 'e'))
ok('past: what is gone from the archive is gone from it', ('c', 'ws', 5.0) not in st.past_reports(arch))

weakly = {'name': 'weakly', 'speed': 0.5, 'longest': 300}
ok('capable: "longest" is the time there, not here', st.capable(unit('l1', 149.0), weakly, 1800) == ''
   and 'about 302 s there at speed 0.50' in st.capable(unit('l2', 151.0), weakly, 1800)
   and 'nothing over 300 s ("longest")' in st.capable(unit('l2', 151.0), weakly, 1800))
ok('capable: no "longest", any length', st.capable(unit('l3', 700.0), {'name': 'w2', 'speed': 0.5}, 1800) == '')

# who ends it first
big = unit('big', 300.0)
gh, ws = host('gh', over=900.0), host('ws')
ok('end: a queued GitHub is left the last test to a busy machine that ends it first',
   st.pick_batch([big], 'gh', 1, [gh, {**ws, 'free_in': 100.0}], 0) == [])
ok('end: ... which takes it when free', st.pick_batch([big], 'ws', 1, [gh, ws], 0) == [big])
ok('end: ... GitHub takes it when the other is busy for longer', st.pick_batch([big], 'gh', 1, [gh, {**ws, 'free_in': 2000.0}], 0) == [big])
sim, left = st.simulate([unit('t%d' % i, 60.0) for i in range(20)], [ws, host('tiny', speed=0.3, over=300.0)], 0)
ok('end: the plan does not hand the slow host what outlasts the fast one', not left and max(e for _, _, e, _ in sim) <= 1200.0)
ok('end: the horizon counts when each host can begin', st.horizon(100.0, [host('a'), host('b', over=1000.0)]) == 100.0
   and st.horizon(100.0, [host('a'), host('b')]) == 50.0)

ok('learned: a slower measured speed forbids nothing the hosts file allows',
   st.capable(unit('h', 900.0), host('d', speed=0.5, guard=0.9), 1800) == '' and st.capable(unit('h', 900.0), host('d', speed=0.5), 1800) != '')

# a second copy
ok('copy: a fast idle host takes over a late batch', st.takeover(ws, [(1, [big], 2000.0)], 0) == 1)
ok('copy: not one that ends about as soon', st.takeover(ws, [(1, [big], 350.0)], 0) is None)
ok('copy: not one it cannot run', st.takeover(ws, [(1, [st.Unit(['g'], [], [], 9.0, True, 1)], 2000.0)], 0) is None)
ok('copy: a late batch needs half again', st.remaining(100.0, 40.0) == 60.0 and st.remaining(100.0, 1000.0) == 500.0)

# a real batch on this machine that is called off
F = os.path.join(T, 'copy'); os.makedirs(F)
st.say = lambda text: print('     ' + text)
st.board = lambda *a, **k: None
st.run_script = lambda h, names, *a, **k: ('echo $$ > %s/pid; sleep 60\n' % F if h.name == 'slow' else 'true\n') + 'echo "@@EXIT 0"\n'
def fetch(h, dest):
    os.makedirs(dest, exist_ok=True)
    p = os.path.join(dest, 'plain.xml')
    open(p, 'w').write('<testsuite><testcase name="big" time="6" status="run"/></testsuite>')
    return [p]
st.fetch_junit = fetch
hs = []
for n, speed in (('slow', 0.1), ('fast', 1.0)):
    h = st.Host(n, {'repo': F, 'src': F, 'build': F, 'speed': speed, 'cap': 1, 'lock': '/bin/true'}, 'ps3')
    h.state, h.lock = 'ready', ''
    hs.append(h)
slow, fast = hs
a = types.SimpleNamespace(timeout=0, min_batch=1.0)
big = unit('big', 6.0)
run = st.Run(a, hs, [big], 'f' * 40, F, types.SimpleNamespace(k=1), learned=st.Learned(F + '/state.json'), weights={'big': 6.0}, ref={'big'})
run.logdir = F
run.queue = []
run.nbatch = 1
run.inflight[1] = (slow, [big])
run.fly(1, slow, [big], 1)
t = threading.Thread(target=run.run_batch, args=(slow, 1, [big], 1)); t.start()
for _ in range(200):
    if os.path.exists(F + '/pid') and run.flying[1]['proc']: break
    time.sleep(0.05)
with run.cond:
    second = run.take_over(fast, {**fast.view(), 'lanes': 1})
ok('copy: the idle host gets the batch, once', second and second[0] == 2 and run.take_over(fast, fast.view()) is None)
t0 = time.time()
run.run_batch(fast, 2, second[1], 1)
t.join(20)
ok('copy: the other one is stopped', not t.is_alive() and time.time() - t0 < 20)
ok('copy: the first result counts, nothing goes back to the queue, no strike',
   run.results['big'][1] == 'fast' and not run.queue and not run.inflight and slow.strikes == 0 and not run.errors)

# the card is busy (lock.sh gives builds only): no second copy of a RUN_SERIAL batch from the host's loop
import contextlib
serial = st.Unit(['gpu'], ['gpu'], [], 6000.0, True, 1); serial.max_test = 600.0
slow.gpu = fast.gpu = True
slots = types.SimpleNamespace(k=1, hosts_lock=contextlib.nullcontext, held=lambda name: (0, ()), hold=lambda *a: None,
                              waiting=lambda: False)
st.host_probe = lambda h: ({}, None)
st.host_room = lambda *a: (1, (False,), '')
def loop_run():
    r = st.Run(types.SimpleNamespace(timeout=0, min_batch=1.0, no_wait=False), hs, [serial], 'f' * 40, F, slots)
    r.logdir, r.queue, r.nbatch = F, [], 1
    r.inflight[1] = (slow, [serial])
    r.fly(1, slow, [serial], 1)
    r.ready.set()
    return r
r = loop_run()
t = threading.Thread(target=r.host_loop, args=(fast,), daemon=True); t.start()
time.sleep(1)
ok('copy: none of a RUN_SERIAL batch while the card is busy', r.nbatch == 1 and not r.flying[1]['twin'])
with r.cond:
    r.stop = True
    r.cond.notify_all()
t.join(20)

# called off before its process was known: everything under it is told to end, not the sh alone killed
import subprocess
def sh(script, log=None, timeout=None, started=None):
    p = subprocess.Popen(['sh', '-c', 'sh -c \'trap "touch %s/termed; exit" TERM; touch %s/up; sleep 30 & wait\'; true' % (F, F)])
    for _ in range(200):
        if os.path.exists(F + '/up'): break
        time.sleep(0.05)
    slow.procs.append(p)
    r.flying[1]['off'] = True  # the other copy ends now, before this one's process is known
    started(p)
    p.wait()
    return p.returncode, b''
slow.sh = sh
r = loop_run()
r.run_batch(slow, 1, [serial], 1)
for _ in range(100):
    if os.path.exists(F + '/termed'): break
    time.sleep(0.05)
ok('copy: a batch called off as it starts is stopped with all under it', os.path.exists(F + '/termed'))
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
# git push's: the commit goes to the other clone
case ${!#} in git-receive-pack*)
  [ "${FAKE_SSH_DIES:-}" != all ] || { echo "ssh: connect to host far port 22: Connection refused" >&2; exit 255; }
  exec sh -c "${!#}" ;;
esac
# the script ends at its last line; what follows on stdin is the line that the run holds, which goes on to the shell
script=; while IFS= read -r l; do script+=$l$'\n'; [ "$l" = "# the end" ] && break; done
case ${FAKE_SSH_DIES:-} in
  all) echo "ssh: connect to host far port 22: Connection refused" >&2; exit 255 ;;
  run) grep -q run-tests.py <<<"$script" && { rm -f "$FAKE/wsfull"; echo "ssh: Connection reset by far" >&2; exit 255; } ;;
esac
exec setsid sh -s < <(printf '%s' "$script"; exec cat 2> /dev/null)
S
chmod +x "$F/bin/"* "$F/lock.sh"
R=$T/area/xspe; mkdir -p "$R/tools/ci" "$R/tests/golden"
echo old > "$R/tests/golden/good1.txt"; echo 'build-*/' > "$R/.gitignore"
# FAKE_HOLD=NAME: a batch says so in $FAKE/holding and waits for $FAKE/release-NAME (two minutes at most);
# --accept writes each test's golden in the checkout it runs from
cat > "$R/tools/ci/run-tests.py" <<'S'
import os, sys, time, types
class Refused(Exception): pass
at = types.SimpleNamespace(GATE_FIXTURES={'gate'})
def main(argv):
    b = argv[argv.index('--build') + 1]
    names = [x for x in argv if not x.startswith('-') and x != b and not x.isdigit()]
    hold = os.environ.get('FAKE_HOLD')
    if hold:
        open(os.path.join(os.environ['FAKE'], 'holding'), 'a').write('%s %s\n' % (hold, os.getcwd()))
        t0 = time.time()
        open(os.path.join(os.environ['FAKE'], 'pid-' + hold), 'w').write(str(os.getpid()))
        while time.time() - t0 < 120 and not any(os.path.exists(os.path.join(os.environ['FAKE'], 'release-' + x))
                                                 for x in (hold, 'all')):
            time.sleep(0.1)
    if '--accept' in argv:
        for n in names:
            open(os.path.join('tests', 'golden', n + '.txt'), 'w').write('new %s\n' % n)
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
check "an unreachable host is said, its units run elsewhere, exit 3" '[ $rc = 3 ] && has "HOST ERROR far: git push of $(git -C "$R" rev-parse HEAD | cut -c1-10) to far:$R failed: ssh: connect to host far port 22: Connection refused" "$out" && has "the other hosts take its share" "$out" && has "2 pass" "$out" && has "host errors:" "$out"'
touch "$F/wsfull"
out=$(FAKE_SSH_DIES=run $FT HEAD good1 good2 2>&1) rc=$?
check "a host lost during a batch: its units go back to the queue and run on the other" '[ $rc = 3 ] && has "far b1:" "$out" && has "units back to the queue, host dropped" "$out" && grep -qE "^ +ws +ready +1 batches, +2 tests" <<<"$out" && has "2 pass" "$out"'

# lock.sh with a line: this machine asks for its turn, for what only it can run
touch "$F/wsfull"; : > "$F/lock.log"
out=$(timeout 60 $ST HEAD good1 good2 gpu1 2>&1) rc=$?
check "a line at lock.sh: a run on this machine alone waits its turn there and runs" '[ $rc = 0 ] && has "3 pass" "$out" && has "ws: 2 tests that no other host can run wait their turn in lock.sh" "$out" && grep -q "^build " "$F/lock.log" && grep -q "^gpu-shared " "$F/lock.log"'
: > "$F/lock.log"
out=$(timeout 60 $FT HEAD good1 good2 gpu1 2>&1) rc=$?
check "... with another host in the run it asks for the GPU test alone, the rest goes there" '[ $rc = 0 ] && has "3 pass" "$out" && has "ws: 1 tests that no other host can run" "$out" && [ "$(cut -d" " -f1 "$F/lock.log")" = gpu-shared ] && grep -qE "^ +far +ready +[12] batches, +2 tests" <<<"$out"'
rm "$F/wsfull"

# a commit that is on this machine alone, and a host whose build folder is in its checkout
git clone -q "$R" "$T/area/far-xspe"; git -C "$T/area/far-xspe" remote set-url origin "$T/nowhere"
python3 - "$T/hosts.json" "$T/hosts-p.json" "$T/area" <<'J'
import json, sys
d = json.load(open(sys.argv[1])); a = sys.argv[3]
d['hosts']['far'].update(repo=a + '/far-xspe', src=a + '/farp-src', build='{src}/build-{machine}', build_kept=a + '/build/farp-{machine}')
json.dump(d, open(sys.argv[2], 'w'))
J
git -C "$R" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -q --allow-empty -m "not pushed"
P="python3 -I $TOOLS/shared-test.py --hosts far --hosts-file $T/hosts-p.json"
out=$($P HEAD good1 2>&1) rc=$?
check "a commit that is on no server goes to the other machine by ssh" '[ $rc = 0 ] && has "1 pass" "$out" && [ "$(git -C "$T/area/far-xspe" rev-parse refs/shared-test/slot-1)" = "$(git -C "$R" rev-parse HEAD)" ]'
check "{src} in \"build\": the build tree is in the slot's checkout, and stays there" '[ -d "$T/area/farp-src/build-ps3/Testing/run-tests" ] && [ ! -e "$T/area/build/farp-ps3" ]'
mv "$T/area/farp-src/build-ps3" "$T/area/build/farp-ps3"; rm -r "$T/area/build/farp-ps3/Testing"
out=$($P HEAD good1 2>&1) rc=$?
check "\"build_kept\": the tree that a slot has there stays in use" '[ $rc = 0 ] && has "1 pass" "$out" && [ -d "$T/area/build/farp-ps3/Testing/run-tests" ] && [ ! -e "$T/area/farp-src/build-ps3" ]'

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

# ---- several runs at once: slots, the line, the hosts' shared caps, SIGTERM, --accept
wait_for() {  # FILE TEXT COUNT: until FILE has COUNT lines with TEXT, 60 s at most
  local i=0 n
  while n=$(grep -cF -- "$2" "$1" 2>/dev/null); [ "${n:-0}" -lt "$3" ]; do
    i=$((i + 1)); [ $i -lt 600 ] || { echo "wait_for: $1 has $n of $3 lines with '$2' after 60 s"; return 1; }
    sleep 0.1
  done
}
cat > "$T/hosts2.json" <<J
{"archive": "$T/archive2", "cost_data": [], "slots": 2,
 "hosts": {"ws": {"repo": "$R", "src": "$T/area/st2-src", "build": "$T/area/build/st2-{machine}", "cap": 4,
                  "speed": 1.0, "gpu": true, "lock": "$F/lock.sh", "configure": ["-DX=1"]},
           "far": {"ssh": "far", "repo": "$R", "src": "$T/area/far2-src", "build": "$T/area/build/far2-{machine}",
                   "cap": 2, "speed": 0.9, "nice": 5}}}
J
export SHARED_TEST_HOSTS=$T/hosts2.json
mkdir -p "$T/wa" "$T/wb" "$T/wc"
(cd "$T/wa" && LOCK_LABEL=AO55-a FAKE_HOLD=p1 exec $ST HEAD good1) > "$T/a.out" 2>&1 & pa=$!
(cd "$T/wb" && FAKE_HOLD=p1 exec $ST HEAD good2) > "$T/b.out" 2>&1 & pb=$!
wait_for "$F/holding" "p1 " 2
out=$(cat "$T/a.out" "$T/b.out")
check "two runs at once take the two slots, each with its own trees" 'has "slot 1 of 2" "$out" && has "slot 2 of 2" "$out" && [ -d "$T/area/st2-src" ] && [ -d "$T/area/st2-src-s2" ] && [ -d "$T/area/build/st2-ps3" ] && [ -d "$T/area/build/st2-ps3-s2" ]'
out=$($ST HEAD good1 --no-wait 2>&1) rc=$?
check "--no-wait refuses when every slot is taken, saying who holds them and since when" '[ $rc = 2 ] && has "all 2 slots are taken" "$out" && has "pid $pa AO55-a in wa: " "$out" && has "pid $pb in wb: " "$out" && has "1 test, since " "$out" && has "--no-wait refuses" "$out"'
rm -f "$T/c.out"
(cd "$T/wc" && exec $ST HEAD freq1) > "$T/c.out" 2>&1 & pc=$!
wait_for "$T/c.out" "waiting, 1st in line" 1
out=$(cat "$T/c.out")
check "a third run waits in line, saying who holds the slots" 'has "all 2 slots are taken (slot 1: pid" "$out" && has "waiting, 1st in line" "$out" && ! has "slot 1 of 2" "$out" && ! has "slot 2 of 2" "$out"'
out=$($ST HEAD good1 --no-wait 2>&1) rc=$?
check "--no-wait refuses while others wait in line" '[ $rc = 2 ] && has "1 run(s) wait in line before this one" "$out"'
touch "$F/release-p1"
wait $pa; ra=$?; wait $pb; rb=$?; wait $pc; rc=$?
out=$(cat "$T/c.out")
check "the runs held end, and the one in line takes a slot they freed and runs" '[ $ra = 0 ] && [ $rb = 0 ] && [ $rc = 0 ] && grep -qE "slot [12] taken after [0-9]+ s in line" <<<"$out" && has "2 pass" "$out"'
check "the line is empty once it is served" '[ -z "$(ls "$T/archive2/.queue")" ]'

(cd "$T/wa" && FAKE_HOLD=p2 exec $ST HEAD good1) > "$T/a.out" 2>&1 & pa=$!
(cd "$T/wb" && FAKE_HOLD=p2 exec $ST HEAD good2) > "$T/b.out" 2>&1 & pb=$!
wait_for "$F/holding" "p2 " 2
rm -f "$T/c.out"
(cd "$T/wc" && exec $ST HEAD freq1) > "$T/c.out" 2>&1 & pc=$!
wait_for "$T/c.out" "waiting, 1st in line" 1
cp "$T/hosts2.json" "$T/hosts2.keep"
sed -i 's/"slots": 2/"slots": 3/' "$T/hosts2.json"
wait $pc; rc=$?
out=$(cat "$T/c.out")
check "a run in line takes a slot added to the hosts file while it waits, saying so" '[ $rc = 0 ] && has "the hosts file now has 3 slots (was 2)" "$out" && has "slot 3 taken after" "$out" && has "slot 3 of 3" "$out" && has "2 pass" "$out"'
touch "$F/release-p2"
wait $pa; wait $pb
mv "$T/hosts2.keep" "$T/hosts2.json"

# one slot: the short run that came later goes first
sed 's/"slots": 2/"slots": 1/' "$T/hosts2.json" > "$T/hosts1.json"
(cd "$T/wa" && SHARED_TEST_HOSTS=$T/hosts1.json FAKE_HOLD=line1 exec $ST HEAD good1) > "$T/a.out" 2>&1 & pa=$!
wait_for "$F/holding" "line1 " 1
rm -f "$T/b.out" "$T/c.out"
(cd "$T/wb" && SHARED_TEST_HOSTS=$T/hosts1.json exec $ST HEAD good1 good2 freq1) > "$T/b.out" 2>&1 & pb=$!
wait_for "$T/b.out" "waiting, 1st in line" 1
(cd "$T/wc" && SHARED_TEST_HOSTS=$T/hosts1.json exec $ST HEAD good1) > "$T/c.out" 2>&1 & pc=$!
wait_for "$T/c.out" "waiting, 1st in line" 1
out=$(cat "$T/c.out")
check "a run of less work goes before one that came first" 'has "waiting, 1st in line" "$out"'
touch "$F/release-line1"
wait $pa; wait $pc; rc=$?; wait $pb
out=$(cat "$T/c.out"; cat "$T/b.out")
check "... and both end" '[ $rc = 0 ] && has "slot 1 taken after" "$out"'

# a run whose hosts have no room gives its slot to the line, and runs when one frees
sed 's/{/{"yield_after": 1, /' "$T/hosts1.json" | sed '2,$s/{"yield_after": 1, /{/' > "$T/hosts-y.json"
echo "9.00 9.00 9.00 9/100 1" > "$T/busy"
rm -f "$T/a.out" "$T/c.out"
(cd "$T/wa" && SHARED_TEST_LOADAVG=$T/busy SHARED_TEST_HOSTS=$T/hosts-y.json exec python3 -I $TOOLS/shared-test.py --hosts far HEAD good1) > "$T/a.out" 2>&1 & pa=$!
wait_for "$T/a.out" "no room" 1
(cd "$T/wc" && SHARED_TEST_HOSTS=$T/hosts-y.json exec $ST HEAD good2) > "$T/c.out" 2>&1 & pc=$!
wait $pc; rc=$?
cp "$F/loadavg" "$T/busy"
wait $pa; ra=$?
out=$(cat "$T/a.out")
check "a run with no room for yield_after gives its slot to the line, takes one again and runs" '[ $rc = 0 ] && [ $ra = 0 ] && has "goes to the line" "$out" && has "1 pass" "$out"'

python3 -c 'import fcntl, sys, time; f = open(sys.argv[1], "a"); fcntl.flock(f, fcntl.LOCK_EX); open(sys.argv[2], "w").close(); time.sleep(60)' "$T/archive2/.lock" "$T/oldheld" & pold=$!
while [ ! -e "$T/oldheld" ]; do sleep 0.1; done
out=$($ST HEAD good1 --no-wait 2>&1) rc=$?
check "a one-run version holding ARCHIVE/.lock keeps slot 1's trees: the run takes slot 2" '[ $rc = 0 ] && has "slot 2 of 2" "$out"'
kill $pold; wait $pold 2>/dev/null

(FAKE_HOLD=p2b exec python3 -I $TOOLS/shared-test.py HEAD good1 --hosts far) > "$T/d.out" 2>&1 & pd=$!
wait_for "$F/holding" "p2b " 1
out=$($FT HEAD good1 good2 --dry-run 2>&1) rc=$?
check "the lanes a run holds on a host come off the other runs' room there, said" '[ $rc = 0 ] && grep -qE "far: speed 0.90, .*2 lanes held by other runs \(slot [12]: 2\)" <<<"$out"'
out=$($FT HEAD good1 good2 2>&1) rc=$?
check "... so with its cap held, a host takes nothing of the other run" '[ $rc = 0 ] && grep -qE "^ +far +ready +0 batches" <<<"$out" && has "2 pass" "$out"'
touch "$F/release-p2b"
wait $pd; rd=$?
check "... and the run that held it ends well" '[ $rd = 0 ] && grep -qE "^ +far +ready +1 batches" "$T/d.out"'

(FAKE_HOLD=p3 exec $ST HEAD good1) > "$T/e.out" 2>&1 & pe=$!
wait_for "$F/holding" "p3 " 1
kill -TERM $pe; wait $pe; re=$?
out=$(cat "$T/e.out")
check "SIGTERM stops a run as Ctrl-C does: its report, exit 130" '[ $re = 130 ] && has "stopped: the report has what finished" "$out" && has "report: " "$out"'
touch "$F/release-p3"

# a run on another machine ends with this side, however that ended
gone() { local i; for i in $(seq 150); do kill -0 "$1" 2>/dev/null || return 0; sleep 0.1; done; return 1; }
(FAKE_HOLD=far1 exec python3 -I $TOOLS/shared-test.py HEAD good1 --hosts far) > "$T/f.out" 2>&1 & pf=$!
wait_for "$F/holding" "far1 " 1; r=$(cat "$F/pid-far1"); up=0; sleep 1; kill -0 "$r" && up=1
kill -KILL $pf; wait $pf 2>/dev/null
check "a run killed with KILL: its batch on the other machine ends too" '[ $up = 1 ] && gone "$r"'
(SHARED_TEST_QUIET=2 FAKE_HOLD=far2 exec python3 -I $TOOLS/shared-test.py HEAD good1 --hosts far) > "$T/f.out" 2>&1 & pf=$!
wait_for "$F/holding" "far2 " 1; r=$(cat "$F/pid-far2")
gone "$r"; rc=$?; out=$(cat "$T/f.out")
check "no byte from this side for QUIET seconds: the batch there ends" '[ $rc = 0 ]'
kill -KILL $pf 2>/dev/null; wait $pf 2>/dev/null

git -C "$R" worktree add -q --detach "$T/caller" HEAD
out=$(cd "$T/caller" && $ST HEAD good1 good2 --accept 2>&1) rc=$?
slot=$(sed -n 's/.*slot [0-9] of 2: \([^,]*\),.*/\1/p' <<<"$out" | head -1)
check "--accept: the goldens land in the caller's tree, said in the report" '[ $rc = 0 ] && [ "$(cat "$T/caller/tests/golden/good1.txt")" = "new good1" ] && [ "$(cat "$T/caller/tests/golden/good2.txt")" = "new good2" ] && has "goldens copied into $T/caller: tests/golden/good1.txt tests/golden/good2.txt" "$out"'
check "--accept: the slot's checkout is put back as it was" '[ -n "$slot" ] && [ "$(cat "$slot/tests/golden/good1.txt")" = old ] && [ ! -e "$slot/tests/golden/good2.txt" ] && [ -z "$(git -C "$slot" status --porcelain)" ]'
check "--accept: run-tests.py is given --accept" 'grep -q "^good1 good2$" "$F/runs.log"'
out=$(cd "$T/caller" && python3 -I $TOOLS/shared-test.py HEAD good1 --accept --dry-run 2>&1) rc=$?
check "--accept with no --hosts runs on this machine only, said" '[ $rc = 0 ] && has "--accept: this machine (ws) only, not far" "$out"'
out=$(cd "$T/caller" && $FT HEAD good1 --accept 2>&1) rc=$?
check "--accept with another host in --hosts is refused" '[ $rc = 2 ] && has "--accept runs on this machine (ws) only, and --hosts names ws,far" "$out"'
git -C "$R" worktree add -q --detach "$T/caller2" HEAD
git -C "$T/caller2" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -q --allow-empty -m other
out=$($ST HEAD good1 --accept-into "$T/caller2" 2>&1) rc=$?
check "--accept into a tree at another commit is refused, with both" '[ $rc = 2 ] && has "and $T/caller2 is at $(git -C "$T/caller2" rev-parse HEAD | cut -c1-12): check out $(git -C "$R" rev-parse HEAD | cut -c1-12)" "$out"'
out=$(cd "$T" && $ST HEAD good1 --accept 2>&1) rc=$?
check "--accept from a folder in no git tree is refused" '[ $rc = 2 ] && has "is in none: give --accept-into DIR" "$out"'
sed 's/"slots": 2/"slots": 0/' "$T/hosts2.json" > "$T/hosts0.json"
out=$(python3 -I $TOOLS/shared-test.py HEAD good1 --hosts-file "$T/hosts0.json" 2>&1) rc=$?
check "a slot count below 1 is refused, named" '[ $rc = 2 ] && has "\"slots\" 0 is no whole number of 1 or more" "$out"'
asked() { sed "s/\"ssh\": \"far\",/& \"asked\": $1,/" "$T/hosts2.json" > "$T/hostsq.json"; }
Q="python3 -I $TOOLS/shared-test.py HEAD good1 --dry-run --hosts-file $T/hostsq.json"
asked true; out=$($Q 2>&1) rc=$?; took() { grep -qE "^ *[0-9:]* *(shared-test: )?far: " <<<"$1"; }
check "a host that is \"asked\" is left out of a run without --hosts, whose first line says which and why" '[ $rc = 0 ] && has "left out: far, which $T/hostsq.json has as \"asked\": only a run that names it in --hosts goes there" "$(head -n 1 <<<"$out")" && ! took "$out"'
out=$($Q --hosts ws,far 2>&1) rc=$?
check "... and takes part in one that names it, with no such line" '[ $rc = 0 ] && ! has "left out:" "$out" && took "$out"'
asked false; out=$($Q 2>&1) rc=$?
check "... and with \"asked\": false in every run" '[ $rc = 0 ] && ! has "left out:" "$out" && took "$out"'
asked '"yes"'; out=$($Q 2>&1) rc=$?
check "an \"asked\" that is neither true nor false is refused, named" '[ $rc = 2 ] && has "\"asked\" of far is '"'yes'"', not true or false" "$out"'
echo "{\"archive\": \"$T/archive\", \"hosts\": {\"ws\": {\"repo\": \"$R\", \"asked\": true}}}" > "$T/hostsq.json"; out=$($Q 2>&1) rc=$?
check "every host \"asked\" and none named: refused" '[ $rc = 2 ] && has "has every host as \"asked\": name one in --hosts" "$out"'

# ---- a checkout that a stopped run left between two commits (hosts1: one slot; far's tree is $T/area/far2-src)
A=$(git -C "$R" rev-parse HEAD); S5=$T/area/far2-src
echo two > "$R/tests/golden/good2.txt"; echo new > "$R/tests/golden/good1.txt"; git -C "$R" add -A
git -C "$R" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -qm two; B=$(git -C "$R" rev-parse HEAD)
H1="python3 -I $TOOLS/shared-test.py --hosts far --hosts-file $T/hosts1.json"
$H1 $A good1 > /dev/null 2>&1
gd() { git -C "$S5" rev-parse --absolute-git-dir; }
half() { git -C "$S5" checkout -q -f --detach $A; echo new > "$S5/tests/golden/good1.txt"; echo "${1:-two}" > "$S5/tests/golden/good2.txt"
         echo $B > "$(gd)/shared-test.to"; }
clean() { [ -z "$(git -C "$S5" status --porcelain)" ] && [ "$(git -C "$S5" rev-parse HEAD)" = "$1" ]; }
plog() { cat "$(ls -d "$T"/archive*/*/*/logs/far-prepare.log | xargs ls -t | head -1)"; } # the last run's prepare on far
half; out=$($H1 $B good1 2>&1) rc=$?
check "a checkout stopped halfway is finished: every file is one of the two commits'" '[ $rc = 0 ] && has "1 pass" "$out" && clean $B'
# 2026-12-23, popola: stopped on the way to a commit with a new test, finished to one without it, then every commit that has
# it was refused, by a file that no commit of the tree's had put there
half; git -C "$S5" update-index -q --refresh; : > "$(gd)/index.lock"; touch -d '5 minutes ago' "$(gd)/index.lock"
out=$($H1 $A good1 2>&1) rc=$?; log=$(plog)
check "... to a commit without the stopped one's new file: that file goes, and so does the killed git's index.lock" '[ $rc = 0 ] && has "1 pass" "$out" && clean $A && [ ! -e "$S5/tests/golden/good2.txt" ] && [ ! -e "$(gd)/index.lock" ]'
check "... named in the log, with where the run was going" 'has "2 files that are not of its commit (a run was stopped here on its way to ${B:0:10})" "$log" && has "?? tests/golden/good2.txt" "$log" && has " M tests/golden/good1.txt" "$log"'
git -C "$S5" checkout -q -f --detach $A; echo mine > "$S5/tests/golden/good2.txt"; mkdir -p "$S5/left"; echo x > "$S5/left/over file.txt"
echo edit > "$S5/tests/golden/good1.txt"; out=$($H1 $B good1 2>&1) rc=$?; log=$(plog)
check "a file in the way, one that is not, and an edit: the slot's tree is made the commit's" '[ $rc = 0 ] && has "1 pass" "$out" && clean $B && [ "$(cat "$S5/tests/golden/good2.txt")" = two ] && [ ! -e "$S5/left/over file.txt" ]'
blob() { git -C "$S5" cat-file -p "$(sed -n "s#^   .. $1 \([0-9a-f]*\)\$#\1#p" <<<"$log" | grep -xE '[0-9a-f]{40}')"; }
check "... each is named in the log, and its blob keeps what was in it" '[ "$(blob tests/golden/good2.txt)" = mine ] && [ "$(blob tests/golden/good1.txt)" = edit ] && [ "$(blob "left/over file.txt")" = x ]'
git -C "$S5" checkout -q -b somebodys; echo mine > "$S5/tests/golden/good1.txt"; out=$($H1 $A good1 2>&1) rc=$?
check "a tree on a branch is somebody's: refused, nothing in it touched" '[ $rc != 0 ] && has "is on the branch somebodys" "$out" && [ "$(cat "$S5/tests/golden/good1.txt")" = mine ] && [ "$(git -C "$S5" symbolic-ref --short HEAD)" = somebodys ]'
check "... and the report says it on its first line" 'grep -qE "^shared-test [0-9a-f]{12} \(slot 1\): .*; FAR DEAD: .*is on the branch somebodys" <<<"$out"'
out=$(python3 -I $TOOLS/shared-test.py --hosts far --hosts-file "$T/hosts2.json" $B good1 2>&1) rc=$?
check "a slot that no host could prepare: the run takes another, once, and says the host's error" '[ $rc = 3 ] && has "no host could prepare slot 1" "$out" && has "1 pass" "$out" && has "is on the branch somebodys" "$out"'
check "... on the first line too, with the slot" 'grep -qE "^shared-test [0-9a-f]{12} \(slot 2\): 1 tests, 1 pass; .*; FAR DEAD in slot 1: " <<<"$out"'
git -C "$S5" checkout -q -f --detach $A; git -C "$S5" branch -q -D somebodys

# ---- LAN cache (HTTP/1.1 + CRSH v1), offload helpers & subcommand refusals
out=$(python3 -I - "$TOOLS/shared-test.py" "$T" <<'PY' 2>&1
import http.client, importlib.util, json, os, shutil, socket, struct, subprocess, sys, tempfile, time
spec = importlib.util.spec_from_file_location('st', sys.argv[1])
st = importlib.util.module_from_spec(spec); spec.loader.exec_module(st)
tmp = sys.argv[2]
bad = []
def ok(name, cond):
    print(('ok   ' if cond else 'FAIL ') + name)
    if not cond: bad.append(name)

# cmake define helpers
defs = st.extract_cmake_defines(['-DXSPE_CTIL_WORKERS=8', '-DXSPE_SEARCH_CACHE:PATH=/a/b', '-G', 'Ninja'])
ok('extract_cmake_defines parses -DVAR=VAL and -DVAR:TYPE=VAL',
   defs == {'XSPE_CTIL_WORKERS': '8', 'XSPE_SEARCH_CACHE': '/a/b'})
ov = st.override_cmake_define(['-DXSPE_CTIL_WORKERS=8', '-DFOO=1'], 'XSPE_CTIL_WORKERS', '4')
ok('override_cmake_define replaces existing define', ov == ['-DXSPE_CTIL_WORKERS=4', '-DFOO=1'])
ov2 = st.override_cmake_define(['-DFOO=1'], 'XSPE_CTIL_WORKERS', '2')
ok('override_cmake_define appends missing define', ov2 == ['-DFOO=1', '-DXSPE_CTIL_WORKERS=2'])

# a kept tree takes the commit's own default of what is built, a host's own setting still wins (real cmake)
class H: repo = src = build = '/x'; kept = adb = github = ''; guest = False; lock = False; nice = 0; pin = ''; configure = ['-DXSPE_BUILD_B=OFF']
script = st.prepare_script(H, 'a' * 40, 'ps2')
ok('prepare_script forgets the kept build options, quoted, before the settings',
   " -U 'XSPE_BUILD_*' -DXSPE_MACHINE=ps2 -DXSPE_ENABLE_TESTING=ON -DXSPE_ACCEPT=OFF -DXSPE_BUILD_B=OFF" in script)
cmake = next((c for c in ('/usr/bin/cmake', '/usr/local/bin/cmake') if os.access(c, os.X_OK)), None)
if cmake is None:
    print('skip  no real cmake here: the kept option default is not tried')
else:
    ot = os.path.join(tmp, 'options'); os.makedirs(ot)
    def conf(default, args):
        with open(ot + '/CMakeLists.txt', 'w') as f:
            f.write('cmake_minimum_required(VERSION 3.28)\nproject(t NONE)\n'
                    'option(XSPE_BUILD_A "a" %s)\noption(XSPE_BUILD_B "b" %s)\n'
                    'message(STATUS "A=${XSPE_BUILD_A} B=${XSPE_BUILD_B} M=${XSPE_MACHINE}")\n' % (default, default))
        r = subprocess.run([cmake, '-S', ot, '-B', ot + '/b', *args], capture_output=True, text=True)
        return next((l[3:] for l in r.stdout.splitlines() if l.startswith('-- A=')), r.stdout + r.stderr)
    args = [a for a in st.cmake_args_for('ps2') if a not in ('-G', 'Ninja')] + ['-DXSPE_BUILD_B=OFF']
    first, second = conf('OFF', args), conf('ON', args)
    ok('a kept tree takes a changed default, not a changed host setting',
       (first, second) == ('A=OFF B=OFF M=ps2', 'A=ON B=OFF M=ps2'))

# memory: a unit that needs the kit goes to no machine under twice what its compile takes
q = 'kit:\n  input: phony\n    kit.ps3.cell.hle\n    | gen/x.lisp\n  outputs:\n    all\n'
ok('kit_tests: the tests whose own command names the kit', st.kit_tests([
    {'name': 'a', 'command': ['/b/kit.ps3.cell.hle', '--x']}, {'name': 'b', 'command': ['cmake', '-DX=/b/gen/x.lisp']},
    {'name': 'c', 'command': ['cmake', '-DKIT=/b/kit.ps3.cell.hle']}, {'name': 'd'}], q) == {'a', 'c'})
u = st.Unit(['a'], ['a'], [], 5, False, 0); u.mem = 4.0
ok('a kit of 4 GB goes to 16 GB, not to 3.8, and where the memory is not known', st.capable(u, {'name': 'h', 'mem': 16}, 0) == ''
   and 'takes 4 GB' in st.capable(u, {'name': 'h', 'mem': 3.8}, 0) and st.capable(u, {'name': 'h'}, 0) == '')
ok('used: the CPUs, the wait for the disk and the swap between two looks', st.used(
    'cpu 100 50 850\nswap 10 20\npage 4096\n', 'cpu 400 150 1450\nswap 1010 20\npage 4096\n') ==
    'CPUs 30 % busy, 10 % waiting for the disk; swap 4 MB in, 0 MB out' and st.used('', 'cpu 1 1 1') == '')

# the copy to another machine: by content, with the other machine played by a local folder behind a stub ssh
sbin = os.path.join(tmp, 'sync-bin')
os.makedirs(sbin)
with open(os.path.join(sbin, 'ssh'), 'w') as f:
    f.write('#!/bin/sh\nwhile [ "$1" = -o ]; do shift 2; done\nshift\nexec sh -c "$*"\n')
os.chmod(os.path.join(sbin, 'ssh'), 0o755)
os.environ['PATH'] = sbin + os.pathsep + os.environ['PATH']

def put(tree, rel, text, mtime=None):
    path = os.path.join(tree, rel)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, 'w') as f:
        f.write(text)
    if mtime:
        os.utime(path, (mtime, mtime))

def listing(tree):
    return sorted(os.path.relpath(os.path.join(r, f), tree) for r, ds, fs in os.walk(tree)
                  for f in fs + [d for d in ds if os.path.islink(os.path.join(r, d))])

sa, sb, far = (os.path.join(tmp, d) for d in ('sync-a', 'sync-b', 'sync far'))
keep = ('docs/build-models.md', 'src/out', 'src/x.c', 'src/same.c', 'src/run.sh', 'gone/dir/y.c', 'swap/z.c')
for rel in keep:
    put(sa, rel, rel)
for rel in ('build/x.c', 'build-ps2/x.c', 'sub/build-1/x.c', 'out/x.c', 'src/x.o', '.cache/x'):
    put(sa, rel, rel)
os.symlink('src', os.path.join(sa, 'ln'))
os.symlink('x.c', os.path.join(sa, 'src/alias'))
first = st.sync_source(sa, 'far', far)
ok('the source copy keeps docs/build-models.md and links, and leaves out build folders',
   listing(far) == sorted(keep + ('ln', 'src/alias')) and first == {'sent': 9, 'deleted': 0})
past = time.time() - 1000
for rel in ('src/x.c', 'src/same.c'):
    os.utime(os.path.join(far, rel), (past, past))
put(far, 'src/x.o', 'the object')
put(far, 'build-ps2/kept', 'the build')
made = os.stat(os.path.join(far, 'src/x.o')).st_mtime_ns
for rel in ('src/same.c', 'docs/build-models.md', 'src/out', 'ln_', 'swap'):
    if rel == 'swap':
        put(sb, rel, 'a file where a folder was')
    elif rel != 'ln_':
        put(sb, rel, rel)
put(sb, 'src/x.c', 'other c', mtime=past - 1000)  # older than the object, and the same size as before
put(sb, 'src/run.sh', 'src/run.sh')
os.chmod(os.path.join(sb, 'src/run.sh'), 0o755)
os.symlink('docs', os.path.join(sb, 'ln'))
os.symlink('x.c', os.path.join(sb, 'src/alias'))
same = os.stat(os.path.join(far, 'src/same.c')).st_mtime_ns
second = st.sync_source(sb, 'far', far)
ok('a file of other content is newer than the object, though its own time is older',
   open(os.path.join(far, 'src/x.c')).read() == 'other c' and os.stat(os.path.join(far, 'src/x.c')).st_mtime_ns >= made)
ok('a file of the same content is not touched', os.stat(os.path.join(far, 'src/same.c')).st_mtime_ns == same)
ok('a deleted file, a mode bit, a link and a file in a folder\'s place arrive; the folders left out stay',
   listing(far) == sorted(['docs/build-models.md', 'src/out', 'src/x.c', 'src/same.c', 'src/run.sh', 'swap', 'ln',
                           'src/alias', 'src/x.o', 'build-ps2/kept'])
   and os.access(os.path.join(far, 'src/run.sh'), os.X_OK) and os.readlink(os.path.join(far, 'ln')) == 'docs'
   and not os.path.exists(os.path.join(far, 'gone')) and second == {'sent': 4, 'deleted': 2})
times = {rel: os.lstat(os.path.join(far, rel)).st_mtime_ns for rel in listing(far)}
third = st.sync_source(sb, 'far', far)
ok('the same tree again sends and touches nothing',
   third == {'sent': 0, 'deleted': 0} and times == {rel: os.lstat(os.path.join(far, rel)).st_mtime_ns for rel in times})
os.unlink(far + '.sent')
past_all = {rel: time.time() - 1000 for rel in listing(far)}
for rel, t in past_all.items():
    os.utime(os.path.join(far, rel), (t, t), follow_symlinks=False)
fourth = st.sync_source(sb, 'far', far)
ok('a copy with no record of a whole send gets every file once, newer than before',
   fourth == {'sent': 8, 'deleted': 0} and os.path.exists(far + '.sent')
   and os.stat(os.path.join(far, 'src/same.c')).st_mtime > time.time() - 500
   and st.sync_source(sb, 'far', far) == {'sent': 0, 'deleted': 0})

# the line: the least work first, nobody who waited LINE_AGE passed by a younger one
now = 1e9
order = sorted({'head': {'came': now - 5, 'head': True, 'est': 9000}, 'old': {'came': now - st.LINE_AGE, 'est': 8000},
                'short': {'came': now - 10, 'est': 20}, 'long': {'came': now - 600, 'est': 900},
                'older-tool': {'came': now - 700}}.items(), key=lambda kv: st.line_place(kv[1], kv[0], now))
ok('the line: a run that gave its slot away, then the aged, then the least work',
   [k for k, _ in order] == ['head', 'old', 'short', 'long', 'older-tool'])
w = {'a_one': 30.0, 'a_two': 50.0, 'b': 7.0}
ok('the estimate: past times, the default for the unknown, -R its timed matches, a build where no tree is there',
   st.estimate(['a_one', 'new'], None, w, 10, True) == 40 and st.estimate(None, '^a_', w, 10, True) == 80
   and st.estimate(['b'], None, w, 10, False) == 7 + st.BUILD_COST and st.estimate(None, None, w, 10, True) == st.RANGE_COST)
put(far, 'src/same.c', 'SRC/same.c', mtime=same / 1e9)
ok('a file changed over there, its size and time kept, is sent again',
   st.sync_source(sb, 'far', far) == {'sent': 1, 'deleted': 0} and open(os.path.join(far, 'src/same.c')).read() == 'src/same.c')

# safe_cache_relpath strict validation
h64 = 'a' * 64
ok('safe_cache_relpath accepts valid ccache/ctil/search keys',
   st.safe_cache_relpath('ab/cdef0123-45R', 'ccache') == 'ab/cdef0123-45R'
   and st.safe_cache_relpath(h64 + '.run', 'ctil') == h64 + '.run'
   and st.safe_cache_relpath(h64 + '.inputs', 'ctil') == h64 + '.inputs'
   and st.safe_cache_relpath(h64 + '.lisp', 'search') == h64 + '.lisp')
ok('safe_cache_relpath rejects traversal, bad chars, and wrong extensions',
   st.safe_cache_relpath('../etc/passwd', 'ccache') is None
   and st.safe_cache_relpath('/abs/path', 'ccache') is None
   and st.safe_cache_relpath('a\\b', 'ccache') is None
   and st.safe_cache_relpath('short.run', 'ctil') is None
   and st.safe_cache_relpath(h64 + '.exe', 'ctil') is None
   and st.safe_cache_relpath(h64 + '.run', 'search') is None)
ok("safe_cache_relpath takes the solver's kept answers, by their whole name only",
   st.safe_cache_relpath('sat-' + h64 + '-200000', 'search') == 'sat-' + h64 + '-200000'
   and st.safe_cache_relpath('sat-' + h64, 'search') is None
   and st.safe_cache_relpath('sat-' + h64 + '-2/../x', 'search') is None
   and st.safe_cache_relpath('sat-' + h64 + '-200000', 'ctil') is None)

# AArch64 ELF detection
elf_a64 = os.path.join(tmp, 'fake-a64.elf')
elf_x86 = os.path.join(tmp, 'fake-x86.elf')
open(elf_a64, 'wb').write(b'\x7fELF\x02\x01\x01' + b'\x00' * 11 + struct.pack('<H', 183))
open(elf_x86, 'wb').write(b'\x7fELF\x02\x01\x01' + b'\x00' * 11 + struct.pack('<H', 62))
ok('is_aarch64_elf distinguishes aarch64 from x86-64',
   st.is_aarch64_elf(elf_a64) and not st.is_aarch64_elf(elf_x86))

# offload probe, per-host safe limits & auto host selection
pr_pop = st.parse_offload_probe('load 0.5\nrun 0\nncpu 4\nmem_mb 3800\nfree_mb 7800\nos linux\nhas_rsync 1\nhas_crsh 1\n')
pr_dev = st.parse_offload_probe('load 1.0\nrun 1\nncpu 8\nmem_mb 16000\nfree_mb 80000\nos freebsd\nhas_rsync 0\nhas_crsh 0\n')
pr_low = st.parse_offload_probe('load 0.0\nrun 0\nncpu 8\nmem_mb 16000\nfree_mb 512\nos linux\nhas_rsync 1\nhas_crsh 1\n')
lim_pop = st.offload_limits('popola', {'cap': 4}, pr_pop)
lim_dev = st.offload_limits('devola', {'cap': 8}, pr_dev)
ok('offload_limits caps low-RAM/low-disk popola and high-RAM devola safely',
   lim_pop['build_jobs'] == 3 and lim_pop['ctil_workers'] == 2 and lim_pop['remote_only_ccache']
   and lim_pop['search_budget_mb'] == 256
   and lim_dev['build_jobs'] == 6 and lim_dev['ctil_workers'] == 4 and lim_dev['search_budget_mb'] == 512)
cands = [
    ('popola', {'cap': 4, 'speed': 0.5}, pr_pop),
    ('devola', {'cap': 8, 'speed': 0.9}, pr_dev),
    ('full', {'cap': 8, 'speed': 1.0}, pr_low),
]
picked, _, _ = st.pick_offload_host(cands, need_linux=False, min_free_mb=2048)
ok('pick_offload_host skips low-disk host and picks highest free_lanes*speed', picked == 'devola')
picked_lin, _, _ = st.pick_offload_host(cands, need_linux=True, min_free_mb=2048)
ok('pick_offload_host respects need_linux=True', picked_lin == 'popola')
pr_dev_busy = st.parse_offload_probe('load 1.0\nrun 1\nncpu 8\nmem_mb 16000\nfree_mb 80000\nos freebsd\nhas_rsync 0\nhas_crsh 0\noffload_busy 1\n')
picked_unbusy, _, _ = st.pick_offload_host([('devola', {'cap': 8, 'speed': 0.9}, pr_dev_busy), ('popola', {'cap': 4, 'speed': 0.5}, pr_pop)], min_free_mb=2048)
ok('pick_offload_host avoids offload_busy=1 host and picks free popola', pr_dev_busy['offload_busy'] and picked_unbusy == 'popola')

# CacheServer refuses wildcard bind without allow_any
try:
    st.CacheServer(bind='0.0.0.0', port=0, ccache_dir=os.path.join(tmp, 'cc0'),
                   ctil_dirs=[os.path.join(tmp, 'ct0')], search_dir=os.path.join(tmp, 'sr0'))
    ok('CacheServer refuses 0.0.0.0 without allow_any', False)
except st.Refused:
    ok('CacheServer refuses 0.0.0.0 without allow_any', True)

# CacheServer HTTP/1.1 keep-alive + CRSH v1 binary socket end-to-end
croot = os.path.join(tmp, 'lan-cache-test')
ct1, ct2 = os.path.join(croot, 'ctil1'), os.path.join(croot, 'ctil2')
os.makedirs(ct2, exist_ok=True)
open(os.path.join(ct2, h64 + '.run'), 'wb').write(b'fallback-ctil-bytes')
with st.CacheServer(bind='127.0.0.1', port=0, ccache_dir=os.path.join(croot, 'ccache'),
                    ctil_dirs=[ct1, ct2], search_dir=os.path.join(croot, 'search')) as srv:
    conn = http.client.HTTPConnection('127.0.0.1', srv.port, timeout=5)
    # 1. HTTP /ccache PUT/GET/HEAD/DELETE
    conn.request('GET', '/ccache/ab/key1')
    r = conn.getresponse(); r.read()
    miss_ok = (r.status == 404)
    conn.request('PUT', '/ccache/ab/key1', body=b'obj-v1', headers={'Content-Length': '6'})
    r = conn.getresponse(); r.read()
    put_ok = (r.status == 201)
    conn.request('GET', '/ccache/ab/key1')
    r = conn.getresponse(); b1 = r.read()
    get_ok = (r.status == 200 and b1 == b'obj-v1')
    conn.request('DELETE', '/ccache/ab/key1')
    r = conn.getresponse(); r.read()
    del_ok = (r.status == 204)
    ok('CacheServer HTTP/1.1 keep-alive GET/PUT/DELETE on /ccache', miss_ok and put_ok and get_ok and del_ok)

    # 2. HTTP /search immutable no-overwrite + /index/search
    skey = 'b' * 64 + '.lisp'
    conn.request('PUT', '/search/' + skey, body=b'(plan 1)', headers={'Content-Length': '8'})
    r = conn.getresponse(); r.read(); st1 = r.status
    conn.request('PUT', '/search/' + skey, body=b'(evil 2)', headers={'Content-Length': '8'})
    r = conn.getresponse(); r.read(); st2 = r.status
    conn.request('GET', '/search/' + skey)
    r = conn.getresponse(); sb = r.read()
    conn.request('GET', '/index/search')
    r = conn.getresponse(); idx = r.read().decode()
    ok('CacheServer /search is immutable (no overwrite) and listed in /index/search',
       st1 == 201 and st2 == 200 and sb == b'(plan 1)' and skey in idx)

    # 3. HTTP /ctil read-through across fallback dir + traversal 400
    conn.request('GET', '/ctil/' + h64 + '.run')
    r = conn.getresponse(); cb = r.read()
    conn.request('GET', '/ccache/../secret')
    r = conn.getresponse(); r.read(); bad_st = r.status
    conn.request('GET', '/health')
    r = conn.getresponse(); health = json.loads(r.read().decode())
    ok('CacheServer /ctil read-through, traversal rejected (400), /health stats',
       cb == b'fallback-ctil-bytes' and bad_st == 400 and health['ok'] and health['ctil_hits'] == 1)
    conn.close()

    # 4. CRSH v1 binary Unix socket protocol (GET/PUT/overwrite/REMOVE/STOP)
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect(srv.crsh_sock)
    greet = s.recv(3)
    k = b'\xde\xad\xbe\xef'
    s.sendall(b'\x00' + bytes([len(k)]) + k)  # GET miss
    g0 = s.recv(1)
    s.sendall(b'\x01' + bytes([len(k)]) + k + b'\x00' + struct.pack('<Q', 5) + b'hello')  # PUT
    p0 = s.recv(1)
    s.sendall(b'\x01' + bytes([len(k)]) + k + b'\x00' + struct.pack('<Q', 5) + b'other')  # PUT no-overwrite -> noop
    p1 = s.recv(1)
    s.sendall(b'\x00' + bytes([len(k)]) + k)  # GET hit
    gh = s.recv(1)
    gl = struct.unpack('<Q', s.recv(8))[0]
    gv = s.recv(gl)
    s.sendall(b'\x02' + bytes([len(k)]) + k)  # REMOVE
    rm0 = s.recv(1)
    s.sendall(b'\x03')  # STOP
    st0 = s.recv(1)
    s.close()
    ok('CacheServer CRSH v1 binary protocol (greeting, GET, PUT, no-overwrite, REMOVE, STOP)',
       greet == b'\x01\x01\x00' and g0 == b'\x01' and p0 == b'\x00' and p1 == b'\x01'
       and gh == b'\x00' and gv == b'hello' and rm0 == b'\x00' and st0 == b'\x00')

    # 5. Live ccache 4.x CRSH hit test when ccache with crsh-storage + a C compiler are installed
    cc = shutil.which('ccache')
    compiler = shutil.which('clang') or shutil.which('cc')
    if cc and compiler and 'crsh-storage' in subprocess.run([cc, '--version'], capture_output=True, text=True).stdout:
        csrc = os.path.join(croot, 'sample.c'); cobj = os.path.join(croot, 'sample.o')
        open(csrc, 'w').write('int add1(int x) { return x + 1; }\n')
        cenv = dict(os.environ, CCACHE_DIR=os.path.join(croot, 'local-cc'),
                    CCACHE_REMOTE_STORAGE='crsh:' + srv.crsh_sock, CCACHE_REMOTE_ONLY='1', CCACHE_NOCOMPRESS='1')
        before_hits = srv.store.snapshot()['ccache_hits']
        r1 = subprocess.run([cc, compiler, '-c', csrc, '-o', cobj], env=cenv, capture_output=True)
        os.unlink(cobj)
        r2 = subprocess.run([cc, compiler, '-c', csrc, '-o', cobj], env=cenv, capture_output=True)
        after = srv.store.snapshot()
        ok('live ccache 4.x CRSH remote compile hit over Unix socket',
           r1.returncode == 0 and r2.returncode == 0 and after['ccache_hits'] > before_hits and after['ccache_puts'] >= 2)

sys.exit(1 if bad else 0)
PY
) || fail=1
echo "$out"
grep -q "^FAIL " <<<"$out" && fail=1

out=$(python3 -I $TOOLS/shared-test.py build --host nope --hosts-file "$T/hosts2.json" --src "$T" 2>&1) rc=$?
check "build with unknown host is refused, named" '[ $rc = 2 ] && has "--host '\''nope'\'' is not a remote host" "$out"'
out=$(python3 -I $TOOLS/shared-test.py cache-sync nope --hosts-file "$T/hosts2.json" 2>&1) rc=$?
check "cache-sync with unknown host is refused, named" '[ $rc = 2 ] && has "host '\''nope'\'' is not a remote host" "$out"'
out=$(python3 -I $TOOLS/shared-test.py poco-ctil 2>&1) rc=$?
check "poco-ctil with no args is refused" '[ $rc = 2 ] && has "pass ctil arguments after --" "$out"'

# Verify board() passes --client-pid cleanly into isolated AGENT_BOARD_FILE (never live board)
out=$(python3 -I - "$TOOLS/shared-test.py" "$AGENT_BOARD_FILE" <<'PY' 2>&1
import importlib.util, json, os, sys
spec = importlib.util.spec_from_file_location('st', sys.argv[1])
st = importlib.util.module_from_spec(spec); spec.loader.exec_module(st)
bf = sys.argv[2]
bid = 'shared-build-%d-testbox' % os.getpid()
st.board('open', bid, host='testbox', client_pid=os.getpid(), needs='2 CPUs', what='unit test')
st.board('done', bid, host='testbox', rc=143)
rows = [json.loads(l) for l in open(bf) if l.strip()]
opens = [r for r in rows if r.get('id') == bid and r.get('event') == 'open']
dones = [r for r in rows if r.get('id') == bid and r.get('event') == 'done']
assert opens and opens[-1].get('client_pid') == os.getpid(), opens
assert dones and dones[-1].get('rc') == 143, dones
print('ok')
PY
) rc=$?
check "board() records client_pid and done rc into isolated AGENT_BOARD_FILE" '[ $rc = 0 ] && has "ok" "$out"'

# Verify SIGTERM to `shared-test.py build` writes board('done', ..., rc=143) and clears remote-active lease
mkdir -p "$T/fakebin" "$T/src-sig" "$T/locks-sig"
cat > "$T/fakebin/ssh" <<'EOS'
#!/bin/sh
case "$*" in
  *"sh -s"*)
    body=; while IFS= read -r l; do body="$body$l
"; [ "$l" = "# the end" ] && break; done
    case "$body" in
      *"offload_busy"*)
        printf 'os Linux\nncpu 4\nmem_mb 4096\nfree_mb 10000\nload 0.1\nrun 0\nhas_rsync 0\nhas_crsh 0\nhas_ccache 0\noffload_busy 0\n'
        exit 0 ;;
      *"echo @@LOCKED"*)
        echo @@LOCKED; sleep 30
        exit 0 ;;
      *)
        sleep 30
        exit 0 ;;
    esac ;;
  *) exit 0 ;;
esac
EOS
chmod +x "$T/fakebin/ssh"
echo "hi" > "$T/src-sig/a.txt"
cat > "$T/hosts-sig.json" <<'EOS'
{"archive": "/tmp/st-sig-archive",
 "hosts": {"ws": {"local": true, "repo": "/tmp/r", "build": "/tmp/b"},
           "fakebox": {"ssh": "fakebox", "repo": "/tmp/fb/repo", "build": "/tmp/fb/build", "lanes": 2}}}
EOS
PATH="$T/fakebin:$PATH" CLAUDE_LOCK_DIR="$T/locks-sig" \
    python3 -I "$TOOLS/shared-test.py" build --host fakebox --hosts-file "$T/hosts-sig.json" --sha deadbeefdeadbeefdeadbeefdeadbeefdeadbeef --no-cache --cmd "sleep 30" > "$T/sigb.out" 2>&1 &
sig_pid=$!
for _i in $(seq 1 60); do
    grep -q "shared-build-$sig_pid-fakebox" "$AGENT_BOARD_FILE" 2>/dev/null && break
    sleep 0.1
done
kill -TERM "$sig_pid" 2>/dev/null || true
wait "$sig_pid" 2>/dev/null || true
out=$(python3 -c '
import json, os, sys
bf, bid, ldir = sys.argv[1:4]
rows = [json.loads(l) for l in open(bf) if l.strip()] if os.path.isfile(bf) else []
opens = [r for r in rows if r.get("id") == bid and r.get("event") == "open"]
dones = [r for r in rows if r.get("id") == bid and r.get("event") == "done"]
rem = os.path.join(ldir, "remote-active", "fakebox")
left = os.listdir(rem) if os.path.isdir(rem) else []
assert opens and opens[-1].get("client_pid") == int(sys.argv[4]), ("opens", opens)
assert dones and dones[-1].get("rc") == 143, ("dones", dones)
assert not left, ("leftover leases", left)
print("ok")
' "$AGENT_BOARD_FILE" "shared-build-$sig_pid-fakebox" "$T/locks-sig" "$sig_pid" 2>&1) rc=$?
check "SIGTERM to shared-test.py build writes board done (rc=143) and cleans remote-active lease" '[ $rc = 0 ] && has "ok" "$out"'

# `build` with real folders, "the other machine" being this one behind a stub ssh: what is built is what was asked for
W=$T/bw; mkdir -p "$W/bin" "$W/work" "$W/a" "$W/b"
printf '#!/bin/bash\nwhile [ "$1" = -o ] || [ "$1" = -R ]; do shift 2; done; shift\n[ "$*" != "sh -s" ] || exec setsid sh -s\nexec sh -c "$*"\n' > "$W/bin/ssh"
cat > "$W/bin/cmake" <<'S'
#!/bin/bash
while [ $# -gt 0 ]; do [ "$1" = -S ] && S=$2; [ "$1" = -B ] && B=$2; shift; done
mkdir -p "$B"; echo "CMAKE_HOME_DIRECTORY:INTERNAL=$S" > "$B/CMakeCache.txt"; touch "$B/build.ninja"
S
cat > "$W/bin/ninja" <<'S'
#!/bin/bash
[ "$1" = -C ]; S=$(sed -n 's/^CMAKE_HOME_DIRECTORY:INTERNAL=//p' "$2/CMakeCache.txt")
if [ -e "$W_HOLD" ]; then touch "$W_HOLD.on"; for i in $(seq 600); do [ -e "$W_HOLD" ] || break; sleep 0.05; done; fi
echo "built $(cat "$S/what")"
S
chmod +x "$W/bin/"*
echo commit > "$W/a/what"; git -C "$W/a" init -q; git -C "$W/a" add -A; git -C "$W/a" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -qm c
C=$(git -C "$W/a" rev-parse HEAD); git clone -q "$W/a" "$W/work/repo"; echo edited > "$W/a/what"; echo other > "$W/b/what"
echo "{\"archive\": \"$W/ar\", \"hosts\": {\"ws\": {\"repo\": \"$W/a\"}, \"far\": {\"ssh\": \"far\", \"repo\": \"$W/work/repo\"}}}" > "$W/hosts.json"
bld() { PATH="$W/bin:$PATH" W_HOLD=$W/hold CLAUDE_LOCK_DIR=$W/locks python3 -I "$TOOLS/shared-test.py" build --host far --hosts-file "$W/hosts.json" --no-cache --target x "$@" 2>&1; }
out=$(bld --src "$W/a"; bld --sha "${C:0:9}"; bld --src "$W/a"); rc=$?
check "build: --src, --sha (a short id) and --src again each build their own sources" '[ $rc = 0 ] && [ "$(grep "^built" <<<"$out" | tr "\n" " ")" = "built edited built commit built edited " ]'
check "build: ... and say what they built" 'has "== built from $W/work/offload-src-sha at $C" "$out" && has "== built from $W/work/offload-src, the files of $W/a" "$out"'
echo mine > "$W/work/offload-src-sha/what"; echo x > "$W/work/offload-src-sha/stray"; out=$(bld --sha "${C:0:9}"); rc=$?
check "build: an edit and a stray file in --sha's own tree go, named, and the commit is built" '[ $rc = 0 ] && has "built commit" "$out" && has " M what " "$out" && has "?? stray " "$out" && [ ! -e "$W/work/offload-src-sha/stray" ]'
sed -i "s#=.*offload-src\$#=$W/work/offload-src-sha#" "$W/work/offload-build-ps3/CMakeCache.txt"
out=$(bld --src "$W/a"); rc=$?
check "build: a tree of the other source folder is configured again, said" '[ $rc = 0 ] && has "configured again" "$out" && has "built edited" "$out"'
touch "$W/hold"; bld --src "$W/a" > "$W/1.out" & p1=$!; for i in $(seq 200); do [ -e "$W/hold.on" ] && break; sleep 0.1; done
bld --src "$W/b" > "$W/2.out" & p2=$!; sleep 3; now=$(cat "$W/work/offload-src/what"); rm "$W/hold"; wait $p1; wait $p2
out=$(cat "$W/1.out" "$W/2.out")
check "build: a second run copies nothing until the first has ended" '[ "$now" = edited ] && grep -q "^built edited" "$W/1.out" && grep -q "^built other" "$W/2.out"'
out=$(bld --sha 0123456); rc=$?
check "build: an id that is no commit is refused here, before the wait" '[ $rc = 2 ] && has "0123456 is no commit" "$out"'

# prepare_script skip-reconfigure optimization: skip cmake when no CMake file or config changed
P=$T/prep-skip; mkdir -p "$P/bin" "$P/repo" "$P/build"
cat > "$P/bin/cmake" <<'S'
#!/bin/bash
echo "cmake $*" >> "$P_LOG"
while [ $# -gt 0 ]; do [ "$1" = -B ] && B=$2; shift; done
mkdir -p "$B"
printf 'XSPE_ACCEPT:BOOL=OFF\n' > "$B/CMakeCache.txt"
touch "$B/build.ninja"
echo "-- Build files have been written to: $B"
S
cat > "$P/bin/ninja" <<'S'
#!/bin/bash
echo "ninja $*" >> "$P_LOG"
echo "ninja: no work to do."
S
cat > "$P/bin/ctest" <<'S'
#!/bin/sh
echo '{"tests":[{"name":"t1"}]}'
S
chmod +x "$P/bin/"*
git -C "$P/repo" init -q
echo "cmake_minimum_required(VERSION 3.28)" > "$P/repo/CMakeLists.txt"
echo "(defun f () 1)" > "$P/repo/a.lisp"
git -C "$P/repo" add -A && git -C "$P/repo" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -qm c1
SHA1=$(git -C "$P/repo" rev-parse HEAD)
echo "(defun f () 2)" > "$P/repo/a.lisp"
git -C "$P/repo" add -A && git -C "$P/repo" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -qm c2
SHA2=$(git -C "$P/repo" rev-parse HEAD)
echo "# edit" >> "$P/repo/CMakeLists.txt"
git -C "$P/repo" add -A && git -C "$P/repo" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -qm c3
SHA3=$(git -C "$P/repo" rev-parse HEAD)
echo "(defun g () 3)" > "$P/repo/b.lisp"
git -C "$P/repo" add -A && git -C "$P/repo" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -qm c4
SHA4=$(git -C "$P/repo" rev-parse HEAD)
run_prep() {
    python3 - "$TOOLS" "$P" "$1" "$2" <<'E' | PATH="$P/bin:$PATH" P_LOG="$P/ops.log" sh -s
import importlib.util, sys
s = importlib.util.spec_from_file_location('st', sys.argv[1] + '/shared-test.py'); sys.dont_write_bytecode = True; st = importlib.util.module_from_spec(s); s.loader.exec_module(st)
P, sha, extra = sys.argv[2], sys.argv[3], sys.argv[4]
class H: repo = P + '/repo'; src = P + '/wt'; build = P + '/build'; kept = adb = github = ''; guest = False; lock = False; nice = 0; pin = ''; configure = ([extra] if extra else [])
print(st.prepare_script(H, sha, 'ps3'))
E
}
# FreeBSD's sh takes no ${name:0:10}; the sh of this machine may be bash, which does
prep_text() { PATH="$P/none:$PATH" run_prep "$@"; }
mkdir -p "$P/none"; printf '#!/bin/bash\ncat\n' > "$P/none/sh"; chmod +x "$P/none/sh"
out=$(prep_text "$SHA1" "" | grep -nE '\$\{[A-Za-z_]+:[0-9]|\$\{[A-Za-z_]+//|<<<|\[\[ ')
check "prepare: nothing in the far machine's script that sh has not" '[ -z "$out" ] && prep_text "$SHA1" "" | grep -q "skipped cmake"'
: > "$P/ops.log"
out=$(run_prep "$SHA1" "" 2>&1); rc1=$?
check "prepare skip: cold build runs cmake and writes .shared-test-cfg" '[ $rc1 = 0 ] && [ "$(grep -c "^cmake " "$P/ops.log")" = 1 ] && [ -s "$P/build/.shared-test-cfg" ]'
: > "$P/ops.log"
out=$(run_prep "$SHA2" "" 2>&1); rc2=$?
check "prepare skip: lisp-only modify skips cmake and runs ninja build.ninja" '[ $rc2 = 0 ] && [ "$(grep -c "^cmake " "$P/ops.log")" = 0 ] && [ "$(grep -c "^ninja -C $P/build build.ninja" "$P/ops.log")" = 1 ]'
: > "$P/ops.log"
out=$(run_prep "$SHA3" "" 2>&1); rc3=$?
check "prepare skip: CMakeLists.txt change runs full cmake" '[ $rc3 = 0 ] && [ "$(grep -c "^cmake " "$P/ops.log")" = 1 ]'
: > "$P/ops.log"
out=$(run_prep "$SHA4" "" 2>&1); rc4a=$?
check "prepare skip: added non-CMake file (file(GLOB)) runs full cmake" '[ $rc4a = 0 ] && [ "$(grep -c "^cmake " "$P/ops.log")" = 1 ]'
: > "$P/ops.log"
out=$(run_prep "$SHA4" "-DFOO=1" 2>&1); rc4=$?
check "prepare skip: changed configure args run full cmake" '[ $rc4 = 0 ] && [ "$(grep -c "^cmake " "$P/ops.log")" = 1 ]'
echo "MANUAL_EDIT:BOOL=ON" >> "$P/build/CMakeCache.txt"
: > "$P/ops.log"
out=$(run_prep "$SHA4" "-DFOO=1" 2>&1); rc5a=$?
check "prepare skip: manual CMakeCache.txt edit forces full cmake" '[ $rc5a = 0 ] && [ "$(grep -c "^cmake " "$P/ops.log")" = 1 ]'
sed -i 's/XSPE_ACCEPT:BOOL=OFF/XSPE_ACCEPT:BOOL=ON/' "$P/build/CMakeCache.txt"
: > "$P/ops.log"
out=$(run_prep "$SHA4" "-DFOO=1" 2>&1); rc5=$?
check "prepare skip: XSPE_ACCEPT=ON forces full cmake" '[ $rc5 = 0 ] && [ "$(grep -c "^cmake " "$P/ops.log")" = 1 ]'

[ "$fail" = 0 ] && echo "test-shared-test: all ok" || { echo "test-shared-test: FAILED"; exit 1; }
