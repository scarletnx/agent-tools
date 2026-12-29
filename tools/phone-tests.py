#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""phone-tests.py: xspe's evaluator tests with their ctil running on an Android phone, over adb.

  phone-tests.py list    --build B                                 the tests a phone can run, one a line
  phone-tests.py where   --serial S                                what adb calls the phone now, or exit 3
  phone-tests.py ctil    --build B --ctil-dir D [--cpu FLAG]       ctil for arm64 Android, from the C that B's own holds
  phone-tests.py probe   --serial S [--dir P] [--lanes N] [--screen-lanes N]
                                                                   the phone's room, as shared-test.py's load probe
  phone-tests.py prepare --serial S --build B --dir P --ctil-dir D the phone's folder P at B's commit, and `list`
  phone-tests.py run     --serial S --build B --dir P --ctil-dir D --out DIR [--lanes N] [--timeout S] [--speed F] NAME...
  phone-tests.py clean   --serial S --dir P                        P removed from the phone, what ran in it ended

The test runs here and its ctil there. B is a configured build tree of xspe whose ctil is built. A golden test is
`cmake -DCTIL=... -P tests/golden.cmake`: ctil over some Lisp files, then a comparison of what it printed. `run` has the
phone run that ctil command, brings back its stdout, stderr and exit status, and then runs the test's own command here
with a CTIL that says those again: the comparison is the test's, unchanged. An output that is not the golden's is kept in
DIR/got/. The phone needs no cmake, ctest or python.

What a phone can run is read from each test's own command and properties, never from a list by name (`list`): golden.cmake
over the tree's ctil, in --eval or --read, on files of the source tree alone (nothing a build generated), with no option
that names a file outside it, and neither RUN_SERIAL nor with a regex over its output. A test that asks for more than
one processor (PROCESSORS: a search over ctil's --workers) goes to a phone of WIDE lanes or more (--lanes), runs there
before the others, alone, with a worker for each lane.

S is a name `adb devices` shows, or the phone's own number (its ro.serialno), which stays when its address changes.

The phone's folder P is under /data/local/tmp: src/ (the commit, by `git archive`; a second commit sends what changed),
ctil, cache/ (the plan searches' cache, which holds ctil's own digest in its keys: a phone's is never a PC's; it is
brought back here after each batch, D/cache-KEY/, and sent again), and one batch's files, removed as they are read.
Nothing else is touched there: no app, no setting, no root. A folder P that is there and that this tool did not make is
refused.

What stops a batch, with its reason said and exit 3 (its tests are then nobody's result): the battery at --hot degrees C
(BATTERY_HOT; 0: no limit of ours) or over, or under BATTERY_LOW and not charging; less than MEM_FLOOR of memory left; or no word from this machine for LEASE
seconds. A process on the phone looks at these for as long as P is there, so a lost connection or a killed run ends the
tests there too and removes P: `run` and `probe --dir P` are such a word. (adb's own restart on the phone ends all that
adb started, that process too: P then stays until the run's `clean`.) `touch P/stop` on the phone ends a batch after the tests that run (exit 3).

A batch that ends early has a result, in the JUnit file, for each test that had finished.

Exit 0 when every NAME passed, 1 when one failed or timed out, 2 refused, 3 the phone could not do it."""
import argparse, concurrent.futures, contextlib, difflib, hashlib, io, json, os, re, shlex, shutil, signal, subprocess, sys, tarfile, tempfile
import time
import xml.sax.saxutils as sax

BATTERY_HOT = 45       # degrees C, --hot's default
BATTERY_LOW = 40       # percent, when it is not charging
MEM_FLOOR = 400        # MiB of MemAvailable: under it the batch ends (--mem-floor)
MEM_START = 700        # MiB over MEM_FLOOR that a test waits for before it starts (--mem-start)
LEASE = 120            # seconds without a word from this machine
WIDE = 4               # lanes a phone needs for a test that asks for more than one processor
POLL = 3               # seconds between two looks at a batch
ANSWER = 20            # seconds in which a phone answers a shell's `true`, or it is stuck
ROOT = os.environ.get('PHONE_TESTS_ROOT', '/data/local/tmp') + '/'   # the variable: the gate test's
MARK = '.phone-tests'  # the file that says a folder on a phone is this tool's to remove
KEYS = {'WORKING_DIRECTORY', 'DEPENDS', 'ENVIRONMENT', 'FIXTURES_REQUIRED', 'LABELS', 'TIMEOUT', 'PROCESSORS',
        'FIXTURES_SETUP'}


class Refused(Exception):
    """an argument refused: exit 2"""


class PhoneError(Exception):
    """the phone could not do what it was asked: exit 3"""


# ---------------------------------------------------------------- the tests, read from the build tree

class Tree:
    def __init__(self, build):
        self.build = os.path.realpath(build)
        try:
            cache = open(os.path.join(self.build, 'CMakeCache.txt'), errors='replace').read()
        except OSError:
            raise Refused('--build %s is no configured build tree: it has no CMakeCache.txt' % build)
        m = re.search(r'^CMAKE_HOME_DIRECTORY:INTERNAL=(.*)$', cache, re.M)
        self.src = os.path.realpath(m[1]) if m else ''
        m = re.search(r'^XSPE_SEARCH_CACHE:[A-Z]+=(.*)$', cache, re.M)
        self.search = m[1] if m else ''
        m = re.search(r'^CMAKE_MAKE_PROGRAM:[A-Z]+=(.*)$', cache, re.M)
        self.ninja = m[1] if m else 'ninja'

    def commit(self):
        r = subprocess.run(['git', '-C', self.src, 'rev-parse', 'HEAD'], capture_output=True, text=True)
        if r.returncode != 0:
            raise Refused('%s is no git tree: %s' % (self.src, r.stderr.strip()[-200:]))
        d = subprocess.run(['git', '-C', self.src, 'status', '--porcelain', '--untracked-files=no'],
                           capture_output=True, text=True).stdout.splitlines()
        if d:
            raise Refused('%s has changes, and the phone gets the commit: %s' % (self.src, ', '.join(d[:3])))
        return r.stdout.strip()

    def tests(self):
        r = subprocess.run(['ctest', '--test-dir', self.build, '--show-only=json-v1'], capture_output=True)
        if r.returncode != 0:
            raise Refused('ctest --show-only in %s exited %d' % (self.build, r.returncode))
        return json.loads(r.stdout).get('tests', [])


def cmake_arg(command, key):
    return next((a[len(key) + 3:] for a in command if a.startswith('-D%s=' % key)), '')


def rsp_words(text):
    """the arguments of a ctil response file (tools/btil/src/main.c's rsp_expand_file: quotes keep blanks, a backslash
    is a letter)"""
    lex = shlex.shlex(text, posix=True, punctuation_chars=False)
    lex.whitespace_split, lex.escape, lex.commenters = True, '', ''
    return list(lex)


def wide(test):
    """does TEST ask for more than one processor?"""
    return any(p['name'] == 'PROCESSORS' and p['value'] > 1 for p in test.get('properties', []))


def why_not(test, build, src, search='', opts=None, lanes=1):
    """'' when a phone of LANES lanes can run TEST (an entry of ctest's json), else why not. OPTS: the text of its ctil
    options' response file (read when None). BUILD may lie in SRC: what is in it is generated, and not the commit's"""
    ours = lambda f: f.startswith(src + '/') and not f.startswith(build + '/')
    c = test.get('command') or []
    if not any(a.endswith('/tests/golden.cmake') for a in c):
        return 'no golden.cmake test'
    if cmake_arg(c, 'CTIL') != build + '/tools/ctil/ctil':
        return 'runs another program than ctil: %s' % cmake_arg(c, 'CTIL')
    mode = cmake_arg(c, 'MODE').split()
    if mode not in (['--eval'], ['--read']):
        return 'ctil mode %s' % ' '.join(mode)
    for p in test.get('properties', []):
        if p['name'] not in KEYS:
            return 'has the property %s' % p['name']
        if p['name'] == 'PROCESSORS' and p['value'] > 1 and lanes < WIDE:
            return 'asks for %d processors, and the phone has %d lane(s), not %d' % (p['value'], lanes, WIDE)
    out = [f for f in cmake_arg(c, 'INPUT').split(';') if not ours(f)]
    if out:
        return 'reads %s, no file of the source tree' % out[0]
    if opts is None:
        f = cmake_arg(c, 'CTIL_OPTS').lstrip('@')
        try:
            opts = open(f).read() if f else ''
        except OSError:
            return 'its options %s are not written' % f
    for w in rsp_words(opts):
        v = w.split('=', 1)[-1]
        if v.startswith('/') and not ours(v) and w != 'search-cache=' + search:
            return 'its option %s names a file outside the source tree' % w
    return ''


def phone_args(test, src, there, search='', lanes=1):
    """the words of TEST's ctil command on the phone, whose folder is THERE; LANES: the workers of a wide one"""
    c = test['command']
    f = cmake_arg(c, 'CTIL_OPTS').lstrip('@')
    words, out, skip = rsp_words(open(f).read()) if f else [], [], False
    for w in words:
        if skip:
            # a wide test's is the build's count of CPUs, and its output the same with any (docs/ctil.md); another test's own
            # count, two to four, is part of what it tests (core_worker says it)
            w, skip = str(lanes) if wide(test) else w, False
        elif w == '--workers':
            skip = True
        elif w == 'search-cache=' + search:
            w = 'search-cache=%s/cache' % there
        out.append(w)
    out += cmake_arg(c, 'MODE').split() + cmake_arg(c, 'INPUT').split(';')
    return [w.replace(src + '/', there + '/src/') for w in out]


def rsp_text(words):
    return ''.join('"%s"\n' % w.replace('"', '"\'"\'"') if w == '' or re.search(r'[\s\'"]', w) else w + '\n'
                   for w in words)


def selectable(tree, lanes=1):
    return {t['name']: t for t in tree.tests() if not why_not(t, tree.build, tree.src, tree.search, lanes=lanes)}


# ---------------------------------------------------------------- ctil for the phone

def ctil_jobs(build, src, cpu):
    """[(object, source, flags)] of BUILD's own ctil (build.ninja), its CPU's flags replaced by CPU"""
    text = open(os.path.join(build, 'build.ninja')).read().replace('$\n', '')
    m = re.search(r'^build tools/ctil/ctil: \S+ (.*)$', text, re.M)
    if not m:
        raise Refused('%s/build.ninja links no tools/ctil/ctil' % build)
    jobs = []
    for obj in [o for o in m[1].split(' | ')[0].split() if o.endswith('.o')]:
        r = re.search(r'^build %s: \S+ (\S+).*\n((?:  .*\n)*)' % re.escape(obj), text, re.M)
        if not r:
            raise Refused('%s/build.ninja has no rule for %s' % (build, obj))
        var = dict(re.findall(r'^  (\w+) = (.*)$', r[2], re.M))
        flags = [f for f in shlex.split(var.get('FLAGS', '')) if not f.startswith(('-march', '-mtune', '-mcpu', '-flto'))]
        # no Vulkan in it (these tests ask no GPU); where its first Lisp files are is written in it later (placed)
        defs = [d.replace(src + '/', '') for d in shlex.split(var.get('DEFINES', '')) if 'HAVE_VULKAN' not in d]
        jobs.append((os.path.basename(obj), r[1], flags + [cpu] + defs + shlex.split(var.get('INCLUDES', ''))))
    return jobs


def ctil_key(jobs, src, cc):
    """the name of the ctil JOBS make: their sources, the headers of ctil, their flags and the compiler"""
    h = hashlib.sha256()
    h.update(subprocess.run([cc, '--version'], capture_output=True, check=True).stdout)
    for part in ('tools/btil/src', 'tools/ctil/resolute/common'):
        for f in sorted(os.listdir(os.path.join(src, part))):
            if f.endswith(('.h', '.inc')):
                h.update(f.encode() + open(os.path.join(src, part, f), 'rb').read())
    for obj, source, flags in sorted(jobs):
        h.update(('\0'.join([obj] + flags)).replace(src, '<src>').encode())
        h.update(open(source, 'rb').read().replace(src.encode(), b'<src>'))
    return h.hexdigest()[:24]


def ndk_clang(given):
    if given:
        return given
    sdk = os.environ.get('ANDROID_SDK_ROOT') or os.path.expanduser('~/Android/Sdk')
    root = os.path.join(sdk, 'ndk')
    found = sorted((d for d in os.listdir(root) if re.match(r'^\d+(\.\d+)+$', d)),
                   key=lambda d: [int(x) for x in d.split('.')]) if os.path.isdir(root) else []
    if not found:
        raise Refused('no NDK in %s: give --cc its clang, or ANDROID_SDK_ROOT' % root)
    return os.path.join(root, found[-1], 'toolchains/llvm/prebuilt/linux-x86_64/bin/clang')


def ctil_path(a, tree):
    cc = ndk_clang(a.cc)
    jobs = ctil_jobs(tree.build, tree.src, a.cpu)
    lack = [s for _, s, _ in jobs if not os.path.isfile(s)]
    if lack:
        raise Refused('%s has not built its ctil: no %s' % (tree.build, lack[0]))
    key = ctil_key(jobs, tree.src, cc)
    return cc, jobs, key, os.path.join(a.ctil_dir, 'ctil-' + key)


def locked(a, seconds, name, cmd):
    """CMD's exit status, run in --fast's lane when there is one (`FAST -t SECONDS -n NAME CMD`: 75 says that it ran out of
    them), else, and then, as a build of --make's lock: a phone waits for a ctil, and behind whole kits it stood idle"""
    env = dict(os.environ, LOCK_LABEL=os.environ.get('LOCK_LABEL', 'phone-tests') + ': ctil')
    if a.fast:
        rc = subprocess.run([a.fast, '-t', str(seconds), '-n', name] + cmd, env=env).returncode
        if rc != 75:
            return rc
        print('phone-tests: %s took more than %d s: in the build line' % (name, seconds), flush=True)
    return subprocess.run([a.make, 'build'] + cmd, env=env).returncode


def cmd_ctil(a):
    """the phone's ctil in --ctil-dir, made when it is not there yet; its path on the last line. With --make LOCK, B's
    own ctil is built first when it is not up to date, and each of the two builds goes through `LOCK build`"""
    tree = Tree(a.build)
    if a.make:
        cmd = ['cmake', '--build', tree.build, '--target', 'ctil']
        # is it up to date? With build.ninja by its whole path ninja does not take it for a target of its own: else its
        # dry run ends at "Re-running CMake", which the globs of xspe's files ask for each time
        dry = subprocess.run([tree.ninja, '-C', tree.build, '-f', os.path.join(tree.build, 'build.ninja'), '-n', 'ctil'],
                             capture_output=True, text=True)
        if 'no work to do' not in dry.stdout:
            rc = locked(a, 300, 'the ctil of %s' % tree.commit()[:10], cmd)  # 100 s with warm caches, 200 with a new search in it
            if rc != 0:
                raise PhoneError('building ctil in %s exited %d' % (tree.build, rc))
        key, path = ctil_path(a, tree)[2:]
        if not os.path.isfile(path):
            return locked(a, 90, 'the ctil %s for a phone' % key, [  # 14 to 30 s
                sys.executable, os.path.realpath(__file__), 'ctil', '--build', a.build, '--ctil-dir', a.ctil_dir,
                '--cpu=' + a.cpu, '--cc', a.cc])
    cc, jobs, key, path = ctil_path(a, tree)
    if os.path.isfile(path):
        print(path)
        return 0
    os.makedirs(a.ctil_dir, exist_ok=True)
    n = int(os.environ.get('CMAKE_BUILD_PARALLEL_LEVEL') or 2)
    target, t0 = '--target=aarch64-linux-android33', time.time()
    launcher = [shutil.which('ccache')] if shutil.which('ccache') else []
    with tempfile.TemporaryDirectory(dir=a.ctil_dir) as tmp:
        def one(j):
            obj, source, flags = j
            return j, subprocess.run(launcher + [cc, target] + flags + ['-fPIC', '-w', '-c', source, '-o',
                                                                        os.path.join(tmp, obj)],
                                     capture_output=True, text=True)
        with concurrent.futures.ThreadPoolExecutor(n) as ex:
            for j, r in ex.map(one, sorted(jobs, key=lambda j: -os.path.getsize(j[1]))):
                if r.returncode != 0:
                    raise Refused('%s for the phone: %s' % (j[1], r.stderr.strip()[-1500:]))
        r = subprocess.run([cc, target, '-pie', '-s'] + [os.path.join(tmp, j[0]) for j in jobs] +
                           ['-lm', '-ldl', '-o', os.path.join(tmp, 'ctil')], capture_output=True, text=True)
        if r.returncode != 0:
            raise Refused('linking ctil for the phone: %s' % r.stderr.strip()[-1500:])
        os.replace(os.path.join(tmp, 'ctil'), path)
    print('ctil for arm64 Android: %d files, %d at once, %.0f s, %.1f MB' % (
        len(jobs), n, time.time() - t0, os.path.getsize(path) / 1e6))
    print(path)
    return 0


# ---------------------------------------------------------------- the phone

class Stuck(PhoneError):
    """adb's shell to the phone answers nothing, and one reconnect did not help: nothing more is asked of it"""

def transport(adb, serial):
    """what adb calls the phone SERIAL now: SERIAL itself, or, when that is the phone's own number (ro.serialno), the
    address it is connected by, which changes with each wireless debugging. Only phones adb is connected to are asked"""
    r = subprocess.run([adb, 'devices'], capture_output=True, text=True, timeout=20)
    ready = [l.split()[0] for l in r.stdout.splitlines()[1:] if l.split()[1:2] == ['device']]
    if serial in ready:
        return serial
    for x in ready:
        with contextlib.suppress(subprocess.TimeoutExpired):
            if subprocess.run([adb, '-s', x, 'shell', '-T', 'getprop ro.serialno'], capture_output=True, text=True,
                              stdin=subprocess.DEVNULL, timeout=20).stdout.strip() == serial:
                return x
    raise PhoneError('the phone %s is not connected: adb has %s' % (serial, ', '.join(ready) or 'none'))


class Phone:
    def __init__(self, serial, there=''):
        self.there = there.rstrip('/')
        if there and (not self.there.startswith(ROOT) or len(self.there) <= len(ROOT) or
                      not re.match(r'^[A-Za-z0-9._/-]+$', self.there) or '..' in self.there):
            raise Refused('--dir %s: the phone\'s folder is one under %s' % (there, ROOT))
        self.given = serial
        self.reconnected = self.stuck = False
        self.hot = BATTERY_HOT * 10  # tenths of a degree C, as dumpsys says it; 0: none
        self.find()

    def answers(self):
        try:
            return subprocess.run(self.adb + ['shell', '-T', 'true'], stdin=subprocess.DEVNULL, capture_output=True,
                                  timeout=ANSWER).returncode == 0
        except subprocess.TimeoutExpired:
            return False

    def revive(self):
        """after a shell that did not end in time: nothing when the phone answers `true` (the script was slow). Else one
        `adb reconnect`, said (2026-12-29: every shell hung while `adb devices` said "device"; that brought it back);
        Stuck when it does not help, or was tried before"""
        if self.answers():
            return
        if not self.reconnected:
            self.reconnected = True
            print('phone-tests: %s answers no shell in %d s: adb reconnect' % (self.serial, ANSWER), flush=True)
            with contextlib.suppress(subprocess.TimeoutExpired):
                subprocess.run(self.adb + ['reconnect'], stdin=subprocess.DEVNULL, capture_output=True, timeout=ANSWER)
            end = time.time() + ANSWER
            while time.time() < end:
                time.sleep(1)
                if ':' in self.serial:
                    with contextlib.suppress(subprocess.TimeoutExpired):
                        subprocess.run([self.adb[0], 'connect', self.serial], capture_output=True, timeout=ANSWER)
                with contextlib.suppress(PhoneError, subprocess.TimeoutExpired):
                    self.find()
                    if self.answers():
                        print('phone-tests: %s answers again' % self.serial, flush=True)
                        return
        self.stuck = True
        raise Stuck('%s does not answer, after one adb reconnect' % self.serial)

    def find(self):
        """the phone at the address it has now: a phone named by its own number is found again after that changed"""
        adb = os.environ.get('PHONE_TESTS_ADB', 'adb')
        self.serial = transport(adb, self.given)
        self.adb = [adb, '-s', self.serial]

    def sh(self, script, data=None, timeout=60, check=True):
        """SCRIPT in the phone's shell, DATA on its stdin: its stdout, bytes"""
        try:
            r = subprocess.run(self.adb + ['shell', '-T', script], input=data if data is not None else b'',
                               capture_output=True, timeout=timeout)
        except subprocess.TimeoutExpired:
            self.revive()
            raise PhoneError('%s: no answer in %d s' % (self.serial, timeout))
        if check and r.returncode != 0:
            raise PhoneError('%s: adb shell exited %d: %s' % (
                self.serial, r.returncode, (r.stderr or r.stdout).decode(errors='replace').strip()[-300:] or
                script[:100]))
        return r.stdout

    def send(self, make, into, timeout=900):
        """a tar stream that MAKE writes (a callable of a binary file), unpacked in INTO on the phone"""
        p = subprocess.Popen(self.adb + ['shell', '-T', 'mkdir -p %s && tar -xzf - -C %s' % (into, into)],
                             stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        z = subprocess.Popen(['gzip', '-1'], stdin=subprocess.PIPE, stdout=p.stdin)
        p.stdin.close()
        p.stdin = None
        try:
            make(z.stdin)
            z.stdin.close()
            z.wait(timeout=timeout)
            out = p.communicate(timeout=timeout)[0]
        except (BrokenPipeError, subprocess.TimeoutExpired) as e:
            z.kill()
            p.kill()
            self.revive()
            raise PhoneError('%s: sending to %s: %s' % (self.serial, into, e))
        if p.returncode != 0 or z.returncode != 0:
            raise PhoneError('%s: tar in %s exited %d: %s' % (self.serial, into, p.returncode,
                                                              out.decode(errors='replace').strip()[-300:]))


STATE = r'''set -- $(dumpsys battery | awk '/^ +(AC|USB|Wireless|Dock) powered: true/ {c = 1} /^ +level:/ {l = $2}
 /^ +temperature:/ {t = $2} END {print c + 0, l, t}'); charging=$1 level=$2 heat=$3
mem=$(awk '/^MemAvailable:/ {print int($2 / 1024)}' /proc/meminfo)
why=
if [ -z "$level" ] || [ -z "$heat" ] || [ -z "$mem" ]; then why="its battery and memory cannot be read"
elif [ @HOT@ -gt 0 ] && [ "$heat" -ge @HOT@ ]; then why="battery at $heat tenths of a degree, the limit is "@HOT@
elif [ "$charging" = 0 ] && [ "$level" -lt @LOW@ ]; then why="battery at $level %, not charging, the limit is @LOW@"
elif [ "$mem" -lt @MEM@ ]; then why="$mem MiB of memory left, the limit is @MEM@"; fi
'''.replace('@LOW@', str(BATTERY_LOW))


def parse_state(text):
    """{word: value} of `word value` lines"""
    return dict(l.split(' ', 1) for l in text.splitlines() if ' ' in l)


def lanes_now(state, lanes, screen_lanes, floor=MEM_FLOOR, start=MEM_START):
    """(lanes, why): how many tests at once now, by STATE (cmd_probe's lines): none when a limit is passed,
    SCREEN_LANES while the screen is on, and no more than the memory over FLOOR holds (START for each)"""
    if state.get('why', '').strip():
        return 0, state['why'].strip()
    n, why = lanes, 'screen off'
    if state.get('screen') != 'off':
        n, why = min(lanes, screen_lanes), 'screen on'
    fit = max(0, (int(state['mem']) - floor) // start)
    return (fit, '%s MiB of memory available' % state['mem']) if fit < n else (n, why)


def cmd_probe(a):
    def say(*text):  # what lock.sh knows of the device, or says of it
        return subprocess.run([a.lock, 'devices', a.device, *text], capture_output=True, text=True).stdout.split() \
            if a.device else []
    try:
        ph = Phone(a.serial, a.dir)
        ph.hot = round(a.hot * 10)
    except PhoneError:
        say('not reachable')
        raise
    if say()[1:2] == ['exclusive']:
        if a.dir:
            ph.sh('[ -e %s/lease ] && touch %s/lease' % (ph.there, ph.there), check=False)
        print('load 0\nrun 0\nncpu 0\nphone: 0 lanes (somebody has it alone, or waits for that: lock.sh status)')
        return 0
    # a run's folder there, if any, hears that this machine still is
    out = ph.sh(('[ -e %s/lease ] && touch %s/lease\n' % (ph.there, ph.there) if a.dir else '') + STATE.replace('@MEM@', str(a.mem_floor)).replace('@HOT@', str(ph.hot)) + r'''
echo "why $why"; echo "mem $mem"; echo "battery $level"; echo "heat $heat"; echo "charging $charging"
if dumpsys power | grep -q 'mWakefulness=Awake'; then echo "screen on"; else echo "screen off"; fi
''').decode(errors='replace')
    st = parse_state(out)
    if st.get('why', '').strip():
        say(st['why'].strip())
    n, why = lanes_now(st, a.lanes, min(a.lanes, a.screen_lanes), a.mem_floor, a.mem_start)
    # shared-test.py's probe: the lanes are the CPUs, and what else runs on the phone is in them already
    print('load 0\nrun 0\nncpu %d' % n)
    print('phone: %d lanes (%s); battery %s %%, %.1f C%s, %s MiB available' % (
        n, why, st.get('battery'), int(st.get('heat') or 0) / 10, ', charging' if st.get('charging') == '1' else '',
        st.get('mem')))
    return 0


# what a batch started on the phone ends: every process that stands in P/src, which the lanes and their ctils do and the
# watch does not. Not by the process group: timeout(1) gives its child another (2026-12-22: a ctil went on alone)
ENDS_SH = r'''ends() { for k in 1 2 3 4 5 6 7 8 9; do
  p=$(ls -ld /proc/[0-9]*/cwd 2>/dev/null | sed -n 's#^.*/proc/\([0-9]*\)/cwd -> @DIR@/src$#\1#p')
  [ "$p" ] || return 0; kill -KILL $p 2>/dev/null; sleep 0.2
done; return 1; }
'''

# the wide jobs (w*) one after the other, then the others in the lanes; one lane takes the next job nobody took (mkdir is
# the claim); a job is its arguments (.rsp) and its seconds (.t)
RUN_SH = r'''cd @DIR@/src || exit 97
B=@DIR@/batch
lane() {
  for j in $B/$1*.rsp; do
    [ -e $j ] || continue   # none of this kind, or read and removed already
    n=${j##*/}; n=${n%.rsp}
    [ -e $B/stop ] || [ -e @DIR@/stop ] && return
    mkdir $B/$n.taken 2>/dev/null || continue
    while [ $(awk '/^MemAvailable:/ {print int($2 / 1024)}' /proc/meminfo) -lt @START@ ]; do
      [ -e $B/stop ] && return; sleep 2; done
    read t < $B/$n.t; s=$(date +%s.%N)
    nice -n 10 timeout -s KILL $t @DIR@/ctil @$j > $B/$n.out 2> $B/$n.err < /dev/null; rc=$?
    echo "$rc $s $(date +%s.%N)" > $B/$n.tmp; mv $B/$n.tmp $B/$n.rc   # its shell counts in 32 bits: subtracted here
  done
}
lane w; i=0; while [ $i -lt @LANES@ ]; do lane n & i=$((i + 1)); done; wait
[ -e @DIR@/stop ] && echo "asked to stop: @DIR@/stop is there" > $B/ended
'''

# lives as long as P does, a batch or none: it ends a batch past a limit, and with no word from this machine it ends all and
# removes P (2026-12-22: one that ended with its batch left P behind when this machine was gone before the batch's end)
WATCH_SH = ENDS_SH + r'''B=@DIR@/batch
while [ -e @DIR@/lease ]; do
  read floor lease hot < @DIR@/limits
  ''' + STATE.replace('@MEM@', '$floor').replace('@HOT@', '$hot').replace('\n', '\n  ').rstrip(' ') + r'''
  quiet=$(($(date +%s) - $(stat -c %Y @DIR@/lease)))
  [ $quiet -gt $lease ] && { ends; rm -rf @DIR@; exit; }
  if [ "$why" ] && [ -e $B/group ] && [ ! -e $B/ended ]; then echo "$why" > $B/stop; ends; echo "$why" > $B/ended; fi
  sleep 5
done
'''


def own_folder(ph, make=True, floor=MEM_FLOOR):
    """PH's folder with its watch running (FLOOR: the MiB of memory it keeps free), made when it is not there (MAKE); one that this tool did not make is refused: it would be removed at
    the end. False when there is none"""
    said = ph.sh('if [ -e %s/%s ]; then echo ours; elif [ -e %s ]; then echo other; %sfi' % (
        ph.there, MARK, ph.there, 'else mkdir -p %s && touch %s/%s && echo ours; ' % (ph.there, ph.there, MARK)
        if make else '')).decode().strip()
    if said == 'other':
        raise Refused('%s has a folder %s that this tool did not make (no %s in it), and a run ends by removing its '
                      'folder: give another --dir' % (ph.serial, ph.there, MARK))
    if said == 'ours' and make:
        text = WATCH_SH.replace('@DIR@', ph.there)
        ph.sh('cd %s && touch lease && echo %d %d %d > limits && { kill -0 $(cat watch 2>/dev/null) 2>/dev/null || { cat > watch.sh; '
              'cd /; setsid sh %s/watch.sh > /dev/null 2>&1 < /dev/null & echo $! > %s/watch; }; }' % (
                  ph.there, floor, LEASE, ph.hot, ph.there, ph.there), text.encode())
    return said == 'ours'


def cmd_clean(a):
    ph = Phone(a.serial, a.dir)
    if not own_folder(ph, make=False):
        return 0
    ph.sh(ENDS_SH.replace('@DIR@', ph.there) + 'ends; rm -rf %s; [ ! -e %s ]' % (ph.there, ph.there), timeout=120)
    return 0


def push_tree(ph, tree, sha, floor=MEM_FLOOR):
    """PH's src/ at SHA: what changed since the commit it has, or all of it"""
    own_folder(ph, floor=floor)
    had = ph.sh('cat %s/commit 2>/dev/null' % ph.there, check=False).decode(errors='replace').strip()
    if had == sha:
        return 'at %s already' % sha[:10]
    paths, gone = None, []
    if re.match(r'^[0-9a-f]{40}$', had):
        r = subprocess.run(['git', '-C', tree.src, 'diff', '--no-renames', '--name-status', '-z', had, sha],
                           capture_output=True)
        if r.returncode == 0:
            w = r.stdout.decode(errors='surrogateescape').split('\0')[:-1]
            pairs = list(zip(w[::2], w[1::2]))
            if len(pairs) <= 1500:
                paths, gone = [p for s, p in pairs if s != 'D'], [p for s, p in pairs if s == 'D']
    # no commit is named while the folder is between two
    ph.sh('mkdir -p %s && rm -f %s/commit%s' % (ph.there, ph.there, '' if paths is not None else
                                                '; rm -rf %s/src' % ph.there), timeout=120)
    if gone:
        ph.sh('cd %s/src && xargs rm -f' % ph.there, ('\n'.join(shlex.quote(p) for p in gone) + '\n').encode())
    if paths is None or paths:
        def make(out):
            r = subprocess.run(['git', '-C', tree.src, 'archive', '--format=tar', sha] + (['--'] + paths if paths else []),
                               stdout=out, stderr=subprocess.PIPE)
            if r.returncode != 0:
                raise Refused('git archive %s: %s' % (sha[:10], r.stderr.decode(errors='replace').strip()[-300:]))
        ph.send(make, ph.there + '/src')
    ph.sh('echo %s > %s/commit' % (sha, ph.there))
    return 'whole tree' if paths is None else '%d files, %d removed, since %s' % (len(paths), len(gone), had[:10])


def placed(binary, there):
    """BINARY, a phone's ctil, with the Lisp files it loads first under THERE/src: its messages name them. Each path has a
    field of a fixed length of its own in it, filled with zeros, which ctil's digest leaves out (tools/btil/src/paths.c)"""
    for name in (b'tools/ctil/lisp/prelude.lisp', b'tools/ctil/lisp/clsyms.lisp'):
        path = there.encode() + b'/src/' + name
        # another string may end in the name: the field starts with it and has zeros after it
        at = [m.start() for m in re.finditer(b'(?<!/)' + re.escape(name) + b'\0{%d}' % (len(path) - len(name) + 1), binary)]
        if len(at) != 1:
            raise Refused('ctil has %d fields for the path of %s, not one' % (len(at), name.decode()))
        binary = binary[:at[0]] + path + binary[at[0] + len(path):]
    return binary


def cache_dir(a, key):
    return os.path.join(a.ctil_dir, 'cache-' + key)


def push_ctil(ph, a, tree):
    _, _, key, path = ctil_path(a, tree)
    if not os.path.isfile(path):
        raise Refused('no ctil for the phone at %s: phone-tests.py ctil makes it' % path)
    if ph.sh('cat %s/ctil.key 2>/dev/null' % ph.there, check=False).decode().strip() == key:
        return key
    ph.sh('cat > %s/ctil' % ph.there, placed(open(path, 'rb').read(), ph.there), timeout=300)
    ph.sh('cd %s && chmod 755 ctil && rm -rf cache && mkdir cache' % ph.there)
    kept = cache_dir(a, key)
    if os.path.isdir(kept) and os.listdir(kept):
        def make(out):
            with tarfile.open(fileobj=out, mode='w|') as t:
                for f in sorted(os.listdir(kept)):
                    t.add(os.path.join(kept, f), arcname=f)
        ph.send(make, ph.there + '/cache')
    ph.sh('cd %s && touch cache.mark && echo %s > ctil.key' % (ph.there, key))
    return key


def pull_cache(ph, a, key):
    """the searches PH kept since the last look, into this machine's folder for that ctil"""
    data = ph.sh('cd %s/cache && touch ../cache.next && find . -type f -newer ../cache.mark > ../cache.list; '
                 '[ -s ../cache.list ] && tar -czf - -T ../cache.list; mv ../cache.next ../cache.mark; rm ../cache.list'
                 % ph.there, timeout=300)
    if not data:
        return 0
    kept, n = cache_dir(a, key), 0
    os.makedirs(kept, exist_ok=True)
    with tarfile.open(fileobj=io.BytesIO(data)) as t:
        for m in t.getmembers():
            name = os.path.basename(m.name)
            if m.isfile() and re.match(r'^[A-Za-z0-9._-]+$', name) and '.tmp' not in name:
                tmp = os.path.join(kept, '.%s.%d' % (name, os.getpid()))
                with open(tmp, 'wb') as f:
                    f.write(t.extractfile(m).read())
                os.replace(tmp, os.path.join(kept, name))
                n += 1
    return n


def cmd_prepare(a):
    tree, ph, t0 = Tree(a.build), Phone(a.serial, a.dir), time.time()
    how = push_tree(ph, tree, tree.commit(), a.mem_floor)
    key = push_ctil(ph, a, tree)
    names = sorted(selectable(tree, a.lanes))
    print('phone %s: %s, ctil %s, %d tests, %.0f s' % (a.serial, how, key, len(names), time.time() - t0))
    print('@@NAMES')
    print('\n'.join(names))
    return 0


def verdict(test, here, keep, name, rc, out, err):
    """TEST's own command run HERE, with a CTIL that says what the phone's said: (passed, what it printed); an output
    that is not the golden's goes to the folder KEEP"""
    there = {}
    for k, v in (('out', out), ('err', err)):
        there[k] = os.path.join(here, name + '.' + k)
        with open(there[k], 'wb') as f:
            f.write(v)
    say = os.path.join(here, name + '.sh')
    with open(say, 'w') as f:
        f.write('#!/bin/sh\ncat %s\ncat %s >&2\nexit %d\n' % (shlex.quote(there['out']), shlex.quote(there['err']), rc))
    os.chmod(say, 0o755)
    cmd = []
    for w in test['command']:
        if w.startswith('-DCTIL='):
            w = '-DCTIL=' + say
        elif w.startswith('-DRUN_CACHE='):
            w = '-DRUN_CACHE=OFF'
        elif w.startswith('-DBIN='):
            w = '-DBIN=' + here
        if not w.startswith('-DCTIL_OPTS='):
            cmd.append(w)
    r = subprocess.run(cmd, capture_output=True, text=True, errors='replace', cwd=here)
    for f in list(there.values()) + [say]:
        os.unlink(f)
    text = r.stdout + r.stderr
    got = os.path.join(here, 'tests', 'golden', (cmake_arg(cmd, 'GOT') or os.path.basename(cmake_arg(cmd, 'EXPECTED'))) +
                       '.got')
    if os.path.isfile(got):  # what golden.cmake left: kept, and its difference said first
        os.makedirs(keep, exist_ok=True)
        text = text.replace(got, os.path.join(keep, os.path.basename(got)))
        got = shutil.move(got, os.path.join(keep, os.path.basename(got)))
        if r.returncode != 0:
            want = cmake_arg(cmd, 'EXPECTED')  # a test may have no golden yet: all that it said is the difference
            text = ''.join(list(difflib.unified_diff(*(open(f, errors='replace').readlines() if os.path.isfile(f) else [] for f in (
                want, got)), 'golden', 'phone', n=0))[:40]) + text
    return r.returncode == 0, text


def junit(results):
    """ctest's JUnit form of {name: (status, seconds, text)}"""
    out = ['<?xml version="1.0" encoding="UTF-8"?>\n<testsuite name="phone" tests="%d">' % len(results)]
    for n, (st, s, text) in sorted(results.items()):
        text = re.sub('[^\t\n\r\x20-\ud7ff\ue000-\ufffd]', '?', text)[-60000:]
        fail = {'fail': '<failure message="Failed"/>', 'timeout': '<failure message="Timeout"/>'}.get(st, '')
        out.append('<testcase name=%s time="%.3f" status="%s">%s<system-out>%s</system-out></testcase>' % (
            sax.quoteattr(n), s, 'fail' if fail else 'notrun' if st == 'notrun' else 'run', fail, sax.escape(text)))
    return '\n'.join(out) + '\n</testsuite>\n'


def seconds_for(test, timeout, speed):
    """TEST's limit on a phone of SPEED: its own TIMEOUT (a PC's seconds) at that speed, else TIMEOUT as it is"""
    own = next((p['value'] for p in test.get('properties', []) if p['name'] == 'TIMEOUT'), None)
    return int(timeout if own is None else max(own, own / speed) + 0.999)


def cmd_run(a):
    with contextlib.suppress(FileNotFoundError):  # the last batch's results are not this one's
        os.unlink(os.path.join(a.out, 'phone.xml'))
    shutil.rmtree(os.path.join(a.out, 'got'), ignore_errors=True)
    tree = Tree(a.build)
    ph = Phone(a.serial, a.dir)
    ph.hot = round(a.hot * 10)
    ph.hot = round(a.hot * 10)
    sha, tests = tree.commit(), selectable(tree, max(a.lanes, a.most_lanes))
    lack = [n for n in a.names if n not in tests]
    if lack:
        every = {t['name']: t for t in tree.tests()}
        raise Refused('%s: %s' % (lack[0], why_not(every[lack[0]], tree.build, tree.src, tree.search, lanes=a.lanes)
                                  if lack[0] in every else 'the tree has no such test'))
    push_tree(ph, tree, sha, a.mem_floor)
    key = push_ctil(ph, a, tree)
    batch = ph.there + '/batch'
    files, ids = {'run.sh': RUN_SH.replace('@DIR@', ph.there).replace('@LANES@', str(a.lanes)).replace(
        '@START@', str(a.mem_floor + a.mem_start))}, {}
    for i, n in enumerate(a.names):
        j = '%s%04d' % ('w' if wide(tests[n]) else 'n', i)
        ids[j] = n
        files[j + '.rsp'] = rsp_text(phone_args(tests[n], tree.src, ph.there, tree.search, a.lanes))
        files[j + '.t'] = '%d\n' % seconds_for(tests[n], a.timeout, a.speed)

    def make(out):
        with tarfile.open(fileobj=out, mode='w|') as t:
            for f, text in files.items():
                info = tarfile.TarInfo(f)
                info.size, info.mode, info.mtime = len(text.encode()), 0o644, int(time.time())
                t.addfile(info, io.BytesIO(text.encode()))
    results, lost, ended, here = {}, None, '', tempfile.mkdtemp(prefix='phone-tests-')
    os.makedirs(os.path.join(here, 'tests', 'golden'))
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    started = False
    try:
        ph.sh('rm -rf %s && mkdir -p %s && rm -f %s/stop' % (batch, batch, ph.there))
        ph.send(make, batch)
        started = True
        ph.sh('cd %s && touch ../lease && { setsid sh run.sh > run.log 2>&1 < /dev/null & echo $! > group; } && sleep 0.2'
              % batch)
        while len(results) < len(ids) and not ended:
            time.sleep(POLL)
            try:
                # the word to the phone, what ended there and why, and the finished tests' files, which go
                data = ph.sh('cd %s && touch ../lease; cat ended 2>/dev/null; echo @@; kill -0 $(cat group) 2>/dev/null || '
                             'echo over; echo @@; ls | grep "rc$"; true' % batch, timeout=ANSWER).decode(errors='replace')
                said, over, done = [x.strip() for x in data.split('@@')]
                done = [d[:-3] for d in done.split()]
                if done:
                    raw = ph.sh('cd %s && tar -czf - %s && rm -f %s' % (batch, *(' '.join(
                        '%s.%s' % (d, e) for d in done for e in es) for es in (('rc', 'out', 'err'),
                                                                                ('rc', 'out', 'err', 'rsp', 't')))),
                                timeout=300)
                    lost = None
            except Stuck:
                raise
            except PhoneError as e:
                lost = lost or time.time()
                if time.time() - lost > LEASE:
                    raise PhoneError('no answer for %d s: %s' % (LEASE, e))
                if ':' in ph.serial:
                    subprocess.run([ph.adb[0], 'connect', ph.serial], capture_output=True, timeout=30)
                with contextlib.suppress(PhoneError):
                    ph.find()
                    if ph.reconnected:  # adb's restart there may have ended the watch with all it had started
                        own_folder(ph, floor=a.mem_floor)
                continue
            lost = None
            if done:
                with tarfile.open(fileobj=io.BytesIO(raw)) as t:
                    got = {m.name: t.extractfile(m).read() for m in t.getmembers() if m.isfile()}
                for d in done:
                    n = ids[d]
                    rc, began, end = got[d + '.rc'].split()
                    rc, secs = int(rc), float(end) - float(began)
                    back = lambda b: b.replace((ph.there + '/src').encode(), tree.src.encode())
                    limit = int(files[d + '.t'])
                    if rc == 137 and secs >= limit:
                        results[n] = ('timeout', secs, 'ctil on the phone ran past %d s' % limit)
                    elif rc == 137:
                        # the phone's watch says why in `stop` before it ends a batch, whose test may come first
                        ended = ph.sh('cat %s/stop 2>/dev/null' % batch, check=False).decode(errors='replace').strip()
                        if ended:
                            break
                        raise PhoneError('ctil of %s was killed on the phone after %d s (its memory?)' % (n, secs))
                    else:
                        ok, text = verdict(tests[n], here, os.path.join(a.out, 'got'), n, rc, back(got[d + '.out']), back(got[d + '.err']))
                        results[n] = ('pass' if ok else 'fail', secs, text)
                    print('%-7s %8.2f s  %s' % (results[n][0], secs, n), flush=True)
            ended = ended or said or ('the lanes ended early' if over and not done and len(results) < len(ids) else '')
        kept = pull_cache(ph, a, key)
        if kept:
            print('%d kept searches brought back' % kept)
    finally:
        shutil.rmtree(here, ignore_errors=True)
        if started and ph.stuck:
            print('phone-tests: its own watch ends the batch and removes the folder in %d s' % LEASE, file=sys.stderr)
        elif started:
            try:
                ph.sh(ENDS_SH.replace('@DIR@', ph.there) + 'touch %s/stop; ends; rm -rf %s' % (batch, batch), check=False)
            except PhoneError as e:
                print('phone-tests: %s; its own watch ends the batch in %d s' % (e, LEASE), file=sys.stderr)
        os.makedirs(a.out, exist_ok=True)  # a batch cut short too: what finished has its result
        with open(os.path.join(a.out, 'phone.xml'), 'w') as f:
            f.write(junit(results))
    if ended:
        raise PhoneError('%s stopped after %d of %d tests: %s' % (ph.serial, len(results), len(ids), ended))
    bad = sorted(n for n, r in results.items() if r[0] != 'pass')
    print('%d passed, %d did not%s' % (len(results) - len(bad), len(bad), ': ' + ' '.join(bad) if bad else ''))
    return 1 if bad else 0


def main(argv):
    ap = argparse.ArgumentParser(prog='phone-tests.py', description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest='cmd', required=True)

    def add(name, *opts):
        p = sub.add_parser(name)
        for o, kw in opts:
            p.add_argument(o, **kw)
        return p
    serial = ('--serial', dict(required=True))
    build = ('--build', dict(required=True))
    there = ('--dir', dict(required=True, help="the phone's folder, under " + ROOT))
    ctil = [('--ctil-dir', dict(required=True, help="where the phones' ctils and their kept searches are, here")),
            ('--cc', dict(default='', help="the NDK's clang (default: the newest NDK's)")),
            ('--cpu', dict(default='-march=armv8-a', help='the flag of the CPU ctil is compiled for'))]
    lanes = [('--lanes', dict(type=int, default=1)),
             ('--hot', dict(type=float, default=BATTERY_HOT, help='degrees C of the battery that end a batch; 0: no limit of ours')),
             ('--mem-floor', dict(type=int, default=MEM_FLOOR, help='MiB of memory that stay free, else a batch ends')),
             ('--mem-start', dict(type=int, default=MEM_START, help='MiB over that for each test that starts'))]
    add('where', serial)
    add('list', build, lanes[0])
    add('ctil', build, *ctil, ('--make', dict(default='', metavar='LOCK', help='tools/lock.sh: build under it')),
        ('--fast', dict(default='', metavar='CMD', help='try `CMD -t SECONDS -n NAME ...` before LOCK; 75: out of time')))
    add('probe', serial, ('--dir', dict(default='', help="the phone's folder, kept by this look")), *lanes,
        ('--device', dict(default='', help="lock.sh's name of the phone: no lanes while somebody has it alone")),
        ('--lock', dict(default='lock.sh', help='tools/lock.sh, with --device')), ('--screen-lanes', dict(type=int, default=1, help='while the screen is on')))
    add('prepare', serial, build, there, *ctil, *lanes)
    add('run', serial, build, there, *ctil, *lanes,
        ('--most-lanes', dict(type=int, default=0, help="the phone's lanes when all are free: what `prepare` was given")),
        ('--timeout', dict(type=int, default=1800)),
        ('--speed', dict(type=float, default=1.0, help="the phone's, a PC's being 1: scales a test's own TIMEOUT")),
        ('--out', dict(required=True, help='the folder of the JUnit file')), ('names', dict(nargs='+')))
    add('clean', serial, there)
    a = ap.parse_args(argv)
    try:
        for k in ('lanes', 'screen_lanes', 'timeout', 'speed', 'mem_floor', 'mem_start'):
            if getattr(a, k, 1) <= 0:
                raise Refused('--%s %s is not above 0' % (k.replace('_', '-'), getattr(a, k)))
        if not 0 <= getattr(a, 'hot', 0) < 1000:
            raise Refused('--hot %s is no temperature in degrees C: 0 (no limit) or above, the default %d' % (a.hot, BATTERY_HOT))
        if a.cmd == 'where':
            print(Phone(a.serial).serial)
            return 0
        if a.cmd == 'list':
            print('\n'.join(sorted(selectable(Tree(a.build), a.lanes))))
            return 0
        return {'ctil': cmd_ctil, 'probe': cmd_probe, 'prepare': cmd_prepare, 'run': cmd_run, 'clean': cmd_clean}[a.cmd](a)
    except Refused as e:
        print('phone-tests: refused: %s' % e, file=sys.stderr)
        return 2
    except (PhoneError, OSError) as e:
        print('phone-tests: %s' % e, file=sys.stderr)
        return 3


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
