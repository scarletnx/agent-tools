#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""shared-test.py: one queue of xspe tests at one commit, run on every machine at once,
plus remote build/ctil offload, Poco F8 ARM64 ctil runner, and uncompressed LAN cache.

  shared-test.py SHA [NAME...] [--tests-from-file F | -R REGEX | --range A..B] [--hosts NAME,NAME...]
                 [--machine M] [--dry-run] [--timeout S] [--min-batch S] [--default-weight S] [--hosts-file F]
                 [--no-wait] [--accept | --accept-into DIR] [--lan-cache]
  shared-test.py build [--host auto|popola|devola|zero|poco] [--src DIR | --sha SHA] [--machine M]
                 [--target T...] [--ctest-regex RE] [--cmd CMD...] [--prebuilt-ctil BIN]
                 [--sync-search | --no-sync-search] [--sync-ctil] [--no-cache] [--timeout S]
  shared-test.py cache-server [--bind 127.0.0.1] [--port 17842] [--crsh-sock PATH]
                 [--ccache-dir DIR] [--ctil-dir DIR]... [--search-dir DIR]
  shared-test.py cache-sync <host|all> [--push | --pull | --both] [--namespaces search,ctil]
                 [--max-mb N] [--min-free-mb 2048] [--workers 8]
  shared-test.py poco-ctil [--serial cf8a5797] [--bin ARM64_CTIL] [--src DIR] [--workers 8] -- [CTIL_ARGS...]

SHA is any revision of xspe (a sha, origin/main, a PR's head); it is resolved in the workstation's clone, sent
from there to each machine's clone by ssh (git push to refs/shared-test/), so it need not be on GitHub, and checked out
there. The selection is resolved here, in the workstation's tree configured at SHA: NAMEs, a file of names (one a line, # comments), ctest's -R, or the
tests a range reaches (xspe's tools/ci/affected-tests.py; the range must end at SHA).

Units: a test, or a fixture's setup with every selected test that requires it (a fixture is never split across
machines; xspe's gate fixtures, GATE_FIXTURES, group nothing). Weights: the median of the seconds each test took in
the local trees' CTestCostData.txt and in this tool's past reports (scaled by each host's speed), else
--default-weight. A unit runs only where every test of it is registered (each host's ctest --show-only at SHA),
where its tests would not reach --timeout at that host's speed, and, for a RUN_SERIAL test (GPU, audio, a window),
only on a host with "gpu": true.

Each host keeps its own checkout and build tree (the hosts file says where) and pulls work: when it has room (its
CPUs less what runs there, from /proc/loadavg or ps; on the workstation lock.sh line's build slots), it takes the
heaviest unit it can run, then lighter ones up to about one lane each, and runs them in one
tools/ci/run-tests.py --build B NAME... (on the workstation under lock.sh build, or gpu-shared for RUN_SERIAL tests,
with no -j; elsewhere at nice, -j its room). While others wait for lock.sh's build slots, the
workstation takes only what no other host of the run can (the GPU's tests, a run on it alone), and waits its turn in that
line with it. A slower host leaves a unit that would outlast the rest of the queue there and take it more than twice as long as on another host with room. JUnit files and logs come back over ssh. A host that cannot be reached, or fails a batch twice, is
reported and its units go back to the queue.

A host with "runs": N takes the batches of N runs at a time: a weak machine gives one run every lane it has ("runs": 1)
in place of a lane to each of three. The other runs go on elsewhere, and take it once it is free.

A host with "longest": S takes no unit that would run over S seconds there, at its speed: a long search on a weak machine
holds up the whole run. Such a unit is for the others, and when no other host is named the run says so.

A host with "adb" (a phone's serial) in the place of "ssh" is an Android phone: its tests are read from this machine's
tree and run here, and only their ctil runs on the phone (phone-tests.py, which says which tests that can be). One that
is not connected is said and left out, unless --hosts names it. A run whose hosts are phones alone takes one of the
hosts file's "phone_slots" (numbers above "slots"; default none), which have a line of their own.

A host with "github" (OWNER/NAME of a public repository of workflows) is GitHub's machines: github-tests.py starts one
workflow for a batch and reads its one result. It takes every test but those that the repository's file tests-not-there
names, RUN_SERIAL ones too (there is a drawn GPU there, no card), at a commit that is public, and with "min_work" no batch of less work than that many seconds while another host can do it. A test that does not pass there runs
again on a host of ours, and while GitHub takes no request (the account's are used up) the tests are for the other hosts, or
wait. When one passes here, the report has a section with what it said on GitHub, and the exit is 1.

Several runs go at once, one a slot: the hosts file's "slots" (default 3). Slot K has its own checkout and build tree
on every host: the configured "src" and "build" with {slot} replaced by K, or, with no {slot} in them, as they are
for slot 1 and with -sK appended for the others; the caches the "configure" arguments name stay shared. A "build" with
{src} in it lies in the slot's checkout ("{src}/build-{machine}"; xspe ignores build-*), where ccache gives it what another
slot's tree compiled; a build tree that the slot already has at the "build_kept" of its host stays in use. A run takes
the first free slot (one whose checkout here is at SHA first), held with a flock on ARCHIVE/.lock (slot 1) or
ARCHIVE/.lock-K. When every slot is taken it waits in line (ARCHIVE/.queue/) and says who
holds each slot and since when; --no-wait refuses instead. The line takes the run with the least estimated work first:
the past times of its tests (--default-weight for one never timed; -R counts the timed tests it matches; --range is
taken as 600 s), plus 600 s of build where no slot's checkout here is at the commit. A run that waited 20 minutes is
passed by none that waited less. A run whose hosts all have no room for it, so that it holds no lanes for 2 minutes
(the hosts file's "yield_after", seconds), gives its slot to the line and takes the next one that frees, before
everybody else; so does, once, a run whose hosts could all not prepare their trees of the slot. A slot's tree is
shared-test's own: what is not its commit's there (a stopped run's checkout, a golden, an edit) is thrown away as the next
run prepares it, each file named in HOST-prepare.log with the blob that keeps it; a tree on a branch is refused. A host
that failed is on the report's first line. A host's cap is shared by the slots: the lanes each run's batches hold on it
are kept in ARCHIVE/.slot-K.json, and a host's room is its CPUs less the busy ones or the lanes the other runs hold
there, whichever is more. On GitHub a batch gives back the lanes of each machine as that one is done.

--accept (or --accept-into DIR) runs on this machine only and passes --accept to run-tests.py, which writes the
selected tests' goldens in the slot's checkout and checks them; the files a batch changed there are copied into the
caller's tree (DIR, else the git tree of the current folder, which must be at SHA) and the checkout is put back.

--dry-run prepares the workstation's tree only (to resolve the selection), reads each other host's test list when
its tree is already at SHA, and prints the units, weights and the expected assignment; it runs no test.

The hosts file: --hosts-file, else SHARED_TEST_HOSTS, else $XDG_CONFIG_HOME/shared-test/hosts.json
(tools/shared-test.hosts.example.json shows its keys). A host with "asked": true there takes part only where --hosts
names it; a run without --hosts says in its first line which it left out. Each run writes ARCHIVE/<date>/<time>-<sha>/: plan.txt,
report.txt, report.tsv (test, status, host, seconds, batch), junit/<host>/b<N>/*.xml and logs/. got/<host>/ has
what each test on a phone or on GitHub said that is not its golden (NAME.out.got, NAME.github). SIGTERM (timeout,
kill) stops a run as Ctrl-C does, its children too.

A phone's "hot" is the battery temperature in degrees C that ends its batch (45; 0: no limit of
ours), said at the start. A phone and GitHub say at the start how many of the selected tests they cannot run, and why. The report's second line and the
last one printed say what the run proves: GREEN when every selected test has a result and none failed, RED when one failed, NOT PROVED
when tests did not run, with how many did; the report's last lines name those that did not, by reason.

Exit 0 when every selected test passed or was skipped; 1 when one failed, timed out or did not run, or failed on GitHub alone; 2 on a refused
argument (named, with the value given); 3 when every test passed but a host failed (said in the report); 4 when not one of the
selected tests ran, on any host."""
import argparse, concurrent.futures, contextlib, fcntl, glob, hashlib, http.client, http.server, io, json, math, os, re
import shlex, shutil, signal, socket, statistics, struct, subprocess, sys, tarfile, tempfile, threading, time
import urllib.parse
import xml.etree.ElementTree as ET

HERE = os.path.dirname(os.path.realpath(__file__))
SUBCOMMANDS = ('cache-server', 'build', 'cache-sync', 'poco-ctil')
SSH_FAST_OPTS = (
    '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=10', '-o', 'ServerAliveInterval=30',
    '-o', 'ServerAliveCountMax=6', '-o', 'Compression=no',
    '-o', 'Ciphers=aes128-gcm@openssh.com,chacha20-poly1305@openssh.com',
)
# rsync's patterns; a / at the end is a folder alone: 'build-*' also left out the file docs/build-models.md, and the
# documents' check then failed on the other machine only
SYNC_EXCLUDES = (
    '.git', 'build/', 'build-*/', 'out/', '*.o', '*.a', '__pycache__/', '.cache/', 'ctil-cache/', 'search-cache/',
)
DEFAULT_POCO_SERIAL = 'cf8a5797'
DEFAULT_MIN_FREE_MB = 2048
POLL = float(os.environ.get('SHARED_TEST_POLL', 20))  # seconds between two looks at a host with no room or nothing to take; the variable: the gate test's
SLOT_FD = 213     # the fd of this run's slot lock, which its local batches inherit
MAX_TRIES = 3      # a unit sent back this many times is reported not run
HOST_STRIKES = 2   # a host whose batches fail this many times is dropped
SLOT_POLL = 2      # seconds between two looks at the slots while waiting for one
SLOT_SAY = 300     # a run waiting for a slot says so again after this many seconds without news
LINE_AGE = 1200    # a run that waited this long in line is passed by none that waited less
BUILD_COST = 600   # seconds of work a build counts for in the line, where no slot's checkout is at the commit
RANGE_COST = 600   # ... and the tests of a --range, not known before the run has a slot
YIELD_AFTER = 120  # seconds with no batch taken anywhere before a run gives its slot to the line ("yield_after")
FAILED = ('fail', 'timeout', 'notrun', 'missing')
PAST = '.past-reports.json'  # in the archive: the passed tests of each report, so that a report is read once (past_reports)
STATE = 'speed-state.json'  # in the archive: what the batches measured of each host
KEEP = 30           # the latest samples per host and number whose median counts
SPEED_SECS = 5.0    # a batch with less test time than this says nothing of a speed
BETTER = 1.25       # a host is left a unit, or takes a batch over, only when it ends it this much sooner
SAY_SHIFT = 120     # the expected end is said again when it moved by this many seconds, and by a fifth of what was left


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
        self.why = {}               # and in what words, where one gave them
        self.tries = 0
        self.max_test = 0.0         # its heaviest test, seconds at speed 1
        self.wide = False           # a test in it asks for more than one processor
        self.mem = 0.0              # GB that one process takes when its tests need a big build (the machine's kit)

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
        u.wide = any((props[n].get('PROCESSORS') or 1) > 1 for n in names)
        units.append(u)
    units.sort(key=lambda u: (-u.weight, u.names[0]))
    return units


def too_big(need, mem):
    """is a compile of NEED GB too much for a machine of MEM GB (0: not known)? It is under twice that: on 3.8 GB the PS3
    kit's one C file, 3.5 GB in the compiler, took 36 minutes in swap with everything else there waiting for the disk"""
    return bool(need and mem and 2 * need > mem)


def kit_tests(tests, query):
    """the names of TESTS (ctest's json) whose own command names the kit, QUERY being `ninja -t query kit`'s words"""
    inputs = query.split('outputs:')[0].splitlines()
    files = [l.strip() for l in inputs if l.startswith('    ') and not l.strip().startswith('|')]
    return {t['name'] for t in tests if any(f in w for f in files for w in t.get('command') or [])}


def used(a, b):
    """what a machine did between the looks A and B (USE's lines) in words, '' when they do not say"""
    try:
        a, b = ({l.split()[0]: [float(x) for x in l.split()[1:]] for l in t.splitlines() if l.strip()} for t in (a, b))
        cpu = [y - x for x, y in zip(a['cpu'], b['cpu'])]
        total, (busy, wait) = sum(cpu), cpu[:2]
        swap = [(y - x) * a['page'][0] / 1e6 for x, y in zip(a['swap'], b['swap'])]
    except (KeyError, ValueError, IndexError):
        return ''
    if total <= 0:
        return ''
    return 'CPUs %.0f %% busy%s; swap %.0f MB in, %.0f MB out' % (
        100 * busy / total, ', %.0f %% waiting for the disk' % (100 * wait / total) if wait >= 0 else '', *swap)


def capable(unit, host, timeout):
    """'' when HOST (a dict: name, gpu, speed, registered: a set of names or None for not known yet) can run UNIT,
    else why not"""
    if host['name'] in unit.excluded:
        return unit.why.get(host['name'], 'refused it before')
    if unit.serial and not host.get('gpu') and not host.get('mixed'):
        return 'a RUN_SERIAL test (GPU, audio, window) and no GPU'
    reg = host.get('registered')
    if reg is not None:
        lack = [n for n in unit.names if n not in reg]
        if lack:
            return host.get('reasons', {}).get(lack[0]) or 'not registered there: %s' % ' '.join(lack[:5])
    if too_big(unit.mem, host.get('mem', 0)):
        return 'its kit takes %g GB to compile, and the machine has %g GB, not twice that' % (unit.mem, host['mem'])
    # "guard": a measured speed, a median over many tests run at once, never forbids what the hosts file's speed allows:
    # it plans; a test that does time out there runs again on a faster host (timed_out_again)
    guard = host.get('guard', host.get('speed', 1.0))
    if timeout and unit.max_test / guard > 0.8 * timeout:
        return 'its heaviest test, %.0f s here at speed %.2f, nears --timeout %d' % (unit.max_test / guard, guard, timeout)
    longest = host.get('longest', 0)
    if longest and unit.weight / guard > longest:
        return 'about %.0f s there at speed %.2f, and the hosts file gives it nothing over %g s ("longest")' % (
            unit.weight / guard, guard, longest)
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


class Learned:
    """each host's measured speed and the seconds a batch takes there beside its tests (sending, building, GitHub's
    queue), kept in PATH for every run: the median of the latest KEEP. Several runs write it at once: read and written
    under a lock of its own, and replaced whole"""
    def __init__(self, path):
        self.path = path

    def read(self):
        try:
            with open(self.path) as f:
                d = json.load(f)
        except FileNotFoundError:
            return {}
        except (OSError, ValueError) as e:
            say('%s cannot be read (%s): the hosts file\'s speeds are used' % (self.path, e))
            return {}
        return d if isinstance(d, dict) else {}

    def add(self, host, speed=None, over=None):
        os.makedirs(os.path.dirname(self.path) or '.', exist_ok=True)
        with open(self.path + '.lock', 'w') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            d = self.read()
            h = d.setdefault(host, {})
            for key, v in (('speed', speed), ('over', over)):
                if v is not None:
                    h[key] = (h.get(key, []) + [round(v, 3)])[-KEEP:]
            tmp = '%s.%d.%d' % (self.path, os.getpid(), threading.get_ident())
            with open(tmp, 'w') as f:
                json.dump(d, f)
            os.replace(tmp, self.path)

    def numbers(self, host, hand, fixed=False):
        """(speed, seconds a batch beside its tests, both said in words) for HOST, whose hosts file says HAND. FIXED:
        the machine whose seconds the weights are, its speed is HAND by that definition"""
        h = self.read().get(host, {})
        s, o = h.get('speed', []), h.get('over', [])
        speed = hand if fixed or not s else statistics.median(s)
        over = statistics.median(o) if o else 0.0
        how = 'the unit of the weights' if fixed else 'median of %d batches' % len(s) if s else \
            'hosts file, nothing measured yet'
        return speed, over, 'speed %.2f (%s), %s' % (speed, how, '%.0f s a batch beside its tests (median of %d)' % (
            over, len(o)) if o else 'no batch time measured yet')


def real_span(times, lanes):
    """the seconds tests that took TIMES need on LANES lanes"""
    return max(max(times), sum(times) / min(max(1, lanes), len(times))) if times else 0.0


def samples(got, weights, ref, secs, lanes):
    """(speed, seconds beside the tests) that a batch of SECS seconds on LANES lanes shows: GOT {test: (status,
    seconds, output)}. The speed is taken only over tests whose weight is the reference machine's (REF): a weight made
    from this host's own times would say back the speed it was made with. None where it says nothing"""
    pairs = [(weights[n], g[1]) for n, g in got.items() if n in ref and n in weights and g[0] == 'pass']
    w, t = sum(p[0] for p in pairs), sum(p[1] for p in pairs)
    times = [g[1] for g in got.values()]
    return (w / t if t >= SPEED_SECS and w > 0 else None), (max(0.0, secs - real_span(times, lanes)) if times else None)


def horizon(total, hosts):
    """the seconds till TOTAL work is done when every host of HOSTS joins once it is free (free_in) and its batch has
    begun (over)"""
    starts = sorted((h.get('free_in', 0.0) + h.get('over', 0.0), h.get('speed', 1.0) * h.get('lanes', 1)) for h in hosts)
    rate = done = 0.0
    for i, (at, r) in enumerate(starts):
        rate += r
        done += r * at
        end = (total + done) / rate
        if i + 1 == len(starts) or end <= starts[i + 1][0]:
            return end
    return 0.0


def remaining(expected, elapsed):
    """the seconds a batch still needs that was expected to last EXPECTED and runs ELAPSED: one that is late is taken to
    need half again of what it has had"""
    return expected - elapsed if elapsed < expected else elapsed / 2


def takeover(me, flying, timeout, min_batch=30.0, kinds=(False, True)):
    """the batch that the idle host ME (its view) runs a second copy of: of FLYING [(number, units, seconds it still
    needs)] the one that ends latest among those ME can run whole and ends BETTER times sooner, of the KINDS (serial or
    not) it has room for now; None"""
    best = None
    for n, units, left in flying:
        if any(capable(u, me, timeout) for u in units) or sum(u.weight for u in units) < me.get('min_work', 0) or len({u.serial for u in units}) > 1 and not me.get('mixed'):
            continue
        if not me.get('mixed') and units[0].serial not in kinds:
            continue
        here = me.get('over', 0.0) + span(units, me.get('speed', 1.0), me.get('lanes', 1))
        if here * BETTER + min_batch < left and (best is None or left > best[1]):
            best = n, left
    return best and best[0]


def pick_batch(queue, host, room, hosts, timeout, min_batch=30.0, kinds=(False, True)):
    """the units HOST takes now from QUEUE (heaviest first), for ROOM lanes. First the heaviest it can run, unless
    the unit would end here after MIN_BATCH, after the whole queue can be done (the horizon), and BETTER times later
    than on another host that can run it and had room at its last look, what that one still has to do (free_in) and
    what a batch takes there beside its tests (over) counted: that one is left to it. Then lighter ones of the same kind (serial or
    not; KINDS the kinds it has room for) while the batch's work stays within ROOM lanes of the first unit's length
    (MIN_BATCH seconds a lane at least) and within the host's share of the queue (by speed x lanes), MIN_BATCH at
    least: a batch costs its build check and ctest's listing, so a short queue is not cut finer than that. GitHub's
    ("mixed") takes its whole share at once, and all that no other host can run. HOSTS: the live hosts' dicts (name,
    speed, lanes, gpu, registered), HOST among them"""
    me = next(h for h in hosts if h['name'] == host)
    mine = [u for u in queue if u.serial in kinds and not capable(u, me, timeout)]
    if not mine or room < 1:
        return []
    # a host that takes minutes to begin gets no batch of less work than "min_work", while another with room can do it
    if sum(u.weight for u in mine) < me.get('min_work', 0) and all(
            any(h['name'] != host and not h.get('full') and not capable(u, h, timeout) for h in hosts) for u in mine):
        return []
    total = sum(u.weight for u in queue)
    done_at = horizon(total, hosts)
    speed, over = me.get('speed', 1.0), me.get('over', 0.0)

    def leave(u):
        here = over + span([u], speed, room)
        if here <= max(done_at, over + min_batch):
            return False
        others = [h.get('free_in', 0.0) + h.get('over', 0.0) + span([u], h.get('speed', 1.0), h.get('lanes', 1))
                  for h in hosts if h['name'] != host and not h.get('full') and not capable(u, h, timeout)]
        return bool(others) and here > BETTER * min(others) * (1 + 1e-9)

    first = next((u for u in mine if not leave(u)), None)
    if first is None:
        return []
    share = speed * room * max(0.0, done_at - over)
    budget = min(room * max(first.weight, min_batch), max(share, first.weight, min_batch))
    # GitHub's: a batch waits minutes for its machines, so one holds the whole share, and all that no other host can run
    far = me.get('mixed')
    if far:
        budget = max(share, first.weight, min_batch)
    only = {id(u) for u in mine if far and not any(h['name'] != host and not capable(u, h, timeout) for h in hosts)}
    # the budget may be the sum of these same weights in another order: its rounding must not leave the last one for a batch of its own
    batch, used, count = [first], first.weight, len(first.names)
    for u in mine:
        if u is first or (u.serial != first.serial and not me.get('mixed')) or leave(u):
            continue
        if (id(u) in only or used + u.weight <= budget * (1 + 1e-9)) and count + len(u.names) <= me.get('most', 1e9):
            batch.append(u)
            used += u.weight
            count += len(u.names)
    return batch


def simulate(units, hosts, timeout, min_batch=30.0):
    """the expected assignment: each host pulls (pick_batch) when it is free (at first after its free_in), on its
    lanes, a batch lasting its over and its span. [(host, start, end, [units])], and the units no host can run"""
    queue = list(units)
    free = {h['name']: h.get('free_in', 0.0) for h in hosts}
    out, last = [], 0.0
    while queue:
        took = False
        for h in sorted(hosts, key=lambda h: (free[h['name']], -h.get('speed', 1.0))):
            name = h['name']
            start = max(free[name], last)
            seen = [{**x, 'free_in': max(0.0, free[x['name']] - start)} for x in hosts]
            batch = pick_batch(queue, name, h.get('lanes', 1), seen, timeout, min_batch)
            if not batch:
                continue
            free[name] = start + h.get('over', 0.0) + span(batch, h.get('speed', 1.0), h.get('lanes', 1))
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
    """lanes free: the CPUs (CAP when the hosts file gives one: fewer to spare a host, a few more since a run holds its
    lanes while it still configures on one CPU) less those busy, the smaller of the 1-minute load and the processes
    running now (a run that just ended still weighs on the load), or the lanes other runs' batches hold there (HELD:
    they count before the load shows them), whichever is more"""
    busy = max(0, min(round(probe['load']), int(probe['run'])), int(held))
    top = int(cap) if cap else int(probe['ncpu'])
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


def line_place(d, name, now):
    """where ticket NAME (its info D) stands in line, the lowest first: a run that gave its slot away; then those that
    waited LINE_AGE, the oldest first; then the one with the least work (D's "est", seconds; unknown, as a ticket of an
    older shared-test: last), then the oldest"""
    came = d.get('came') or int(name.split('-')[0]) / 1e9
    if d.get('head'):
        return (0, 0, came, name)
    if now - came >= LINE_AGE:
        return (1, 0, came, name)
    return (2, d.get('est', float('inf')), came, name)


def estimate(names, regex, weights, default_weight, built):
    """the seconds of work a run asks for, before it has a slot: NAMES' past times (None: a --range, or REGEX's timed
    matches), and a build unless BUILT"""
    if names is None and regex is not None:
        try:
            names = [n for n in weights if re.search(regex, n)] or ['']
        except re.error:
            names = ['']
    work = RANGE_COST if names is None else sum(weights.get(n, default_weight) for n in names)
    return work + (0 if built else BUILD_COST)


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
        self.adb = cfg.get('adb', '')  # an Android phone's serial: its tests run here, their ctil there (phone-tests.py)
        self.github = cfg.get('github', '')  # OWNER/NAME of the public workflows that run them (github-tests.py)
        self.later = 0.0  # GitHub takes no request before this time
        self.guest = bool(self.adb or self.github)  # a host whose tests are read from this machine's tree
        sub = machine.replace('/', '-')
        for k in ('dir', 'ctil_dir', 'build') if self.adb else ('build',) if self.github else ('repo', 'src', 'build'):
            if not cfg.get(k):
                raise Refused('host %s has no "%s" in the hosts file' % (name, k))
        self.repo = cfg.get('repo', '')
        self.sub = sub
        self.use_slot(1)
        self.speed = float(cfg.get('speed', 1.0))
        self.hand = self.speed   # the hosts file's, whatever is measured
        self.hot = cfg.get('hot', 45)  # a phone's: the battery's degrees C that end its batch, 0 none (phone-tests.py --hot)
        if self.adb and not (isinstance(self.hot, (int, float)) and not isinstance(self.hot, bool) and 0 <= self.hot < 1000):
            raise Refused('host %s: "hot" %r is no temperature in degrees C: 0 (no limit) or above, the default 45' % (
                name, self.hot))
        self.over = 0.0    # seconds a batch takes here beside its tests (Learned)
        self.cap = int(cfg.get('cap', 0))
        self.runs = cfg.get('runs', 0)  # the runs whose batches it takes at once; 0: as many as have room
        if not isinstance(self.runs, int) or isinstance(self.runs, bool) or self.runs < 0:
            raise Refused('host %s: "runs" %r is no whole number: 0 (as many runs as have room, the default) or more' % (
                name, self.runs))
        self.longest = cfg.get('longest', 0)  # the most seconds that a unit may take there; 0: any
        if not isinstance(self.longest, (int, float)) or isinstance(self.longest, bool) or self.longest < 0:
            raise Refused('host %s: "longest" %r is no time in seconds: 0 (any, the default) or more' % (name, self.longest))
        self.nice = int(cfg.get('nice', 0))
        self.pin = cfg.get('pin', '')
        self.gpu = bool(cfg.get('gpu', False))
        self.mem = float(cfg.get('mem_gb', 0))
        self.use = ''      # USE's lines as the run began here
        self.lock = '' if self.guest else cfg.get('lock') or (os.path.join(HERE, 'lock.sh') if not self.ssh else '')
        self.configure = list(cfg.get('configure', []))
        self.state = 'preparing'
        self.registered = None
        self.reasons = {}  # test: why it cannot go there, as far as a guest's list says it
        self.ncpu = 0
        self.full = False  # no room at its last look
        self.empty = False  # no batch at its last look
        self.strikes = 0
        self.batches = 0
        self.busy = 0.0
        self.procs = []
        self.nsh = 0
        self.crsh_sock = None
        self.tree = None   # for a phone, this machine's Host: its tree has the tests
        self.has_ctil = not self.adb  # a phone: its ctil, and the tree's here that it comes from, are built
        self.weights = ''  # a file of the tests' past seconds, for a host that deals them out itself
        self.late = False  # a phone whose preparing was ended because no test waited any more

    def use_slot(self, k):
        """this host's checkout and build tree for slot K"""
        self.slot = k
        self.src = slot_path(self.cfg['src'], k) if not self.guest else ''
        self.dir = slot_path(self.cfg['dir'], k) if self.adb else ''
        # {src}: the build folder lies in the slot's checkout, where ccache gives it what another slot's tree compiled. A
        # tree that the slot has at "build_kept" already stays in use (KEPT here, by the host's own script elsewhere)
        build, kept = self.cfg['build'].replace('{machine}', self.sub), self.cfg.get('build_kept', '').replace('{machine}', self.sub)
        self.build = build.replace('{src}', self.src) if '{src}' in build else slot_path(build, k)
        self.kept = slot_path(kept, k) if kept else ''
        if self.kept and not self.ssh and os.path.isfile(os.path.join(self.kept, 'CMakeCache.txt')):
            self.build = self.kept

    def view(self):
        return {'name': self.name, 'gpu': self.gpu, 'mixed': bool(self.github),  # its list says which RUN_SERIAL tests run there, on a drawn GPU
                'min_work': float(self.cfg.get('min_work', 0)), 'longest': self.longest,
                # a workflow's input takes the list of about 1,650 tests (github-tests.py, LIMIT)
                'most': int(self.cfg.get('most', 1500 if self.github else 10**9)), 'speed': self.speed, 'guard': max(self.speed, self.hand), 'over': self.over, 'mem': self.mem, 'registered': self.registered,
                'lanes': self.cap or self.ncpu or 1, 'full': self.full, 'reasons': self.reasons}

    def sh(self, script, log=None, timeout=None, started=None):
        """run SCRIPT with sh here, or with ssh on the host; (exit status, stdout bytes). LOG takes the output when
        given (stdout then holds nothing)"""
        rsock = None
        if not self.ssh:
            cmd = ['sh', '-s']
        else:
            cmd = ['ssh', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=10', '-o', 'ServerAliveInterval=30',
                   '-o', 'ServerAliveCountMax=6', '-o', 'Compression=no']
            if self.crsh_sock:
                rsock = '/tmp/st-crsh-%d-%s-%d.sock' % (os.getpid(), self.name, self.nsh + 1)
                cmd += ['-o', 'ExitOnForwardFailure=no', '-R', '%s:%s' % (rsock, self.crsh_sock)]
            cmd += [self.ssh, 'sh -s']
        pgfile = None
        if self.ssh:
            # sshd starts the command in a session of its own: its process group, kept in PGFILE, is what
            # stop_all kills there, so a stopped run leaves no batch running on (or holding the tree of) the host
            self.nsh += 1
            pgfile = '/tmp/shared-test-%d-%s-%d.pgid' % (os.getpid(), self.name, self.nsh)
            env_crsh = ''
            if rsock:
                env_crsh = (
                    'if [ -S %s ] && ccache --version 2>/dev/null | grep -q crsh-storage; then '
                    'export CCACHE_REMOTE_STORAGE=crsh:%s CCACHE_NOCOMPRESS=1 CCACHE_NOHASHDIR=1; fi\n'
                    % (shlex.quote(rsock), shlex.quote(rsock))
                )
            cleanup = 'rm -f %s %s\n' % (pgfile, shlex.quote(rsock) if rsock else '')
            script = 'ps -o pgid= -p $$ > %s\n%s%s\n%s' % (pgfile, env_crsh, script.rstrip('\n'), cleanup)
        out = open(log, 'ab') if log else subprocess.PIPE
        let_go = None
        try:
            keep = (SLOT_FD,) if not self.ssh and slot_fd_open() else ()
            p = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=out, stderr=subprocess.STDOUT if log else
                                 subprocess.PIPE, pass_fds=keep)
            p.pgfile = pgfile
            self.procs.append(p)
            if started:
                started(p)
            if self.ssh:
                let_go = hold_line(p, tied(script).encode())
                data, err = p.communicate(timeout=timeout)
            else:
                data, err = p.communicate(script.encode(), timeout=timeout)
        except subprocess.TimeoutExpired:
            p.kill()
            p.communicate()
            raise HostError('%s: no answer in %d s' % (self.name, timeout))
        finally:
            if let_go:
                let_go()
            if log:
                out.close()
        if self.ssh and p.returncode == 255:
            words = (err or b'').decode(errors='replace').strip()
            if log:
                lines = [l for l in open(log, errors='replace').read().splitlines() if l.strip()]
                words = ' | '.join(lines[-2:]) + ' (%s)' % log
            raise HostError('%s: ssh %s failed: %s' % (self.name, self.ssh, words[-400:] or 'no words'))
        return p.returncode, data or b''


# What a run started on another machine ends with the run, however that ended (2026-12-22: a run killed here went on for an
# hour on two machines, the tree of its slot and their CPUs with it). The ssh's stdin stays open for as long as the run
# lives, a byte in it every BEAT seconds: the kernel closes it with the last process that has it, after a SIGKILL too.
# Over there a watch of its own session reads it, and at its end, or after QUIET seconds without a byte (the network, a
# machine asleep), it ends the command's process group.
BEAT = 30
QUIET = float(os.environ.get('SHARED_TEST_QUIET', 600))  # the variable: the gate test's
WATCH_PY = r'''
import os, select, signal, sys, time
group = int(sys.argv[1])
os.setsid()
while select.select([3], [], [], float(sys.argv[2]))[0] and os.read(3, 4096):
    pass
for sig, rest in ((signal.SIGTERM, 5), (signal.SIGKILL, 0)):
    try:
        os.killpg(group, sig)
    except OSError:
        break
    time.sleep(rest)
'''


def tied(body):
    """BODY, a script for `ssh HOST sh -s`, with that watch beside it. One braced command: the shell has read all of it
    before the watch reads the same stdin"""
    return '''{ exec 3<&0
python3 -c %s "$(ps -o pgid= -p $$ | tr -d ' ')" %g > /dev/null 2>&1 < /dev/null &
W=$!
(
%s
) 3<&- < /dev/null &
wait $!; rc=$?
kill $W 2>/dev/null; exit $rc
}
# the end
''' % (shlex.quote(WATCH_PY), QUIET, body.rstrip('\n'))


def hold_line(p, text):
    """TEXT (bytes) to P's stdin, which then stays open with a byte every BEAT seconds. The function that lets it go"""
    pipe, p.stdin, over = p.stdin, None, threading.Event()

    def beat():
        with contextlib.suppress(OSError, ValueError):
            pipe.write(text)
            pipe.flush()
            while not over.wait(BEAT):
                pipe.write(b'\n')
                pipe.flush()
    t = threading.Thread(target=beat, daemon=True)
    t.start()

    def let_go():
        over.set()
        t.join(5)
        with contextlib.suppress(OSError, ValueError):
            pipe.close()
    return let_go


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


def cmake_args_for(machine):
    """what every tree is configured with. A kept tree's cache holds each option's default of the day it was made: -U
    forgets what is built, so that the commit's own default counts (XSPE_BUILD_XCC became ON, and older trees went on
    without xcc's tests, reported as not registered). A -D after it still wins.
    XSPE_ACCEPT is said each time: a kept tree that somebody left at ON wrote the goldens anew instead of comparing, and
    30 tests passed so (2026-12-24)."""
    return ['-G', 'Ninja', '-U', 'XSPE_BUILD_*', '-DXSPE_MACHINE=' + machine, '-DXSPE_ENABLE_TESTING=ON', '-DXSPE_ACCEPT=OFF']


def github_script(h, verb, *more):
    """github-tests.py VERB for the host H (a "github" one), whose tests are read from this machine's tree"""
    words = [sys.executable, os.path.join(HERE, 'github-tests.py'), verb]
    if verb in ('probe', 'run'):
        words += ['--jobs', str(h.cfg.get('jobs', 10))]
    if verb in ('list', 'prepare', 'run'):
        words += ['--build', h.tree.build, '--repo', h.github]
    return script(' '.join(shlex.quote(str(w)) for w in words + list(more)))


def phone_script(h, verb, *more, label=''):
    """phone-tests.py VERB for the phone H, whose tests are read from this machine's tree (h.tree, its Host). What works on
    the phone has it shared by lock.sh, when the hosts file names its device: it waits while somebody has it alone"""
    words = [sys.executable, os.path.join(HERE, 'phone-tests.py'), verb]
    if verb != 'ctil':
        words += ['--serial', h.adb]
    if verb in ('probe', 'prepare', 'run'):
        words += [x for k in ('mem_floor', 'mem_start', 'hot') if k in h.cfg for x in ('--' + k.replace('_', '-'), str(h.cfg[k]))]
    if verb in ('probe', 'prepare'):
        words += ['--lanes', str(h.cfg.get('lanes', 1))]
    if verb == 'probe':
        words += ['--screen-lanes', str(h.cfg.get('screen_lanes', 1))]
    if verb == 'run':
        words += ['--most-lanes', str(h.cfg.get('lanes', 1))]
    if verb in ('ctil', 'prepare', 'run'):
        words += ['--build', h.tree.build, '--ctil-dir', h.cfg['ctil_dir']]
        words += ['--cpu=' + h.cfg['cpu']] if h.cfg.get('cpu') else []
    if verb in ('probe', 'prepare', 'run', 'clean'):
        words += ['--dir', h.dir]
    if h.cfg.get('device'):
        if verb == 'probe':
            words += ['--device', h.cfg['device'], '--lock', h.tree.lock]
        elif verb in ('prepare', 'run', 'clean'):
            words = ['env', 'LOCK_LABEL=' + (label or '%s: %s of %s' % (os.environ.get('LOCK_LABEL', 'shared-test'), verb, h.name)),
                     h.tree.lock, 'device-shared', h.cfg['device']] + words
    return script(' '.join(shlex.quote(str(w)) for w in words + list(more)))


# A tree of shared-test's own (a slot's, and build --sha's) holds nobody's work, so what stands in its way there goes: every
# file that is not HEAD's. A checkout ended halfway (its run was stopped, the host went down) leaves files of the commit it
# went to. A forced checkout to the next commit then took the changed ones back and left the new ones, in git's eyes
# nobody's, and each later commit that has them was refused: on 2026-12-23 popola's slots 2 and 1 were out of use for 4
# hours and for half an hour, by a run stopped on its way to 3dd69612f2 and one to 06369297c2. So the new ones are removed
# here, and the checkout is forced. Each file is named in the log with the blob that keeps its content (git cat-file -p BLOB
# in the clone, till a git gc). An index.lock is a killed git's when it is a minute old; a younger one may be of a git that
# still ends.
CLEAR_PY = r'''
import os, subprocess, sys, time
src, gitdir = sys.argv[1:]
def git(*a):
    r = subprocess.run(["git", "-C", src, *a], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if r.returncode:
        sys.exit("git %s: %s" % (a[0], r.stderr.decode(errors="replace").strip()[-300:]))
    return r.stdout
lock = os.path.join(gitdir, "index.lock")
while os.path.lexists(lock):
    if time.time() - os.lstat(lock).st_mtime > 60:
        os.unlink(lock)
        print("== %s: the index.lock of a git that was killed is removed" % src)
    else:
        time.sleep(1)
items = git("status", "--porcelain=v1", "-z", "--untracked-files=all", "--no-renames").split(b"\0")[:-1]
at = lambda e: os.path.join(os.fsencode(src), e[3:])
if items:
    try:
        way = " (a run was stopped here on its way to %s)" % open(os.path.join(gitdir, "shared-test.to")).read().strip()[:10]
    except OSError:
        way = ""
    print("== %s: thrown away, %d files that are not of its commit%s:" % (src, len(items), way))
for e in items:
    name, kind = os.fsdecode(e[3:]).encode(errors="backslashreplace").decode(), e[:2].decode()
    blob = git("hash-object", "-w", "--no-filters", "--", at(e)).decode().strip() if os.path.isfile(at(e)) else "no file"
    print("   %s %s %s" % (kind, name, blob))
    if kind == "??" and not os.path.isdir(at(e)):
        os.unlink(at(e))
'''
# sh: own_tree TREE SHA [NICE...] makes a tree of shared-test's own SHA's; else 1, with the reason in why
OWN_TREE = '''own_tree() {
  T=$1 C=$2; shift 2
  D=$(git -C "$T" rev-parse --absolute-git-dir) || { why="git rev-parse failed in $T"; return 1; }
  b=$(git -C "$T" symbolic-ref -q --short HEAD) && { why="$T is on the branch $b, so it is somebody's and no tree of shared-test: nothing in it is touched"; return 1; }
  python3 -c %s "$T" "$D" 9>&- || { why="$T could not be cleared of what is not its commit's"; return 1; }
  echo "$C" > "$D/shared-test.to"
  "$@" git -C "$T" checkout -q -f --detach "$C" 9>&- || { why="git checkout $C failed in $T"; return 1; }
  rm -f "$D/shared-test.to"
}''' % shlex.quote(CLEAR_PY)


def build_there(h):
    """sh: B, the build folder of the host H: the one it has at "build_kept", else the configured one"""
    q = shlex.quote
    return f'B={q(h.build)} K={q(h.kept)}; [ -z "$K" ] || [ ! -f "$K/CMakeCache.txt" ] || B=$K; echo "@@BUILD $B"'


def send(ssh, repo, sha, name, src):
    """the commit SHA from this machine's clone SRC to the clone REPO of the machine SSH, straight there: it need not be on
    GitHub. It stands there as refs/shared-test/NAME until the next one of that NAME, so that no names pile up. '' or why not"""
    r = subprocess.run(['git', '-C', src, 'push', '-q', '%s:%s' % (ssh, repo), '+%s:refs/shared-test/%s' % (sha, name)],
                       stdin=subprocess.DEVNULL, capture_output=True, text=True, env=dict(
                           os.environ, LC_ALL='C', GIT_TERMINAL_PROMPT='0', GIT_ASKPASS='/bin/false',
                           GIT_SSH_COMMAND='ssh -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=30'))
    return '' if r.returncode == 0 else 'git push of %s to %s:%s failed: %s' % (
        sha[:10], ssh, repo, ' '.join(r.stderr.split())[-400:] or 'exit %d' % r.returncode)


def prepare_script(h, sha, machine):
    q = shlex.quote
    if h.adb:
        return phone_script(h, 'prepare')
    if h.github:
        return github_script(h, 'prepare')
    cfg_list = cmake_args_for(machine) + h.configure
    args = ' '.join(q(a) for a in cfg_list)
    cfg_sig = hashlib.sha256('\0'.join(cfg_list).encode()).hexdigest()[:16]
    # the slots of a host share its clone: its worktree add and prune run one at a time (a flock on fd 9 through
    # python3, which every host has; the git commands do not keep fd 9, so a git gc they leave behind holds nothing)
    return script(OWN_TREE + f'''
R={q(h.repo)} S={q(h.src)} SHA={sha} SIG={cfg_sig} Q={q(quiet(h))}
{build_there(h)}
[ -d "$R/.git" ] || [ -f "$R/HEAD" ] || {{ echo "@@ERR no git repo at $R: clone xspe there first"; exit 1; }}
G=$(git -C "$R" rev-parse --absolute-git-dir) || {{ echo "@@ERR git rev-parse failed in $R"; exit 1; }}
exec 9>>"$G/shared-test.lock"
python3 -c 'import fcntl; fcntl.flock(9, fcntl.LOCK_EX)' || {{ echo "@@ERR no flock on $G/shared-test.lock"; exit 1; }}
if [ -e "$S/.git" ]; then
  own_tree "$S" "$SHA" $Q || {{ echo "@@ERR $why"; exit 1; }}
else
  [ ! -e "$S" ] || {{ echo "@@ERR $S is there and is no git worktree"; exit 1; }}
  git -C "$R" worktree prune 9>&-
  $Q git -C "$R" worktree add -q --detach "$S" "$SHA" 9>&- || {{ echo "@@ERR git worktree add $S failed"; exit 1; }}
fi
exec 9>&-
echo "== $(git -C "$S" log --oneline -1)"
mkdir -p "$B" || {{ echo "@@ERR no folder $B"; exit 1; }}
skip_cmake=0
cache_sha() {{ python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1" 2>/dev/null || true; }}
if [ -f "$B/build.ninja" ] && [ -f "$B/CMakeCache.txt" ] && [ -f "$B/.shared-test-cfg" ] && command -v ninja >/dev/null 2>&1; then
  read -r prev_sha prev_sig prev_cache prev_src < "$B/.shared-test-cfg" || true
  cur_cache=$(cache_sha "$B/CMakeCache.txt")
  if [ "$prev_sig" = "$SIG" ] && [ "$prev_src" = "$S" ] && [ -n "$prev_sha" ] && \
     [ -n "$prev_cache" ] && [ "$prev_cache" = "$cur_cache" ] && \
     grep -qE '^XSPE_ACCEPT:[A-Z]+=OFF$' "$B/CMakeCache.txt" && \
     git -C "$S" cat-file -e "$prev_sha^{{commit}}" 2>/dev/null; then
    cm_diff=$(git -C "$S" diff --name-only "$prev_sha" "$SHA" -- ':(glob)**/CMakeLists.txt' ':(glob)**/*.cmake' cpmfile.json 2>/dev/null)
    adr_diff=$(git -C "$S" diff --diff-filter=ADR --name-only "$prev_sha" "$SHA" 2>/dev/null)
    if [ -z "$cm_diff" ] && [ -z "$adr_diff" ]; then
      echo "== skipped cmake (no CMake or added/deleted/renamed file since $(printf %.10s "$prev_sha")); checking build.ninja"
      if $Q ninja -C "$B" build.ninja > "$B/configure.log" 2>&1; then
        skip_cmake=1
        printf '%s %s %s %s\n' "$SHA" "$SIG" "$(cache_sha "$B/CMakeCache.txt")" "$S" > "$B/.shared-test-cfg"
      fi
    fi
  fi
fi
if [ "$skip_cmake" = 0 ]; then
  echo "== cmake -S $S -B $B {args}"
  $Q cmake -S "$S" -B "$B" {args} > "$B/configure.log" 2>&1 || {{ tail -15 "$B/configure.log"; echo "@@ERR cmake failed: $B/configure.log"; exit 1; }}
  printf '%s %s %s %s\n' "$SHA" "$SIG" "$(cache_sha "$B/CMakeCache.txt")" "$S" > "$B/.shared-test-cfg"
fi
tail -2 "$B/configure.log"
echo @@NAMES
$Q ctest --test-dir "$B" --show-only=json-v1 | python3 -c 'import json,sys; print("\\n".join(t["name"] for t in json.load(sys.stdin)["tests"]))'
''')


def peek_script(h, sha):
    """the host's test list when its tree is already at SHA (for --dry-run: nothing is changed)"""
    q = shlex.quote
    if h.github:
        return github_script(h, 'list')
    if h.guest:
        return 'echo @@NAMES\n' + script(' '.join(q(w) for w in (
            sys.executable, os.path.join(HERE, 'phone-tests.py'), 'list', '--build', h.tree.build, '--lanes', str(h.cfg.get('lanes', 1)))))
    return script(f'''S={q(h.src)}
{build_there(h)}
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


# the CPUs' ticks since the machine's start (busy, waiting for the disk, idle), its page size, the pages swapped in and out.
# FreeBSD counts no wait for the disk: idle
USE = script('''if [ -r /proc/vmstat ]; then
  awk '/^cpu / {print "cpu", $2 + $3 + $4 + $7 + $8 + $9, $6, $5}' /proc/stat
  awk '/^pswpin/ {i = $2} /^pswpout/ {o = $2} END {print "swap", i + 0, o + 0}' /proc/vmstat
else
  sysctl -n kern.cp_time | awk '{print "cpu", $1 + $2 + $3 + $4, 0, $5}'
  echo "swap $(sysctl -n vm.stats.vm.v_swappgsin) $(sysctl -n vm.stats.vm.v_swappgsout)"
fi
echo "page $(getconf PAGESIZE)"
''')


def look_use(h):
    """USE's lines of the host H, '' when it does not answer: a number in the report, never an error"""
    with contextlib.suppress(HostError, OSError):
        rc, out = h.sh(USE, timeout=30)
        return out.decode(errors='replace') if rc == 0 else ''
    return ''


def names_after(marker, text):
    if marker not in text:
        return None
    return set(l.strip() for l in text.split(marker, 1)[1].splitlines() if l.strip())


def reasons_in(text):
    """{test: why it cannot go there} from the lines "@@NOT TEST WHY" of a guest's list"""
    return {n: why for n, why in re.findall(r'^@@NOT (\S+) (.+)$', text, re.M)}


def prepare(h, sha, machine, logdir):
    log = os.path.join(logdir, '%s-prepare.log' % h.name)
    say('%s: %s%s, configuring %s' % (h.name, 'sending ' if h.ssh else '', sha[:10], h.build))
    t0 = time.time()
    if h.ssh:
        why = send(h.ssh, h.repo, sha, 'slot-%d' % h.slot, h.tree.repo)
        if why:
            raise HostError('%s: %s' % (h.name, why))
    rc, _ = h.sh(prepare_script(h, sha, machine), log=log, timeout=3600)
    text = open(log, errors='replace').read()
    if rc != 0:
        errs = re.findall(r'^@@ERR (.*)$', text, re.M)
        raise HostError('%s: prepare failed (%d): %s' % (h.name, rc, errs[-1] if errs else text.strip()[-400:]))
    h.build = (re.findall(r'^@@BUILD (.*)$', text, re.M) or [h.build])[-1]
    names = names_after('@@NAMES', text)
    if not names:
        raise HostError('%s: its tree at %s registers no test (%s)' % (h.name, sha[:10], log))
    say('%s: ready in %.0f s, %d tests registered' % (h.name, time.time() - t0, len(names)))
    return names


def host_probe(h):
    """the host's load probe, and on this machine lock.sh line's words (None elsewhere)"""
    rc, out = h.sh(phone_script(h, 'probe') if h.adb else github_script(h, 'probe') if h.github else PROBE, timeout=60)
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
    if h.runs and len(by) >= h.runs:  # a weak host works for few runs at a time, with every lane it has
        lanes = 0
    kinds = (False, True) if h.gpu or h.github else (False,)
    why = 'load %.2f, %d running, %d CPUs' % (probe['load'], probe['run'], probe['ncpu'])
    if held:
        why += ', %d lanes held by other runs (%s)' % (held, ', '.join(by))
        if h.runs and len(by) >= h.runs:
            why += ', "runs" %d' % h.runs
    if line is not None:
        builds, gpu = lock_room(line)
        why += '; lock.sh: ' + line
        if not builds:
            return 0, kinds, why
        lanes = max(1, lanes)  # lock.sh gives the jobs
        kinds = tuple(k for k in kinds if gpu or not k)
    return lanes, kinds, why


def lanes_left(log, lanes):
    """LANES, or fewer: the last "@@LANES N" in the file LOG is what github-tests.py's machines that still work take"""
    try:
        said = re.findall(r'^@@LANES (\d+)$', open(log, errors='replace').read(), re.M)
    except OSError:
        said = []
    return min(lanes, int(said[-1])) if said else lanes


def run_script(h, names, lanes, serial, label, timeout, accept=False):
    q = shlex.quote
    if h.adb:
        return phone_script(h, 'run', '--lanes', str(lanes), '--speed', str(h.speed), '--timeout', str(timeout), '--out',
                            os.path.join(h.build, 'Testing', 'run-tests'), *names, label=label) + 'echo "@@EXIT $?"\n'
    if h.github:
        return github_script(h, 'run', '--timeout', str(timeout), '--weights', h.weights, '--out',
                             os.path.join(h.build, 'Testing', 'run-tests'), *names) + 'echo "@@EXIT $?"\n'
    tests = ' '.join(q(n) for n in names)
    rt = f'env -u DISPLAY -u WAYLAND_DISPLAY python3 tools/ci/run-tests.py --build {q(h.build)} --timeout {timeout}'
    if accept:
        rt += ' --accept'
    if h.lock:
        kind = 'gpu-shared' if serial else 'build'
        cmd = f'LOCK_LOCAL=1 LOCK_LABEL={q(label)} {q(h.lock)} {kind} {rt} {tests}'  # its results are read here: not on another machine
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
    first in line takes a slot that frees. ONLY: another set of slots, by number, with a line of its own (QUEUE)"""

    def __init__(self, archive, n, count=None, only=(), queue='.queue'):
        self.archive, self.n = archive, n
        self.only = list(only)  # the slots of a run on phones alone ("phone_slots"); else 1..n
        self.qdir = os.path.join(archive, queue)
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

    def numbers(self):
        return self.only or list(range(1, self.n + 1))

    def holders(self):
        now = time.time()
        return '; '.join('slot %d: %s' % (k, describe(self.read(k), now)) for k in self.numbers())

    def ahead(self, qdir, mine):
        """the live tickets before MINE (every live one when MINE is None), in the order of line_place"""
        live, now = {}, time.time()
        for name in sorted(os.listdir(qdir)):
            if name.startswith('.'):
                continue
            path = os.path.join(qdir, name)
            try:
                f = open(path, 'rb')
            except OSError:
                continue
            try:
                fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError:
                try:
                    d = json.load(f)
                except ValueError:
                    d = {}
                live[name] = line_place(d, name, now)
            else:
                with contextlib.suppress(OSError):
                    os.unlink(path)
            finally:
                f.close()
        if mine is None:
            return sorted(live, key=live.get)
        me = os.path.basename(mine)
        return [n for n in sorted(live, key=live.get) if me in live and live[n] < live[me]]

    def release(self):
        """let the slot go: the lock of it, this run's info"""
        with self.mu:
            with contextlib.suppress(OSError):
                os.unlink(self.info_path(self.k))
            fcntl.flock(self.fd, fcntl.LOCK_UN)
            self.fd.close()
            os.close(SLOT_FD)
            self.k, self.fd = 0, None

    def waiting(self):
        qdir = self.qdir
        return bool(os.path.isdir(qdir) and self.ahead(qdir, None))

    def give(self, order):
        """give this run's slot to the next in line and take one again, at the head of the line. The slot taken"""
        k, info = self.k, self.info
        self.release()
        while self.waiting() and self.try_take(k):  # until another run has it, or nobody waits any more
            self.release()
            time.sleep(SLOT_POLL)
        info = {key: v for key, v in info.items() if key not in ('slot', 'since', 'hosts')}
        return self.take(order, True, dict(info, head=True))

    def take(self, order, wait, info):
        """take a free slot of ORDER (slot numbers, the preferred first) for the run INFO says; with WAIT, wait in
        line for one, else refuse. The slot's number"""
        qdir = self.qdir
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
                            self.info.pop('head', None)
                            self.write()
                            if ticket:
                                say('slot %d taken after %d s in line' % (k, time.time() - t0))
                                board('done', 'shared-test-%d' % os.getpid(), rc=0)
                            return k
                busy = ('%d run(s) wait in line before this one' % len(ahead) if ahead else
                        'all %d slots are taken' % len(self.numbers()))
                if not wait:
                    raise Refused('%s (%s): --no-wait refuses instead of waiting in line' % (busy, self.holders()))
                if ticket is None:
                    ticket, tf = self.enqueue(qdir, info)
                    board('queued', 'shared-test-%d' % os.getpid(), pid=os.getpid(), needs='a shared-test slot',
                          what='%s, waiting for a slot: %s' % (os.environ.get('LOCK_LABEL', 'shared-test'), busy))
                    continue
                now = (len(ahead), tuple(self.read(k).get('pid') for k in self.numbers()))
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
        if self.count is None or self.only:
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
    def __init__(self, a, hosts, units, sha, outdir, slots, accept=None, learned=None, weights=None, ref=()):
        self.learned = learned  # what the batches show of the hosts is kept there
        self.weights, self.ref = weights or {}, set(ref)
        self.flying = {}        # batch -> its start, expected seconds, process, twin, and whether it was called off
        self.said_end = None    # the time the run was last expected to end
        self.a, self.hosts, self.sha, self.outdir = a, hosts, sha, outdir
        self.slots = slots
        self.accept = accept    # the caller's tree the goldens go to (--accept), else None
        self.goldens = []       # the files copied there
        self.queue = list(units)
        self.units = list(units)
        self.inflight = {}
        self.results = {}       # test -> (status, host, seconds, batch, output)
        self.there = {}         # test that failed on GitHub and runs again here -> (host, status, seconds, output)
        self.errors = []        # what went wrong with a host, said
        self.lost = {}          # {host: (slot, why)} of those dropped, for the report's first line
        self.notrun = []        # units no host could run, with why
        self.cond = threading.Condition()
        self.nbatch = 0
        self.stop = False
        self.ready = threading.Event()
        self.give = False       # its host loops end so that the slot goes to the line
        self.gave_after = 0     # the seconds with no batch on any host when it gave the slot
        self.stalled = None     # since when no host has had a batch of it
        self.yield_after = YIELD_AFTER
        self.tree_here = threading.Lock()  # one build in this machine's tree at a time: its batches', a phone's ctil

    def live(self):
        return [h for h in self.hosts if h.state not in ('dead', 'unused')]

    def finished(self):
        """with the lock held: nothing waits, or what waits no live host can run and nothing runs"""
        if self.stop or self.give:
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
                why = '; '.join('%s: %s' % (v['name'], capable(u, v, self.a.timeout)) for v in views + [
                    h.view() for h in self.hosts if h.state == 'unused']) or 'no host left'
                self.notrun.append((u, why))
            self.queue = []
            return True
        return False

    def host_loop(self, h):
        if h.state == 'preparing':
            try:
                if h.guest:  # its tests, and a phone's ctil's C, come from this machine's tree
                    self.ready.wait()
                    log = os.path.join(self.logdir, '%s-list.log' % h.name)
                    rc, _ = h.sh(peek_script(h, self.sha), log=log, timeout=300)
                    out = open(log, errors='replace').read()
                    if rc != 0 and h.github:  # GitHub has not the commit, or gave no answer
                        raise HostError('%s: its tests are not known (%d): %s' % (h.name, rc, self.tail(log)))
                    can = names_after('@@NAMES', out) or set()
                    h.reasons = reasons_in(out)
                    lack = cannot(h.name, self.units, can, h.reasons)
                    if lack:
                        say(lack)
                    with self.cond:
                        if not any(all(x in can for x in u.names) and (h.github or not u.serial) for u in self.units):
                            h.state, h.registered = 'unused', can
                            self.finished()  # with no other host its tests are reported not run
                            self.cond.notify_all()
                    if h.state == 'unused':
                        say('%s: it can run none of these tests: left out' % h.name)
                        return
                if h.adb:
                    log = os.path.join(self.logdir, '%s-ctil.log' % h.name)
                    with self.tree_here:
                        rc, _ = h.sh(phone_script(h, 'ctil', '--make', h.tree.lock, '--fast', h.cfg.get('fast', '')), log=log)
                    if rc != 0:
                        raise HostError('%s: no ctil for it (%d): %s' % (h.name, rc, self.tail(log)))
                    with self.cond:
                        h.has_ctil = True
                        self.cond.notify_all()
                if h.github:
                    # peek_script already ran github-tests.py list (= prepare), checked the commit is public,
                    # and populated can + h.reasons: skip the redundant second github-tests.py prepare call
                    h.registered = can
                    say('%s: ready, %d tests registered' % (h.name, len(can)))
                else:
                    h.use = h.use or ('' if h.guest else look_use(h))
                    h.registered = prepare(h, self.sha, self.a.machine, self.logdir)
                with self.cond:
                    h.state = 'ready'
                    self.cond.notify_all()
            except HostError as e:
                if h.github and 'is not on github.com' in str(e):  # a commit that nobody pushed is no fault of a host
                    with self.cond:
                        h.state = 'unused'
                        self.finished()
                        self.cond.notify_all()
                    say('%s: left out, %s is not on GitHub' % (h.name, self.sha[:10]))
                elif not h.late:
                    self.drop(h, str(e))
                return
        self.ready.wait()  # the queue is filled once the selection is resolved here
        said = ''
        while h.state != 'dead':
            with self.cond:
                if self.finished():
                    self.cond.notify_all()
                    return
                # this machine's batches build in the tree too: a phone's ctil first, which they need as well, else the
                # phone stands idle for the whole of a batch
                if not h.ssh and not h.guest and any(x.state == 'preparing' and not x.has_ctil for x in self.hosts):
                    self.cond.wait(5)
                    continue
            try:
                probe, line = host_probe(h)
            except HostError as e:
                self.drop(h, str(e))
                return
            batch = []
            h.empty = False
            with self.slots.hosts_lock():  # the lanes other runs hold there, and this run's share, taken at once
                lanes, kinds, why = host_room(h, probe, line, *self.slots.held(h.name))
                if h.later > time.time():
                    lanes, why = 0, 'GitHub takes no request till ' + time.strftime('%H:%M:%S', time.localtime(h.later))
                h.full = lanes < 1
                turn = h.full and bool(h.lock)
                if turn:
                    lanes = h.cap or h.ncpu
                if lanes >= 1:
                    with self.cond:
                        queue, views = self.queue, [x.view() for x in self.live()]
                        if turn:
                            # lock.sh has a line: what another host can run too is left to it, and what only this machine can
                            # (the GPU's tests, a run on it alone) waits its turn in that line as everybody's work does, all of
                            # it at once
                            queue = [u for u in queue if all(capable(u, v, self.a.timeout) for v in views if v['name'] != h.name)]
                            views = [h.view()]
                        free = {v['name']: v['free_in'] for v in self.views()}
                        views = [{**v, 'free_in': 0.0 if v['name'] == h.name else free.get(v['name'], 0.0)} for v in views]
                        batch = pick_batch(queue, h.name, lanes, views, self.a.timeout, self.a.min_batch, kinds)
                        for u in batch:
                            self.queue.remove(u)
                        if batch:
                            self.nbatch += 1
                            n = self.nbatch
                            self.inflight[n] = (h, batch)
                            self.fly(n, h, batch, lanes)
                        elif not turn:
                            second = self.take_over(h, {**h.view(), 'lanes': lanes}, kinds)
                            if second:
                                n, batch = second
                    if batch:
                        if h.github:  # as many machines as github-tests.py will ask for (PART seconds of work each)
                            lanes = min(lanes, 4 * max(1, math.ceil(sum(u.weight * (4 if u.wide else 1) for u in batch) / 240)))
                        self.slots.hold(h.name, lanes)
            if not batch:
                note = 'no room (%s)' % why if h.full else ''
                if note and note.split(' (')[0] != said:
                    say('%s: %s' % (h.name, note))
                said = note.split(' (')[0]
                with self.cond:
                    h.empty = True
                    if self.stall_over():
                        self.give = True
                        self.gave_after = time.time() - self.stalled   # a batch that ends now resets stalled
                    if self.finished():
                        self.cond.notify_all()
                        return
                    self.cond.wait(min(POLL, self.yield_after))
                continue
            said = ''
            with self.cond:
                self.say_end()
            if turn:
                say('%s: %d tests that no other host can run wait their turn in lock.sh\'s line (%s)' % (
                    h.name, sum(len(u.names) for u in batch), line))
            self.stalled = None
            try:
                with self.tree_here if not h.ssh and not h.guest else \
                        self.giving_back(h, n, lanes) if h.github else contextlib.nullcontext():
                    self.run_batch(h, n, batch, lanes)
            finally:
                self.slots.hold(h.name, 0)

    @contextlib.contextmanager
    def giving_back(self, h, n, lanes):
        """while batch N runs on GitHub: the lanes of its machines that are done are for the other runs at once"""
        over = threading.Event()

        def look():
            held = lanes
            while held and not over.wait(POLL):
                left = lanes_left(os.path.join(self.logdir, '%s-b%d.log' % (h.name, n)), held)
                if left < held:
                    self.slots.hold(h.name, left)
                    held = left
        t = threading.Thread(target=look, daemon=True)
        t.start()
        try:
            yield
        finally:
            over.set()
            t.join()

    def views(self):
        """with the lock held: the live hosts' views, each with the seconds its running batch of this run still needs"""
        now, left = time.time(), {}
        for n, (h, _) in self.inflight.items():
            f = self.flying.get(n)
            if f:
                left[h.name] = remaining(f['expected'], now - f['t0'])
        return [{**h.view(), 'free_in': left.get(h.name, 0.0)} for h in self.live()]

    def say_end(self):
        """with the lock held: when the run is expected to end, per host, said at first and when it moved by much"""
        views, now = self.views(), time.time()
        sim, left = simulate(self.queue, views, self.a.timeout, self.a.min_batch)
        ends = {v['name']: v['free_in'] for v in views if v['free_in'] > 0}
        for host, _, end, _ in sim:
            ends[host] = max(end, ends.get(host, 0.0))
        if not ends:
            return
        end = now + max(ends.values())
        if self.said_end is not None and (abs(end - self.said_end) < SAY_SHIFT or
                                          abs(end - self.said_end) < 0.2 * max(0.0, self.said_end - now)):
            return
        at = lambda t: time.strftime('%H:%M', time.localtime(t))
        say('expected to end %s%s (%.0f min from now): %s%s' % (
            '' if self.said_end is None else 'now ', at(end), (end - now) / 60,
            ', '.join('%s %s' % (k, at(now + v)) for k, v in sorted(ends.items(), key=lambda x: x[1])),
            '; %d units that no host can run not counted' % len(left) if left else ''))
        self.said_end = end

    def take_over(self, h, view, kinds=(False, True)):
        """with the lock held: the number and units of a second copy for the idle host H of another host's batch, or
        None. Not with --accept: a batch called off may have written half its goldens"""
        if self.accept is not None or h.full or h.state != 'ready':
            return None
        now = time.time()
        flying = [(n, batch, remaining(self.flying[n]['expected'], now - self.flying[n]['t0']))
                  for n, (x, batch) in self.inflight.items()
                  if x is not h and n in self.flying and not self.flying[n]['twin'] and not self.flying[n]['off']]
        n = takeover(view, flying, self.a.timeout, self.a.min_batch, kinds)
        if n is None:
            return None
        other, batch = self.inflight[n]
        self.nbatch += 1
        mine = self.nbatch
        self.inflight[mine] = (h, list(batch))
        self.fly(mine, h, batch, view['lanes'], twin=n)
        self.flying[n]['twin'] = mine
        say('%s b%d: nothing left for it, and %s b%d still needs about %.0f s: runs its %d tests too, the first result '
            'counts' % (h.name, mine, other.name, n, dict((f[0], f[2]) for f in flying)[n],
                        sum(len(u.names) for u in batch)))
        return mine, list(batch)

    def fly(self, n, h, batch, lanes, twin=None):
        self.flying[n] = {'t0': time.time(), 'expected': h.over + span(batch, h.speed, lanes), 'proc': None,
                          'twin': twin, 'off': False, 'lanes': lanes, 'host': h}

    def call_off(self, n):
        """with the lock held: batch N's results are no longer wanted. The process to stop, if it has one yet"""
        f = self.flying.get(n)
        if not f or n not in self.inflight:
            return None
        f['off'] = True
        return (f['host'], f['proc']) if f['proc'] else None

    def learn(self, h, got, secs, lanes):
        if self.learned:
            speed, over = samples(got, self.weights, self.ref, secs, lanes)
            try:
                self.learned.add(h.name, speed if is_here(h.cfg) is False else None, over)
            except OSError as e:
                say('%s: what its batch showed is not kept: %s' % (h.name, e))

    def stall_over(self):
        """with the lock held: has the run held no lanes for yield_after seconds, every host's last look giving it
        nothing, while another run waits for a slot? Not with --no-wait, which could not take one again"""
        live = self.live()
        if self.a.no_wait or self.inflight or not self.queue or any(h.state != 'ready' or not h.empty for h in live):
            self.stalled = None
            return False
        self.stalled = self.stalled or time.time()
        return time.time() - self.stalled >= self.yield_after and self.slots.waiting()

    def drop(self, h, why):
        with self.cond:
            h.state = 'dead'
            self.errors.append(why)
            self.lost[h.name] = self.slots.k, why
            self.cond.notify_all()
        say('HOST ERROR %s; the other hosts take its share of the queue' % why)

    def run_batch(self, h, n, batch, lanes):
        names = [x for u in batch for x in u.names]
        serial = batch[0].serial and not h.github
        w = sum(u.weight for u in batch)
        label = ((os.environ.get('LOCK_LABEL', '') + ' ') if os.environ.get('LOCK_LABEL') else '') + \
            'shared-test s%d %s b%d %d tests' % (self.slots.k, self.sha[:8], n, len(names))
        say('%s b%d: %d units, %d tests, %.0f s of work%s, lanes %d: %s' % (
            h.name, n, len(batch), len(names), w / h.speed, ' (RUN_SERIAL, gpu-shared)' if serial else '', lanes,
            ' '.join(u.label() for u in batch[:6]) + (' ...' if len(batch) > 6 else '')))
        log = os.path.join(self.logdir, '%s-b%d.log' % (h.name, n))
        t0 = time.time()
        err = None
        accept = self.accept is not None and not h.ssh and not h.guest
        try:
            before = git_changed(h.src) if accept else None
            try:
                bid = 'shared-test-%d-%s-b%d' % (os.getpid(), h.name, n)
                if h.ssh or h.guest:  # this machine's batches show through lock.sh status; the others' only so
                    board('open', bid, host=h.name, client_pid=os.getpid(), needs='%d CPUs' % lanes,
                          what='%s on %s: %s' % (label, h.name, ' '.join(names[:4]) + (' ...' if len(names) > 4 else '')))
                rc = None
                try:
                    def started(p, n=n):
                        with self.cond:
                            self.flying[n]['proc'] = p
                            off = self.flying[n]['off']
                        if off:  # called off before it began: stopped with all under it, outside the lock
                            stop_all([h], only=p)
                    if not self.flying.get(n, {}).get('off'):
                        rc, _ = h.sh(run_script(h, names, lanes, serial, label, self.a.timeout, accept), log=log,
                                     started=started)
                finally:
                    if h.ssh or h.guest:
                        board('done', bid, host=h.name, rc=rc)
            finally:
                if accept:
                    self.take_goldens(h, before, n)
            text = open(log, errors='replace').read() if os.path.exists(log) else ''
            m = re.findall(r'^@@EXIT (\d+)$', text, re.M)
            code = int(m[-1]) if m else rc
            files = fetch_junit(h, os.path.join(self.outdir, 'junit', h.name, 'b%d' % n))
            if h.guest:  # the outputs that are not their goldens' are here already, till its next batch
                got_dir = os.path.join(h.build, 'Testing', 'run-tests', 'got')
                if os.path.isdir(got_dir):
                    shutil.copytree(got_dir, os.path.join(self.outdir, 'got', h.name), dirs_exist_ok=True)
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
        stop = None
        with self.cond:
            del self.inflight[n]
            f = self.flying.pop(n, {'twin': None, 'off': False})
            twin = f['twin'] if f['twin'] in self.inflight else None
            h.batches += 1
            h.busy += secs
            if f['off']:  # the other copy gave the results; how long this one had is still a lower bound of its time
                if self.learned and secs > f['expected']:
                    with contextlib.suppress(OSError):
                        self.learned.add(h.name, over=secs - (f['expected'] - h.over))
                self.cond.notify_all()
                say('%s b%d: stopped after %.0f s, the other copy gave its results' % (h.name, n, secs))
                return
            if twin:
                self.flying[twin]['twin'] = None
            later = re.search(r'^@@LATER (\d+)$', text, re.M) if h.github and err is None and code == 4 else None
            if later:  # nothing was started, and it is nobody's fault: the tests are free for the others, and for it from then on
                h.later = float(later[1])
                if not twin:
                    self.queue.extend(batch)
                self.queue.sort(key=lambda u: (-u.weight, u.names[0]))
                self.cond.notify_all()
                say('%s b%d: GitHub takes no request till %s: %d tests back to the queue' % (
                    h.name, n, time.strftime('%H:%M:%S', time.localtime(h.later)), len(names)))
                return
            refused = re.search(r'^github-tests: refused: (.+)$', text, re.M) if h.github and err is None and code == 2 else None
            if refused:  # a rule against this batch and no fault of the host, which takes the next one
                for u in batch:
                    u.excluded.add(h.name)
                    u.why[h.name] = refused[1]
                if not twin:
                    self.queue.extend(batch)
                self.queue.sort(key=lambda u: (-u.weight, u.names[0]))
                self.cond.notify_all()
                say('%s b%d: refused, %d tests back to the queue for a host of ours: %s' % (h.name, n, len(names), refused[1]))
                return
            cut = h.guest and err is None and code == 3
            if cut:  # the phone could not go on: what had finished counts, the rest goes back and may come to it again
                done = [u for u in batch if all(x in got for x in u.names)]
                for u in done:
                    for x in u.names:
                        self.results[x] = (got[x][0], h.name, got[x][1], n, got[x][2])
                batch = [u for u in batch if u not in done]
                got = {}
                say('%s b%d: cut short, %d of its tests had finished' % (h.name, n, sum(len(u.names) for u in done)))
            if err is not None or code not in (0, 1) or not got:
                why = err or '%s b%d: run-tests.py exited %s with %d JUnit result(s): %s' % (
                    h.name, n, code, len(got), self.tail(log))
                h.strikes += 1
                self.errors.append(why)
                for u in [] if twin else batch:  # the other copy has them
                    u.tries += 1
                    if err is None and (not cut or h.adb and re.search(r'does not answer, after one adb reconnect', text)):
                        u.excluded.add(h.name)
                    if u.tries >= MAX_TRIES:
                        self.notrun.append((u, 'sent back %d times; last: %s' % (u.tries, why)))
                    else:
                        self.queue.append(u)
                self.queue.sort(key=lambda u: (-u.weight, u.names[0]))
                dead = err is not None or h.strikes >= HOST_STRIKES
                if dead:
                    h.state = 'dead'
                    self.lost[h.name] = self.slots.k, why
                self.cond.notify_all()
                say('HOST ERROR %s; %d units back to the queue%s' % (why, len(batch),
                                                                    ', host dropped' if dead else ''))
                return
            if twin:  # the first result counts
                stop = self.call_off(twin)
            self.learn(h, got, secs, f.get('lanes', 1))
            again = timed_out_again(batch, got, h.view(), [x.view() for x in self.live()], self.a.timeout)
            if h.github:  # its CPUs and system are nobody's here: what fails there runs again on a host of ours, if one can
                ours = [x.view() for x in self.live() if not x.github]
                for u in batch:
                    bad_there = {x: got[x] for x in u.names if got.get(x, ('',))[0] in ('fail', 'timeout', 'notrun')}
                    if bad_there and u not in again and any(not capable(u, v, self.a.timeout) for v in ours):
                        u.excluded.add(h.name)
                        self.there.update({x: (h.name,) + g for x, g in bad_there.items() if g[0] != 'notrun'})  # that is no result
                        again.append(u)
            for u in again:
                u.tries += 1
            again = [u for u in again if u.tries < MAX_TRIES]  # the rest report their timeout
            if again:
                self.queue.extend(again)
                self.queue.sort(key=lambda u: (-u.weight, u.names[0]))
                say('%s b%d: %s %s' % (h.name, n, ' '.join(u.label() for u in again),
                    'did not pass there, back to the queue for a host of ours' if h.github else
                    'timed out on a slow host, back to the queue for a faster one'))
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
            self.say_end()
            self.cond.notify_all()
        say('%s b%d: %d tests in %.0f s, %s' % (h.name, n, len(names), secs,
                                                '%d did not pass' % bad if bad else 'all passed'))
        if stop:
            stop_all([stop[0]], only=stop[1])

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

def is_here(cfg):
    """is a host of the hosts file this machine: neither another one nor a guest"""
    return not any(cfg.get(k) for k in ('ssh', 'adb', 'github'))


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
    for x, h in cfg['hosts'].items():
        if not isinstance(h.get('asked', False), bool):
            raise Refused('%s: "asked" of %s is %r, not true or false' % (path, x, h['asked']))
    if not cfg.get('archive'):
        raise Refused('%s has no "archive" folder' % path)
    n = cfg.setdefault('slots', 3)
    if not isinstance(n, int) or isinstance(n, bool) or n < 1:
        raise Refused('%s: "slots" %r is no whole number of 1 or more' % (path, n))
    ps = cfg.setdefault('phone_slots', [])
    if not isinstance(ps, list) or any(not isinstance(k, int) or isinstance(k, bool) or k <= n for k in ps):
        raise Refused('%s: "phone_slots" %r is no list of slot numbers above "slots", %d' % (path, ps, n))
    return cfg


def past_reports(archive):
    """[(test, host, seconds)] of the passed tests of every report under ARCHIVE. A report is written once, so it is read
    once: PAST keeps what it said. The archive lies on a disk with thousands of these small files, and a run that opened
    them all waited minutes for it, several at a time a quarter of an hour. One file is read here, and a folder's names
    for each day. A file that can't be read or isn't PAST's is made again"""
    path = os.path.join(archive, PAST)
    try:
        with open(path) as f:
            kept = json.load(f)
        if not isinstance(kept, dict) or not all(isinstance(v, list) for v in kept.values()):
            kept = {}
    except (OSError, ValueError):
        kept = {}
    seen, new = {}, False
    try:
        days = sorted(e.name for e in os.scandir(archive) if e.is_dir() and not e.name.startswith('.'))
    except OSError:
        days = []
    for day in days:
        for run in sorted(os.listdir(os.path.join(archive, day))):
            key = '%s/%s' % (day, run)
            if key in kept:
                seen[key] = kept[key]
                continue
            try:
                with open(os.path.join(archive, day, run, 'report.tsv'), errors='replace') as f:
                    seen[key] = [[n, host, secs] for n, st, host, secs in parse_report_tsv(f.read()) if st == 'pass']
                new = True
            except OSError:
                pass  # no report: a dry run, or one still going
    if new or len(seen) != len(kept):
        tmp = '%s.%d' % (path, os.getpid())
        with contextlib.suppress(OSError):
            with open(tmp, 'w') as f:
                json.dump(seen, f, separators=(',', ':'))
            os.replace(tmp, path)
    return [tuple(r) for rows in seen.values() for r in rows]


def past_weights(cfg, speeds, reference=(), ref=None):
    """{test: seconds at speed 1}. A test with a time from this machine (cost data, or a report's host in REFERENCE)
    takes its weight from those alone, and its name goes into the set REF when given"""
    samples, here = {}, {}
    for pat in cfg.get('cost_data', []):
        for f in glob.glob(pat):
            try:
                for k, v in parse_cost_data(open(f, errors='replace').read()).items():
                    here.setdefault(k, []).append(v)
            except OSError:
                pass
    for name, host, secs in past_reports(cfg['archive']):
        if host in speeds:
            (here if host in reference else samples).setdefault(name, []).append(secs * speeds[host])
    if ref is not None:
        ref.update(here)
    return {**merge_weights(samples), **merge_weights(here)}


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


def verdict(res):
    """what the results RES prove, in one line: a run whose tests mostly did not run must not read like a green one"""
    ran = [r[0] for r in res.values() if r[0] not in ('notrun', 'missing')]
    failed, lack = sum(st in FAILED for st in ran), len(res) - len(ran)
    if not ran:
        return 'NOTHING RAN: not one of %d tests; this proves nothing' % len(res)
    said = '%d of %d tests ran, %d failed' % (len(ran), len(res), failed)
    if lack:
        said += '; %d DID NOT RUN and nothing is known of them' % lack
    return '%s: %s' % ('RED' if failed else 'NOT PROVED' if lack else 'GREEN', said)


def cannot(name, units, can, reasons):
    """what a guest host NAME says at the start of the tests of UNITS that it cannot run ('' when it can run all): CAN are the names it
    can, REASONS {name: why} of the others, as far as it knows"""
    every = [n for u in units for n in u.names]
    lack = {n for u in units if not all(n in can for n in u.names) for n in u.names}  # a unit goes whole or not at all
    if not lack:
        return ''
    groups = {}
    for n in sorted(lack):
        groups.setdefault(reasons.get(n) or ('goes with one that cannot' if n in can else 'cannot run there'), []).append(n)
    return '%s: %d of %d tests cannot go there:\n%s' % (name, len(lack), len(every), '\n'.join('    %4d  %s: %s%s' % (
        len(v), why, ' '.join(v[:6]), ' ...' if len(v) > 6 else '') for why, v in sorted(groups.items(), key=lambda x: -len(x[1]))))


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
    waiting = [n for u in run.queue for n in u.names if n not in res]
    if not run.stop:  # every host is gone: what still waited did not run either, and is counted
        for n in waiting:
            res[n] = ('notrun', '-', 0.0, 0, 'no host was left to run it')
            count['notrun'] = count.get('notrun', 0) + 1
    with open(path_tsv, 'w') as f:
        f.write('test\tstatus\thost\tseconds\tbatch\n')
        for n in sorted(res):
            st, host, t, b, _ = res[n]
            f.write('%s\t%s\t%s\t%.3f\tb%d\n' % (n, st, host, t, b))
    lines = ['shared-test %s (slot %d): %d tests, %s; %.0f s' % (
        sha[:12], run.slots.k, len(res),
        ', '.join('%d %s' % (count[k], k) for k in sorted(count, key=lambda k: RANK.get(k, 9))), time.time() - started)]
    for h in run.hosts:  # a lost host is first said here: the others took its work, and "all pass" hid it for hours
        if h.name in run.lost:
            k, why = run.lost[h.name]
            why = re.sub(r'^%s(: | )(prepare failed \(\d+\): )?' % re.escape(h.name), '', why).split('\n')[0]
            lines[0] += '; %s %s: %s' % (h.name.upper(), 'DEAD' if h.state == 'dead' else 'DEAD in slot %d' % k, why[:160])
    lines.append(verdict(res))  # on a line of its own: scripts read the counts of the first
    if run.stop and waiting:
        lines.append('  stopped: %d tests more had not begun' % len(waiting))
    for h in run.hosts:
        mine = [r for r in res.values() if r[1] == h.name]
        lines.append('  %-8s %-9s %3d batches, %4d tests of %d, %6.0f s busy, %d of its own not passed' % (
            h.name, h.state, h.batches, len(mine), len(res), h.busy, sum(r[0] in FAILED for r in mine)))
        did = used(h.use, look_use(h)) if h.use and h.batches else ''
        if did:
            lines.append('           the machine meanwhile, everybody\'s work: ' + did)
    bad = sorted((n for n in res if res[n][0] in FAILED), key=lambda n: (res[n][0], n))
    if bad:
        lines.append('did not pass:')
        for n in bad:
            st, host, t, b, _ = res[n]
            lines.append('  %-8s %-40s %-8s %7.1f s  b%d' % (st.upper(), n, host, t, b))
        for n in bad:
            if res[n][1] == '-':
                continue  # no host had it: the last lines say why
            out = [l for l in res[n][4].splitlines() if l.strip()][:20]
            lines.append('--- %s (%s, %s):' % (n, res[n][0], res[n][1]))
            lines += ['    ' + l for l in out] or ['    (no output)']
    differ = sorted(n for n in run.there if n in res and res[n][0] not in FAILED)
    if differ:
        lines.append('did not pass on GitHub and pass here (%d): the difference is of the machine or the system, look at it:' % len(differ))
        for n in differ:
            host, st, secs, out = run.there[n]
            lines.append('--- %s: %s on %s (%.1f s), %s on %s; there it said (the golden is what it says here):' % (
                n, st, host, secs, res[n][0], res[n][1]))
            lines += ['    ' + l for l in out.splitlines()[:40]]
    alone = sorted(n for n in res if res[n][0] in FAILED and res[n][1] in {h.name for h in run.hosts if h.github})
    if alone:
        lines.append('failed on GitHub and did not run here (%d), so whether they pass here is not known: %s' % (len(alone), ' '.join(alone)))
    skipped = sorted(n for n in res if res[n][0] == 'skipped')
    if skipped:
        lines.append('skipped: ' + ' '.join('%s(%s)' % (n, res[n][1]) for n in skipped))
    if run.accept is not None:
        lines.append('goldens copied into %s: %s' % (run.accept, ' '.join(sorted(run.goldens)) or 'none'))
    if run.errors:
        lines.append('host errors:')
        lines += ['  ' + e for e in run.errors]
    idle = {}
    for n in sorted(res):
        if res[n][0] in ('notrun', 'missing'):
            idle.setdefault((res[n][4].strip() or 'no reason is known').split('\n')[0][:200], []).append(n)
    if idle:
        lines.append('did not run, %d of %d:' % (sum(map(len, idle.values())), len(res)))
        lines += ['  %4d  %s: %s' % (len(v), why, ' '.join(v)) for why, v in sorted(idle.items(), key=lambda x: -len(x[1]))]
    text = '\n'.join(lines) + '\n'
    open(path_txt, 'w').write(text)
    return text, bool(bad or differ), bool(run.errors), verdict(res)


def default_hosts_file():
    return os.environ.get('SHARED_TEST_HOSTS') or os.path.join(
        os.environ.get('XDG_CONFIG_HOME') or os.path.join(os.path.expanduser('~'), '.config'),
        'shared-test', 'hosts.json')


def main(argv):
    if argv and argv[0] in SUBCOMMANDS:
        sub = argv[0]
        signal.signal(signal.SIGTERM, interrupt)
        try:
            if sub == 'cache-server':
                return cmd_cache_server(argv[1:])
            if sub == 'build':
                return cmd_build(argv[1:])
            if sub == 'cache-sync':
                return cmd_cache_sync(argv[1:])
            if sub == 'poco-ctil':
                return cmd_poco_ctil(argv[1:])
        except Refused as e:
            print('shared-test %s: refused: %s' % (sub, e), file=sys.stderr)
            return 2
        except HostError as e:
            print('shared-test %s: host error: %s' % (sub, e), file=sys.stderr)
            return 3
        except KeyboardInterrupt:
            print('shared-test %s: stopped' % sub, file=sys.stderr)
            return 130
    ap = argparse.ArgumentParser(prog='shared-test.py', description=__doc__.split('\n\n')[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter,
                                 epilog='\n\n'.join(__doc__.split('\n\n')[1:]))
    ap.add_argument('sha', help='the xspe revision')
    ap.add_argument('names', nargs='*', help='test names')
    ap.add_argument('--tests-from-file', dest='file', help='a file of test names, one a line')
    ap.add_argument('-R', dest='regex', help="the tests whose name matches (ctest's -R)")
    ap.add_argument('--range', help='the tests a commit range reaches (affected-tests.py); it ends at SHA')
    ap.add_argument('--hosts', help='the hosts to use, by name, comma separated (default: every one in the file but those with "asked": true)')
    ap.add_argument('--hosts-file', default=default_hosts_file())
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
    ap.add_argument('--lan-cache', action='store_true', default=bool(os.environ.get('SHARED_TEST_LAN_CACHE')),
                    help='tunnel an uncompressed LAN ccache CRSH cache to remote hosts during this run')
    a = ap.parse_args(argv)
    hosts = []
    lan_srv = None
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
            asked = [x for x in allh if allh[x].get('asked')]
            want = [x for x in allh if x not in asked]
            if asked:
                say('left out: %s, which %s has as "asked": only a run that names it in --hosts goes there' % (
                    ', '.join(asked), a.hosts_file))
            if not want:
                raise Refused('%s has every host as "asked": name one in --hosts' % a.hosts_file)
            for x in [x for x in want if allh[x].get('adb')]:  # a phone comes and goes: one named in --hosts must be there
                why = phone_missing(allh[x]['adb'])
                if why:
                    say('%s: left out, %s' % (x, why))
                    want.remove(x)
        locals_ = [x for x in allh if is_here(allh[x])]
        if len(locals_) != 1:
            raise Refused('%s needs exactly one host with no "ssh", "adb" or "github" (this machine), has %d: %s' % (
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
        for h in hosts:
            h.tree = ws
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

        # a run on phones (or GitHub) alone asks this machine for its tests' list and a ctil only: it waits for no slot of the others
        phones = cfg['phone_slots'] if all(h.guest for h in hosts) else []
        slots = Slots(archive, cfg['slots'], count=lambda: load_hosts(a.hosts_file)['slots'], only=phones,
                      queue='.queue-phones' if phones else '.queue')
        nn = len(set(a.names))
        what = ('%d test%s' % (nn, '' if nn == 1 else 's') if a.names else '-R %s' % a.regex if a.regex else
                '--range %s' % a.range if a.range else '--tests-from-file %s' % os.path.basename(a.file))
        info = {'pid': os.getpid(), 'who': os.environ.get('LOCK_LABEL', ''), 'cwd': os.getcwd(), 'sha': sha,
                'what': what + (' --dry-run' if a.dry_run else '') + (' --accept' if accept else '')}

        def at_sha(k):  # a slot whose checkout here is at SHA already is taken first: its trees are warm
            o = subprocess.run(['git', '-C', slot_path(ws.cfg['src'], k), 'rev-parse', 'HEAD'], capture_output=True,
                               text=True)
            return o.returncode == 0 and o.stdout.strip() == sha
        order = sorted(slots.numbers(), key=lambda k: (not at_sha(k), k))
        listed = sorted(set(a.names)) or None
        if a.file and os.path.isfile(a.file):
            listed = sorted(set(resolve_names(open(a.file).read().splitlines())))
        past = past_weights(cfg, {x: float(allh[x].get('speed', 1.0)) for x in allh})
        info['came'] = time.time()
        info['est'] = estimate(listed, a.regex, past, a.default_weight, any(map(at_sha, order)))
        k = slots.take(order, not a.no_wait, info)
        ws.use_slot(k)
        for h in hosts:
            h.use_slot(k)
        if accept is not None and os.path.realpath(accept) == os.path.realpath(ws.src):
            raise Refused('--accept-into %s is slot %d\'s own checkout' % (accept, k))
        say('slot %d of %s: %s, %s' % (k, 'the phones\'' if phones else slots.n, ws.src, ws.build))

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
        run.yield_after = float(cfg.get('yield_after', YIELD_AFTER))
        for h in hosts:
            why = h.adb and phone_missing(h.adb)  # one named in --hosts: the others were left out above
            if why:
                run.drop(h, '%s: %s' % (h.name, why))
        if a.lan_cache and not a.dry_run and any(h.ssh for h in hosts):
            cdirs = default_cache_dirs(cfg)
            lan_srv = CacheServer(
                bind='127.0.0.1', port=0, ccache_dir=cdirs['ccache'],
                ctil_dirs=cdirs['ctil'], search_dir=cdirs['search'],
            )
            lan_srv.start()
            for h in hosts:
                if h.ssh:
                    h.crsh_sock = lan_srv.crsh_sock
            say('lan-cache active: crsh=%s http=%s' % (lan_srv.crsh_sock, lan_srv.http_url))
        threads, other = [], False
        if not a.dry_run:  # the others prepare while this machine resolves the selection
            for h in hosts:
                if h is not ws:
                    t = threading.Thread(target=run.host_loop, args=(h,), daemon=True)
                    t.start()
                    threads.append(t)
        try:
            ws.use = look_use(ws)
            ws.registered = prepare(ws, sha, a.machine, logdir)
            ws.state = 'ready'
        except HostError as e:
            raise Refused('this machine (%s) could not prepare %s, so the selection cannot be resolved: %s'
                          % (ws.name, sha[:10], e))
        out = subprocess.run(['ctest', '--test-dir', ws.build, '--show-only=json-v1'], capture_output=True)
        if out.returncode != 0:
            raise Refused('ctest --show-only in %s exited %d' % (ws.build, out.returncode))
        listed_tests = json.loads(out.stdout)
        props = props_of(listed_tests)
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
        learned = Learned(os.path.join(cfg['archive'], STATE))
        numbers = {x: learned.numbers(x, float(allh[x].get('speed', 1.0)), is_here(allh[x])) for x in allh}
        for h in hosts:
            h.speed, h.over, words = numbers[h.name]
            say('%s: %s' % (h.name, words))
            if h.adb:
                say('%s: battery heat limit %s' % (h.name, '%g C' % h.hot if h.hot else 'none of ours ("hot": 0)'))
        ref = set()
        weights = past_weights(cfg, {x: numbers[x][0] for x in allh}, {x for x in allh if is_here(allh[x])}, ref)
        units = group_units(props, names, rt.at.GATE_FIXTURES, weights, a.default_weight)
        kit_gb = float((cfg.get('kit_mem_gb') or {}).get(a.machine, 0))
        if kit_gb:
            q = subprocess.run(['ninja', '-C', ws.build, '-f', os.path.join(ws.build, 'build.ninja'), '-t', 'query', 'kit'],
                               capture_output=True, text=True)
            kits = kit_tests(listed_tests.get('tests', []), q.stdout)
            for u in units:
                u.mem = kit_gb if kits.intersection(u.names) else 0.0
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
                    o = o.decode(errors='replace')
                    h.registered = names_after('@@NAMES', o)
                    if h.guest and h.registered is not None:
                        lack = cannot(h.name, units, h.registered, reasons_in(o))
                        if lack:
                            say(lack)
                    if h.registered is None:
                        say('%s: %s' % (h.name, 'its tests are not known, assumed to be %s\'s' % ws.name if h.guest else
                                        'its tree is not at %s yet: assumed to register what %s does' % (sha[:10], ws.name)))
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
        for h in hosts:
            h.weights = os.path.join(outdir, 'weights.json')
        with open(os.path.join(outdir, 'weights.json'), 'w') as f:
            json.dump({n: weights[n] for u in units for n in u.names if n in weights}, f)
        run.learned, run.weights, run.ref = learned, weights, ref
        with run.cond:
            run.queue = list(units)
            run.units = list(units)
        run.ready.set()
        if ws in hosts:
            t = threading.Thread(target=run.host_loop, args=(ws,), daemon=True)
            t.start()
            threads.append(t)
        try:
            while True:
                while any(x.is_alive() for x in threads):
                    for x in threads:
                        x.join(timeout=1)
                    with run.cond:  # no test waits or runs: a phone still preparing is not waited for
                        late = [] if run.queue or run.inflight else [h for h in hosts if h.guest and h.state == 'preparing']
                    for h in late:
                        if not h.late:
                            h.late = True
                            stop_all([h])
                if run.give:
                    say('no batch on any host for %d s and others wait: slot %d goes to the line, this run takes the next '
                        'that frees' % (run.gave_after, slots.k))
                elif other or run.results or a.no_wait or len(order) < 2 or run.live():
                    break
                else:  # a slot that no host could prepare (22/12: 13 minutes in line, then 0 tests): another one, once
                    say('no host could prepare slot %d: it goes to the line, this run takes another' % slots.k)
                    other, order = True, [x for x in order if x != slots.k]
                    run.queue, run.notrun = list(run.units), []
                    for h in hosts:
                        h.state = 'ready'
                k = slots.give(order)
                run.give, run.stalled, threads = False, None, []
                for h in hosts:
                    clean_phone(h)
                    h.use_slot(k)
                    if h.state != 'dead':
                        h.state, h.registered, h.empty, h.has_ctil = 'preparing', None, False, not h.adb
                if any(h.guest and h.state != 'dead' for h in hosts):  # a phone reads its tests here, in the new slot
                    ws.use_slot(k)
                    try:
                        ws.registered = prepare(ws, sha, a.machine, logdir)
                        ws.state = 'ready'
                    except HostError as e:
                        raise Refused('this machine (%s) could not prepare %s again: %s' % (ws.name, sha[:10], e))
                say('slot %d of %d: %s, %s' % (k, slots.n, ws.src, ws.build))
                with slots.mu:
                    slots.info['outdir'] = outdir
                    slots.write()
                for h in hosts:
                    threads.append(threading.Thread(target=run.host_loop, args=(h,), daemon=True))
                    threads[-1].start()
        except KeyboardInterrupt:
            run.stop = True
            stop_all(hosts)
            say('stopped: the report has what finished; a remote run ends at its next line of output')
        text, bad, herr, proved = report(run, os.path.join(outdir, 'report.txt'), os.path.join(outdir, 'report.tsv'),
                                 sha, started)
        print(text, end='')
        say('report: %s' % os.path.join(outdir, 'report.txt'))
        if lan_srv is not None:
            st_sum = lan_srv.store.summary()
            lan_srv.stop()
            say('lan-cache: %s' % st_sum)
        say(proved)
        if run.stop:
            return 130
        return 4 if proved.startswith('NOTHING') else 1 if bad else 3 if herr else 0
    except Refused as e:
        if lan_srv is not None:
            lan_srv.stop()
        stop_all(hosts)
        print('shared-test: refused: %s' % e, file=sys.stderr)
        return 2
    except KeyboardInterrupt:
        if lan_srv is not None:
            lan_srv.stop()
        stop_all(hosts)
        print('shared-test: stopped', file=sys.stderr)
        return 130
    finally:
        for h in hosts:
            clean_phone(h)


def phone_missing(serial):
    """'' when adb has the phone SERIAL ready, else what phone-tests.py says"""
    r = subprocess.run([sys.executable, os.path.join(HERE, 'phone-tests.py'), 'where', '--serial', serial],
                       capture_output=True, text=True, stdin=subprocess.DEVNULL)
    return '' if r.returncode == 0 else r.stderr.strip()[-200:]


def clean_phone(h):
    """what this run put on the phone H goes, and what may still run there ends"""
    if h.adb and h.procs:
        with contextlib.suppress(HostError):
            rc, _ = h.sh(phone_script(h, 'clean'), timeout=900 if h.cfg.get('device') else 150)
            if rc != 0:
                say('%s: its folder %s could not be removed (%d)' % (h.name, h.dir, rc))
        h.procs = []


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
            cmd += ['--' + k.replace('_', '-'), str(v)]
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


def stop_all(hosts, only=None):
    """stop this run's batches with their whole trees: here every process under its sh (lock.sh, run-tests.py,
    ctest, the tests), on a host the ssh command's process group; killing the sh or ssh alone left a batch
    running on after its run had ended, in a slot's tree the next run took"""
    for h in hosts:
        for p in list(h.procs):
            if only is not None and p is not only or p.poll() is not None:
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


# ---------------------------------------------------------------- LAN cache, build offload & Poco F8 ctil

_RE_CCACHE_REL = re.compile(r'^[A-Za-z0-9._-]+(?:/[A-Za-z0-9._-]+)?$')
_RE_CTIL_NAME = re.compile(r'^[0-9a-f]{64}\.(?:run|inputs)$')
_RE_SEARCH_NAME = re.compile(r'^(?:[0-9a-f]{64}\.lisp|sat-[0-9a-f]{64}-\d+)$')   # plans, and the solver's kept answers
_SOCK_BUF = 1 << 20
_STREAM_CHUNK = 1 << 18


def extract_cmake_defines(configure):
    """{VAR: VAL} parsed from cmake -DVAR=VAL or -DVAR:TYPE=VAL arguments"""
    out = {}
    for arg in configure or ():
        if not arg.startswith('-D') or '=' not in arg:
            continue
        lhs, val = arg[2:].split('=', 1)
        var = lhs.split(':', 1)[0]
        out[var] = val
    return out


def override_cmake_define(configure, var, val):
    """CONFIGURE with -DVAR=VAL replaced (or appended if absent)"""
    out = []
    replaced = False
    prefix = '-D' + var
    for arg in configure or ():
        if arg.startswith(prefix) and (arg[len(prefix):len(prefix) + 1] in ('=', ':')):
            if not replaced:
                out.append('-D%s=%s' % (var, val))
                replaced = True
        else:
            out.append(arg)
    if not replaced:
        out.append('-D%s=%s' % (var, val))
    return out


def safe_cache_relpath(rel, namespace):
    """validate REL for NAMESPACE ('ccache', 'ctil', 'search'); return normalized relpath or None"""
    if not rel or '\x00' in rel or '\\' in rel or rel.startswith('/'):
        return None
    parts = rel.split('/')
    if any(p in ('', '.', '..') for p in parts):
        return None
    if namespace == 'ccache':
        return rel if _RE_CCACHE_REL.match(rel) else None
    if namespace == 'ctil':
        return rel if len(parts) == 1 and _RE_CTIL_NAME.match(rel) else None
    if namespace == 'search':
        return rel if len(parts) == 1 and _RE_SEARCH_NAME.match(rel) else None
    return None


def default_cache_dirs(cfg=None):
    """{ccache, ctil: [dirs...], search} derived from hosts.json's local ws host + ~/.cache/xspe fallbacks"""
    ws_cfg = None
    if cfg and isinstance(cfg.get('hosts'), dict):
        for hcfg in cfg['hosts'].values():
            if is_here(hcfg):
                ws_cfg = hcfg
                break
    defs = extract_cmake_defines(ws_cfg.get('configure', []) if ws_cfg else [])
    home_cache = os.path.join(os.path.expanduser('~'), '.cache', 'xspe')
    ctil_dirs = []
    if defs.get('XSPE_CTIL_CACHE'):
        ctil_dirs.append(defs['XSPE_CTIL_CACHE'])
    fallback_ctil = os.path.join(home_cache, 'ctil-cache')
    if fallback_ctil not in ctil_dirs and os.path.isdir(fallback_ctil):
        ctil_dirs.append(fallback_ctil)
    if not ctil_dirs:
        ctil_dirs.append(fallback_ctil)
    search_dir = defs.get('XSPE_SEARCH_CACHE') or os.path.join(home_cache, 'search-cache')
    base_root = os.path.dirname(ctil_dirs[0].rstrip('/')) if ctil_dirs else home_cache
    ccache_dir = os.path.join(base_root, 'lan-ccache')
    return {'ccache': ccache_dir, 'ctil': ctil_dirs, 'search': search_dir}


def is_aarch64_elf(path):
    """True when PATH is a readable 64-bit little-endian AArch64 ELF binary (e_machine == 183)"""
    try:
        with open(path, 'rb') as f:
            hdr = f.read(20)
        return len(hdr) >= 20 and hdr[:4] == b'\x7fELF' and hdr[4] == 2 and hdr[5] == 1 and struct.unpack('<H', hdr[18:20])[0] == 183
    except OSError:
        return False


class CacheStore:
    """Thread-safe content-addressed disk store shared by the HTTP/1.1 and CRSH v1 servers."""

    def __init__(self, ccache_dir, ctil_dirs, search_dir):
        self.ccache_dir = os.path.abspath(ccache_dir)
        self.ctil_dirs = [os.path.abspath(d) for d in (ctil_dirs or [])]
        self.search_dir = os.path.abspath(search_dir)
        os.makedirs(self.ccache_dir, exist_ok=True)
        if self.ctil_dirs:
            os.makedirs(self.ctil_dirs[0], exist_ok=True)
        os.makedirs(self.search_dir, exist_ok=True)
        self.mu = threading.Lock()
        self.started = time.time()
        self.stats = {
            'ccache_hits': 0, 'ccache_misses': 0, 'ccache_puts': 0, 'ccache_removes': 0,
            'ctil_hits': 0, 'ctil_misses': 0, 'ctil_puts': 0,
            'search_hits': 0, 'search_misses': 0, 'search_puts': 0,
            'bytes_sent': 0, 'bytes_recv': 0,
        }

    def _inc(self, **kw):
        with self.mu:
            for k, v in kw.items():
                self.stats[k] = self.stats.get(k, 0) + v

    def _read_roots(self, ns):
        if ns == 'ccache':
            return [self.ccache_dir]
        if ns == 'ctil':
            return self.ctil_dirs
        if ns == 'search':
            return [self.search_dir]
        return []

    def _write_root(self, ns):
        roots = self._read_roots(ns)
        return roots[0] if roots else None

    @staticmethod
    def _confined(root, rel):
        full = os.path.abspath(os.path.join(root, rel))
        if full == root or not full.startswith(root + os.sep):
            return None
        return full

    def lookup(self, ns, rel):
        """return (path, size) or None; does not update hit/miss counters"""
        rel = safe_cache_relpath(rel, ns)
        if not rel:
            return None
        for root in self._read_roots(ns):
            p = self._confined(root, rel)
            if not p:
                continue
            try:
                st = os.stat(p)
                if os.path.isfile(p):
                    return p, st.st_size
            except OSError:
                continue
        return None

    def get_bytes(self, ns, rel):
        """return raw bytes or None; updates hit/miss/bytes_sent stats"""
        found = self.lookup(ns, rel)
        if not found:
            self._inc(**{ns + '_misses': 1})
            return None
        p, _ = found
        try:
            with open(p, 'rb') as f:
                data = f.read()
        except OSError:
            self._inc(**{ns + '_misses': 1})
            return None
        self._inc(**{ns + '_hits': 1, 'bytes_sent': len(data)})
        return data

    def put_bytes(self, ns, rel, data, overwrite=True):
        """atomic write-then-rename; immutable entries (search, ctil .run) are never overwritten.
        Returns 'created', 'updated', 'exists', or None on invalid relpath."""
        rel = safe_cache_relpath(rel, ns)
        if not rel:
            return None
        root = self._write_root(ns)
        if not root:
            return None
        immutable = (ns == 'search') or (ns == 'ctil' and rel.endswith('.run'))
        existing = self.lookup(ns, rel)
        if existing is not None:
            if immutable or not overwrite:
                return 'exists'
        dst = self._confined(root, rel)
        if not dst:
            return None
        parent = os.path.dirname(dst)
        os.makedirs(parent, exist_ok=True)
        tmp = os.path.join(parent, '.tmp.%d.%d.%d' % (os.getpid(), threading.get_ident(), time.time_ns()))
        try:
            with open(tmp, 'wb') as f:
                f.write(data)
            if immutable or not overwrite:
                try:
                    os.link(tmp, dst)
                    os.unlink(tmp)
                    tmp = None
                except FileExistsError:
                    os.unlink(tmp)
                    tmp = None
                    return 'exists'
                except OSError:
                    # filesystems without hard links fall back to check + replace
                    if os.path.exists(dst):
                        os.unlink(tmp)
                        tmp = None
                        return 'exists'
                    os.replace(tmp, dst)
                    tmp = None
            else:
                os.replace(tmp, dst)
                tmp = None
        finally:
            if tmp and os.path.exists(tmp):
                with contextlib.suppress(OSError):
                    os.unlink(tmp)
        self._inc(**{ns + '_puts': 1, 'bytes_recv': len(data)})
        return 'updated' if existing is not None else 'created'

    def remove(self, ns, rel):
        rel = safe_cache_relpath(rel, ns)
        if not rel or ns != 'ccache':
            return False
        dst = self._confined(self.ccache_dir, rel)
        if not dst:
            return False
        try:
            os.unlink(dst)
            self._inc(ccache_removes=1)
            return True
        except FileNotFoundError:
            return False

    def index(self, ns, since=0.0, max_mb=0):
        """[(name, size, mtime)] for NS ('search' or 'ctil'), newest first, optional since & max_mb cap"""
        if ns not in ('search', 'ctil'):
            return []
        seen = {}
        for root in self._read_roots(ns):
            if not os.path.isdir(root):
                continue
            try:
                with os.scandir(root) as it:
                    for entry in it:
                        name = entry.name
                        if name in seen or not safe_cache_relpath(name, ns):
                            continue
                        try:
                            st = entry.stat(follow_symlinks=False)
                        except OSError:
                            continue
                        if since and st.st_mtime < since:
                            continue
                        seen[name] = (name, st.st_size, st.st_mtime)
            except OSError:
                continue
        items = sorted(seen.values(), key=lambda x: (-x[2], x[0]))
        if max_mb and max_mb > 0:
            cap = int(max_mb * 1024 * 1024)
            out, used = [], 0
            for it in items:
                if used + it[1] > cap and out:
                    break
                out.append(it)
                used += it[1]
            return out
        return items

    @staticmethod
    def crsh_key_to_rel(key_bytes):
        h = key_bytes.hex()
        return ('%s/%s' % (h[:2], h[2:])) if len(h) > 2 else h

    def snapshot(self):
        with self.mu:
            d = dict(self.stats)
        d['uptime_s'] = round(time.time() - self.started, 2)
        return d

    def summary(self):
        s = self.snapshot()
        parts = []
        if s['ccache_hits'] or s['ccache_misses'] or s['ccache_puts']:
            parts.append('ccache %d hit / %d miss / %d put' % (s['ccache_hits'], s['ccache_misses'], s['ccache_puts']))
        if s['search_hits'] or s['search_puts']:
            parts.append('search %d sent / %d recv' % (s['search_hits'], s['search_puts']))
        if s['ctil_hits'] or s['ctil_puts']:
            parts.append('ctil %d sent / %d recv' % (s['ctil_hits'], s['ctil_puts']))
        if s['bytes_sent'] or s['bytes_recv']:
            parts.append('%.1f MB sent, %.1f MB recv' % (s['bytes_sent'] / 1e6, s['bytes_recv'] / 1e6))
        return '; '.join(parts) or 'no cache traffic'


class _FastHTTPServer(http.server.ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True
    request_queue_size = 128

    def get_request(self):
        sock, addr = super().get_request()
        with contextlib.suppress(OSError):
            sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, _SOCK_BUF)
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, _SOCK_BUF)
        return sock, addr


def _make_cache_handler(store, meta_fn):
    class CacheHandler(http.server.BaseHTTPRequestHandler):
        protocol_version = 'HTTP/1.1'

        def log_message(self, fmt, *args):
            pass

        def _send_empty(self, code):
            self.send_response(code)
            self.send_header('Content-Length', '0')
            self.end_headers()

        def _send_bytes(self, code, data, ctype='application/octet-stream'):
            self.send_response(code)
            self.send_header('Content-Type', ctype)
            self.send_header('Content-Length', str(len(data)))
            self.end_headers()
            if data:
                self.wfile.write(data)

        def _parse_ns_rel(self):
            u = urllib.parse.urlsplit(self.path)
            p = u.path.lstrip('/')
            if p == 'health':
                return 'health', '', u.query
            if '/' not in p:
                return None, None, u.query
            ns, rel = p.split('/', 1)
            return ns, rel, u.query

        def _handle_get(self, send_body):
            ns, rel, query = self._parse_ns_rel()
            if ns == 'health':
                payload = json.dumps(meta_fn()).encode()
                if send_body:
                    self._send_bytes(200, payload, 'application/json')
                else:
                    self.send_response(200)
                    self.send_header('Content-Type', 'application/json')
                    self.send_header('Content-Length', str(len(payload)))
                    self.end_headers()
                return
            if ns == 'index':
                qs = urllib.parse.parse_qs(query)
                try:
                    since = float(qs.get('since', ['0'])[0])
                    max_mb = float(qs.get('max_mb', ['0'])[0])
                except ValueError:
                    self._send_empty(400)
                    return
                if rel not in ('search', 'ctil'):
                    self._send_empty(404)
                    return
                lines = ['%s\t%d\t%.3f\n' % it for it in store.index(rel, since=since, max_mb=max_mb)]
                payload = ''.join(lines).encode()
                if send_body:
                    self._send_bytes(200, payload, 'text/plain')
                else:
                    self.send_response(200)
                    self.send_header('Content-Length', str(len(payload)))
                    self.end_headers()
                return
            if ns not in ('ccache', 'ctil', 'search') or not safe_cache_relpath(rel, ns):
                self._send_empty(400 if ns in ('ccache', 'ctil', 'search') else 404)
                return
            found = store.lookup(ns, rel)
            if not found:
                store._inc(**{ns + '_misses': 1})
                self._send_empty(404)
                return
            path, size = found
            self.send_response(200)
            self.send_header('Content-Type', 'application/octet-stream')
            self.send_header('Content-Length', str(size))
            self.end_headers()
            if send_body:
                try:
                    with open(path, 'rb') as f:
                        while True:
                            chunk = f.read(_STREAM_CHUNK)
                            if not chunk:
                                break
                            self.wfile.write(chunk)
                    store._inc(**{ns + '_hits': 1, 'bytes_sent': size})
                except OSError:
                    self.close_connection = True

        def do_GET(self):
            self._handle_get(True)

        def do_HEAD(self):
            self._handle_get(False)

        def do_PUT(self):
            ns, rel, _ = self._parse_ns_rel()
            if ns not in ('ccache', 'ctil', 'search') or not safe_cache_relpath(rel, ns):
                self._send_empty(400)
                return
            cl = self.headers.get('Content-Length')
            if cl is None:
                self._send_empty(411)
                return
            try:
                length = int(cl)
                if length < 0:
                    raise ValueError
            except ValueError:
                self._send_empty(400)
                return
            buf = bytearray()
            rem = length
            while rem > 0:
                chunk = self.rfile.read(min(rem, _STREAM_CHUNK))
                if not chunk:
                    self._send_empty(400)
                    return
                buf.extend(chunk)
                rem -= len(chunk)
            res = store.put_bytes(ns, rel, bytes(buf), overwrite=(ns == 'ccache'))
            if res is None:
                self._send_empty(400)
            elif res == 'created':
                self._send_empty(201)
            else:
                self._send_empty(200)

        def do_DELETE(self):
            ns, rel, _ = self._parse_ns_rel()
            if ns != 'ccache' or not safe_cache_relpath(rel, 'ccache'):
                self._send_empty(400 if ns == 'ccache' else 405)
                return
            self._send_empty(204 if store.remove('ccache', rel) else 404)

    return CacheHandler


def _recv_exact(conn, n):
    buf = bytearray()
    while len(buf) < n:
        chunk = conn.recv(n - len(buf))
        if not chunk:
            raise EOFError
        buf.extend(chunk)
    return bytes(buf)


class CacheServer:
    """Dual uncompressed LAN cache server:
      1. HTTP/1.1 keep-alive (GET/HEAD/PUT/DELETE /ccache, /ctil, /search, /index, /health)
      2. Native ccache 4.x CRSH v1 binary Unix-domain socket (crsh:/path/to/sock)
    Both share the same atomic CacheStore. Refuses wildcard bind unless allow_any=True."""

    def __init__(self, bind='127.0.0.1', port=0, ccache_dir=None, ctil_dirs=None, search_dir=None,
                 crsh_sock=None, allow_any=False):
        if bind in ('', '0.0.0.0', '::', '*') and not allow_any:
            raise Refused('cache-server refuses wildcard bind %r without --allow-any (use 127.0.0.1 or a LAN IP)' % bind)
        cdirs = default_cache_dirs(None)
        self.store = CacheStore(
            ccache_dir or cdirs['ccache'],
            ctil_dirs if ctil_dirs is not None else cdirs['ctil'],
            search_dir or cdirs['search'],
        )
        self.bind = bind
        self.port = int(port)
        self._own_sock_dir = None
        if crsh_sock:
            self.crsh_sock = os.path.abspath(crsh_sock)
        else:
            self._own_sock_dir = tempfile.mkdtemp(prefix='st-crsh-')
            self.crsh_sock = os.path.join(self._own_sock_dir, 'crsh.sock')
        self._http = None
        self._http_thread = None
        self._crsh = None
        self._crsh_thread = None
        self._stop = threading.Event()

    @property
    def http_url(self):
        return 'http://%s:%d' % (self.bind, self.port)

    def _meta(self):
        d = self.store.snapshot()
        d.update({'ok': True, 'bind': self.bind, 'port': self.port, 'http_url': self.http_url,
                  'crsh_sock': self.crsh_sock})
        return d

    def _crsh_client(self, conn):
        try:
            with contextlib.suppress(OSError):
                conn.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, _SOCK_BUF)
                conn.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, _SOCK_BUF)
            # CRSH v1 greeting: protocol_ver=0x01, cap_len=1, cap=0x00 (get/put/remove)
            conn.sendall(b'\x01\x01\x00')
            while not self._stop.is_set():
                op = conn.recv(1)
                if not op:
                    break
                code = op[0]
                if code == 0x00:  # GET
                    klen = _recv_exact(conn, 1)[0]
                    key = _recv_exact(conn, klen)
                    rel = self.store.crsh_key_to_rel(key)
                    val = self.store.get_bytes('ccache', rel)
                    if val is None:
                        conn.sendall(b'\x01')
                    else:
                        conn.sendall(b'\x00' + struct.pack('<Q', len(val)))
                        conn.sendall(val)
                elif code == 0x01:  # PUT
                    klen = _recv_exact(conn, 1)[0]
                    key = _recv_exact(conn, klen)
                    flags = _recv_exact(conn, 1)[0]
                    vlen = struct.unpack('<Q', _recv_exact(conn, 8))[0]
                    val = _recv_exact(conn, vlen)
                    rel = self.store.crsh_key_to_rel(key)
                    res = self.store.put_bytes('ccache', rel, val, overwrite=bool(flags & 1))
                    conn.sendall(b'\x00' if res in ('created', 'updated') else b'\x01')
                elif code == 0x02:  # REMOVE
                    klen = _recv_exact(conn, 1)[0]
                    key = _recv_exact(conn, klen)
                    rel = self.store.crsh_key_to_rel(key)
                    conn.sendall(b'\x00' if self.store.remove('ccache', rel) else b'\x01')
                elif code == 0x03:  # STOP (close this client connection gracefully)
                    conn.sendall(b'\x00')
                    break
                else:
                    msg = ('unknown CRSH opcode %d' % code).encode()
                    conn.sendall(b'\x02' + bytes([len(msg)]) + msg)
                    break
        except (EOFError, OSError):
            pass
        finally:
            with contextlib.suppress(OSError):
                conn.close()

    def _crsh_loop(self):
        self._crsh.settimeout(0.25)
        while not self._stop.is_set():
            try:
                conn, _ = self._crsh.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            threading.Thread(target=self._crsh_client, args=(conn,), daemon=True).start()

    def start(self):
        handler = _make_cache_handler(self.store, self._meta)
        self._http = _FastHTTPServer((self.bind, self.port), handler)
        self.port = self._http.server_address[1]
        self._http_thread = threading.Thread(target=self._http.serve_forever, kwargs={'poll_interval': 0.25},
                                             daemon=True)
        self._http_thread.start()

        os.makedirs(os.path.dirname(self.crsh_sock), exist_ok=True)
        with contextlib.suppress(FileNotFoundError):
            os.unlink(self.crsh_sock)
        self._crsh = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self._crsh.bind(self.crsh_sock)
        os.chmod(self.crsh_sock, 0o600)
        self._crsh.listen(128)
        self._crsh_thread = threading.Thread(target=self._crsh_loop, daemon=True)
        self._crsh_thread.start()
        return self

    def stop(self):
        self._stop.set()
        if self._http is not None:
            with contextlib.suppress(Exception):
                self._http.shutdown()
                self._http.server_close()
            self._http = None
        if self._crsh is not None:
            with contextlib.suppress(OSError):
                self._crsh.close()
            self._crsh = None
        with contextlib.suppress(OSError):
            os.unlink(self.crsh_sock)
        if self._own_sock_dir:
            shutil.rmtree(self._own_sock_dir, ignore_errors=True)
            self._own_sock_dir = None

    def __enter__(self):
        return self.start()

    def __exit__(self, *exc):
        self.stop()


# ---- remote offload probe, limits, source sync & HTTP cache sync helper

OFFLOAD_PROBE = script('''
L=/proc/loadavg
if [ -r "$L" ]; then
  read a b c r rest < "$L"
  echo "load $a"
  echo "run $(( ${r%/*} - 1 ))"
  echo "mem_mb $(awk '/^MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo)"
  echo "os linux"
else
  echo "load $(sysctl -n vm.loadavg | awk '{print $2}')"
  echo "run $(ps -AH -o stat= -o comm= | awk '$1 ~ /^R/ && $2 !~ /^idle/ && $2 != "ps" && $2 != "awk"' | wc -l)"
  echo "mem_mb $(sysctl -n hw.physmem | awk '{printf "%d", $1/1048576}')"
  echo "os $(uname -s | tr A-Z a-z)"
fi
echo "ncpu $(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu)"
W=${OFFLOAD_WORK_DIR:-/}
[ -d "$W" ] || W=/
echo "free_mb $(df -Pm "$W" | awk 'NR==2 {print $4}')"
command -v rsync >/dev/null 2>&1 && echo "has_rsync 1" || echo "has_rsync 0"
ccache --version 2>/dev/null | grep -q crsh-storage && echo "has_crsh 1" || echo "has_crsh 0"
if [ -e "$W/offload.lock" ]; then
  python3 -c 'import fcntl, sys
f = open(sys.argv[1], "a+")
try:
    fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
    print("offload_busy 0")
except BlockingIOError:
    print("offload_busy 1")' "$W/offload.lock" 2>/dev/null || echo "offload_busy 0"
else
  echo "offload_busy 0"
fi
''')


def parse_offload_probe(text):
    """parse OFFLOAD_PROBE output into {load, run, ncpu, mem_mb, free_mb, os, has_rsync, has_crsh, offload_busy}"""
    out = {}
    for line in text.splitlines():
        p = line.split()
        if len(p) != 2:
            continue
        k, v = p
        if k in ('load', 'run', 'ncpu', 'mem_mb', 'free_mb'):
            try:
                out[k] = float(v) if k == 'load' else int(float(v))
            except ValueError:
                pass
        elif k in ('has_rsync', 'has_crsh', 'offload_busy'):
            out[k] = v == '1'
        elif k == 'os':
            out[k] = v
    for k in ('load', 'run', 'ncpu'):
        if k not in out:
            raise HostError('offload probe missing %s: %r' % (k, text[-200:]))
    out.setdefault('mem_mb', 8192)
    out.setdefault('free_mb', 16384)
    out.setdefault('os', 'linux')
    out.setdefault('has_rsync', False)
    out.setdefault('has_crsh', False)
    out.setdefault('offload_busy', False)
    return out


def remote_active_dir(host=None):
    base = os.environ.get('CLAUDE_LOCK_DIR') or os.path.join(os.path.expanduser('~'), '.local', 'state', 'claude-locks')
    d = os.path.join(base, 'remote-active')
    return os.path.join(d, host) if host else d


def remote_active_count(host):
    """Number of live local processes currently running/syncing an offload job on HOST (reaps dead PIDs)."""
    d = remote_active_dir(host)
    if not os.path.isdir(d):
        return 0
    n = 0
    for path in glob.glob(os.path.join(d, '*.json')):
        try:
            data = json.load(open(path, encoding='utf-8'))
            pid = int(data.get('pid', 0))
        except (OSError, ValueError, TypeError):
            with contextlib.suppress(OSError):
                os.unlink(path)
            continue
        if alive(pid):
            n += 1
        else:
            with contextlib.suppress(OSError):
                os.unlink(path)
    return n


@contextlib.contextmanager
def remote_active_lease(host, what=''):
    """Track an active local offload on HOST under $CLAUDE_LOCK_DIR/remote-active/<host>/<pid>.json."""
    d = remote_active_dir(host)
    path = os.path.join(d, '%d.json' % os.getpid())
    try:
        os.makedirs(d, exist_ok=True)
        tmp = '%s.tmp' % path
        with open(tmp, 'w', encoding='utf-8') as f:
            json.dump({'pid': os.getpid(), 'host': host, 'what': what, 'since': time.time()}, f)
        os.replace(tmp, path)
    except OSError:
        path = None
    try:
        yield
    finally:
        if path:
            with contextlib.suppress(OSError):
                os.unlink(path)


def offload_limits(name, cfg, probe):
    """safe per-host limits dict: {build_jobs, ctil_workers, ctest_jobs, remote_only_ccache, search_budget_mb}"""
    cap = int(cfg.get('cap') or probe.get('ncpu') or 2)
    ncpu = int(probe.get('ncpu') or cap)
    cap = min(cap, ncpu)
    mem_mb = int(probe.get('mem_mb', 8192))
    free_mb = int(probe.get('free_mb', 16384))
    low_ram = mem_mb <= 4500
    low_disk = free_mb < 16384
    build_jobs = int(cfg.get('build_jobs') or (min(cap, 3) if low_ram else min(cap, 6)))
    ctil_workers = int(cfg.get('ctil_workers') or (min(cap, 2) if low_ram else min(cap, 4)))
    ctest_jobs = int(cfg.get('ctest_jobs') or (min(cap, 2) if low_ram else min(cap, 4)))
    remote_only = bool(cfg.get('remote_only_ccache', True))
    search_budget_mb = int(cfg.get('search_budget_mb') or (256 if low_disk else 512))
    return {
        'build_jobs': max(1, build_jobs),
        'ctil_workers': max(1, ctil_workers),
        'ctest_jobs': max(1, ctest_jobs),
        'remote_only_ccache': remote_only,
        'search_budget_mb': search_budget_mb,
    }


def pick_offload_host(candidates, need_linux=False, min_free_mb=DEFAULT_MIN_FREE_MB):
    """pick the best remote host from [(name, cfg, probe)] by (not busy, free_lanes * speed, free_mb).
    Avoids piling onto a host that already holds offload.lock or has an active local lease.
    Returns (name, cfg, probe) or raises HostError if none qualify."""
    eligible = []
    reasons = []
    for name, cfg, probe in candidates:
        if need_linux and probe.get('os') != 'linux':
            reasons.append('%s: os=%s (need linux)' % (name, probe.get('os')))
            continue
        if probe.get('free_mb', 0) < min_free_mb:
            reasons.append('%s: only %d MiB free (< %d MiB)' % (name, probe.get('free_mb', 0), min_free_mb))
            continue
        busy = bool(probe.get('offload_busy')) or (remote_active_count(name) > 0)
        lanes = room_of(probe, int(cfg.get('cap') or probe['ncpu']))
        score = 0.0 if busy else (lanes * float(cfg.get('speed', 1.0)))
        eligible.append((0 if busy else 1, score, lanes, probe.get('free_mb', 0), name, cfg, probe))
    if not eligible:
        raise HostError('no eligible remote host (%s)' % ('; '.join(reasons) or 'none configured'))
    eligible.sort(key=lambda x: (-x[0], -x[1], -x[2], -x[3], x[4]))
    _, _, _, _, name, cfg, probe = eligible[0]
    return name, cfg, probe


def default_probe_cache_path():
    base = os.environ.get('XDG_CACHE_HOME') or os.path.join(os.path.expanduser('~'), '.cache')
    return os.path.join(base, 'shared-test', 'host-probes.json')


def _ssh_mux_opts():
    """Fast local LAN SSH ControlMaster options so live parallel probes take ~20-50 ms."""
    if os.environ.get('SHARED_TEST_NO_MUX'):
        return ()
    mux_dir = os.path.join(tempfile.gettempdir(), 'st-mux-%d' % os.getuid())
    with contextlib.suppress(OSError):
        os.makedirs(mux_dir, mode=0o700, exist_ok=True)
    return (
        '-o', 'ControlMaster=auto',
        '-o', 'ControlPersist=120',
        '-o', 'ControlPath=' + os.path.join(mux_dir, '%C'),
    )


def probe_remote_host(name, cfg, timeout=10):
    work_dir = os.path.dirname(cfg['repo'].rstrip('/'))
    cmd = ['ssh', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=%d' % min(5, max(2, int(timeout))),
           '-o', 'Compression=no', *_ssh_mux_opts(), cfg['ssh'],
           'OFFLOAD_WORK_DIR=%s sh -s' % shlex.quote(work_dir)]
    r = subprocess.run(cmd, input=OFFLOAD_PROBE, capture_output=True, text=True, timeout=timeout)
    if r.returncode != 0:
        raise HostError('%s: ssh probe failed (%d): %s' % (name, r.returncode, r.stderr.strip()[-200:]))
    return parse_offload_probe(r.stdout)


def probe_remote_hosts_cached(remotes, ttl=0.0, cache_path=None, timeout=5.0):
    """Probe REMOTES ({name: cfg}) in parallel using a short-TTL JSON cache (default 8s).
    Returns {name: {'ok': True, 'probe': dict, 'ts': float} | {'ok': False, 'err': str, 'ts': float}}."""
    path = cache_path or os.environ.get('LOCK_PROBE_CACHE') or default_probe_cache_path()
    now = time.time()
    cached = {}
    if ttl > 0 and os.path.isfile(path):
        try:
            raw = json.load(open(path, encoding='utf-8'))
            if isinstance(raw, dict):
                cached = raw
        except (OSError, ValueError):
            cached = {}

    results = {}
    stale = {}
    for name, cfg in remotes.items():
        ent = cached.get(name)
        if ttl > 0 and isinstance(ent, dict) and (now - float(ent.get('ts', 0))) < ttl and ent.get('ssh') == cfg.get('ssh'):
            results[name] = ent
        else:
            stale[name] = cfg

    if stale:
        def _do(n, c):
            try:
                p = probe_remote_host(n, c, timeout=timeout)
                return n, {'ok': True, 'probe': p, 'ssh': c.get('ssh'), 'ts': time.time()}
            except Exception as e:
                return n, {'ok': False, 'err': str(e), 'ssh': c.get('ssh'), 'ts': time.time()}

        with concurrent.futures.ThreadPoolExecutor(max_workers=len(stale)) as ex:
            for n, ent in ex.map(lambda kv: _do(kv[0], kv[1]), stale.items()):
                results[n] = ent
                cached[n] = ent
        if ttl > 0:
            with contextlib.suppress(OSError):
                os.makedirs(os.path.dirname(path), exist_ok=True)
                tmp = '%s.%d.tmp' % (path, os.getpid())
                with open(tmp, 'w', encoding='utf-8') as f:
                    json.dump(cached, f)
                os.replace(tmp, path)
    return results


def probe_poco_cached(serial=DEFAULT_POCO_SERIAL, ttl=0.0, cache_path=None):
    """Short-TTL cached readiness probe for Poco F8 Pro ARM64 ctil (8 Oryon cores)."""
    bin_path = _discover_arm64_ctil()
    if not bin_path:
        return {'ok': False, 'err': 'no ARM64 ctil binary found', 'ts': time.time()}
    path = cache_path or os.environ.get('LOCK_PROBE_CACHE') or default_probe_cache_path()
    key = 'poco:' + serial
    now = time.time()
    cached = {}
    if ttl > 0 and os.path.isfile(path):
        try:
            raw = json.load(open(path, encoding='utf-8'))
            if isinstance(raw, dict):
                cached = raw
        except (OSError, ValueError):
            cached = {}
    ent = cached.get(key)
    if ttl > 0 and isinstance(ent, dict) and (now - float(ent.get('ts', 0))) < ttl:
        return ent
    try:
        r = subprocess.run(['adb', '-s', serial, 'get-state'], capture_output=True, text=True, timeout=2.5)
        if r.returncode == 0 and r.stdout.strip() == 'device':
            ent = {'ok': True, 'probe': {'ncpu': 8, 'load': 0.0, 'run': 0, 'mem_mb': 12288, 'free_mb': 40960,
                                         'os': 'android-arm64', 'bin': bin_path}, 'ts': time.time()}
        else:
            ent = {'ok': False, 'err': 'adb %s not ready' % serial, 'ts': time.time()}
    except Exception as e:
        ent = {'ok': False, 'err': str(e), 'ts': time.time()}
    if ttl > 0:
        cached[key] = ent
        with contextlib.suppress(OSError):
            os.makedirs(os.path.dirname(path), exist_ok=True)
            tmp = '%s.%d.tmp' % (path, os.getpid())
            with open(tmp, 'w', encoding='utf-8') as f:
                json.dump(cached, f)
            os.replace(tmp, path)
    return ent


def _list_source_files(src_dir):
    """list relative file paths in SRC_DIR (tracked + untracked non-ignored if git repo, else walk minus excludes)"""
    src_dir = os.path.abspath(src_dir)
    if os.path.exists(os.path.join(src_dir, '.git')):
        r = subprocess.run(['git', '-C', src_dir, 'ls-files', '-co', '--exclude-standard', '-z'],
                           capture_output=True)
        if r.returncode == 0:
            files = []
            for p in r.stdout.decode('utf-8', 'surrogateescape').split('\0'):
                if not p:
                    continue
                full = os.path.join(src_dir, p)
                if os.path.isfile(full) or os.path.islink(full):
                    files.append(p)
            return sorted(files)
    files = []
    for root, dirs, fnames in os.walk(src_dir):
        dirs[:] = sorted(d for d in dirs if d not in ('.git', 'build', 'out', '__pycache__', '.cache',
                                                       'ctil-cache', 'search-cache') and not d.startswith('build-'))
        rel_root = os.path.relpath(root, src_dir)
        for fn in sorted(fnames):
            if fn.endswith(('.o', '.a')):
                continue
            rel = fn if rel_root == '.' else os.path.join(rel_root, fn)
            files.append(rel)
    return files


# What the source copy compares: each file by its content, not its time (the time of a second worktree's file can be
# older than the object the first one's made, and ninja then keeps that object). scan_source() runs here and, as this
# same text, on the other machine; there the hashes are kept beside the folder, each trusted while the file's size,
# modification time and change time stay.
SYNC_SCAN_PY = r'''
import fnmatch, hashlib, json, os, stat, sys


def scan_source(root, excludes, keep=None):
    "{relative path: [l, target] or [f, executable, sha1]} of ROOT, leaving out EXCLUDES (rsync's patterns)"
    def left_out(name, is_dir):
        return any((is_dir or not p.endswith('/')) and fnmatch.fnmatchcase(name, p.rstrip('/')) for p in excludes)

    try:
        with open(keep, encoding='utf-8') as f:
            kept = json.load(f)
    except (TypeError, OSError, ValueError):
        kept = {}
    hashes, out = {}, {}
    for top, dirs, files in os.walk(root):
        links = [d for d in dirs if os.path.islink(os.path.join(top, d))]
        files = [n for n in files + links if not left_out(n, False) and not (n in links and left_out(n, True))]
        dirs[:] = [d for d in dirs if d not in links and not left_out(d, True)]
        for name in files:
            path = os.path.join(top, name)
            rel = os.path.relpath(path, root)
            st = os.lstat(path)
            if stat.S_ISLNK(st.st_mode):
                out[rel] = ['l', os.readlink(path)]
                continue
            if not stat.S_ISREG(st.st_mode):
                continue
            key = [st.st_size, st.st_mtime_ns, st.st_ctime_ns]
            old = kept.get(rel)
            if old and old[:3] == key:
                digest = old[3]
            else:
                h = hashlib.sha1()
                with open(path, 'rb') as f:
                    for block in iter(lambda: f.read(1 << 20), b''):
                        h.update(block)
                digest = h.hexdigest()
            hashes[rel] = key + [digest]
            out[rel] = ['f', bool(st.st_mode & 0o111), digest]
    if keep:
        tmp = '%s.%d.tmp' % (keep, os.getpid())
        with open(tmp, 'w', encoding='utf-8') as f:
            json.dump(hashes, f)
        os.replace(tmp, keep)
    return out
'''
_scan_ns = {}
exec(SYNC_SCAN_PY, _scan_ns)
scan_source = _scan_ns['scan_source']

_SYNC_DELETE_PY = (
    'import json, os, sys\n'
    'root = sys.argv[1]\n'
    'for rel in json.load(sys.stdin):\n'
    '    if rel.startswith("/") or ".." in rel.split("/"):\n'
    '        continue\n'
    '    try: os.unlink(os.path.join(root, rel))\n'
    '    except FileNotFoundError: continue\n'
    '    d = os.path.dirname(rel)\n'
    '    while d:\n'
    '        try: os.rmdir(os.path.join(root, d))\n'
    '        except OSError: break\n'
    '        d = os.path.dirname(d)\n'
)


def output_of(p, timeout=None):
    """P's (stdout, stderr) once its stdin, which the caller wrote to, is closed. Popen.communicate of Python 3.12
    flushes that stdin again and fails on a closed one ("flush of closed file"): it is not shown any"""
    with contextlib.suppress(BrokenPipeError):
        p.stdin.close()
    p.stdin = None
    return p.communicate(timeout=timeout)


def sync_source(src_dir, ssh_target, remote_src):
    """copy SRC_DIR to REMOTE_SRC, leaving out SYNC_EXCLUDES: what differs in content, executable bit or link target
    is sent (an uncompressed tar stream) and takes the time it arrives, what is gone here is removed there, and what
    is the same is not touched"""
    src_dir = os.path.abspath(src_dir)
    root = remote_src.rstrip('/')
    # the marker says a whole copy was sent here: without it, what is there may be older than objects made from it
    # (an earlier shared-test kept the files' times), so every file is sent, once
    mark = root + '.sent'
    scan_main = (SYNC_SCAN_PY + '\nos.makedirs(sys.argv[1], exist_ok=True)\n'
                 'root = sys.argv[1]\n'
                 'json.dump([os.path.exists(root + ".sent"), scan_source(root, %r, root + ".hashes")], sys.stdout)\n'
                 % (SYNC_EXCLUDES,))
    r = subprocess.run(['ssh', *SSH_FAST_OPTS, ssh_target, 'python3 - %s' % shlex.quote(root)],
                       input=scan_main, capture_output=True, text=True, timeout=600)
    if r.returncode != 0:
        raise HostError('remote manifest on %s failed: %s' % (ssh_target, r.stderr.strip()[-200:]))
    sent_before, there = json.loads(r.stdout)
    here = scan_source(src_dir, SYNC_EXCLUDES)
    to_send = sorted(rel for rel, ent in here.items() if not sent_before or there.get(rel) != ent)
    to_del = sorted(set(there) - set(here))

    # first, so that a file can take the place of a folder that is gone and the other way round
    if to_del:
        r = subprocess.run(['ssh', *SSH_FAST_OPTS, ssh_target,
                            'python3 -c %s %s' % (shlex.quote(_SYNC_DELETE_PY), shlex.quote(root))],
                           input=json.dumps(to_del), capture_output=True, text=True, timeout=120)
        if r.returncode != 0:
            raise HostError('remote delete on %s failed: %s' % (ssh_target, r.stderr.strip()[-200:]))
    if to_send:
        # -m: a file takes the time it arrives, newer than any object made from what it replaces
        recv_cmd = 'mkdir -p %s && tar -xmf - -C %s' % (shlex.quote(root), shlex.quote(root))
        p = subprocess.Popen(['ssh', *SSH_FAST_OPTS, ssh_target, recv_cmd],
                             stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            with tarfile.open(fileobj=p.stdin, mode='w|') as tf:
                for rel in to_send:
                    tf.add(os.path.join(src_dir, rel), arcname=rel, recursive=False)
        except BrokenPipeError:
            pass
        _, err = output_of(p)
        if p.returncode != 0:
            raise HostError('tar sync to %s failed (%d): %s' % (ssh_target, p.returncode,
                                                                 err.decode(errors='replace')[-300:]))
    if not sent_before:
        r = subprocess.run(['ssh', *SSH_FAST_OPTS, ssh_target, 'touch %s' % shlex.quote(mark)],
                           capture_output=True, text=True, timeout=60)
        if r.returncode != 0:
            raise HostError('marking the copy on %s failed: %s' % (ssh_target, r.stderr.strip()[-200:]))
    return {'sent': len(to_send), 'deleted': len(to_del)}


# Tiny self-contained remote HTTP/1.1 keep-alive parallel cache syncer (runs on Linux & FreeBSD stdlib python3)
_REMOTE_HTTP_SYNC_PY = r'''
import concurrent.futures, http.client, os, sys, threading, time

mode, url_base, ns, local_dir, max_mb, min_free_mb, workers = (
    sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4],
    float(sys.argv[5]), float(sys.argv[6]), int(sys.argv[7]),
)
os.makedirs(local_dir, exist_ok=True)
host_port = url_base.split("://", 1)[1].split("/", 1)[0]
host, port_s = host_port.split(":")
port = int(port_s)
tls = threading.local()

def conn():
    c = getattr(tls, "c", None)
    if c is None:
        c = http.client.HTTPConnection(host, port, timeout=30)
        tls.c = c
    return c

def reset_conn():
    c = getattr(tls, "c", None)
    if c is not None:
        try: c.close()
        except Exception: pass
        tls.c = None

def req(method, path, body=None):
    for attempt in range(2):
        try:
            c = conn()
            hdrs = {"Connection": "keep-alive"}
            if body is not None:
                hdrs["Content-Length"] = str(len(body))
            c.request(method, path, body=body, headers=hdrs)
            resp = c.getresponse()
            data = resp.read()
            return resp.status, data
        except Exception:
            reset_conn()
            if attempt == 1:
                raise

def free_mb(path):
    st = os.statvfs(path)
    return (st.f_bavail * st.f_frsize) / (1024 * 1024)

def get_remote_index(cap_mb):
    q = ("?max_mb=%g" % cap_mb) if cap_mb > 0 else ""
    st, data = req("GET", "/index/%s%s" % (ns, q))
    if st != 200:
        return {}
    out = {}
    for line in data.decode(errors="replace").splitlines():
        p = line.split("\t")
        if len(p) >= 2:
            out[p[0]] = int(p[1])
    return out

t0 = time.time()
pulled, pushed, b_pull, b_push = 0, 0, 0, 0

if mode in ("pull", "both"):
    fm = free_mb(local_dir)
    if fm <= min_free_mb:
        print("cache-sync %s pull: skipped (disk guard: %.0f MiB free <= %.0f MiB floor)" % (ns, fm, min_free_mb), flush=True)
    else:
        avail_bytes = int((fm - min_free_mb) * 1024 * 1024)
        budget = min(avail_bytes, int(max_mb * 1024 * 1024)) if max_mb > 0 else avail_bytes
        ridx = get_remote_index(max_mb)
        existing = set(os.listdir(local_dir))
        todo, planned = [], 0
        for name, sz in ridx.items():
            if name in existing:
                continue
            if planned + sz > budget:
                continue
            todo.append(name)
            planned += sz
        def fetch(name):
            st, data = req("GET", "/%s/%s" % (ns, name))
            if st != 200:
                return 0
            dst = os.path.join(local_dir, name)
            tmp = os.path.join(local_dir, ".tmp.%d.%d" % (os.getpid(), threading.get_ident()))
            with open(tmp, "wb") as f:
                f.write(data)
            os.replace(tmp, dst)
            return len(data)
        if todo:
            with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, workers)) as ex:
                for n in ex.map(fetch, todo):
                    if n:
                        pulled += 1
                        b_pull += n

if mode in ("push", "both"):
    ridx = get_remote_index(0)
    todo = []
    for name in os.listdir(local_dir):
        if name.startswith(".") or name in ridx:
            continue
        p = os.path.join(local_dir, name)
        if os.path.isfile(p):
            todo.append(name)
    def send(name):
        p = os.path.join(local_dir, name)
        try:
            with open(p, "rb") as f:
                data = f.read()
        except OSError:
            return 0
        st, _ = req("PUT", "/%s/%s" % (ns, name), body=data)
        return len(data) if st in (200, 201) else 0
    if todo:
        with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, workers)) as ex:
            for n in ex.map(send, todo):
                if n:
                    pushed += 1
                    b_push += n

dt = time.time() - t0
print("cache-sync %s (%s): pulled %d (%.1f MB), pushed %d (%.1f MB) in %.2fs" % (
    ns, mode, pulled, b_pull / 1e6, pushed, b_push / 1e6, dt), flush=True)
'''


def cmd_cache_server(argv):
    ap = argparse.ArgumentParser(prog='shared-test.py cache-server',
                                 description='Uncompressed LAN HTTP/1.1 + ccache CRSH v1 cache server')
    ap.add_argument('--bind', default='127.0.0.1',
                    help='bind address (default 127.0.0.1; use a LAN IP for direct LAN, never 0.0.0.0 unless --allow-any)')
    ap.add_argument('--port', type=int, default=17842, help='HTTP/1.1 port (default 17842; 0 for ephemeral)')
    ap.add_argument('--crsh-sock', help='Unix socket path for ccache 4.x CRSH remote storage')
    ap.add_argument('--ccache-dir', help='directory for shared ccache objects')
    ap.add_argument('--ctil-dir', action='append', dest='ctil_dirs',
                    help='ctil-cache directory (repeatable; first is writable primary, rest are read-through)')
    ap.add_argument('--search-dir', help='search-cache directory')
    ap.add_argument('--hosts-file', default=default_hosts_file())
    ap.add_argument('--allow-any', action='store_true', help='allow wildcard bind (0.0.0.0 / ::)')
    a = ap.parse_args(argv)
    cfg = load_hosts(a.hosts_file) if os.path.isfile(a.hosts_file) else None
    cdirs = default_cache_dirs(cfg)
    with CacheServer(
        bind=a.bind, port=a.port,
        ccache_dir=a.ccache_dir or cdirs['ccache'],
        ctil_dirs=a.ctil_dirs or cdirs['ctil'],
        search_dir=a.search_dir or cdirs['search'],
        crsh_sock=a.crsh_sock,
        allow_any=a.allow_any,
    ) as srv:
        say('cache-server listening: http=%s crsh=crsh:%s' % (srv.http_url, srv.crsh_sock))
        say('  ccache: %s' % srv.store.ccache_dir)
        say('  ctil:   %s' % ', '.join(srv.store.ctil_dirs))
        say('  search: %s' % srv.store.search_dir)
        try:
            while True:
                time.sleep(1)
        except KeyboardInterrupt:
            say('cache-server stopping: %s' % srv.store.summary())
    return 0


def cmd_cache_sync(argv):
    ap = argparse.ArgumentParser(prog='shared-test.py cache-sync',
                                 description='Sync content-addressed search/ctil caches with remote hosts over uncompressed HTTP/1.1')
    ap.add_argument('target', help='host name from hosts.json, or "all"')
    mode = ap.add_mutually_exclusive_group()
    mode.add_argument('--push', action='store_true', help='push PC -> remote only')
    mode.add_argument('--pull', action='store_true', help='pull remote -> PC only')
    mode.add_argument('--both', action='store_true', help='bidirectional sync (default)')
    ap.add_argument('--namespaces', default='search',
                    help='comma-separated cache namespaces to sync: search,ctil (default: search)')
    ap.add_argument('--max-mb', type=float, default=256.0,
                    help='max MiB to push per namespace per host (0: unlimited; default 256)')
    ap.add_argument('--min-free-mb', type=float, default=float(DEFAULT_MIN_FREE_MB),
                    help='never push past this free-space floor on remote host in MiB (default 2048)')
    ap.add_argument('--workers', type=int, default=8, help='parallel HTTP/1.1 keep-alive workers (default 8)')
    ap.add_argument('--hosts-file', default=default_hosts_file())
    a = ap.parse_args(argv)
    cfg = load_hosts(a.hosts_file)
    allh = cfg['hosts']
    remotes = [k for k, v in allh.items() if v.get('ssh')]
    if a.target == 'all':
        targets = remotes
    elif a.target in allh and allh[a.target].get('ssh'):
        targets = [a.target]
    else:
        raise Refused('host %r is not a remote host in %s (have: %s)' % (a.target, a.hosts_file, ', '.join(remotes)))
    nss = [x.strip() for x in a.namespaces.split(',') if x.strip()]
    bad_ns = [x for x in nss if x not in ('search', 'ctil')]
    if bad_ns:
        raise Refused('unknown cache namespace(s) %s (use search, ctil)' % ', '.join(bad_ns))
    # Note: from the remote's perspective, PC --push means remote pulls, PC --pull means remote pushes!
    rmode = 'pull' if a.push else 'push' if a.pull else 'both'
    cdirs = default_cache_dirs(cfg)
    rc_all = 0
    with CacheServer(bind='127.0.0.1', port=0, ccache_dir=cdirs['ccache'],
                     ctil_dirs=cdirs['ctil'], search_dir=cdirs['search']) as srv:
        for name in targets:
            hcfg = allh[name]
            defs = extract_cmake_defines(hcfg.get('configure', []))
            work_dir = os.path.dirname(hcfg['repo'].rstrip('/'))
            for ns in nss:
                rdir = defs.get('XSPE_SEARCH_CACHE' if ns == 'search' else 'XSPE_CTIL_CACHE') or os.path.join(
                    work_dir, 'cache', ns)
                cmd = [
                    'ssh', *SSH_FAST_OPTS,
                    '-o', 'ExitOnForwardFailure=yes',
                    '-R', '127.0.0.1:%d:127.0.0.1:%d' % (srv.port, srv.port),
                    hcfg['ssh'],
                    'python3 - %s %s %s %s %g %g %d' % (
                        shlex.quote(rmode), shlex.quote('http://127.0.0.1:%d' % srv.port),
                        shlex.quote(ns), shlex.quote(rdir), a.max_mb, a.min_free_mb, a.workers),
                ]
                r = subprocess.run(cmd, input=_REMOTE_HTTP_SYNC_PY, capture_output=True, text=True, timeout=600)
                if r.stdout.strip():
                    for line in r.stdout.strip().splitlines():
                        say('%s: %s' % (name, line))
                if r.returncode != 0:
                    say('%s: cache-sync %s failed (%d): %s' % (name, ns, r.returncode, r.stderr.strip()[-200:]))
                    rc_all = 1
        say('cache-sync totals: %s' % srv.store.summary())
    return rc_all


def _discover_arm64_ctil(explicit=None):
    if explicit:
        if not os.path.isfile(explicit):
            raise Refused('--bin %s: no such file' % explicit)
        if not is_aarch64_elf(explicit):
            raise Refused('--bin %s: not an AArch64 ELF binary' % explicit)
        return os.path.abspath(explicit)
    # Check canonical standalone build first, then scan build/*{android,a64,arm64}*/tools/ctil/ctil
    canonical = '/home/dravee/BuildDir/aogo-scarlet/build/xspe-ctil-arm64/tools/ctil/ctil'
    if is_aarch64_elf(canonical):
        return canonical
    roots = [
        '/home/dravee/BuildDir/aogo-scarlet/build',
    ]
    for root in roots:
        if not os.path.isdir(root):
            continue
        for pat in ('*ctil-arm64*/tools/ctil/ctil', '*android*/tools/ctil/ctil', '*a64*/tools/ctil/ctil', '*arm64*/tools/ctil/ctil'):
            for cand in sorted(glob.glob(os.path.join(root, pat))):
                if is_aarch64_elf(cand):
                    return cand
    return None


def cmd_poco_ctil(argv):
    ap = argparse.ArgumentParser(prog='shared-test.py poco-ctil',
                                 description='Run pure-Lisp ctil tasks natively on Poco F8 Pro (8 Oryon ARM64 cores)')
    ap.add_argument('--serial', default=os.environ.get('POCO_SERIAL', DEFAULT_POCO_SERIAL),
                    help='adb device serial (default %s)' % DEFAULT_POCO_SERIAL)
    ap.add_argument('--bin', dest='ctil_bin', help='path to an ARM64 Android ctil ELF binary (else auto-discovered)')
    ap.add_argument('--src', help='local directory to sync into /data/local/tmp/xspe-farm/src before running')
    ap.add_argument('--workers', type=int, default=8, help='ctil --workers count on Poco F8 (default 8)')
    ap.add_argument('--remote-dir', default='/data/local/tmp/xspe-farm', help='working dir on phone')
    ap.add_argument('--timeout', type=int, default=1800, help='command timeout in seconds')
    ap.add_argument('ctil_args', nargs=argparse.REMAINDER, help='arguments passed to ctil (prefix with --)')
    a = ap.parse_args(argv)
    ctil_args = list(a.ctil_args)
    if ctil_args and ctil_args[0] == '--':
        ctil_args = ctil_args[1:]
    if not ctil_args:
        raise Refused('pass ctil arguments after -- (e.g. shared-test.py poco-ctil -- --eval file.lisp)')

    adb = ['adb', '-s', a.serial]
    st = subprocess.run(adb + ['get-state'], capture_output=True, text=True, timeout=10)
    if st.returncode != 0 or st.stdout.strip() != 'device':
        raise HostError('adb device %s not ready: %s' % (a.serial, (st.stderr or st.stdout).strip()))

    rdir = a.remote_dir.rstrip('/')
    rbin = rdir + '/ctil'
    subprocess.run(adb + ['shell', 'mkdir -p %s/src %s/cache' % (shlex.quote(rdir), shlex.quote(rdir))],
                   check=True, timeout=15)

    local_bin = _discover_arm64_ctil(a.ctil_bin)
    if local_bin:
        lsz = os.path.getsize(local_bin)
        rsz = subprocess.run(adb + ['shell', 'stat -c %s ' + shlex.quote(rbin) + ' 2>/dev/null || echo 0'],
                             capture_output=True, text=True, timeout=10).stdout.strip()
        if rsz != str(lsz):
            say('poco-ctil: pushing ARM64 ctil (%s, %.1f MB) -> %s' % (local_bin, lsz / 1e6, rbin))
            subprocess.run(adb + ['push', local_bin, rbin], check=True, timeout=60)
            subprocess.run(adb + ['shell', 'chmod 755 ' + shlex.quote(rbin)], check=True, timeout=10)
    else:
        chk = subprocess.run(adb + ['shell', '[ -x %s ] && echo ok' % shlex.quote(rbin)],
                             capture_output=True, text=True, timeout=10)
        if chk.stdout.strip() != 'ok':
            raise Refused(
                'no ARM64 ctil binary found locally or at %s on %s.\n'
                'Build once with Android NDK (or pass --bin PATH):\n'
                '  cmake -S <xspe> -B <build-arm64-ctil> -G Ninja '
                '-DCMAKE_TOOLCHAIN_FILE=$HOME/Android/Sdk/ndk/30.0.16248370/build/cmake/android.toolchain.cmake '
                '-DANDROID_ABI=arm64-v8a -DANDROID_PLATFORM=android-31 && ninja -C <build-arm64-ctil> ctil'
                % (rbin, a.serial))

    t0 = time.time()
    if a.src:
        src_abs = os.path.abspath(a.src)
        if not os.path.isdir(src_abs):
            raise Refused('--src %s: not a directory' % a.src)
        say('poco-ctil: syncing %s -> %s/src' % (src_abs, rdir))
        p = subprocess.Popen(adb + ['shell', 'tar -xf - -C ' + shlex.quote(rdir + '/src')],
                             stdin=subprocess.PIPE, stderr=subprocess.PIPE)
        with tarfile.open(fileobj=p.stdin, mode='w|') as tf:
            for rel in _list_source_files(src_abs):
                tf.add(os.path.join(src_abs, rel), arcname=rel, recursive=False)
        _, err = output_of(p, timeout=180)
        if p.returncode != 0:
            raise HostError('adb tar sync failed: %s' % err.decode(errors='replace')[-200:])

    # Add --workers unless caller already passed it
    if not any(x == '--workers' or x.startswith('--workers=') for x in ctil_args):
        ctil_args = ['--workers', str(a.workers)] + ctil_args
    remote_cmd = 'cd %s/src && %s %s' % (shlex.quote(rdir), shlex.quote(rbin),
                                         ' '.join(shlex.quote(x) for x in ctil_args))
    say('poco-ctil (%s): %s' % (a.serial, ' '.join(ctil_args[:8])))
    r = subprocess.run(adb + ['shell', remote_cmd], timeout=a.timeout)
    say('poco-ctil: finished rc=%d in %.2fs' % (r.returncode, time.time() - t0))
    return r.returncode


def full_sha(allh, rev):
    """the whole id of the commit REV, from this machine's clone, fetched when it does not have it: another machine's git
    fetches no shortened one, and said so only after the wait for its lock"""
    repo = next((v.get('repo') for v in allh.values() if is_here(v)), '') or '.'
    for fetch in (False, True):
        if fetch:
            subprocess.run(['git', '-C', repo, 'fetch', '-q', 'origin'], stdin=subprocess.DEVNULL, capture_output=True,
                           env=dict(os.environ, GIT_TERMINAL_PROMPT='0', GIT_ASKPASS='/bin/false'))
        r = subprocess.run(['git', '-C', repo, 'rev-parse', '-q', '--verify', rev + '^{commit}'], capture_output=True, text=True)
        if r.returncode == 0:
            return r.stdout.strip()
    if re.match(r'^[0-9a-f]{40}$', rev):
        return rev  # the other machine's clone may have it
    raise Refused('--sha %s is no commit of %s, fetched' % (rev, repo))


def cmd_build(argv):
    ap = argparse.ArgumentParser(prog='shared-test.py build',
                                 description='Offload an xspe cmake/ninja/ctest or ctil command to a remote host with LAN cache')
    ap.add_argument('--host', default='auto',
                    help='target host: auto (default), popola, devola, zero, or poco')
    ap.add_argument('--src', help='local xspe worktree to sync uncompressed (default: current git tree when no --sha)')
    ap.add_argument('--sha', help='xspe commit SHA to check out in the remote host clone instead of syncing --src')
    ap.add_argument('--machine', default='ps3', help='XSPE_MACHINE (default ps3)')
    ap.add_argument('--target', action='append', dest='targets', default=[],
                    help='ninja target(s) to build (repeatable)')
    ap.add_argument('--ctest-regex', '-R', dest='ctest_regex', help='run ctest -R REGEX after building')
    ap.add_argument('--cmd', help='custom shell command to run inside remote src (env: $SRC, $BUILD, $XSPE_PREBUILT_CTIL)')
    ap.add_argument('--prebuilt-ctil', help='push a local x86-64 ctil binary to remote for pure-Lisp/CI runs (great for zero)')
    ap.add_argument('--cmake-arg', action='append', dest='cmake_args', default=[],
                    help='extra -D... cmake configure argument (repeatable)')
    ap.add_argument('--reconfigure', action='store_true', help='force cmake reconfigure even if configure signature matches')
    ap.add_argument('--no-configure', action='store_true', help='skip cmake configure (use with --cmd / --prebuilt-ctil)')
    ap.add_argument('-j', '--jobs', type=int, help='override ninja build parallelism')
    ap.add_argument('--ctil-workers', type=int, help='override XSPE_CTIL_WORKERS')
    ap.add_argument('--no-cache', action='store_true', help='disable ephemeral LAN CRSH/HTTP cache tunnel')
    ap.add_argument('--remote-only', dest='remote_only', action='store_true', default=None,
                    help='force CCACHE_REMOTE_ONLY=1 (0 MB local ccache disk on remote host)')
    ap.add_argument('--no-remote-only', dest='remote_only', action='store_false',
                    help='allow remote host to also populate its local ccache')
    ap.add_argument('--sync-search', dest='sync_search', action='store_true', default=True,
                    help='sync XSPE_SEARCH_CACHE over HTTP/1.1 keep-alive before & after run (default: on)')
    ap.add_argument('--no-sync-search', dest='sync_search', action='store_false',
                    help='do not sync XSPE_SEARCH_CACHE')
    ap.add_argument('--sync-ctil', action='store_true',
                    help='push newly generated XSPE_CTIL_CACHE entries back to PC after run')
    ap.add_argument('--cache-budget-mb', type=float, default=0.0,
                    help='override max MiB pulled for search-cache (0: host default)')
    ap.add_argument('--min-free-mb', type=float, default=float(DEFAULT_MIN_FREE_MB),
                    help='disk free-space floor in MiB on remote host (default 2048)')
    ap.add_argument('--poco-serial', default=DEFAULT_POCO_SERIAL, help='adb serial when --host poco')
    ap.add_argument('--timeout', type=int, default=3600, help='overall remote command timeout in seconds')
    ap.add_argument('--hosts-file', default=default_hosts_file())
    a = ap.parse_args(argv)

    if a.host == 'poco':
        pargs = ['--serial', a.poco_serial, '--timeout', str(a.timeout)]
        if a.src:
            pargs += ['--src', a.src]
        if a.prebuilt_ctil:
            pargs += ['--bin', a.prebuilt_ctil]
        if a.ctil_workers:
            pargs += ['--workers', str(a.ctil_workers)]
        cmd_tail = shlex.split(a.cmd) if a.cmd else []
        pargs += ['--'] + cmd_tail
        return cmd_poco_ctil(pargs)

    cfg = load_hosts(a.hosts_file)
    allh = cfg['hosts']
    remotes = {k: v for k, v in allh.items() if v.get('ssh')}
    if not remotes:
        raise Refused('no remote ssh hosts in %s' % a.hosts_file)

    if a.prebuilt_ctil and not os.path.isfile(a.prebuilt_ctil):
        raise Refused('--prebuilt-ctil %s: no such file' % a.prebuilt_ctil)

    # Resolve source mode (--sha vs --src)
    src_dir = None
    if a.sha:
        a.sha = full_sha(allh, a.sha)
    if not a.sha:
        if a.src:
            src_dir = os.path.abspath(a.src)
            if not os.path.isdir(src_dir):
                raise Refused('--src %s: not a directory' % a.src)
        else:
            r = subprocess.run(['git', 'rev-parse', '--show-toplevel'], capture_output=True, text=True)
            if r.returncode != 0:
                raise Refused('not inside a git tree: pass --src DIR or --sha SHA')
            src_dir = r.stdout.strip()

    kit_gb = float((cfg.get('kit_mem_gb') or {}).get(a.machine, 0)) if any(
        re.match(r'(kit|all)\b', t) for t in a.targets or []) else 0.0
    # Probe target host(s)
    t_all = time.time()
    need_linux = bool(a.prebuilt_ctil)
    if a.host == 'auto':
        ttl = float(os.environ.get('LOCK_PROBE_TTL', '0'))
        probed = probe_remote_hosts_cached(remotes, ttl=ttl)
        candidates = []
        for k, v in remotes.items():
            ent = probed.get(k) or {}
            if ent.get('ok') and too_big(kit_gb, ent['probe']['mem_mb'] / 1024):
                say('auto probe: skipping %s (the kit takes %g GB to compile, it has %.1f)' % (
                    k, kit_gb, ent['probe']['mem_mb'] / 1024))
            elif ent.get('ok'):
                candidates.append((k, v, ent['probe']))
            else:
                say('auto probe: skipping %s (%s)' % (k, ent.get('err', 'unreachable')))
        host_name, hcfg, probe = pick_offload_host(candidates, need_linux=need_linux, min_free_mb=a.min_free_mb)
    else:
        if a.host not in remotes:
            raise Refused('--host %r is not a remote host in %s (have: %s, poco)' % (
                a.host, a.hosts_file, ', '.join(sorted(remotes))))
        host_name = a.host
        hcfg = remotes[host_name]
        probe = probe_remote_host(host_name, hcfg)
        if too_big(kit_gb, probe['mem_mb'] / 1024):
            raise Refused('--host %s has %.1f GB, and the %s kit takes %g GB to compile: a machine needs twice that' % (
                host_name, probe['mem_mb'] / 1024, a.machine, kit_gb))

    lim = offload_limits(host_name, hcfg, probe)
    build_jobs = a.jobs or lim['build_jobs']
    ctil_workers = a.ctil_workers or lim['ctil_workers']
    ctest_jobs = lim['ctest_jobs']
    remote_only = lim['remote_only_ccache'] if a.remote_only is None else a.remote_only
    search_budget_mb = a.cache_budget_mb if a.cache_budget_mb > 0 else lim['search_budget_mb']

    work_dir = os.path.dirname(hcfg['repo'].rstrip('/'))
    remote_src = os.path.join(work_dir, 'offload-src-sha' if a.sha else 'offload-src')
    # a build tree reads the source folder that it was configured with: one for each of the two (2026-12-22: one for both
    # built the other folder's sources, with exit 0 and no word)
    remote_build = os.path.join(work_dir, ('offload-build-sha-' if a.sha else 'offload-build-') + a.machine.replace('/', '-'))
    remote_lock = os.path.join(work_dir, 'offload.lock')
    rdefs = extract_cmake_defines(hcfg.get('configure', []))
    remote_search_cache = rdefs.get('XSPE_SEARCH_CACHE') or os.path.join(work_dir, 'cache', 'search')
    remote_ctil_cache = rdefs.get('XSPE_CTIL_CACHE') or os.path.join(work_dir, 'cache', 'ctil')

    say('build on %s (%s, %dc, %d MiB RAM, %d MiB free): j=%d ctil_workers=%d crsh=%s rsync=%s' % (
        host_name, probe['os'], probe['ncpu'], probe['mem_mb'], probe['free_mb'],
        build_jobs, ctil_workers, 'yes' if probe['has_crsh'] else 'no', 'yes' if probe['has_rsync'] else 'no'))

    user_cmd = (a.cmd or '').strip()
    if not user_cmd and not a.targets and not a.ctest_regex:
        a.targets = ['ctil']
    what_desc = ' '.join(a.targets) or (('-R ' + a.ctest_regex) if a.ctest_regex else user_cmd[:60])

    prev_sigs = {}
    sig_caught = [0]
    def _build_interrupt(signum, frame):
        sig_caught[0] = signum
        raise KeyboardInterrupt

    for _sname in ('SIGTERM', 'SIGHUP'):
        _sig = getattr(signal, _sname, None)
        if _sig is not None:
            with contextlib.suppress(OSError, ValueError):
                prev_sigs[_sig] = signal.signal(_sig, _build_interrupt)
    try:
        with remote_active_lease(host_name, what_desc):
            return _cmd_build_exec(
                a, cfg, host_name, hcfg, probe, src_dir, work_dir, remote_src, remote_build, remote_lock,
                remote_search_cache, remote_ctil_cache, build_jobs, ctil_workers, ctest_jobs, remote_only,
                search_budget_mb, user_cmd, what_desc, t_all, sig_caught,
            )
    finally:
        for _sig, _h in prev_sigs.items():
            with contextlib.suppress(OSError, ValueError):
                signal.signal(_sig, _h)


def _cmd_build_exec(a, cfg, host_name, hcfg, probe, src_dir, work_dir, remote_src, remote_build, remote_lock,
                    remote_search_cache, remote_ctil_cache, build_jobs, ctil_workers, ctest_jobs, remote_only,
                    search_budget_mb, user_cmd, what_desc, t_all, sig_caught=None):
    # the lock of that machine's folders for as long as this run lives, taken before a file is copied there: a second run
    # changed the sources under the first one's build. Its holder ends with its line
    hold = subprocess.Popen(['ssh', *SSH_FAST_OPTS, hcfg['ssh'], 'sh -s'], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    let_hold_go = hold_line(hold, tied('''mkdir -p %s; exec 9>>%s
if command -v flock >/dev/null 2>&1; then
  flock -n 9 || { echo "== waiting for offload lock on %s" >&2; flock 9; }
else
  python3 -c "import fcntl; fcntl.flock(9, fcntl.LOCK_EX)"
fi
echo @@LOCKED
while :; do sleep 3600; done''' % (shlex.quote(work_dir), shlex.quote(remote_lock), host_name)).encode())
    try:
        if hold.stdout.readline().strip() != b'@@LOCKED':
            raise HostError('%s: no lock on %s there' % (host_name, remote_lock))
        return _cmd_build_locked(a, cfg, host_name, hcfg, probe, src_dir, work_dir, remote_src, remote_build,
                                 remote_search_cache, remote_ctil_cache, build_jobs, ctil_workers, ctest_jobs, remote_only,
                                 search_budget_mb, user_cmd, what_desc, t_all, sig_caught)
    finally:
        let_hold_go()
        with contextlib.suppress(subprocess.TimeoutExpired):
            hold.wait(10)
        hold.kill()
        hold.wait()
        hold.stdout.close()


def _cmd_build_locked(a, cfg, host_name, hcfg, probe, src_dir, work_dir, remote_src, remote_build,
                      remote_search_cache, remote_ctil_cache, build_jobs, ctil_workers, ctest_jobs, remote_only,
                      search_budget_mb, user_cmd, what_desc, t_all, sig_caught=None):
    # Step 1: Sync source (or checkout SHA) uncompressed
    t_sync = time.time()
    if src_dir:
        sinfo = sync_source(src_dir, hcfg['ssh'], remote_src)
        sync_s = time.time() - t_sync
        say('source synced to %s:%s (%d sent, %d deleted) in %.2fs' % (host_name, remote_src, sinfo['sent'],
                                                                       sinfo['deleted'], sync_s))
    else:
        here = next((v.get('repo') for v in cfg['hosts'].values() if is_here(v)), '') or '.'
        # a commit that this clone does not have may be in the other one, or its fetch below gets it
        if subprocess.run(['git', '-C', here, 'cat-file', '-e', a.sha + '^{commit}'], capture_output=True).returncode == 0:
            why = send(hcfg['ssh'], hcfg['repo'], a.sha, 'build', here)
            if why:
                raise HostError('%s: %s' % (host_name, why))
        sync_s = time.time() - t_sync

    # Optional prebuilt x86-64 ctil push (uncompressed, skipped if identical size)
    remote_prebuilt = ''
    if a.prebuilt_ctil:
        remote_prebuilt = os.path.join(work_dir, 'offload-bin', 'ctil')
        lsz = os.path.getsize(a.prebuilt_ctil)
        chk = subprocess.run(['ssh', *SSH_FAST_OPTS, hcfg['ssh'],
                              'stat -c %%s %s 2>/dev/null || echo 0' % shlex.quote(remote_prebuilt)],
                             capture_output=True, text=True, timeout=15)
        if chk.stdout.strip() != str(lsz):
            say('pushing prebuilt ctil (%s, %.1f MB) -> %s:%s' % (
                a.prebuilt_ctil, lsz / 1e6, host_name, remote_prebuilt))
            subprocess.run(['ssh', *SSH_FAST_OPTS, hcfg['ssh'],
                            'mkdir -p %s && cat > %s.tmp && chmod 755 %s.tmp && mv %s.tmp %s' % (
                                shlex.quote(os.path.dirname(remote_prebuilt)),
                                shlex.quote(remote_prebuilt), shlex.quote(remote_prebuilt),
                                shlex.quote(remote_prebuilt), shlex.quote(remote_prebuilt))],
                           input=open(a.prebuilt_ctil, 'rb').read(), check=True, timeout=60)

    # Step 2: Build remote shell command & configure arguments
    cfg_args = override_cmake_define(list(hcfg.get('configure', [])), 'XSPE_CTIL_WORKERS', str(ctil_workers))
    cfg_args = cmake_args_for(a.machine) + cfg_args + list(a.cmake_args)
    cfg_sig = hashlib.sha256('\0'.join(cfg_args).encode()).hexdigest()

    cdirs = default_cache_dirs(cfg)
    bid = 'shared-build-%d-%s' % (os.getpid(), host_name)
    board('open', bid, host=host_name, client_pid=os.getpid(), needs='%d CPUs' % build_jobs,
          what='shared-build on %s: %s' % (host_name, what_desc))

    srv_cm = contextlib.nullcontext(None) if a.no_cache else CacheServer(
        bind='127.0.0.1', port=0, ccache_dir=cdirs['ccache'], ctil_dirs=cdirs['ctil'], search_dir=cdirs['search'])

    t_run = time.time()
    rc = 1
    pgfile = '/tmp/st-offload-%d-%s.pgid' % (os.getpid(), host_name)

    def _kill_remote_pg():
        with contextlib.suppress(OSError, subprocess.SubprocessError):
            subprocess.run(
                ['ssh', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=5', hcfg['ssh'],
                 'g=$(cat %s 2>/dev/null) && [ -n "$g" ] && kill -TERM -- -$g 2>/dev/null; sleep 1; '
                 '[ -n "$g" ] && kill -KILL -- -$g 2>/dev/null; rm -f %s' % (shlex.quote(pgfile), shlex.quote(pgfile))],
                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)

    try:
        with srv_cm as srv:
            ssh_cmd = ['ssh', *SSH_FAST_OPTS]
            rsock = ''
            http_url = ''
            if srv is not None:
                http_url = 'http://127.0.0.1:%d' % srv.port
                ssh_cmd += ['-o', 'ExitOnForwardFailure=yes',
                            '-R', '127.0.0.1:%d:127.0.0.1:%d' % (srv.port, srv.port)]
                if probe['has_crsh']:
                    rsock = '/tmp/st-crsh-%d-%s.sock' % (os.getpid(), host_name)
                    ssh_cmd += ['-R', '%s:%s' % (rsock, srv.crsh_sock)]
            ssh_cmd += [hcfg['ssh'], 'sh -s']

            q = shlex.quote
            nice_pref = 'nice -n %d %s' % (int(hcfg.get('nice', 0)),
                                           ('taskset -c %s ' % q(hcfg['pin'])) if hcfg.get('pin') else '')
            lines = [
                'set -u',
                'PGFILE=%s' % q(pgfile),
                'ps -o pgid= -p $$ > "$PGFILE"',
                'WORK=%s SRC=%s BUILD=%s' % (q(work_dir), q(remote_src), q(remote_build)),
                'export WORK SRC BUILD',
                'mkdir -p "$WORK" "$WORK/cache/ccache-meta" %s %s' % (q(remote_search_cache), q(remote_ctil_cache)),
                'RSOCK=%s' % q(rsock),
                'cleanup() { [ -n "$RSOCK" ] && rm -f "$RSOCK"; rm -f "$PGFILE"; }',
                'trap cleanup EXIT',
            ]
            if a.sha:
                lines += [
                    OWN_TREE,
                    'R=%s SHA=%s' % (q(hcfg['repo']), q(a.sha)),
                    'if ! git -C "$R" cat-file -e "$SHA^{commit}" 2>/dev/null; then git -C "$R" fetch -q origin "$SHA" 9>&-; fi',
                    'if [ -e "$SRC/.git" ]; then own_tree "$SRC" "$SHA" || { echo "shared-test: $why: nothing is built" >&2; exit 1; }; '
                    'else rm -rf "$SRC" && git -C "$R" worktree prune 9>&- && git -C "$R" worktree add -q --detach "$SRC" "$SHA" 9>&-; fi',
                    '[ "$(git -C "$SRC" rev-parse HEAD)" = "$(git -C "$R" rev-parse -q --verify "$SHA^{commit}")" ] || '
                    '{ echo "shared-test: $SRC is not at $SHA after the checkout: nothing is built" >&2; exit 1; }',
                ]
            if rsock:
                lines += [
                    'if [ -S "$RSOCK" ]; then',
                    '  export CCACHE_REMOTE_STORAGE="crsh:$RSOCK"',
                    '  export CCACHE_NOCOMPRESS=1',
                    '  export CCACHE_NOHASHDIR=1',
                    '  export CCACHE_DIR="$WORK/cache/ccache-meta"',
                    '  %s' % ('export CCACHE_REMOTE_ONLY=1' if remote_only else 'unset CCACHE_REMOTE_ONLY'),
                    'fi',
                ]
            if remote_prebuilt:
                lines += [
                    'export XSPE_PREBUILT_CTIL=%s' % q(remote_prebuilt),
                    'export PATH="%s:$PATH"' % os.path.dirname(remote_prebuilt),
                ]
            lines.append('export XSPE_SEARCH_CACHE=%s XSPE_CTIL_CACHE=%s' % (q(remote_search_cache), q(remote_ctil_cache)))
            lines.append('export XSPE_CTIL_WORKERS=%d' % ctil_workers)

            # Pull search-cache before build/test (parallel HTTP/1.1 keep-alive with disk guard)
            if srv is not None and a.sync_search:
                lines.append('python3 -c %s pull %s search %s %g %g 8 || true' % (
                    q(_REMOTE_HTTP_SYNC_PY), q(http_url), q(remote_search_cache), search_budget_mb, a.min_free_mb))

            lines += [
                'RC=0',
                # a tree of another source folder: its cache goes, it is configured again; without a configure it is refused
                'H=$(sed -n "s/^CMAKE_HOME_DIRECTORY:INTERNAL=//p" "$BUILD/CMakeCache.txt" 2>/dev/null)',
                'if [ -n "$H" ] && [ "$(cd "$H" 2>/dev/null && pwd -P)" != "$(cd "$SRC" && pwd -P)" ]; then',
                '  echo "== $BUILD was configured for $H, not $SRC%s"' % (
                    ': refused with --no-configure" >&2; exit 1; : "' if a.no_configure else ': configured again'),
                '  rm -rf "$BUILD/CMakeCache.txt" "$BUILD/CMakeFiles" "$BUILD/build.ninja" "$BUILD/.offload-cfg.sha256"',
                'fi',
            ]
            if not a.no_configure:
                args_str = ' '.join(q(x) for x in cfg_args)
                lines += [
                    'SIG=%s' % q(cfg_sig),
                    'CUR=$(cat "$BUILD/.offload-cfg.sha256" 2>/dev/null || true)',
                    'if %s || [ ! -f "$BUILD/build.ninja" ] || [ "$CUR" != "$SIG" ]; then' % (
                        'true' if a.reconfigure else 'false'),
                    '  echo "== cmake -S $SRC -B $BUILD"',
                    '  if %scmake -S "$SRC" -B "$BUILD" %s; then' % (nice_pref, args_str),
                    '    printf "%s\\n" "$SIG" > "$BUILD/.offload-cfg.sha256"',
                    '  else RC=$?; fi',
                    'fi',
                ]
            if a.targets:
                tstr = ' '.join(q(t) for t in a.targets)
                lines += [
                    'if [ "$RC" = 0 ]; then',
                    '  echo "== ninja -C $BUILD -j %d %s"' % (build_jobs, tstr),
                    '  %sninja -C "$BUILD" -j %d %s || RC=$?' % (nice_pref, build_jobs, tstr),
                    'fi',
                ]
            if a.ctest_regex:
                lines += [
                    'if [ "$RC" = 0 ]; then',
                    '  echo "== ctest --test-dir $BUILD -j %d -R %s"' % (ctest_jobs, a.ctest_regex),
                    '  env -u DISPLAY -u WAYLAND_DISPLAY %sctest --test-dir "$BUILD" --output-on-failure -j %d -R %s || RC=$?' % (
                        nice_pref, ctest_jobs, q(a.ctest_regex)),
                    'fi',
                ]
            if user_cmd:
                lines += [
                    'if [ "$RC" = 0 ]; then',
                    '  echo "== cmd: %s"' % user_cmd.replace('\\', '\\\\').replace('"', '\\"').replace('$', '\\$'),
                    '  (cd "$SRC" && %ssh -c %s) || RC=$?' % (nice_pref, q(user_cmd)),
                    'fi',
                ]

            # Push newly produced search (and optionally ctil) entries back to PC
            if srv is not None and a.sync_search:
                lines.append('python3 -c %s push %s search %s 0 %g 8 || true' % (
                    q(_REMOTE_HTTP_SYNC_PY), q(http_url), q(remote_search_cache), a.min_free_mb))
            if srv is not None and a.sync_ctil:
                lines.append('python3 -c %s push %s ctil %s 0 %g 8 || true' % (
                    q(_REMOTE_HTTP_SYNC_PY), q(http_url), q(remote_ctil_cache), a.min_free_mb))

            lines.append('echo "== built from %s"' % (
                '$SRC at $(git -C "$SRC" rev-parse HEAD)' if a.sha else '$SRC, the files of %s as they were copied' % (
                    re.sub(r'[^A-Za-z0-9./_+@-]', '?', src_dir))))
            lines.append('exit "$RC"')
            rscript = script('\n'.join(lines))
            p = subprocess.Popen(ssh_cmd, stdin=subprocess.PIPE)
            let_go = hold_line(p, tied(rscript).encode())
            try:
                p.communicate(timeout=a.timeout)
                rc = p.returncode
            except subprocess.TimeoutExpired:
                _kill_remote_pg()
                p.kill()
                p.communicate()
                raise HostError('%s: build timed out after %ds' % (host_name, a.timeout))
            except KeyboardInterrupt:
                rc = (128 + sig_caught[0]) if (sig_caught and sig_caught[0]) else 130
                _kill_remote_pg()
                p.kill()
                p.communicate()
                raise
            finally:
                let_go()
            if srv is not None:
                say('cache (%s): %s' % (host_name, srv.store.summary()))
    except KeyboardInterrupt:  # also one that comes before the command runs over there
        rc = 128 + sig_caught[0] if sig_caught and sig_caught[0] else 130
        raise
    finally:
        board('done', bid, host=host_name, rc=rc)

    run_s = time.time() - t_run
    tot_s = time.time() - t_all
    say('build on %s finished: rc=%d (sync %.2fs, run %.2fs, total %.2fs)' % (host_name, rc, sync_s, run_s, tot_s))
    return rc


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
