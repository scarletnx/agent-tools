#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""github-tests.py: xspe's tests on GitHub's machines, through a public repository of workflows.

  github-tests.py probe   --jobs N                                    the room there, as shared-test.py's load probe
  github-tests.py list    --build B --repo R                          is B's commit public? The tests it can take, why not the others
  github-tests.py prepare --build B --repo R                          the same
  github-tests.py run     --build B --repo R --out DIR [--jobs N] [--timeout S] [--weights F] NAME...
  github-tests.py watch   URL                                         waits for a run: "completed success", exit 0, 1 or 9

Every test of the tree can go there but those that R's file `tests-not-there` names: a line "REGEX REASON" each, for what needs
a card, a console, somebody's file or a CPU that GitHub does not always give. A machine there has CPUS CPUs and a model that varies.
What a phone can run (phone-tests.py's rule, read from each test's own command: golden.cmake over the tree's ctil on the tree's
own files) needs ctil alone there: a "part", in R's run-list.py, about PART seconds of work each. Every other test needs a build
tree: a "tree" part, about TREE seconds of work, in R's run-tree.py, which configures the tree for B's XSPE_MACHINE, builds what
its tests read and runs them through xspe's own run-tests.py. A fixture's setup and the tests that need it stay in one part. `run`
deals the tests out, N parts of each kind at most, starts R's workflow tests.yml once with the whole list, and reads the file that
each part gives back. With tests for a build tree it asks for main's kept build anew (R's tree.yml) when the last is over OLD
hours old. Before that it waits, WAY seconds at most, while a landing's check (R's machines.yml, "land N ...") has not all its
machines yet: what lands goes first. DIR gets phone.xml's like, github.xml, and got/, each output that is not the golden's. A
test that skips itself there (no device) or that the tree there lacks has not run: `notrun` in github.xml.

R is public, and so is its log: a commit that github.com does not have is refused (push it first). A NAME that `tests-not-there`
has, that the tree lacks, or whose options have this machine's name, its user or a folder of it is left out, said with the reason
and `notrun` in github.xml; the others run. Nothing else of this machine is sent.

GitHub counts requests, 5,000 an hour of each kind: a run costs one to start, one for the landings, one or two for the kept build and
a few for its results (REST), and a look each LOOK seconds (GraphQL, one point). ctil is built there once for the same sources and kept by
GitHub; this side remembers for KEEP days which it has seen built, so that only a new one waits for a build first.

Exit 0 when every NAME passed, 1 when one did not, 2 refused, 3 GitHub could not do it (a part that died: what the others gave
counts), 4 GitHub takes no request now, nothing was started, and the last line is "@@LATER T", when it does again (seconds since
1970); `watch` 9 when there is no answer. Results that are ready are waited for past such a time."""
import argparse, base64, contextlib, datetime, fcntl, getpass, hashlib, importlib.util, json, lzma, math, os, re, shutil, socket
import signal, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.realpath(__file__))
spec = importlib.util.spec_from_file_location('phone_tests', os.path.join(HERE, 'phone-tests.py'))
sys.dont_write_bytecode = True
pt = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pt)

GH = os.environ.get('GITHUB_TESTS_GH') or os.path.join(HERE, 'gh.sh')
XSPE = 'scarletnx/xspe'
CPUS = 4        # of a machine there
PART = 240      # seconds of work, at this machine's speed, that a part gets before there is another
TREE = 600      # the same for a part with a build tree, in seconds of one CPU: it takes four to six minutes to begin
LOOK = float(os.environ.get('GITHUB_TESTS_LOOK', 30))  # seconds between two looks; the variable: the gate test's
PUBLIC_TTL = float(os.environ.get('GITHUB_TESTS_PUBLIC_TTL', 600))     # seconds to keep tests-not-there cached (0: off)
SHA_TTL = float(os.environ.get('GITHUB_TESTS_SHA_TTL', 7 * 86400))     # seconds to keep confirmed-public SHAs cached (0: off)
KEEP = 6        # days: GitHub drops a cache that nobody used for seven
OLD = 2         # hours: a round that needs a build tree asks for main's kept build anew when the last was begun before that
WAY = float(os.environ.get('GITHUB_TESTS_WAY', 900))   # seconds at most that a round waits for a landing's check to have its machines (0: never)
LIMIT = 65000   # letters of a workflow's inputs, all together


class NoAnswer(Exception):
    """GitHub did not do it: exit 3"""


class Later(NoAnswer):
    """the account's requests are used up until AT: exit 4"""
    def __init__(self, at):
        super().__init__('GitHub takes no request of this account until %s' % time.strftime('%H:%M:%S', time.localtime(at)))
        self.at = at


def takes_again():
    """when GitHub takes a request again, from the headers of its answer. `gh api rate_limit` is not asked: on 2026-12-22 it
    said 155 of 5,000 while every request was refused with 5,000 used"""
    r = subprocess.run([GH, 'api', '-i', 'user'], capture_output=True, text=True, timeout=60)
    h = {k.lower(): v.strip() for k, _, v in (l.partition(':') for l in r.stdout.splitlines()) if v}
    now = time.time()
    if h.get('retry-after', '').isdigit():
        return now + int(h['retry-after'])
    if h.get('x-ratelimit-remaining') == '0' and h.get('x-ratelimit-reset', '').isdigit():
        return max(now, int(h['x-ratelimit-reset'])) + 5
    return now + 60


def gh(*args, data=None, timeout=60, tries=3):
    """gh's stdout; a failure is tried again, then NoAnswer with its words; Later at once when the requests are used up"""
    for k in range(tries):
        try:
            r = subprocess.run([GH, *args], input=data, capture_output=True, text=True, timeout=timeout)
            if r.returncode == 0:
                return r.stdout
            words = (r.stderr or r.stdout).strip()
            if 'rate limit' in words.lower():
                raise Later(takes_again())
            words = words[-300:]
        except subprocess.TimeoutExpired:
            words = 'no answer in %d s' % timeout
        if k + 1 < tries:
            time.sleep(min(LOOK, 5 * (k + 1)))
    raise NoAnswer('gh %s: %s' % (' '.join(args[:3]), words))


def graphql(query, **values):
    args = [x for k, v in values.items() for x in ('-f', '%s=%s' % (k, v))]
    return json.loads(gh('api', 'graphql', '-f', 'query=' + query, *args))['data']


def parse_rules(text):
    rules = []
    for line in text.splitlines():
        if line.strip() and not line.startswith('#'):
            rx, _, why = line.partition(' ')
            rules.append((re.compile(rx), why.strip()))
    return rules


def public_cache_path():
    return os.path.join(os.path.dirname(memory()), 'public.json')


def public(sha, repo):
    """does github.com have the commit SHA of xspe? One that is only here is refused: another machine cannot fetch it. Then the
    rules of REPO's file tests-not-there: [(regex, reason)]. Confirmed-public SHAs are cached for SHA_TTL (7d) and
    tests-not-there for PUBLIC_TTL (10m); negative results (unpushed commits) are never cached."""
    now = time.time()
    cpath = public_cache_path()
    cache = {}
    if PUBLIC_TTL > 0 or SHA_TTL > 0:
        with contextlib.suppress(OSError, ValueError):
            cache = json.load(open(cpath))
        shas = cache.get('shas') or {}
        rules_map = cache.get('rules') or {}
        sha_ok = SHA_TTL > 0 and now - float(shas.get(sha, 0)) < SHA_TTL
        r_entry = rules_map.get(repo)
        rules_ok = PUBLIC_TTL > 0 and isinstance(r_entry, list) and len(r_entry) == 2 and now - float(r_entry[0]) < PUBLIC_TTL
        if sha_ok and rules_ok:
            return parse_rules(r_entry[1])
    owner, name = XSPE.split('/')
    o2, n2 = repo.split('/')
    d = graphql('query($o:String!,$n:String!,$s:GitObjectID!,$p:String!,$q:String!){repository(owner:$o,name:$n){object(oid:$s){oid}} '
                'there:repository(owner:$p,name:$q){object(expression:"HEAD:tests-not-there"){... on Blob{text}}}}', o=owner, n=name, s=sha, p=o2, q=n2)
    if not (d.get('repository') or {}).get('object'):
        raise pt.Refused('%s is not on github.com/%s: push it first' % (sha[:12], XSPE))
    text = ((d.get('there') or {}).get('object') or {}).get('text')
    if text is None:
        raise NoAnswer('%s has no file tests-not-there, which says what cannot run on its machines' % repo)
    if PUBLIC_TTL > 0 or SHA_TTL > 0:
        shas = {k: t for k, t in (cache.get('shas') or {}).items() if SHA_TTL > 0 and now - float(t) < SHA_TTL}
        rules_map = dict(cache.get('rules') or {})
        if SHA_TTL > 0:
            shas[sha] = now
        if PUBLIC_TTL > 0:
            rules_map[repo] = [now, text]
        with contextlib.suppress(OSError):
            os.makedirs(os.path.dirname(cpath), exist_ok=True)
            tmp = '%s.%d' % (cpath, os.getpid())
            with open(tmp, 'w') as f:
                json.dump({'shas': shas, 'rules': rules_map}, f)
            os.replace(tmp, cpath)
    return parse_rules(text)


# ---------------------------------------------------------------- the tests

def prop(test, name, other=None):
    return next((p['value'] for p in test.get('properties', []) if p['name'] == name), other)


def sorted_out(tree, rules):
    """({name: test} that ctil alone runs, {name: test} for a build tree, {name: why} that cannot go there) of TREE by RULES"""
    alone, trees, never = {}, {}, {}
    for t in tree.tests():
        n = t['name']
        why = next((w for rx, w in rules if rx.fullmatch(n)), '')
        if why:
            never[n] = why
        elif pt.why_not(t, tree.build, tree.src, tree.search, lanes=CPUS):
            trees[n] = t
        else:
            alone[n] = t
    return alone, trees, never


def machine(tree):
    """the XSPE_MACHINE of TREE"""
    m = re.search(r'^XSPE_MACHINE:[A-Z]+=(.*)$', open(os.path.join(tree.build, 'CMakeCache.txt'), errors='replace').read(), re.M)
    return m[1] if m and m[1] else 'ps3'


# ---------------------------------------------------------------- the list

def ranges(numbers):
    out = []
    for i in numbers:
        if out and out[-1][1] + 1 == i:
            out[-1][1] = i
        else:
            out.append([i, i])
    return out


def deal(names, weights, wide, jobs):
    """NAMES in at most JOBS parts, about PART seconds of work each: the heaviest first, each to the part with the least. A
    WIDE one has a machine to itself while it runs: it counts for all its CPUs"""
    cost = {n: weights.get(n, 10.0) * (CPUS if n in wide else 1) for n in names}
    k = max(1, min(jobs, len(names), math.ceil(sum(cost.values()) / PART)))
    parts, load = [[] for _ in range(k)], [0.0] * k
    for n in sorted(names, key=lambda n: (-cost[n], n)):
        i = load.index(min(load))
        parts[i].append(n)
        load[i] += cost[n]
    return [p for p in parts if p]


def deal_trees(names, tests, weights, jobs):
    """NAMES in at most JOBS parts for build trees, about TREE seconds of one CPU each. TESTS: every test of the tree. Those that share
    the setup of a fixture stay together, and a setup counts with them: it runs in each part that needs it. The gate's fixture
    (xspe_ctest_scope) holds nothing together"""
    setups, up = {}, {n: n for n in tests}
    for n, t in tests.items():
        for f in prop(t, 'FIXTURES_SETUP', []):
            setups.setdefault(f, []).append(n)

    def root(n):
        while up[n] != n:
            up[n] = up[up[n]]
            n = up[n]
        return n

    def needs(n):
        seen, todo = set(), [n]
        while todo:
            x = todo.pop()
            if x not in seen:
                seen.add(x)
                todo += [s for f in prop(tests[x], 'FIXTURES_REQUIRED', []) if f != 'xspe_ctest_scope' for s in setups.get(f, [])]
        return seen
    groups = {}
    for n in names:
        for x in needs(n):
            up[root(x)] = root(n)
    for n in names:
        groups.setdefault(root(n), set()).update(needs(n))
    cost = {k: sum(weights.get(x, 5.0) * min(CPUS, prop(tests[x], 'PROCESSORS', 1)) for x in g) for k, g in groups.items()}
    k = max(1, min(jobs, len(groups), math.ceil(sum(cost.values()) / TREE)))
    parts, load, wanted = [[] for _ in range(k)], [0.0] * k, set(names)
    for g in sorted(groups, key=lambda g: (-cost[g], g)):
        i = load.index(min(load))
        parts[i] += sorted(wanted & groups[g])
        load[i] += cost[g]
    return [p for p in parts if p]


def the_list(tree, tests, names, parts, timeout, trees=()):
    """run-list.py's json for NAMES of TREE, with TREES, the parts of run-tree.py"""
    files, out = {}, {}
    for n in sorted(names):  # in the order of their names the list packs best
        c = tests[n]['command']
        f = pt.cmake_arg(c, 'CTIL_OPTS').lstrip('@')
        opts = [w.replace(tree.src, '@S@') for w in (pt.rsp_words(open(f).read()) if f else [])]
        # its searches are kept nowhere there: the option goes, with the --set before it
        while any(w.startswith('search-cache=') for w in opts):
            i = next(i for i, w in enumerate(opts) if w.startswith('search-cache='))
            del opts[i - 1:i + 1]
        reads = [files.setdefault(p[len(tree.src) + 1:], len(files)) for p in pt.cmake_arg(c, 'INPUT').split(';')]
        want = pt.cmake_arg(c, 'EXPECTED')
        if not want.startswith(tree.src + '/'):
            raise pt.Refused('%s: its golden %s is not in the source tree' % (n, want))
        out[n] = [opts, pt.cmake_arg(c, 'MODE'), ranges(reads), want[len(tree.src) + 1:], pt.cmake_arg(c, 'GOT') or n + '.out',
                  pt.seconds_for(tests[n], timeout, 0.5), pt.wide(tests[n])]
    at = {n: i for i, n in enumerate(out)}
    return json.dumps({'files': list(files), 'tests': out, 'parts': [[at[n] for n in p] for p in parts],
                       'tree': {'timeout': timeout, 'parts': trees}}, separators=(',', ':'))


def leaks(text, tree):
    """the words of this machine that TEXT has: its user, its name, its folders"""
    own = {os.path.expanduser('~'), '/home/', getpass.getuser(), socket.gethostname(), tree.src, tree.build}
    return sorted(w for w in own if len(w) > 2 and w.lower() in text.lower())


def left_out(tree, alone, trees, never, names, timeout):
    """{name: why} of the NAMES that are not sent, so that the others are: NEVER has it (the repository's list, which may have
    changed since a round began), the tree lacks it, or what GitHub would read of it names this machine"""
    out = {}
    for n in names:
        if n in alone:
            try:
                own = leaks(the_list(tree, alone, [n], [], timeout), tree)
                if own:
                    out[n] = 'it names this machine (%s), and the repository is public' % ', '.join(own)
            except pt.Refused as e:
                out[n] = str(e)
        elif n not in trees:
            out[n] = never.get(n, 'the tree has no such test')
    return out


def packed(text):
    return base64.b64encode(lzma.compress(text.encode(), preset=9 | lzma.PRESET_EXTREME)).decode()


# ---------------------------------------------------------------- which ctil GitHub has

def ctil_key(src):
    """what SRC's ctil is made from, as one word: btil's C, ctil's CMake/Lisp/resolute headers, the cmake files that affect
    ctil's build, and each src/ file named by ctil's CMakeLists/host.cmake/grv scripts. Matches xspe-ci's ctil-key.sh"""
    git = lambda *x: subprocess.run(['git', '-C', src, *x], capture_output=True).stdout
    grep = lambda *x: git('grep', *x).decode(errors='replace')
    strip_c = lambda s: '\n'.join(l.split('#', 1)[0] for l in s.splitlines())
    cm = sorted(set(re.findall(r'cmake/[A-Za-z0-9_/.-]+\.(?:cmake|lisp|c)', strip_c(grep(
        '-hE', r'cmake/[A-Za-z0-9_/.-]+\.(cmake|lisp|c)', 'HEAD', '--',
        'tools/ctil/CMakeLists.txt', 'tools/ctil/host.cmake')))))
    grv = [f for f in cm if f.endswith('.lisp')]
    named = sorted(set(re.findall(r'src/[A-Za-z0-9_/.-]+\.(?:lisp|c|h)', grep(
        '-hoE', r'src/[A-Za-z0-9_/.-]+\.(lisp|c|h)', 'HEAD', '--',
        'tools/ctil/CMakeLists.txt', 'tools/ctil/host.cmake', *grv))))
    res = set('tools/ctil/' + x for x in re.findall(r'resolute/[A-Za-z0-9_/.-]+\.(?:h|c|inc)', strip_c(grep(
        '-hE', r'resolute/[A-Za-z0-9_/.-]+\.(h|c|inc)', 'HEAD', '--', 'tools/ctil/CMakeLists.txt'))))
    for h in set(re.findall(r'#include\s+"([A-Za-z0-9_.-]+)"', grep(
            '-hoE', r'#include[[:space:]]+"[A-Za-z0-9_.-]+"', 'HEAD', '--',
            'tools/btil/src', 'tools/ctil/resolute/common/ctilrt.h'))):
        res.add('tools/ctil/resolute/common/' + h)
        res.add('tools/ctil/resolute/vulkan/' + h)
    return hashlib.sha256(git(
        'ls-tree', '-r', 'HEAD', '--',
        'tools/btil',
        'tools/ctil/CMakeLists.txt', 'tools/ctil/host.cmake', 'tools/ctil/host', 'tools/ctil/lisp', 'tools/ctil/src',
        'CMakeLists.txt',
        'cmake/buildmodel.cmake', 'cmake/compilercheck.cmake', 'cmake/costauto.cmake', 'cmake/ctilcache.cmake',
        'cmake/hostcpu.c', 'cmake/hostcpu.cmake', 'cmake/hostisa.cmake', 'cmake/xccid.cmake',
        *cm, *sorted(res), *named)).hexdigest()[:32]


def memory():
    state = os.environ.get('XDG_STATE_HOME') or os.path.expanduser('~/.local/state')
    return os.path.join(state, 'github-tests', 'ctil.json')


def built(repo, key, now=None):
    """has GitHub had REPO's ctil KEY within KEEP days? With NOW, it has it now"""
    path, d = memory(), {}
    with contextlib.suppress(OSError, ValueError):
        d = json.load(open(path))
    if now:
        d = {k: t for k, t in d.items() if now - t < KEEP * 86400}
        d['%s %s' % (repo, key)] = now
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open('%s.%d' % (path, os.getpid()), 'w') as f:
            json.dump(d, f)
        os.replace('%s.%d' % (path, os.getpid()), path)
    return time.time() - d.get('%s %s' % (repo, key), 0) < KEEP * 86400


# ---------------------------------------------------------------- a run there

def times(new=None):
    """{test: seconds} that the tests took there in the runs of this machine. With NEW, those too from now on: a test that is quick here
    with many CPUs may take ten times as long on CPUS"""
    path, d = os.path.join(os.path.dirname(memory()), 'times.json'), {}
    with contextlib.suppress(OSError, ValueError):
        d = json.load(open(path))
    if new:
        d.update({n: round(s, 1) for n, s in new.items() if s > 0})
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open('%s.%d' % (path, os.getpid()), 'w') as f:
            json.dump(d, f)
        os.replace('%s.%d' % (path, os.getpid()), path)
    return d


def keep_fresh(repo):
    """asks for main's kept build (REPO's tree.yml) when the last is OLD: what is due each hour GitHub starts only a few times a day"""
    try:
        d = json.loads(gh('api', 'repos/%s/actions/workflows/tree.yml/runs?branch=main&per_page=1' % repo, tries=1))['workflow_runs']
        began = datetime.datetime.fromisoformat(d[0]['created_at'].replace('Z', '+00:00')).timestamp() if d else 0
        if time.time() - began > OLD * 3600:
            gh('workflow', 'run', 'tree.yml', '--repo', repo, '-f', 'tag=main, for the next rounds', tries=1)
            print("github: main's kept build %s; asked for a new one, for the next rounds" % (
                'was begun %.0f h ago' % ((time.time() - began) / 3600) if d else 'was never made'), flush=True)
    except (Later, NoAnswer, ValueError, LookupError) as e:
        print("github: whether main's kept build is old is not known, and none was asked for (%s)" % e, flush=True)


def landing_in_line(repo):
    """the title of a landing's check (REPO's machines.yml, tag "land N ...") that has not all of its parts under way yet, or None.
    Its first part makes ctil and the others are named only then: fewer than two parts is a check that still wants machines"""
    d = json.loads(gh('api', 'repos/%s/actions/workflows/machines.yml/runs?per_page=5' % repo, tries=1))['workflow_runs']
    for r in d:
        if r['status'] == 'completed' or '(land ' not in r['display_title']:
            continue
        state, _, jobs = look(r['html_url'])
        parts = [s for n, (s, _) in jobs.items() if n.startswith('machines')]
        if state != 'completed' and (len(parts) < 2 or any(s not in ('in_progress', 'completed') for s in parts)):
            return r['display_title']
    return None


def make_way(repo):
    """a round starts behind a landing's check that waits for machines: GitHub gives 20 at once to all of us, in no order of ours. On
    2026-12-29 a train of nine pull requests had its last part 17 minutes after it asked, behind plan searches and test rounds"""
    began, said = time.time(), None
    while WAY > 0:
        try:
            title = landing_in_line(repo)
        except Later:  # no request is taken now: the round could not start either
            raise
        except (NoAnswer, ValueError, LookupError) as e:
            print('github: whether a landing waits for machines is not known, and the round goes (%s)' % e, flush=True)
            return
        waited = time.time() - began
        if not title:
            if said:
                print('github: the landing has its machines after %.0f s, the round goes' % waited, flush=True)
            return
        if waited >= WAY:
            print('github: %s still waits after %.0f s (GITHUB_TESTS_WAY=%.0f): the round goes all the same' % (title, waited, WAY), flush=True)
            return
        if title != said:
            print('github: %s waits for machines and goes first' % title, flush=True)
            said = title
        time.sleep(LOOK)


def parse_suite(suite, url):
    if not suite:
        raise NoAnswer('GitHub knows no run at %s' % url)
    return suite['status'].lower(), (suite['conclusion'] or '').lower(), {
        n['name']: (n['status'].lower(), (n['conclusion'] or '').lower()) for n in suite['checkRuns']['nodes']}


def look(url):
    """(status, conclusion, {job: (status, conclusion)}) of the run at URL"""
    d = graphql('query($u:URI!){resource(url:$u){... on WorkflowRun{checkSuite{status conclusion '
                'checkRuns(first:40){nodes{name status conclusion}}}}}}', u=url)
    return parse_suite((d.get('resource') or {}).get('checkSuite'), url)


def look_many(urls):
    """fetch (status, conclusion, jobs) for multiple run URLs in a single GraphQL query"""
    if len(urls) == 1:
        return {urls[0]: look(urls[0])}
    params = ','.join('$u%d:URI!' % i for i in range(len(urls)))
    body = ' '.join(
        'r%d:resource(url:$u%d){... on WorkflowRun{checkSuite{status conclusion '
        'checkRuns(first:40){nodes{name status conclusion}}}}}' % (i, i)
        for i in range(len(urls))
    )
    vals = {'u%d' % i: u for i, u in enumerate(urls)}
    d = graphql('query(%s){%s}' % (params, body), **vals)
    out = {}
    for i, u in enumerate(urls):
        suite = (d.get('r%d' % i) or {}).get('checkSuite')
        if suite:
            out[u] = parse_suite(suite, u)
    return out


def _pid_alive(pid):
    try:
        os.kill(int(pid), 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except (OSError, TypeError, ValueError):
        return False


@contextlib.contextmanager
def watch_state():
    path = os.path.join(os.path.dirname(memory()), 'watch.json')
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path + '.lock', 'a+') as lf:
        fcntl.flock(lf, fcntl.LOCK_EX)
        d = {'active': {}, 'cache': {}}
        with contextlib.suppress(OSError, ValueError):
            got = json.load(open(path))
            if isinstance(got, dict):
                d = {'active': dict(got.get('active') or {}), 'cache': dict(got.get('cache') or {})}
        now = time.time()
        d['active'] = {u: v for u, v in d['active'].items() if _pid_alive(v.get('pid')) and now - float(v.get('at', 0)) < 21600}
        d['cache'] = {u: v for u, v in d['cache'].items() if now - float(v.get('at', 0)) < 3600}
        yield d
        tmp = '%s.%d' % (path, os.getpid())
        with open(tmp, 'w') as f:
            json.dump(d, f)
        os.replace(tmp, path)


def look_shared(url, max_age, min_at=0.0):
    """look up URL using a shared multi-slot batched GraphQL state cache"""
    now = time.time()
    with watch_state() as d:
        cached = d['cache'].get(url)
        cat = float(cached.get('at', 0)) if cached else 0.0
        if cached and cat >= min_at and now - cat < max_age:
            return cached['status'], cached['conclusion'], {k: tuple(v) for k, v in cached['jobs'].items()}
        urls = sorted(set(d['active']) | {url})[:15]
    fetched = look_many(urls)
    now = time.time()
    with watch_state() as d:
        for u, (st, conc, jobs) in fetched.items():
            d['cache'][u] = {'at': now, 'status': st, 'conclusion': conc, 'jobs': {k: list(v) for k, v in jobs.items()}}
    if url not in fetched:
        raise NoAnswer('GitHub knows no run at %s' % url)
    return fetched[url]


def poll_interval(poll_idx):
    """progressive polling interval: LOOK (30s) -> 1.5*LOOK (45s) -> 2*LOOK (60s)"""
    if poll_idx <= 3:
        return LOOK
    if poll_idx <= 7:
        return 1.5 * LOOK
    return 2.0 * LOOK


def wait(url, limit, said=lambda jobs: None, initial_wait=None):
    """the conclusion of the run at URL, looked at with INITIAL_WAIT then progressive backoff (30 -> 45 -> 60s),
    batched across concurrent github-tests.py runs; or what SAID answers to a look, when that is something;
    NoAnswer after LIMIT seconds or ten looks without one"""
    started = time.time()
    end, lost, poll_idx = started + limit, 0, 0
    first_sleep = LOOK if initial_wait is None else max(0.0, float(initial_wait))
    with contextlib.suppress(OSError):
        with watch_state() as d:
            d['active'][url] = {'pid': os.getpid(), 'at': started}
    try:
        while time.time() < end:
            poll_idx += 1
            step = first_sleep if poll_idx == 1 else poll_interval(poll_idx - 1)
            rem = end - time.time()
            if rem <= 0:
                break
            time.sleep(min(step, rem))
            try:
                max_age = max(0.0, min(LOOK, step) * 0.8)
                status, conclusion, jobs = look_shared(url, max_age, min_at=started)
                lost = 0
            except (NoAnswer, ValueError, KeyError) as e:
                lost += 1
                if lost >= 10:
                    raise NoAnswer('ten looks without an answer; last: %s' % e)
                continue
            enough = said(jobs)
            if status == 'completed' or enough:
                return conclusion or enough
    finally:
        with contextlib.suppress(OSError):
            with watch_state() as d:
                if (d['active'].get(url) or {}).get('pid') == os.getpid():
                    d['active'].pop(url, None)
    raise NoAnswer('%s is not through after %d s' % (url, limit))


def cmd_watch(a):
    try:
        c = wait(a.url, a.limit)
    except NoAnswer as e:
        print('github-tests: %s' % e, file=sys.stderr)
        return 9
    print('completed %s' % c)
    return 0 if c == 'success' else 1


def cmd_probe(a):
    print('load 0\nrun 0\nncpu %d' % (a.jobs * CPUS))
    return 0


def cmd_list(a):
    tree = pt.Tree(a.build)
    alone, trees, never = sorted_out(tree, public(tree.commit(), a.repo))
    for n in sorted(never):
        print('@@NOT %s %s' % (n, never[n]))
    print('github: %s is public, %d tests with ctil alone, %d in a build tree, %d cannot go there' % (
        tree.commit()[:10], len(alone), len(trees), len(never)))
    print('@@NAMES')
    print('\n'.join(sorted([*alone, *trees])))
    return 0


def cmd_run(a):
    with contextlib.suppress(FileNotFoundError):  # the last batch's results are not this one's
        os.unlink(os.path.join(a.out, 'github.xml'))
    shutil.rmtree(os.path.join(a.out, 'got'), ignore_errors=True)
    tree, began = pt.Tree(a.build), time.time()
    sha = tree.commit()
    alone, trees, never = sorted_out(tree, public(sha, a.repo))
    tests = {**alone, **trees}
    out = left_out(tree, alone, trees, never, a.names, a.timeout)
    for n in sorted(out):
        print('github: %s is left out: %s' % (n, out[n]))
    results, took = {n: ('notrun', 0.0, why) for n, why in out.items()}, {}
    os.makedirs(a.out, exist_ok=True)
    if len(results) == len(set(a.names)):
        with open(os.path.join(a.out, 'github.xml'), 'w') as f:
            f.write(pt.junit(results))
        print('0 passed, 0 did not, %d did not run: nothing was sent' % len(results))
        return 1
    weights = {**(json.load(open(a.weights)) if a.weights else {}), **times()}
    first, second = [n for n in a.names if n in alone and n not in out], [n for n in a.names if n in trees]
    parts = deal(first, weights, {n for n in first if pt.wide(tests[n])}, a.jobs) if first else []
    in_trees = deal_trees(second, {t['name']: t for t in tree.tests()}, weights, a.jobs) if second else []
    text = the_list(tree, tests, first, parts, a.timeout, in_trees)
    own = leaks(text, tree)
    if own:
        raise pt.Refused('the list names this machine (%s), and the repository is public: nothing sent' % ', '.join(own))
    word, key = packed(text), ctil_key(tree.src)
    if len(word) > LIMIT:
        raise pt.Refused('the list of %d tests is %d letters packed, over the %d that a workflow takes: fewer at once' % (
            len(first) + len(second), len(word), LIMIT))
    make_way(a.repo)
    kept = built(a.repo, key)
    said = gh('workflow', 'run', 'tests.yml', '--repo', a.repo, '--json', tries=1, data=json.dumps({
        'sha': sha, 'list': word, 'parts': json.dumps(list(range(len(parts)))), 'trees': json.dumps(list(range(len(in_trees)))),
        'machine': machine(tree), 'ctil': 'kept' if kept else 'build',
        'tag': 'shared-test, %d tests' % (len(first) + len(second))}))
    m = re.search(r'https://github\.com/\S+/actions/runs/(\d+)', said)
    if not m:
        raise NoAnswer('gh started a run and did not say which: %s' % said.strip()[-200:])
    print('github: %d tests with ctil alone in %d parts, ctil %s; %d in a build tree in %d parts: %s' % (
        len(first), len(parts), 'kept there' if kept else 'to be built', len(second), len(in_trees), m[0]), flush=True)
    if second:
        keep_fresh(a.repo)
    last = ['']

    def progress(jobs):
        done = [n for n, (s, c) in jobs.items() if n.startswith(('part', 'tree')) and s == 'completed' and c != 'skipped']
        line = '%d of %d parts done%s' % (len(done), len(parts) + len(in_trees), '; '.join([''] + ['%s: %s' % (n, c) for n, (s, c) in jobs.items()
                                                                               if s == 'completed' and c not in ('success', 'skipped')]))
        if line != last[0]:
            print('%4.0f s  %s' % (time.time() - began, line), flush=True)
            print('@@LANES %d' % (CPUS * (len(parts) + len(in_trees) - len(done))), flush=True)
            last[0] = line
        return 'every part is done' if len(done) == len(parts) + len(in_trees) else ''
    # Smart initial wait scaled by LOOK (default 30s -> 60s kept / 120s ctil-build / 180s tree)
    initial_wait = (6 if in_trees else 2 if kept else 4) * LOOK
    def called_off(signum, frame):  # a run called off is cancelled there, and never sent again
        signal.signal(signum, signal.SIG_IGN)
        try:
            gh('run', 'cancel', m[1], '--repo', a.repo, timeout=8, tries=1)
            print('github: stopped, %s cancelled' % m[0], flush=True)
        except (Later, NoAnswer) as e:
            print('github: stopped, and %s was not cancelled: %s' % (m[0], e), flush=True)
        sys.exit(143)
    before = signal.signal(signal.SIGTERM, called_off)
    conclusion = wait(m[0], a.timeout + (9000 if in_trees else 1800), progress, initial_wait=initial_wait)
    signal.signal(signal.SIGTERM, before)
    with tempfile.TemporaryDirectory() as tmp:
        try:
            while True:
                try:
                    # each part's own: the workflow's last job, which puts them into one, may wait minutes for a machine
                    gh('run', 'download', m[1], '--repo', a.repo, '-p', 'part-*', '-D', tmp, timeout=180)
                    break
                except Later as e:  # they ran: their results are worth the wait
                    print('%s; the results are ready there' % e, flush=True)
                    time.sleep(max(1, e.at - time.time()))
        except NoAnswer as e:
            raise NoAnswer('%s ended (%s) with no results: %s' % (m[0], conclusion, e))
        for f in sorted(os.path.join(at, x) for at, _, fs in os.walk(tmp) for x in fs):
            d = json.load(open(f))
            print('%s: %d tests on %d CPUs, %s' % (os.path.basename(f)[:-5], len(d['tests']), d['cpus'], d['cpu']))
            took.update(d.get('setups') or {})
            for n, (st, secs, words, output) in d['tests'].items():
                if n not in tests or st not in ('pass', 'fail', 'timeout', 'skip'):
                    raise NoAnswer('%s: a result that is none: %s %s' % (f, n, st))
                results[n] = ('notrun' if st == 'skip' else st, secs, words)
                took[n] = secs
                if output:
                    os.makedirs(os.path.join(a.out, 'got'), exist_ok=True)
                    with open(os.path.join(a.out, 'got', n + '.github'), 'w') as g:
                        g.write(output)
    with open(os.path.join(a.out, 'github.xml'), 'w') as f:
        f.write(pt.junit(results))
    if took:
        built(a.repo, key, time.time())
        times(took)
    gone = [n for n in a.names if n not in results]
    bad = sorted(n for n, r in results.items() if r[0] != 'pass')
    idle = [n for n in bad if results[n][0] == 'notrun']
    print('%d passed, %d did not%s%s; %.0f s from the request' % (
        len(results) - len(bad), len(bad) - len(idle), ''.join([': ' * (len(bad) > len(idle)), ' '.join(n for n in bad if n not in idle)]),
        ', %d did not run: %s' % (len(idle), ' '.join(idle)) if idle else '', time.time() - began))
    if gone:
        raise NoAnswer('%d of %d tests have no result (%s): %s' % (len(gone), len(a.names), conclusion, m[0]))
    return 1 if bad else 0


def main(argv):
    ap = argparse.ArgumentParser(prog='github-tests.py', description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest='cmd', required=True)

    def add(name, *opts):
        p = sub.add_parser(name)
        for o, kw in opts:
            p.add_argument(o, **kw)
    build, jobs = ('--build', dict(required=True)), ('--jobs', dict(type=int, default=10))
    repo = ('--repo', dict(required=True, help='the public repository of the workflows, OWNER/NAME'))
    add('probe', jobs)
    add('list', build, repo)
    add('prepare', build, repo)
    add('run', build, repo, jobs, ('--out', dict(required=True)), ('--timeout', dict(type=int, default=1800)),
        ('--weights', dict(default='', help='a json of past seconds: {test: seconds}')), ('names', dict(nargs='+')))
    add('watch', ('url', dict()), ('--limit', dict(type=int, default=3600)))
    a = ap.parse_args(argv)
    try:
        return {'probe': cmd_probe, 'list': cmd_list, 'prepare': cmd_list, 'run': cmd_run, 'watch': cmd_watch}[a.cmd](a)
    except pt.Refused as e:
        print('github-tests: refused: %s' % e, file=sys.stderr)
        return 2
    except Later as e:
        print('github-tests: %s' % e, file=sys.stderr, flush=True)
        print('@@LATER %d' % math.ceil(e.at))
        return 4
    except (NoAnswer, OSError, ValueError) as e:
        print('github-tests: %s' % e, file=sys.stderr)
        return 3


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
