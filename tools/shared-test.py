#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""shared-test.py: one queue of xspe tests at one commit, run on every machine at once.

  shared-test.py SHA [NAME...] [--tests-from-file F | -R REGEX | --range A..B] [--hosts NAME,NAME...]
                 [--machine M] [--dry-run] [--timeout S] [--min-batch S] [--default-weight S] [--hosts-file F]
                 [--no-wait] [--accept | --accept-into DIR]

SHA is any revision of xspe (a sha, origin/main, a PR's head); it is resolved in the workstation's clone and every
machine checks out that exact commit (fetched from origin, GIT_TERMINAL_PROMPT=0). The selection is resolved here,
in the workstation's tree configured at SHA: NAMEs, a file of names (one a line, # comments), ctest's -R, or the
tests a range reaches (xspe's tools/ci/affected-tests.py; the range must end at SHA).

Units: a test, or a fixture's setup with every selected test that requires it (a fixture is never split across
machines; xspe's gate fixtures, GATE_FIXTURES, group nothing). Weights: the median of the seconds each test took in
the local trees' CTestCostData.txt and in this tool's past reports (scaled by each host's speed), else
--default-weight. A unit runs only where every test of it is registered (each host's ctest --show-only at SHA),
where its tests would not reach --timeout at that host's speed, and, for a RUN_SERIAL test (GPU, audio, a window),
only on a host with "gpu": true.

Each host keeps its own checkout and build tree (the hosts file says where) and pulls work: when it has room (its
CPUs less what runs there, from /proc/loadavg or ps; on the workstation also lock.sh line's build slots), it takes the
heaviest unit it can run, then lighter ones up to about one lane each, and runs them in one
tools/ci/run-tests.py --build B NAME... (on the workstation under lock.sh build, or gpu-shared for RUN_SERIAL tests,
with no -j; elsewhere at nice, -j its room). A slower host leaves a unit that would outlast the rest of the queue
there and take it more than twice as long as on another host with room. JUnit files and logs come back over ssh. A host that cannot be reached, or fails a batch twice, is
reported and its units go back to the queue.

Several runs go at once, one a slot: the hosts file's "slots" (default 3). Slot K has its own checkout and build tree
on every host: the configured "src" and "build" with {slot} replaced by K, or, with no {slot} in them, as they are
for slot 1 and with -sK appended for the others; the caches the "configure" arguments name stay shared. A run takes
the first free slot (one whose checkout here is at SHA first), held with a flock on ARCHIVE/.lock (slot 1) or
ARCHIVE/.lock-K. When every slot is taken it waits in line (ARCHIVE/.queue/, first come first served) and says who
holds each slot and since when; --no-wait refuses instead. A host's cap is shared by the slots: the lanes each run's
batches hold on it are kept in ARCHIVE/.slot-K.json, and a host's room is its CPUs less the busy ones or the lanes
the other runs hold there, whichever is more. On a host, the slots fetch into its clone one at a time.

--accept (or --accept-into DIR) runs on this machine only and passes --accept to run-tests.py, which writes the
selected tests' goldens in the slot's checkout and checks them; the files a batch changed there are copied into the
caller's tree (DIR, else the git tree of the current folder, which must be at SHA) and the checkout is put back.

--dry-run prepares the workstation's tree only (to resolve the selection), reads each other host's test list when
its tree is already at SHA, and prints the units, weights and the expected assignment; it runs no test.

The hosts file: --hosts-file, else SHARED_TEST_HOSTS, else $XDG_CONFIG_HOME/shared-test/hosts.json
(tools/shared-test.hosts.example.json shows its keys). Each run writes ARCHIVE/<date>/<time>-<sha>/: plan.txt,
report.txt, report.tsv (test, status, host, seconds, batch), junit/<host>/b<N>/*.xml and logs/. SIGTERM (timeout,
kill) stops a run as Ctrl-C does, its children too.

Exit 0 when every selected test passed or was skipped; 1 when one failed, timed out or did not run; 2 on a refused
argument (named, with the value given); 3 when every test passed but a host failed (said in the report)."""
import argparse, contextlib, fcntl, glob, hashlib, io, json, os, re, shlex, shutil, signal, statistics, subprocess, sys
import tarfile, threading, time
import xml.etree.ElementTree as ET

HERE = os.path.dirname(os.path.abspath(__file__))
POLL = 20          # seconds between two looks at a host with no room or nothing to take
SLOT_FD = 213     # the fd of this run's slot lock, which its local batches inherit
MAX_TRIES = 3      # a unit sent back this many times is reported not run
HOST_STRIKES = 2   # a host whose batches fail this many times is dropped
SLOT_POLL = 2      # seconds between two looks at the slots while waiting for one
SLOT_SAY = 300     # a run waiting for a slot says so again after this many seconds without news
FAILED = ('fail', 'timeout', 'notrun', 'missing')


class Refused(Exception):
    """an argument or setting refused: exit 2"""


class HostError(Exception):
    """a host could not do what it was asked: reported, its units go back to the queue"""


# ---------------------------------------------------------------- pure parts (tools/test-shared-test.sh)

class Unit:
    def __init__(self, names, selected, fixtures, weight, serial, known):
        self.names = names          # every test the run names: the selected ones and the setups they need
        self.selected = selected    # the ones the selection asked for
        self.fixtures = fixtures    # the fixtures that hold it together (none: a test alone)
        self.weight = weight        # seconds, on a host of speed 1
        self.serial = serial        # a RUN_SERIAL test in it: a GPU, audio or window test
        self.known = known          # how many of its tests had a past time
        self.excluded = set()       # hosts that refused it
        self.tries = 0
        self.max_test = 0.0         # its heaviest test, seconds at speed 1

    def label(self):
        if self.fixtures:
            return 'fixture %s%s (%d tests)' % (self.fixtures[0], ' +%d' % (len(self.fixtures) - 1)
                                                if len(self.fixtures) > 1 else '', len(self.names))
        return self.names[0]


def props_of(show_only):
    """{name: {property: value}} from ctest --show-only=json-v1's object"""
    return {t['name']: {p['name']: p['value'] for p in t.get('properties', [])} for t in show_only.get('tests', [])}


def group_units(props, selected, gate=(), weights=None, default_weight=10.0):
    """the units of SELECTED (names of PROPS): each test with the setups (and cleanups) of the fixtures it requires,
    transitively, joined with every other selected test that shares one of those fixtures; the fixtures in GATE join
    nothing and add no setup. A selected name PROPS lacks is refused, named"""
    missing = sorted(set(selected) - set(props))
    if missing:
        raise Refused('the tree has no test %s' % ', '.join(missing[:20]) + (' ...' if len(missing) > 20 else ''))
    weights = weights or {}
    gate = set(gate)
    providers = {}
    for n, p in props.items():
        for key in ('FIXTURES_SETUP', 'FIXTURES_CLEANUP'):
            for f in p.get(key) or []:
                providers.setdefault(f, set()).add(n)
    parent = {}

    def find(x):
        parent.setdefault(x, x)
        while parent[x] != x:
            parent[x] = parent[parent[x]]
            x = parent[x]
        return x

    def union(a, b):
        ra, rb = find(a), find(b)
        if ra != rb:
            parent[max(ra, rb)] = min(ra, rb)

    holds = {}  # root -> fixtures
    todo, seen = list(selected), set()
    while todo:
        n = todo.pop()
        if n in seen:
            continue
        seen.add(n)
        find(n)
        for f in props[n].get('FIXTURES_REQUIRED') or []:
            if f in gate:
                continue
            anchor = 'fixture:' + f
            union(n, anchor)
            for s in sorted(providers.get(f, ())):
                union(s, anchor)
                todo.append(s)
    groups = {}
    for n in seen:
        groups.setdefault(find(n), []).append(n)
    for a in parent:
        if a.startswith('fixture:'):
            holds.setdefault(find(a), set()).add(a[len('fixture:'):])
    chosen = set(selected)
    units = []
    for root, names in groups.items():
        names = sorted(names, key=lambda n: (not props[n].get('FIXTURES_SETUP'), n))
        known = [n for n in names if n in weights]
        w = [weights.get(n, default_weight) for n in names]
        u = Unit(names, sorted(set(names) & chosen), sorted(holds.get(root, ())), sum(w),
                 any(props[n].get('RUN_SERIAL') for n in names), len(known))
        u.max_test = max(w)
        units.append(u)
    units.sort(key=lambda u: (-u.weight, u.names[0]))
    return units


def capable(unit, host, timeout):
    """'' when HOST (a dict: name, gpu, speed, registered: a set of names or None for not known yet) can run UNIT,
    else why not"""
    if host['name'] in unit.excluded:
        return 'refused it before'
    if unit.serial and not host.get('gpu'):
        return 'a RUN_SERIAL test (GPU, audio, window) and no GPU'
    reg = host.get('registered')
    if reg is not None:
        lack = [n for n in unit.names if n not in reg]
        if lack:
            return 'not registered there: %s' % ' '.join(lack[:5])
    if timeout and unit.max_test / host.get('speed', 1.0) > 0.8 * timeout:
        return 'its heaviest test, %.0f s here at speed %.2f, nears --timeout %d' % (
            unit.max_test / host.get('speed', 1.0), host.get('speed', 1.0), timeout)
    return ''


def timed_out_again(batch, got, host, hosts, timeout):
    """the units of BATCH to run again elsewhere: those with a test that hit TIMEOUT on HOST (a dict: name, speed)
    while a live host of HOSTS is faster. Such a timeout says the host was too slow (a past time read warm, a search
    gone cold), not that the test fails: each comes back with HOST excluded and its heaviest test raised to what the
    timeout showed (TIMEOUT at HOST's speed), so capable() keeps it off hosts as slow"""
    out = []
    faster = [x for x in hosts if x.get('speed', 1.0) > host.get('speed', 1.0) and x['name'] != host['name']]
    for u in batch:
        if any(got.get(name, ('',))[0] == 'timeout' for name in u.names) and \
                any(x['name'] not in u.excluded for x in faster):
            u.excluded.add(host['name'])
            need = timeout * host.get('speed', 1.0)
            u.weight += max(0.0, need - u.max_test)
            u.max_test = max(u.max_test, need)
            out.append(u)
    return out


def span(units, speed, lanes):
    """the seconds UNITS take together on LANES lanes at SPEED: their heaviest test, or their work spread over the
    lanes (a unit spreads over no more lanes than it has tests), whichever is longer"""
    width = min(max(1, lanes), sum(len(u.names) for u in units))
    return max(max(u.max_test for u in units), sum(u.weight for u in units) / width) / speed


def pick_batch(queue, host, room, hosts, timeout, min_batch=30.0, kinds=(False, True)):
    """the units HOST takes now from QUEUE (heaviest first), for ROOM lanes. First the heaviest it can run, unless
    the unit would take it longer than MIN_BATCH, longer than the rest of the queue takes every host (the horizon), and
    twice as long as on the quickest other host that can run it and had room at its last look: that one is left
    to it. Then lighter ones of the same kind (serial or
    not; KINDS the kinds it has room for) while the batch's work stays within ROOM lanes of the first unit's length
    (MIN_BATCH seconds a lane at least) and within the host's share of the queue (by speed x lanes), MIN_BATCH at
    least: a batch costs its build check and ctest's listing, so a short queue is not cut finer than that. HOSTS:
    the live hosts' dicts (name, speed, lanes, gpu, registered), HOST among them"""
    me = next(h for h in hosts if h['name'] == host)
    mine = [u for u in queue if u.serial in kinds and not capable(u, me, timeout)]
    if not mine or room < 1:
        return []
    total = sum(u.weight for u in queue)
    pool = sum(h.get('speed', 1.0) * h.get('lanes', 1) for h in hosts)
    horizon = total / pool
    speed = me.get('speed', 1.0)

    def leave(u):
        here = span([u], speed, room)
        if here <= max(horizon, min_batch):
            return False
        others = [span([u], h.get('speed', 1.0), h.get('lanes', 1)) for h in hosts
                  if h['name'] != host and not h.get('full') and not capable(u, h, timeout)]
        return bool(others) and here > 2 * min(others)

    first = next((u for u in mine if not leave(u)), None)
    if first is None:
        return []
    share = total * speed * room / pool
    budget = min(room * max(first.weight, min_batch), max(share, first.weight, min_batch))
    batch, used = [first], first.weight
    for u in mine:
        if u is first or u.serial != first.serial or leave(u):
            continue
        if used + u.weight <= budget:
            batch.append(u)
            used += u.weight
    return batch


def simulate(units, hosts, timeout, min_batch=30.0):
    """the expected assignment: each host pulls (pick_batch) when it is free, on its lanes, a batch lasting its span.
    [(host, start, end, [units])], and the units no host can run"""
    queue = list(units)
    free = {h['name']: 0.0 for h in hosts}
    out, last = [], 0.0
    while queue:
        took = False
        for h in sorted(hosts, key=lambda h: (free[h['name']], -h.get('speed', 1.0))):
            name = h['name']
            batch = pick_batch(queue, name, h.get('lanes', 1), hosts, timeout, min_batch)
            if not batch:
                continue
            start = max(free[name], last)
            free[name] = start + span(batch, h.get('speed', 1.0), h.get('lanes', 1))
            last = start
            out.append((name, start, free[name], batch))
            for u in batch:
                queue.remove(u)
            took = True
            break
        if not took:
            break
    return out, queue


def parse_cost_data(text):
    """{test: seconds} from a CTestCostData.txt (lines NAME RUNS AVERAGE, up to the --- line of failed tests)"""
    out = {}
    for line in text.splitlines():
        if line.startswith('---'):
            break
        p = line.split()
        if len(p) == 3:
            try:
                out[p[0]] = float(p[2])
            except ValueError:
                pass
    return out


def parse_report_tsv(text):
    """[(test, status, host, seconds)] from a report.tsv this tool wrote"""
    out = []
    for line in text.splitlines():
        p = line.split('\t')
        if len(p) >= 4 and p[0] != 'test':
            try:
                out.append((p[0], p[1], p[2], float(p[3])))
            except ValueError:
                pass
    return out


def merge_weights(samples):
    """{test: median} of {test: [seconds]}"""
    return {k: statistics.median(v) for k, v in samples.items() if v}


def parse_junit(data):
    """[(test, status, seconds, output)] of a ctest JUnit file: status pass, fail, timeout, skipped (SKIP_RETURN_CODE,
    SKIP_REGULAR_EXPRESSION, disabled) or notrun (a fixture's setup failed, files missing...)"""
    out = []
    for case in ET.fromstring(data).iter('testcase'):
        name = case.get('name')
        try:
            secs = float(case.get('time') or 0)
        except ValueError:
            secs = 0.0
        text = case.findtext('system-out') or ''
        fail, skip = case.find('failure'), case.find('skipped')
        st = case.get('status') or ''
        if fail is not None or case.find('error') is not None or st == 'fail':
            msg = (fail.get('message') if fail is not None else '') or ''
            status = 'timeout' if 'timeout' in msg.lower() else 'fail'
        elif st == 'disabled' or (skip is not None and (skip.get('message') or '').upper().startswith(('SKIP',
                                                                                                    'DISABLED'))):
            status = 'skipped'
        elif skip is not None or st == 'notrun':
            status = 'notrun'
            text = ((skip.get('message') or '') + '\n' + text) if skip is not None else text
        else:
            status = 'pass'
        out.append((name, status, secs, text))
    return out


RANK = {'pass': 0, 'skipped': 1, 'notrun': 2, 'missing': 2, 'timeout': 3, 'fail': 4}


def worst(a, b):
    return a if RANK.get(a, 9) >= RANK.get(b, 9) else b


def parse_probe(text):
    """{load, run, ncpu} from the probe script's lines 'load X', 'run N', 'ncpu N'"""
    out = {}
    for line in text.splitlines():
        p = line.split()
        if len(p) == 2 and p[0] in ('load', 'run', 'ncpu'):
            try:
                out[p[0]] = float(p[1])
            except ValueError:
                pass
    for k in ('load', 'run', 'ncpu'):
        if k not in out:
            raise HostError('the load probe gave no %s line: %r' % (k, text[-200:]))
    return out


def room_of(probe, cap, held=0):
    """lanes free: the CPUs (at most CAP) less those busy, the smaller of the 1-minute load and the processes
    running now (a run that just ended still weighs on the load), or the lanes other runs' batches hold there (HELD:
    they count before the load shows them), whichever is more"""
    busy = max(0, min(round(probe['load']), int(probe['run'])), int(held))
    top = min(int(cap), int(probe['ncpu'])) if cap else int(probe['ncpu'])
    return max(0, top - busy)


def slot_path(path, k):
    """PATH for slot K: its {slot} replaced by K; else PATH itself for slot 1 (the trees of the one-run versions) and
    PATH-sK for the others"""
    if '{slot}' in path:
        return path.replace('{slot}', str(k))
    return path if k == 1 else '%s-s%d' % (path.rstrip('/'), k)


def describe(d, now=None):
    """a slot holder's info (Slots.info) in words"""
    if not d:
        return 'holder unknown (an older shared-test, or one just starting)'
    now = now or time.time()
    since = d.get('since', now)
    who = ' %s' % d['who'] if d.get('who') else ''
    return 'pid %s%s in %s: %s %s, since %s (%d min)' % (
        d.get('pid'), who, os.path.basename(d.get('cwd', '').rstrip('/')) or '?', (d.get('sha') or '?')[:8],
        d.get('what', ''), time.strftime('%H:%M:%S', time.localtime(since)), max(0, now - since) // 60)


def ordinal(n):
    return '%d%s' % (n, 'th' if 10 <= n % 100 <= 20 else {1: 'st', 2: 'nd', 3: 'rd'}.get(n % 10, 'th'))


def lock_room(line):
    """(builds, gpu) from lock.sh line: whether a build may start now (a slot free and nobody waiting for one), and
    whether a gpu-shared test may (no exclusive GPU holder)"""
    m = re.search(r'builds (\d+)/(\d+)(?: \+(\d+))?', line)
    builds = True
    if m:
        held, slots, waiting = int(m.group(1)), int(m.group(2)), int(m.group(3) or 0)
        builds = held < slots and waiting == 0
    gpu = not re.search(r'(?:^|\| )gpu \S.* x(?: \+\d+)?(?: \||$)', line)
    return builds, gpu


def resolve_names(lines):
    """test names from a file's lines: one a line, blank lines and # comments left out"""
    return [l.strip() for l in lines if l.strip() and not l.strip().startswith('#')]


# ---------------------------------------------------------------- hosts

def say(text):
    print('%s shared-test: %s' % (time.strftime('%H:%M:%S'), text), flush=True)


class Host:
    def __init__(self, name, cfg, machine):
        self.name = name
        self.cfg = cfg
        self.ssh = cfg.get('ssh', '')
        sub = machine.replace('/', '-')
        for k in ('repo', 'src', 'build'):
            if not cfg.get(k):
                raise Refused('host %s has no "%s" in the hosts file' % (name, k))
        self.repo = cfg['repo']
        self.sub = sub
        self.use_slot(1)
        self.speed = float(cfg.get('speed', 1.0))
        self.cap = int(cfg.get('cap', 0))
        self.nice = int(cfg.get('nice', 0))
        self.pin = cfg.get('pin', '')
        self.gpu = bool(cfg.get('gpu', False))
        self.lock = cfg.get('lock') or (os.path.join(HERE, 'lock.sh') if not self.ssh else '')
        self.configure = list(cfg.get('configure', []))
        self.state = 'preparing'
        self.registered = None
        self.ncpu = 0
        self.full = False  # no room at its last look
        self.strikes = 0
        self.batches = 0
        self.busy = 0.0
        self.procs = []
        self.nsh = 0

    def use_slot(self, k):
        """this host's checkout and build tree for slot K"""
        self.slot = k
        self.src = slot_path(self.cfg['src'], k)
        self.build = slot_path(self.cfg['build'].replace('{machine}', self.sub), k)

    def view(self):
        return {'name': self.name, 'gpu': self.gpu, 'speed': self.speed, 'registered': self.registered,
                'lanes': self.cap or self.ncpu or 1, 'full': self.full}

    def sh(self, script, log=None, timeout=None):
        """run SCRIPT with sh here, or with ssh on the host; (exit status, stdout bytes). LOG takes the output when
        given (stdout then holds nothing)"""
        cmd = ['sh', '-s'] if not self.ssh else [
            'ssh', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=10', '-o', 'ServerAliveInterval=30',
            '-o', 'ServerAliveCountMax=6', self.ssh, 'sh -s']
        pgfile = None
        if self.ssh:
            # sshd starts the command in a session of its own: its process group, kept in PGFILE, is what
            # stop_all kills there, so a stopped run leaves no batch running on (or holding the tree of) the host
            self.nsh += 1
            pgfile = '/tmp/shared-test-%d-%s-%d.pgid' % (os.getpid(), self.name, self.nsh)
            script = 'ps -o pgid= -p $$ > %s\n%s\nrm -f %s\n' % (pgfile, script.rstrip('\n'), pgfile)
        out = open(log, 'ab') if log else subprocess.PIPE
        try:
            keep = (SLOT_FD,) if not self.ssh and slot_fd_open() else ()
            p = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=out, stderr=subprocess.STDOUT if log else
                                 subprocess.PIPE, pass_fds=keep)
            p.pgfile = pgfile
            self.procs.append(p)
            data, err = p.communicate(script.encode(), timeout=timeout)
        except subprocess.TimeoutExpired:
            p.kill()
            p.communicate()
            raise HostError('%s: no answer in %d s' % (self.name, timeout))
        finally:
            if log:
                out.close()
        if self.ssh and p.returncode == 255:
            words = (err or b'').decode(errors='replace').strip()
            if log:
                lines = [l for l in open(log, errors='replace').read().splitlines() if l.strip()]
                words = ' | '.join(lines[-2:]) + ' (%s)' % log
            raise HostError('%s: ssh %s failed: %s' % (self.name, self.ssh, words[-400:] or 'no words'))
        return p.returncode, data or b''


ENV = 'LC_ALL=C; export LC_ALL; GIT_TERMINAL_PROMPT=0; GIT_ASKPASS=/bin/false; export GIT_TERMINAL_PROMPT GIT_ASKPASS\n'


def script(body):
    """BODY as one braced command, read whole before it runs: its commands then read /dev/null, not the rest of the
    script that sh -s reads on stdin"""
    return ENV + '{\n' + body.rstrip('\n') + '\n} </dev/null\n'


def quiet(h):
    """the prefix that keeps a remote host's command at its nice and on its CPUs"""
    if h.lock:
        return ''
    return 'nice -n %d %s' % (h.nice, 'taskset -c %s ' % shlex.quote(h.pin) if h.pin else '')


def prepare_script(h, sha, machine):
    q = shlex.quote
    args = ' '.join(q(a) for a in ['-G', 'Ninja', '-DXSPE_MACHINE=' + machine, '-DXSPE_ENABLE_TESTING=ON'] +
                    h.configure)
    # the slots of a host share its clone: its fetch and worktree add run one at a time (a flock on fd 9 through
    # python3, which every host has; the git commands do not keep fd 9, so a git gc they leave behind holds nothing)
    return script(f'''R={q(h.repo)} S={q(h.src)} B={q(h.build)} SHA={sha} Q={q(quiet(h))}
[ -d "$R/.git" ] || [ -f "$R/HEAD" ] || {{ echo "@@ERR no git repo at $R: clone xspe there first"; exit 1; }}
G=$(git -C "$R" rev-parse --absolute-git-dir) || {{ echo "@@ERR git rev-parse failed in $R"; exit 1; }}
exec 9>>"$G/shared-test.lock"
python3 -c 'import fcntl; fcntl.flock(9, fcntl.LOCK_EX)' || {{ echo "@@ERR no flock on $G/shared-test.lock"; exit 1; }}
if ! git -C "$R" cat-file -e "$SHA^{{commit}}" 2>/dev/null; then
  echo "== git fetch origin $SHA"
  $Q git -C "$R" fetch -q origin "$SHA" 9>&- || {{ echo "@@ERR git fetch origin $SHA failed in $R (is it pushed?)"; exit 1; }}
fi
if [ -e "$S/.git" ]; then
  d=$(git -C "$S" status --porcelain --untracked-files=no | head -5)
  [ -z "$d" ] || {{ echo "@@ERR $S has changes: $d"; exit 1; }}
  $Q git -C "$S" checkout -q --detach "$SHA" 9>&- || {{ echo "@@ERR git checkout $SHA failed in $S"; exit 1; }}
else
  [ ! -e "$S" ] || {{ echo "@@ERR $S is there and is no git worktree"; exit 1; }}
  git -C "$R" worktree prune 9>&-
  $Q git -C "$R" worktree add -q --detach "$S" "$SHA" 9>&- || {{ echo "@@ERR git worktree add $S failed"; exit 1; }}
fi
exec 9>&-
echo "== $(git -C "$S" log --oneline -1)"
echo "== cmake -S $S -B $B {args}"
$Q cmake -S "$S" -B "$B" {args} > "$B.configure.log" 2>&1 || {{ tail -15 "$B.configure.log"; echo "@@ERR cmake failed: $B.configure.log"; exit 1; }}
tail -2 "$B.configure.log"
echo @@NAMES
$Q ctest --test-dir "$B" --show-only=json-v1 | python3 -c 'import json,sys; print("\\n".join(t["name"] for t in json.load(sys.stdin)["tests"]))'
''')


def peek_script(h, sha):
    """the host's test list when its tree is already at SHA (for --dry-run: nothing is changed)"""
    q = shlex.quote
    return script(f'''S={q(h.src)} B={q(h.build)}
[ "$(git -C "$S" rev-parse HEAD 2>/dev/null)" = {sha} ] && [ -f "$B/CTestTestfile.cmake" ] || {{ echo @@NOTREADY; exit 0; }}
echo @@NAMES
ctest --test-dir "$B" --show-only=json-v1 | python3 -c 'import json,sys; print("\\n".join(t["name"] for t in json.load(sys.stdin)["tests"]))'
''')


# SHARED_TEST_LOADAVG reads a file in place of /proc/loadavg (the gate test's; it reaches a local sh, not ssh)
PROBE = script('''L=${SHARED_TEST_LOADAVG:-/proc/loadavg}
if [ -r "$L" ]; then read a b c r rest < "$L"; echo "load $a"; echo "run $(( ${r%/*} - 1 ))"
else echo "load $(sysctl -n vm.loadavg | awk '{print $2}')"
  echo "run $(ps -AH -o stat= -o comm= | awk '$1 ~ /^R/ && $2 !~ /^idle/ && $2 != "ps" && $2 != "awk"' | wc -l)"; fi
echo "ncpu $(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu)"
''')


def names_after(marker, text):
    if marker not in text:
        return None
    return set(l.strip() for l in text.split(marker, 1)[1].splitlines() if l.strip())


def prepare(h, sha, machine, logdir):
    log = os.path.join(logdir, '%s-prepare.log' % h.name)
    say('%s: fetching %s, configuring %s' % (h.name, sha[:10], h.build))
    t0 = time.time()
    rc, _ = h.sh(prepare_script(h, sha, machine), log=log, timeout=3600)
    text = open(log, errors='replace').read()
    if rc != 0:
        errs = re.findall(r'^@@ERR (.*)$', text, re.M)
        raise HostError('%s: prepare failed (%d): %s' % (h.name, rc, errs[-1] if errs else text.strip()[-400:]))
    names = names_after('@@NAMES', text)
    if not names:
        raise HostError('%s: its tree at %s registers no test (%s)' % (h.name, sha[:10], log))
    say('%s: ready in %.0f s, %d tests registered' % (h.name, time.time() - t0, len(names)))
    return names


def host_probe(h):
    """the host's load probe, and on this machine lock.sh line's words (None elsewhere)"""
    rc, out = h.sh(PROBE, timeout=60)
    probe = parse_probe(out.decode(errors='replace'))
    h.ncpu = int(probe['ncpu'])
    line = None
    if h.lock:
        r = subprocess.run([h.lock, 'line'], capture_output=True, text=True)
        if r.returncode != 0:
            raise HostError('%s: %s line exited %d: %s' % (h.name, h.lock, r.returncode, r.stderr.strip()[-200:]))
        line = r.stdout.strip()
    return probe, line


def host_room(h, probe, line, held=0, by=()):
    """(lanes, kinds, why): the room host H (cap, gpu) has now, from its PROBE, lock.sh LINE (None: no lock.sh) and
    the HELD lanes other runs' batches hold there (BY: whose)"""
    lanes = room_of(probe, h.cap, held)
    kinds = (False, True) if h.gpu else (False,)
    why = 'load %.2f, %d running, %d CPUs' % (probe['load'], probe['run'], probe['ncpu'])
    if held:
        why += ', %d lanes held by other runs (%s)' % (held, ', '.join(by))
    if line is not None:
        builds, gpu = lock_room(line)
        why += '; lock.sh: ' + line
        if not builds:
            return 0, kinds, why
        lanes = max(1, lanes)  # lock.sh gives the jobs
        kinds = tuple(k for k in kinds if gpu or not k)
    return lanes, kinds, why


def run_script(h, names, lanes, serial, label, timeout, accept=False):
    q = shlex.quote
    tests = ' '.join(q(n) for n in names)
    rt = f'env -u DISPLAY -u WAYLAND_DISPLAY python3 tools/ci/run-tests.py --build {q(h.build)} --timeout {timeout}'
    if accept:
        rt += ' --accept'
    if h.lock:
        kind = 'gpu-shared' if serial else 'build'
        cmd = f'LOCK_LABEL={q(label)} {q(h.lock)} {kind} {rt} {tests}'
    else:
        cmd = f'{quiet(h)}{rt} -j {lanes} {tests}'
    return script(f'''cd {q(h.src)} || exit 97
rm -rf {q(h.build)}/Testing/run-tests
{cmd}
echo "@@EXIT $?"
''')


def fetch_junit(h, dest):
    rc, data = h.sh(script(f'tar -cf - -C {shlex.quote(h.build)}/Testing run-tests 2>/dev/null'), timeout=300)
    os.makedirs(dest, exist_ok=True)
    if rc != 0 or not data:
        return []
    files = []
    with tarfile.open(fileobj=io.BytesIO(data)) as t:
        for m in t.getmembers():
            if m.isfile() and m.name.endswith('.xml'):
                path = os.path.join(dest, os.path.basename(m.name))
                with open(path, 'wb') as f:
                    f.write(t.extractfile(m).read())
                files.append(path)
    return files


def git_changed(src):
    """{path: (status, sha1 of its bytes)} of the files git sees changed or new in SRC"""
    r = subprocess.run(['git', '-C', src, 'status', '--porcelain=v1', '-z', '--untracked-files=all'],
                       capture_output=True)
    if r.returncode != 0:
        raise HostError('git status in %s exited %d: %s' % (src, r.returncode,
                                                            r.stderr.decode(errors='replace').strip()[-200:]))
    out, items = {}, r.stdout.decode(errors='surrogateescape').split('\0')
    i = 0
    while i < len(items):
        e = items[i]
        i += 1
        if len(e) < 4:
            continue
        if e[0] in 'RC':
            i += 1  # the rename's source follows
        try:
            with open(os.path.join(src, e[3:]), 'rb') as f:
                digest = hashlib.sha1(f.read()).hexdigest()
        except OSError:
            digest = ''
        out[e[3:]] = (e[:2], digest)
    return out


def alive(pid):
    try:
        os.kill(int(pid), 0)
    except (TypeError, ValueError, ProcessLookupError):
        return False
    except PermissionError:
        pass
    return True


class Slots:
    """the runs of one archive at once. Slot K (1..N) is its own checkout and build tree on every host (slot_path),
    held with a flock on ARCHIVE/.lock for slot 1 (the lock of the one-run versions, so one still running keeps its
    trees) or ARCHIVE/.lock-K; its holder says who it is, and the lanes its batches hold on each host, in
    ARCHIVE/.slot-K.json. A run that finds every slot taken waits in line: a ticket in ARCHIVE/.queue/ named by the
    time it came, flocked by its waiter (a ticket whose flock is free is a waiter gone, and is removed); only the
    first in line takes a slot that frees"""

    def __init__(self, archive, n, count=None):
        self.archive, self.n = archive, n
        self.count = count  # reads the hosts file's slot count again while a run waits in line, else None
        self.k, self.fd, self.info = 0, None, {}
        self.mu = threading.Lock()

    def lock_path(self, k):
        return os.path.join(self.archive, '.lock' if k == 1 else '.lock-%d' % k)

    def info_path(self, k):
        return os.path.join(self.archive, '.slot-%d.json' % k)

    def try_take(self, k):
        f = open(self.lock_path(k), 'a+')
        try:
            fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            f.close()
            return False
        self.k, self.fd = k, f
        # the batches on this machine hold the slot's lock too (fd SLOT_FD, which Host.sh passes them): a batch
        # left running after its run ended keeps the slot, so no later run takes its tree while it runs
        os.dup2(f.fileno(), SLOT_FD)
        return True

    def read(self, k):
        """slot K's holder info, {} when there is none or its process is gone"""
        try:
            with open(self.info_path(k)) as f:
                d = json.load(f)
        except (OSError, ValueError):
            return {}
        return d if isinstance(d, dict) and alive(d.get('pid')) else {}

    def write(self):
        """this run's info, replaced whole (with self.mu held, or before the threads start)"""
        path = self.info_path(self.k)
        tmp = '%s.%d.tmp' % (path, os.getpid())
        with open(tmp, 'w') as f:
            json.dump(self.info, f)
        os.replace(tmp, path)

    def hold(self, host, lanes):
        """record the lanes this run's batch holds on HOST (0: none)"""
        with self.mu:
            hs = self.info.setdefault('hosts', {})
            if lanes:
                hs[host] = int(lanes)
            else:
                hs.pop(host, None)
            self.write()

    def held(self, host):
        """(lanes, [whose]) the other slots' batches hold on HOST now"""
        total, by = 0, []
        for path in sorted(glob.glob(os.path.join(self.archive, '.slot-*.json'))):
            m = re.search(r'\.slot-(\d+)\.json$', path)
            if not m or int(m.group(1)) == self.k:
                continue
            lanes = int((self.read(int(m.group(1))).get('hosts') or {}).get(host, 0))
            if lanes > 0:
                total += lanes
                by.append('slot %s: %d' % (m.group(1), lanes))
        return total, by

    @contextlib.contextmanager
    def hosts_lock(self):
        """one run at a time reads what the others hold on a host and takes its own share"""
        with open(os.path.join(self.archive, '.hosts.lock'), 'a+') as f:
            fcntl.flock(f, fcntl.LOCK_EX)
            yield

    def holders(self):
        now = time.time()
        return '; '.join('slot %d: %s' % (k, describe(self.read(k), now)) for k in range(1, self.n + 1))

    def ahead(self, qdir, mine):
        """the live tickets before MINE (every live one when MINE is None)"""
        live = []
        for name in sorted(os.listdir(qdir)):
            if name.startswith('.') or (mine is not None and name >= os.path.basename(mine)):
                continue
            path = os.path.join(qdir, name)
            try:
                f = open(path, 'rb')
            except OSError:
                continue
            try:
                fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError:
                live.append(name)
            else:
                with contextlib.suppress(OSError):
                    os.unlink(path)
            finally:
                f.close()
        return live

    def take(self, order, wait, info):
        """take a free slot of ORDER (slot numbers, the preferred first) for the run INFO says; with WAIT, wait in
        line for one, else refuse. The slot's number"""
        qdir = os.path.join(self.archive, '.queue')
        os.makedirs(qdir, exist_ok=True)
        ticket = tf = None
        said, said_at, t0 = None, 0.0, time.time()
        try:
            while True:
                order = self.recount(order)
                ahead = self.ahead(qdir, ticket)
                if not ahead:
                    for k in order:
                        if self.try_take(k):
                            self.info = dict(info, slot=k, since=time.time())
                            self.write()
                            if ticket:
                                say('slot %d taken after %d s in line' % (k, time.time() - t0))
                                board('done', 'shared-test-%d' % os.getpid(), rc=0)
                            return k
                busy = ('%d run(s) wait in line before this one' % len(ahead) if ahead else
                        'all %d slots are taken' % self.n)
                if not wait:
                    raise Refused('%s (%s): --no-wait refuses instead of waiting in line' % (busy, self.holders()))
                if ticket is None:
                    ticket, tf = self.enqueue(qdir, info)
                    board('queued', 'shared-test-%d' % os.getpid(), pid=os.getpid(), needs='a shared-test slot',
                          what='%s, waiting for a slot: %s' % (os.environ.get('LOCK_LABEL', 'shared-test'), busy))
                    continue
                now = (len(ahead), tuple(self.read(k).get('pid') for k in range(1, self.n + 1)))
                if now != said or time.time() - said_at >= SLOT_SAY:
                    say('%s (%s); waiting, %s in line for %d s (%s; --no-wait refuses instead)' % (
                        busy, self.holders(), ordinal(len(ahead) + 1), time.time() - t0, qdir))
                    said, said_at = now, time.time()
                time.sleep(SLOT_POLL)
        finally:
            if tf is not None:
                with contextlib.suppress(OSError):
                    os.unlink(ticket)
                tf.close()

    def recount(self, order):
        """ORDER with the slots the hosts file has now: a run waiting in line takes a slot added while it waits,
        and no longer one taken away"""
        if self.count is None:
            return order
        try:
            n = self.count()
        except Refused as e:
            say('the slot count stays %d: %s' % (self.n, e))
            return order
        if n == self.n:
            return order
        say('the hosts file now has %d slots (was %d)' % (n, self.n))
        self.n = n
        return [k for k in order if k <= n] + [k for k in range(1, n + 1) if k not in order]

    def enqueue(self, qdir, info):
        """a ticket for this run, flocked before it shows under its name"""
        tmp = os.path.join(qdir, '.tmp-%d-%d' % (os.getpid(), time.time_ns()))
        f = open(tmp, 'w')
        fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
        json.dump(info, f)
        f.flush()
        path = os.path.join(qdir, '%020d-%d' % (time.time_ns(), os.getpid()))
        os.rename(tmp, path)
        return path, f


# ---------------------------------------------------------------- the run

class Run:
    def __init__(self, a, hosts, units, sha, outdir, slots, accept=None):
        self.a, self.hosts, self.sha, self.outdir = a, hosts, sha, outdir
        self.slots = slots
        self.accept = accept    # the caller's tree the goldens go to (--accept), else None
        self.goldens = []       # the files copied there
        self.queue = list(units)
        self.units = list(units)
        self.inflight = {}
        self.results = {}       # test -> (status, host, seconds, batch, output)
        self.errors = []        # what went wrong with a host, said
        self.notrun = []        # units no host could run, with why
        self.cond = threading.Condition()
        self.nbatch = 0
        self.stop = False
        self.ready = threading.Event()

    def live(self):
        return [h for h in self.hosts if h.state != 'dead']

    def finished(self):
        """with the lock held: nothing waits, or what waits no live host can run and nothing runs"""
        if self.stop:
            return True
        if self.inflight:
            return False
        if not self.queue:
            return True
        live = self.live()
        if any(h.state == 'preparing' for h in live):
            return False
        views = [h.view() for h in live]
        left = [u for u in self.queue if not any(not capable(u, v, self.a.timeout) for v in views)]
        if len(left) == len(self.queue):
            for u in left:
                why = '; '.join('%s: %s' % (v['name'], capable(u, v, self.a.timeout)) for v in views) or 'no host left'
                self.notrun.append((u, why))
            self.queue = []
            return True
        return False

    def host_loop(self, h):
        if h.state == 'preparing':
            try:
                h.registered = prepare(h, self.sha, self.a.machine, self.logdir)
                with self.cond:
                    h.state = 'ready'
                    self.cond.notify_all()
            except HostError as e:
                self.drop(h, str(e))
                return
        self.ready.wait()  # the queue is filled once the selection is resolved here
        said = ''
        while h.state != 'dead':
            with self.cond:
                if self.finished():
                    self.cond.notify_all()
                    return
            try:
                probe, line = host_probe(h)
            except HostError as e:
                self.drop(h, str(e))
                return
            batch = []
            with self.slots.hosts_lock():  # the lanes other runs hold there, and this run's share, taken at once
                lanes, kinds, why = host_room(h, probe, line, *self.slots.held(h.name))
                h.full = lanes < 1
                if lanes >= 1:
                    with self.cond:
                        batch = pick_batch(self.queue, h.name, lanes, [x.view() for x in self.live()],
                                           self.a.timeout, self.a.min_batch, kinds)
                        for u in batch:
                            self.queue.remove(u)
                        if batch:
                            self.nbatch += 1
                            n = self.nbatch
                            self.inflight[n] = (h, batch)
                    if batch:
                        self.slots.hold(h.name, lanes)
            if not batch:
                note = 'no room (%s)' % why if lanes < 1 else ''
                if note and note.split(' (')[0] != said:
                    say('%s: %s' % (h.name, note))
                said = note.split(' (')[0]
                with self.cond:
                    if self.finished():
                        self.cond.notify_all()
                        return
                    self.cond.wait(POLL)
                continue
            said = ''
            try:
                self.run_batch(h, n, batch, lanes)
            finally:
                self.slots.hold(h.name, 0)

    def drop(self, h, why):
        with self.cond:
            h.state = 'dead'
            self.errors.append(why)
            self.cond.notify_all()
        say('HOST ERROR %s; the other hosts take its share of the queue' % why)

    def run_batch(self, h, n, batch, lanes):
        names = [x for u in batch for x in u.names]
        serial = batch[0].serial
        w = sum(u.weight for u in batch)
        label = ((os.environ.get('LOCK_LABEL', '') + ' ') if os.environ.get('LOCK_LABEL') else '') + \
            'shared-test s%d %s b%d %d tests' % (self.slots.k, self.sha[:8], n, len(names))
        say('%s b%d: %d units, %d tests, %.0f s of work%s, lanes %d: %s' % (
            h.name, n, len(batch), len(names), w / h.speed, ' (RUN_SERIAL, gpu-shared)' if serial else '', lanes,
            ' '.join(u.label() for u in batch[:6]) + (' ...' if len(batch) > 6 else '')))
        log = os.path.join(self.logdir, '%s-b%d.log' % (h.name, n))
        t0 = time.time()
        err = None
        accept = self.accept is not None and not h.ssh
        try:
            before = git_changed(h.src) if accept else None
            try:
                bid = 'shared-test-%d-%s-b%d' % (os.getpid(), h.name, n)
                if h.ssh:  # this machine's batches show through lock.sh status; the others' only so
                    board('open', bid, host=h.name, needs='%d CPUs' % lanes,
                          what='%s on %s: %s' % (label, h.name, ' '.join(names[:4]) + (' ...' if len(names) > 4 else '')))
                rc = None
                try:
                    rc, _ = h.sh(run_script(h, names, lanes, serial, label, self.a.timeout, accept), log=log)
                finally:
                    if h.ssh:
                        board('done', bid, host=h.name, rc=rc)
            finally:
                if accept:
                    self.take_goldens(h, before, n)
            text = open(log, errors='replace').read()
            m = re.findall(r'^@@EXIT (\d+)$', text, re.M)
            code = int(m[-1]) if m else rc
            files = fetch_junit(h, os.path.join(self.outdir, 'junit', h.name, 'b%d' % n))
        except HostError as e:
            err, code, files = str(e), None, []
        secs = time.time() - t0
        got = {}
        for f in files:
            try:
                for name, st, t, out in parse_junit(open(f, 'rb').read()):
                    if name in got:
                        st = worst(st, got[name][0])
                    got[name] = (st, t, out)
            except ET.ParseError as e:
                say('%s b%d: %s is no JUnit file: %s' % (h.name, n, f, e))
        with self.cond:
            del self.inflight[n]
            h.batches += 1
            h.busy += secs
            if err is not None or code not in (0, 1) or not got:
                why = err or '%s b%d: run-tests.py exited %s with %d JUnit result(s): %s' % (
                    h.name, n, code, len(got), self.tail(log))
                h.strikes += 1
                self.errors.append(why)
                for u in batch:
                    u.tries += 1
                    if err is None:
                        u.excluded.add(h.name)
                    if u.tries >= MAX_TRIES:
                        self.notrun.append((u, 'sent back %d times; last: %s' % (u.tries, why)))
                    else:
                        self.queue.append(u)
                self.queue.sort(key=lambda u: (-u.weight, u.names[0]))
                dead = err is not None or h.strikes >= HOST_STRIKES
                if dead:
                    h.state = 'dead'
                self.cond.notify_all()
                say('HOST ERROR %s; %d units back to the queue%s' % (why, len(batch),
                                                                    ', host dropped' if dead else ''))
                return
            again = timed_out_again(batch, got, h.view(), [x.view() for x in self.live()], self.a.timeout)
            for u in again:
                u.tries += 1
            again = [u for u in again if u.tries < MAX_TRIES]  # the rest report their timeout
            if again:
                self.queue.extend(again)
                self.queue.sort(key=lambda u: (-u.weight, u.names[0]))
                say('%s b%d: %s timed out on a slow host, back to the queue for a faster one' % (
                    h.name, n, ' '.join(u.label() for u in again)))
            redo = {x for u in again for x in u.names}
            names = [x for x in names if x not in redo]
            bad = 0
            for name in names:
                st, t, out = got.get(name, ('missing', 0.0, 'no JUnit result: see %s' % log))
                self.results[name] = (st, h.name, t, n, out)
                bad += st in FAILED
            for name, (st, t, out) in got.items():
                if name not in self.results and st in FAILED:  # a gate setup that failed
                    self.results[name] = (st, h.name, t, n, out)
                    bad += 1
            self.cond.notify_all()
        say('%s b%d: %d tests in %.0f s, %s' % (h.name, n, len(names), secs,
                                                '%d did not pass' % bad if bad else 'all passed'))

    def take_goldens(self, h, before, n):
        """copy the files an --accept batch wrote in this machine's slot checkout into the caller's tree, then put
        the checkout back as it was (a golden left there would answer for a missing one in the next run)"""
        after = git_changed(h.src)
        new = sorted(p for p in after if after[p][1] and before.get(p) != after[p])
        for p in new:
            dest = os.path.join(self.accept, p)
            os.makedirs(os.path.dirname(dest), exist_ok=True)
            shutil.copy2(os.path.join(h.src, p), dest)
        tracked = [p for p in new if after[p][0] != '??']
        if tracked:
            r = subprocess.run(['git', '-C', h.src, 'checkout', '-q', '--'] + tracked, capture_output=True,
                               text=True)
            if r.returncode != 0:
                raise HostError('%s b%d: git checkout of the goldens in %s exited %d: %s' % (
                    h.name, n, h.src, r.returncode, r.stderr.strip()[-200:]))
        for p in new:
            if after[p][0] == '??' and p not in before:
                os.unlink(os.path.join(h.src, p))
        with self.cond:
            self.goldens += [p for p in new if p not in self.goldens]
        say('%s b%d: --accept: %s' % (h.name, n, '%d golden(s) copied into %s: %s' % (
            len(new), self.accept, ' '.join(new[:10]) + (' ...' if len(new) > 10 else '')) if new else
            'no golden changed'))

    @staticmethod
    def tail(log):
        try:
            lines = [l for l in open(log, errors='replace').read().splitlines() if l.strip()]
        except OSError:
            return log
        return ' | '.join(lines[-4:])[-600:] + ' (%s)' % log


# ---------------------------------------------------------------- main

def load_hosts(path):
    if not os.path.isfile(path):
        raise Refused('no hosts file at %s (give --hosts-file or SHARED_TEST_HOSTS; '
                      'tools/shared-test.hosts.example.json shows the keys)' % path)
    try:
        cfg = json.load(open(path))
    except ValueError as e:
        raise Refused('%s is no JSON: %s' % (path, e))
    if not isinstance(cfg.get('hosts'), dict) or not cfg['hosts']:
        raise Refused('%s has no "hosts" object' % path)
    if not cfg.get('archive'):
        raise Refused('%s has no "archive" folder' % path)
    n = cfg.setdefault('slots', 3)
    if not isinstance(n, int) or isinstance(n, bool) or n < 1:
        raise Refused('%s: "slots" %r is no whole number of 1 or more' % (path, n))
    return cfg


def past_weights(cfg, speeds):
    samples = {}
    for pat in cfg.get('cost_data', []):
        for f in glob.glob(pat):
            try:
                for k, v in parse_cost_data(open(f, errors='replace').read()).items():
                    samples.setdefault(k, []).append(v)
            except OSError:
                pass
    for f in glob.glob(os.path.join(cfg['archive'], '*', '*', 'report.tsv')):
        for name, st, host, secs in parse_report_tsv(open(f, errors='replace').read()):
            if st == 'pass' and host in speeds:
                samples.setdefault(name, []).append(secs * speeds[host])
    return merge_weights(samples)


def load_xspe_tools(src):
    import importlib.util
    path = os.path.join(src, 'tools', 'ci', 'run-tests.py')
    if not os.path.isfile(path):
        raise Refused('%s has no tools/ci/run-tests.py: this commit is older than the tool needs' % src)
    sys.dont_write_bytecode = True
    spec = importlib.util.spec_from_file_location('xspe_run_tests', path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def write_plan(path, units, sim=None, left=None):
    with open(path, 'w') as f:
        for i, u in enumerate(units, 1):
            f.write('u%-4d %8.1f s  %-3s %s  [%s]\n' % (i, u.weight, 'GPU' if u.serial else '', u.label(),
                                                       ' '.join(u.names)))
        if sim is not None:
            f.write('\nexpected assignment:\n')
            for host, start, end, batch in sim:
                f.write('%-8s %7.0f-%7.0f s  %s\n' % (host, start, end, ' '.join(u.label() for u in batch)))
            for u in left or []:
                f.write('nowhere: %s\n' % u.label())


def report(run, path_txt, path_tsv, sha, started):
    res = run.results
    count = {}
    for st, *_ in res.values():
        count[st] = count.get(st, 0) + 1
    for u, why in run.notrun:
        for n in u.names:
            if n not in res:
                res[n] = ('notrun', '-', 0.0, 0, why)
                count['notrun'] = count.get('notrun', 0) + 1
    with open(path_tsv, 'w') as f:
        f.write('test\tstatus\thost\tseconds\tbatch\n')
        for n in sorted(res):
            st, host, t, b, _ = res[n]
            f.write('%s\t%s\t%s\t%.3f\tb%d\n' % (n, st, host, t, b))
    lines = ['shared-test %s (slot %d): %d tests, %s; %.0f s' % (
        sha[:12], run.slots.k, len(res),
        ', '.join('%d %s' % (count[k], k) for k in sorted(count, key=lambda k: RANK.get(k, 9))), time.time() - started)]
    for h in run.hosts:
        mine = [r for r in res.values() if r[1] == h.name]
        lines.append('  %-8s %-9s %3d batches, %4d tests, %6.0f s busy, %d not passed' % (
            h.name, h.state, h.batches, len(mine), h.busy, sum(r[0] in FAILED for r in mine)))
    bad = sorted((n for n in res if res[n][0] in FAILED), key=lambda n: (res[n][0], n))
    if bad:
        lines.append('did not pass:')
        for n in bad:
            st, host, t, b, _ = res[n]
            lines.append('  %-8s %-40s %-8s %7.1f s  b%d' % (st.upper(), n, host, t, b))
        for n in bad:
            out = [l for l in res[n][4].splitlines() if l.strip()][:20]
            lines.append('--- %s (%s, %s):' % (n, res[n][0], res[n][1]))
            lines += ['    ' + l for l in out] or ['    (no output)']
    skipped = sorted(n for n in res if res[n][0] == 'skipped')
    if skipped:
        lines.append('skipped: ' + ' '.join('%s(%s)' % (n, res[n][1]) for n in skipped))
    if run.accept is not None:
        lines.append('goldens copied into %s: %s' % (run.accept, ' '.join(sorted(run.goldens)) or 'none'))
    if run.errors:
        lines.append('host errors:')
        lines += ['  ' + e for e in run.errors]
    text = '\n'.join(lines) + '\n'
    open(path_txt, 'w').write(text)
    return text, bool(bad), bool(run.errors)


def main(argv):
    ap = argparse.ArgumentParser(prog='shared-test.py', description=__doc__.split('\n\n')[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter,
                                 epilog='\n\n'.join(__doc__.split('\n\n')[1:]))
    ap.add_argument('sha', help='the xspe revision')
    ap.add_argument('names', nargs='*', help='test names')
    ap.add_argument('--tests-from-file', dest='file', help='a file of test names, one a line')
    ap.add_argument('-R', dest='regex', help="the tests whose name matches (ctest's -R)")
    ap.add_argument('--range', help='the tests a commit range reaches (affected-tests.py); it ends at SHA')
    ap.add_argument('--hosts', help='the hosts to use, by name, comma separated (default: every one in the file)')
    ap.add_argument('--hosts-file', default=os.environ.get('SHARED_TEST_HOSTS') or os.path.join(
        os.environ.get('XDG_CONFIG_HOME') or os.path.join(os.path.expanduser('~'), '.config'),
        'shared-test', 'hosts.json'))
    ap.add_argument('--machine', default='ps3', help="the trees' XSPE_MACHINE (default ps3)")
    ap.add_argument('--timeout', type=int, default=1800, help="each test's limit in seconds (run-tests.py's)")
    ap.add_argument('--min-batch', type=float, default=30.0, help='seconds of work a lane of a batch gets at least')
    ap.add_argument('--default-weight', type=float, default=10.0, help='seconds for a test with no past time')
    ap.add_argument('--dry-run', action='store_true')
    ap.add_argument('--no-wait', action='store_true', help='refuse when every slot is taken, rather than wait in line')
    ap.add_argument('--accept', action='store_true',
                    help="write the selected tests' goldens (run-tests.py --accept) on this machine only, and copy "
                         "them into the caller's tree (--accept-into, else the git tree of the current folder)")
    ap.add_argument('--accept-into', metavar='DIR',
                    help='the xspe tree at SHA that takes the goldens (implies --accept)')
    a = ap.parse_args(argv)
    hosts = []
    signal.signal(signal.SIGTERM, interrupt)  # timeout(1) and kill stop the run as Ctrl-C does: its children too
    try:
        given = [x for x in (a.file, a.regex, a.range) if x] + ([a.names] if a.names else [])
        if len(given) != 1:
            raise Refused('give one selection: NAMEs, --tests-from-file, -R or --range (got %d)' % len(given))
        for k in ('timeout', 'min_batch', 'default_weight'):
            if getattr(a, k) <= 0:
                raise Refused('--%s %s is not above 0' % (k.replace('_', '-'), getattr(a, k)))
        cfg = load_hosts(a.hosts_file)
        allh = cfg['hosts']
        if a.hosts:
            want = [x.strip() for x in a.hosts.split(',') if x.strip()]
            unknown = [x for x in want if x not in allh]
            if unknown:
                raise Refused('--hosts names %s, which %s has not (it has %s)' % (
                    ', '.join(unknown), a.hosts_file, ', '.join(allh)))
        else:
            want = list(allh)
        locals_ = [x for x in allh if not allh[x].get('ssh')]
        if len(locals_) != 1:
            raise Refused('%s needs exactly one host with no "ssh" (this machine), has %d: %s' % (
                a.hosts_file, len(locals_), ', '.join(locals_) or 'none'))
        ws = Host(locals_[0], allh[locals_[0]], a.machine)
        accept = None
        if a.accept or a.accept_into:
            # the goldens are written in the checkout the tests ran from: this machine's, whence they are copied
            if a.hosts and want != [ws.name]:
                raise Refused('--accept runs on this machine (%s) only, and --hosts names %s' % (ws.name, a.hosts))
            if not a.hosts and want != [ws.name]:
                say('--accept: this machine (%s) only, not %s' % (ws.name, ', '.join(x for x in want if x != ws.name)))
            want = [ws.name]
            if a.accept_into:
                accept = os.path.abspath(a.accept_into)
            else:
                r = subprocess.run(['git', 'rev-parse', '--show-toplevel'], capture_output=True, text=True)
                if r.returncode != 0:
                    raise Refused('--accept copies the goldens into the git tree of the current folder, and %s is '
                                  'in none: give --accept-into DIR' % os.getcwd())
                accept = r.stdout.strip()
            if not os.path.isfile(os.path.join(accept, 'tools', 'ci', 'run-tests.py')):
                raise Refused('--accept-into %s: no xspe tree there (no tools/ci/run-tests.py)' % accept)
        hosts = [ws if x == ws.name else Host(x, allh[x], a.machine) for x in want]
        archive = cfg['archive']
        os.makedirs(archive, exist_ok=True)

        r = subprocess.run(['git', '-C', ws.repo, 'rev-parse', '--verify', '-q', a.sha + '^{commit}'],
                           capture_output=True, text=True)
        if r.returncode != 0:
            subprocess.run(['git', '-C', ws.repo, 'fetch', '-q', 'origin'], env=dict(
                os.environ, GIT_TERMINAL_PROMPT='0', GIT_ASKPASS='/bin/false'))
            r = subprocess.run(['git', '-C', ws.repo, 'rev-parse', '--verify', '-q', a.sha + '^{commit}'],
                               capture_output=True, text=True)
        if r.returncode != 0:
            raise Refused('%s is no commit of %s, fetched' % (a.sha, ws.repo))
        sha = r.stdout.strip()
        if accept is not None:
            r = subprocess.run(['git', '-C', accept, 'rev-parse', 'HEAD'], capture_output=True, text=True)
            if r.stdout.strip() != sha:
                raise Refused('--accept writes the goldens of %s, and %s is at %s: check out %s there, or give '
                              '--accept-into a tree at it' % (sha[:12], accept, r.stdout.strip()[:12] or 'no commit',
                                                              sha[:12]))

        slots = Slots(archive, cfg['slots'], count=lambda: load_hosts(a.hosts_file)['slots'])
        nn = len(set(a.names))
        what = ('%d test%s' % (nn, '' if nn == 1 else 's') if a.names else '-R %s' % a.regex if a.regex else
                '--range %s' % a.range if a.range else '--tests-from-file %s' % os.path.basename(a.file))
        info = {'pid': os.getpid(), 'who': os.environ.get('LOCK_LABEL', ''), 'cwd': os.getcwd(), 'sha': sha,
                'what': what + (' --dry-run' if a.dry_run else '') + (' --accept' if accept else '')}

        def at_sha(k):  # a slot whose checkout here is at SHA already is taken first: its trees are warm
            o = subprocess.run(['git', '-C', slot_path(ws.cfg['src'], k), 'rev-parse', 'HEAD'], capture_output=True,
                               text=True)
            return o.returncode == 0 and o.stdout.strip() == sha
        order = sorted(range(1, slots.n + 1), key=lambda k: (not at_sha(k), k))
        k = slots.take(order, not a.no_wait, info)
        ws.use_slot(k)
        for h in hosts:
            h.use_slot(k)
        if accept is not None and os.path.realpath(accept) == os.path.realpath(ws.src):
            raise Refused('--accept-into %s is slot %d\'s own checkout' % (accept, k))
        say('slot %d of %d: %s, %s' % (k, slots.n, ws.src, ws.build))

        stamp = time.strftime('%Y-%m-%d'), time.strftime('%H%M%S')
        outdir = base = os.path.join(archive, stamp[0], '%s-%s%s' % (stamp[1], sha[:10], '-dry' if a.dry_run else ''))
        os.makedirs(os.path.dirname(base), exist_ok=True)
        n = 1
        while True:  # another run may name its folder in the same second
            try:
                os.mkdir(outdir)
                break
            except FileExistsError:
                n += 1
                outdir = '%s.%d' % (base, n)
        logdir = os.path.join(outdir, 'logs')
        os.makedirs(logdir, exist_ok=True)
        with slots.mu:
            slots.info['outdir'] = outdir
            slots.write()
        say('%s at %s: %s' % (a.sha, sha[:12], outdir))
        started = time.time()

        run = Run(a, hosts, [], sha, outdir, slots, accept)
        run.logdir = logdir
        threads = []
        if not a.dry_run:  # the others prepare while this machine resolves the selection
            for h in hosts:
                if h is not ws:
                    t = threading.Thread(target=run.host_loop, args=(h,), daemon=True)
                    t.start()
                    threads.append(t)
        try:
            ws.registered = prepare(ws, sha, a.machine, logdir)
            ws.state = 'ready'
        except HostError as e:
            raise Refused('this machine (%s) could not prepare %s, so the selection cannot be resolved: %s'
                          % (ws.name, sha[:10], e))
        out = subprocess.run(['ctest', '--test-dir', ws.build, '--show-only=json-v1'], capture_output=True)
        if out.returncode != 0:
            raise Refused('ctest --show-only in %s exited %d' % (ws.build, out.returncode))
        props = props_of(json.loads(out.stdout))
        rt = load_xspe_tools(ws.src)
        if a.names:
            names = sorted(set(a.names))
        elif a.file:
            if not os.path.isfile(a.file):
                raise Refused('--tests-from-file %s: no such file' % a.file)
            names = sorted(set(resolve_names(open(a.file).read().splitlines())))
        elif a.regex:
            # ctest -R lists the setups of the fixtures the matches require too: those join their units below
            try:
                rx = re.compile(a.regex)
            except re.error as e:
                raise Refused('-R %r: %s' % (a.regex, e))
            o = subprocess.run(['ctest', '--test-dir', ws.build, '--show-only=json-v1', '-R', a.regex],
                               capture_output=True)
            if o.returncode != 0:
                raise Refused('ctest -R %r in %s exited %d: %s' % (a.regex, ws.build, o.returncode,
                                                                   o.stderr.decode(errors='replace')[-300:]))
            names = sorted(n for n in props_of(json.loads(o.stdout)) if rx.search(n))
        else:
            end = a.range.split('..')[-1].lstrip('.') or 'HEAD'
            e = subprocess.run(['git', '-C', ws.src, 'rev-parse', '--verify', '-q', end + '^{commit}'],
                               capture_output=True, text=True)
            if e.stdout.strip() != sha:
                raise Refused('--range %s ends at %s, not at %s' % (a.range, e.stdout.strip()[:12] or end, sha[:12]))
            say('affected-tests.py --build %s %s' % (ws.build, a.range))
            try:
                names, _ = rt.from_range(rt.Tree(ws.build), a.range, None)
            except rt.Refused as e:
                raise Refused(str(e))
        if not names:
            raise Refused('the selection names no test of %s' % ws.build)
        weights = past_weights(cfg, {x: float(allh[x].get('speed', 1.0)) for x in allh})
        units = group_units(props, names, rt.at.GATE_FIXTURES, weights, a.default_weight)
        known = sum(u.known for u in units)
        total = sum(len(u.names) for u in units)
        say('%d selected tests, %d with setups, in %d units (%d fixture groups); %.0f s of work at speed 1, '
            '%d of %d tests timed before, the others %g s each' % (
                len(names), total, len(units), sum(1 for u in units if u.fixtures), sum(u.weight for u in units),
                known, total, a.default_weight))
        for u in units[:15]:
            say('  %8.1f s  %s%s' % (u.weight, 'GPU ' if u.serial else '', u.label()))
        if len(units) > 15:
            say('  ... %d more in %s' % (len(units) - 15, os.path.join(outdir, 'plan.txt')))

        if a.dry_run:
            rooms = {}
            for h in hosts:
                try:
                    lanes, _, why = host_room(h, *host_probe(h), *slots.held(h.name))
                except HostError as e:
                    say('%s: %s: left out of the plan' % (h.name, e))
                    h.state = 'dead'
                    continue
                if h is not ws:
                    rc, o = h.sh(peek_script(h, sha), timeout=120)
                    h.registered = names_after('@@NAMES', o.decode(errors='replace'))
                    if h.registered is None:
                        say('%s: its tree is not at %s yet: assumed to register what %s does' % (
                            h.name, sha[:10], ws.name))
                lanes = lanes or max(1, h.cap or 1)
                rooms[h.name] = lanes
                say('%s: speed %.2f, %d lanes (%s)%s, %s tests registered' % (
                    h.name, h.speed, lanes, why, ', GPU' if h.gpu else '',
                    len(h.registered) if h.registered is not None else 'unknown'))
            live = [h.view() for h in hosts if h.state != 'dead']
            for v in live:
                v['lanes'] = rooms[v['name']]
            sim, left = simulate(units, live, a.timeout, a.min_batch)
            write_plan(os.path.join(outdir, 'plan.txt'), units, sim, left)
            per = {}
            for host, start, end, batch in sim:
                p = per.setdefault(host, [0, 0, 0.0, 0.0])
                p[0] += 1
                p[1] += sum(len(u.names) for u in batch)
                p[2] += sum(u.weight for u in batch)
                p[3] = max(p[3], end)
            say('expected assignment (batches as each host pulls them):')
            for host, start, end, batch in sim:
                print('  %-8s %6.0f-%6.0f s  %s' % (host, start, end, ', '.join(u.label() for u in batch[:8]) + (
                    ' +%d more' % (len(batch) - 8) if len(batch) > 8 else '')))
            for host, (nb, nt, w, end) in per.items():
                say('  %-8s %d batches, %d tests, %.0f s of work, done at ~%.0f s' % (host, nb, nt, w, end))
            for u in left:
                why = '; '.join('%s: %s' % (v['name'], capable(u, v, a.timeout)) for v in live)
                say('  NO HOST can run %s: %s' % (u.label(), why))
            say('dry run: nothing ran; plan in %s' % os.path.join(outdir, 'plan.txt'))
            return 1 if left else 0

        write_plan(os.path.join(outdir, 'plan.txt'), units)
        with run.cond:
            run.queue = list(units)
            run.units = list(units)
        run.ready.set()
        if ws in hosts:
            t = threading.Thread(target=run.host_loop, args=(ws,), daemon=True)
            t.start()
            threads.append(t)
        try:
            while any(x.is_alive() for x in threads):
                for x in threads:
                    x.join(timeout=1)
        except KeyboardInterrupt:
            run.stop = True
            stop_all(hosts)
            say('stopped: the report has what finished; a remote run ends at its next line of output')
        text, bad, herr = report(run, os.path.join(outdir, 'report.txt'), os.path.join(outdir, 'report.tsv'),
                                 sha, started)
        print(text, end='')
        say('report: %s' % os.path.join(outdir, 'report.txt'))
        if run.stop:
            return 130
        return 1 if bad else 3 if herr else 0
    except Refused as e:
        stop_all(hosts)
        print('shared-test: refused: %s' % e, file=sys.stderr)
        return 2
    except KeyboardInterrupt:
        stop_all(hosts)
        print('shared-test: stopped', file=sys.stderr)
        return 130


def interrupt(signum, frame):
    raise KeyboardInterrupt


def board(event, bid, **kw):
    """note EVENT (queued, open, done) of BID on agent-board (tools/agent-board note), so the person at the machine
    sees the runs waiting for a slot and the batches on the other machines; a board missing or failing is no error"""
    exe = os.path.join(HERE, 'agent-board')
    if not os.access(exe, os.X_OK):
        return
    cmd = [exe, 'note', event, '--id', bid]
    label = os.environ.get('LOCK_LABEL', '').split()
    if label and re.match(r'^[A-Z]{2}[0-9]{2}$', label[0]):
        cmd += ['--owner', label[0]]
    for k, v in kw.items():
        if v is not None and v != '':
            cmd += ['--' + k, str(v)]
    with contextlib.suppress(OSError, subprocess.SubprocessError):
        subprocess.run(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                       timeout=5)


def slot_fd_open():
    try:
        os.fstat(SLOT_FD)
        return True
    except OSError:
        return False


def descendants(pid):
    """the pids under PID on this machine (from /proc), deepest last"""
    kids = {}
    for d in os.listdir('/proc'):
        if d.isdigit():
            try:
                with open('/proc/%s/stat' % d) as f:
                    ppid = int(f.read().rsplit(')', 1)[1].split()[1])
            except (OSError, ValueError, IndexError):
                continue
            kids.setdefault(ppid, []).append(int(d))
    out, todo = [], [pid]
    while todo:
        for k in kids.get(todo.pop(), []):
            out.append(k)
            todo.append(k)
    return out


def stop_all(hosts):
    """stop this run's batches with their whole trees: here every process under its sh (lock.sh, run-tests.py,
    ctest, the tests), on a host the ssh command's process group; killing the sh or ssh alone left a batch
    running on after its run had ended, in a slot's tree the next run took"""
    for h in hosts:
        for p in h.procs:
            if p.poll() is not None:
                continue
            if not h.ssh:
                pids = descendants(p.pid)
                for pid in pids:
                    try:
                        os.kill(pid, signal.SIGTERM)
                    except OSError:
                        pass
                end = time.time() + 10  # lock.sh, on TERM, waits for its command and then clears its state
                while time.time() < end and any(os.path.exists('/proc/%d' % x) for x in pids):
                    time.sleep(0.2)
                for pid in pids:
                    try:
                        os.kill(pid, signal.SIGKILL)
                    except OSError:
                        pass
            elif p.pgfile:
                try:
                    subprocess.run(['ssh', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=10', h.ssh,
                                    'g=$(cat %s 2>/dev/null) && [ -n "$g" ] && kill -TERM -- -$g; sleep 2; '
                                    '[ -n "$g" ] && kill -KILL -- -$g; rm -f %s' % (p.pgfile, p.pgfile)],
                                   stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                   timeout=30)
                except (OSError, subprocess.TimeoutExpired):
                    say('%s: could not stop its batch (process group in %s); look there' % (h.name, p.pgfile))
            p.kill()


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
