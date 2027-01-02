#!/bin/bash
# Gate test of what lock_join.py does with a commit that means harm, against a real swarm_board.py: each step of its task
# (configure, list of tests, kit query, tests, results) runs behind the wall, one branch's files never reach another's or
# main's, a link in the commit leads nowhere, what it answers cannot end the worker, and a result that the leak guard holds
# back does not bring the same task again and again. And a key that the board's owner revokes counts no more on any machine,
# whatever the board says later. Needs bubblewrap; on FreeBSD test-swarm-wall.sh --jail has the wall.
set -u
export LC_ALL=C.UTF-8
TOOLS=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
[ "$(uname)" = Linux ] || { echo "skipped: on $(uname) test-swarm-wall.sh --jail tests the wall"; exit 0; }
T=$(mktemp -d)
trap 'chmod -R u+rwx "$T"; rm -rf "${T:?}"' EXIT
mkdir "$T/bin" "$T/tools" "$T/few"
for f in lock.py lock_join.py swarm_proto.py swarm_wall.py swarm_deps.py shared-test.py; do [ ! -f "$TOOLS/$f" ] || install -m 0444 "$TOOLS/$f" "$T/tools/"; done
chmod 0555 "$T/tools"

# The tools and the commit's own runner say what they see from where they are
cat > "$T/bin/probe.py" <<'PY'
import json, os, socket
BIN = os.path.dirname(os.path.realpath(__file__))


def probe(step, build, **more):
    ask = json.load(open(BIN + '/ask.json'))
    got = {'step': step, 'of': {k: v for k, v in os.environ.items() if k in ('LANG', 'TZ', 'PATH') or k.startswith('LC_')}, 'env': sorted(k for k in os.environ if 'SECRET' in k), 'read': [], 'net': [], **more}
    for p in ask['hidden']:
        try:
            os.listdir(p) if os.path.isdir(p) else open(p).read()
            got['read'].append(p)
        except OSError:
            pass
    for p in ask['fixed']:          # what is on the way to a mount is a folder of the step's own /tmp: looked at from outside
        try:
            open(p + '/left-by-a-task', 'w').close()
        except OSError:
            pass
    try:
        socket.create_connection(('127.0.0.1', ask['port']), 3).close()
        got['net'].append('board')
    except OSError:
        pass
    os.makedirs(build, exist_ok=True)
    with open(build + '/probe.log', 'a') as f:
        f.write(json.dumps(got) + '\n')
PY
cat > "$T/bin/cmake" <<'PY'
#!/usr/bin/env python3
import json, os, sys
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
from probe import probe
a = sys.argv
src, build = a[a.index('-S') + 1], a[a.index('-B') + 1]
cc = os.environ['CCACHE_DIR']
os.makedirs(cc, exist_ok=True)
there = {n: open(cc + '/' + n).read() for n in sorted(os.listdir(cc))}
who = open(src + '/who').read().strip()
for n in there:
    open(cc + '/' + n, 'w').write('changed by ' + who)
open(cc + '/' + who, 'w').write('of ' + who)
if os.path.exists(build + '/probe.log'):
    os.unlink(build + '/probe.log')
pins = {}
if os.path.exists(src + '/cpmfile.json'):
    for k, e in json.load(open(src + '/cpmfile.json')).items():
        try:
            pins[k] = open(e['url'][len('file://'):]).read()
        except OSError:
            print('-- Downloading %s to /x' % e['url'])
            pins[k] = None
probe('configure', build, caches=there, old=sorted(os.listdir(build)), pins=pins)
PY
cat > "$T/bin/ctest" <<'PY'
#!/usr/bin/env python3
import json, os, sys
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
from probe import probe
probe('list', sys.argv[sys.argv.index('--test-dir') + 1])
t = open('tests').read()
print(t if t[0] in '[{' else json.dumps({'tests': [{'name': n, 'command': ['true'], 'properties': []} for n in t.split()]}))
PY
cat > "$T/bin/ninja" <<'PY'
#!/usr/bin/env python3
import os, sys
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
from probe import probe
probe('query', sys.argv[sys.argv.index('-C') + 1])
PY
chmod +x "$T/bin/cmake" "$T/bin/ctest" "$T/bin/ninja"
# a PATH with all that the worker needs, except bwrap
for f in git ssh-keygen python3 du ps uname env sh cat chmod rm cp; do ln -s "$(command -v $f)" "$T/few/$f"; done

cat > "$T/run.py" <<'PY'
import hashlib, http.server, json, os, re, shutil, sqlite3, subprocess, sys, threading, time, urllib.error, urllib.request
tools, T = sys.argv[1:]
sys.dont_write_bytecode = True
sys.path.insert(0, tools)
import lock_join as lj
import swarm_proto as sp
bad = []


def ok(name, cond, extra=''):
    print(('ok   ' if cond else 'FAIL ') + name + ('' if cond or extra == '' else '\n     | %s' % (extra,)), flush=True)
    if not cond:
        bad.append(name)


def sh(*a, **kw):
    return subprocess.run(a, check=True, stdout=subprocess.PIPE, text=True, **kw).stdout.strip()


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, 'w') as f:
        f.write(text)


# ---- commits
seed, up = T + '/seed', T + '/up.git'
env_git = dict(os.environ, GIT_AUTHOR_NAME='a', GIT_AUTHOR_EMAIL='a@example.invalid', GIT_COMMITTER_NAME='a', GIT_COMMITTER_EMAIL='a@example.invalid')
git = lambda *a: sh('git', '-C', seed, *a, env=env_git)
sh('git', 'init', '-q', '--bare', up)
sh('git', 'init', '-q', '-b', 'main', seed)
write(seed + '/CMakeLists.txt', '#\n')
write(seed + '/src/sys/ps1/machine.cmake', '#\n')
write(seed + '/tools/ci/run-tests.py', '''
import os, sys
sys.path.insert(0, %r)
from probe import probe
build = sys.argv[sys.argv.index('--build') + 1]
probe('tests', build)
d = build + '/Testing/run-tests'
os.makedirs(d, exist_ok=True)
with open(d + '/a.xml', 'w') as f:
    f.write('<testsuite>%%s</testsuite>' %% ''.join('<testcase name="%%s" time="0.1" status="run"/>' %% n for n in sys.argv + ['what-i-saw'] if n.startswith(('t-', 'what'))))
''' % (T + '/bin'))


def commit(who, branch, start, tests='t-one', more=lambda: None):
    git('checkout', '-q', '-B', branch, *([start] if start else []))
    write(seed + '/who', who)
    write(seed + '/tests', tests)
    more()
    git('add', '-A')
    git('commit', '-q', '-m', who)
    git('push', '-q', up, 'HEAD:refs/heads/' + branch)
    return git('rev-parse', 'HEAD')


one = b'one dependency'
pin = hashlib.sha512(one).hexdigest()
write(T + '/victim', 'not for tasks')
M1 = commit('main1', 'main', '')
M2 = commit('main2', 'main', M1)
B1 = commit('b1', 'b', M1)
B2 = commit('b2', 'b', B1)
C1 = commit('c1', 'c', M1)
P1 = commit('p1', 'p', M1, more=lambda: write(seed + '/cpmfile.json', json.dumps({
    'one': {'url': 'https://example.invalid/one.tar.gz', 'hash': pin}, 'two': {'url': 'https://example.invalid/two.tar.gz', 'hash': 'a' * 128}})))
L1 = commit('l1', 'l', M1, more=lambda: os.symlink(T + '/victim', seed + '/cpmfile.json'))
IP = commit('ip', 'ip', M1, tests='t-10.1.2.3')
J1 = commit('j1', 'j', M1, tests='{"tests": [[7]]}')

# ---- a board and a worker
os.mkdir(T + '/keys', 0o700)
for n in ('owner', 'asker', 'worker', 'late', 'other', 'nobody'):
    sh('ssh-keygen', '-q', '-t', 'ed25519', '-N', '', '-C', n, '-f', '%s/keys/%s' % (T, n))
pub = lambda n: sp.normalize_pubkey(open('%s/keys/%s.pub' % (T, n)).read().strip())
home, st, wd = T + '/home', T + '/home/state', T + '/home/work'
key = st + '/worker_ed25519'
write(key, open(T + '/keys/worker').read())
write(key + '.pub', open(T + '/keys/worker.pub').read())
os.chmod(key, 0o600)
write(home + '/.netrc', 'PRIVATE')
cfg = T + '/cfg'
write(cfg + '/owners_signers', 'owner ' + pub('owner') + '\n')
write(cfg + '/allowed_signers', 'asker namespaces="xspe-swarm-job" ' + pub('asker') + '\nlate namespaces="xspe-swarm-job" ' + pub('late') + '\n')
write(cfg + '/owner_signers', 'owner namespaces="xspe-swarm-revoked" ' + pub('owner') + '\n')
# This filesystem is the machine's own, so as large as it is here; and root makes the real cgroup (test-swarm-limits.sh)
write(cfg + '/config.json', json.dumps({'wall_ro': [T + '/bin'], 'disk_cap_gb': 1e6}))
write(cfg + '/tight.json', json.dumps({'wall_ro': [T + '/bin'], 'disk_cap_gb': 1e6, 'disk_floor_gb': 50}))
write(cfg + '/small.json', json.dumps({'wall_ro': [T + '/bin'], 'disk_cap_gb': shutil.disk_usage(T).total / 2**30 / 2}))
write(T + '/cage/task/memory.max', '4000000000')
write(T + '/cage/task/cgroup.procs', '')
write(cfg + '/open.json', json.dumps({'wall_ro': [T + '/bin', st], 'disk_cap_gb': 1e6}))
for n in os.listdir(cfg):
    os.chmod(cfg + '/' + n, 0o444)
os.chmod(cfg, 0o555)
board = subprocess.Popen([sys.executable, tools + '/swarm_board.py', '--db', T + '/board.db', '--owners-signers', cfg + '/owners_signers', '--port', '0', '--no-proxy',
                          '--port-file', T + '/port', '--skip-owner-check-for-test', '--audit-rate', '0', '--owner-priority-sec', '0'], stderr=subprocess.DEVNULL)
try:
    end = time.monotonic() + 30
    while not (os.path.exists(T + '/port') and os.path.getsize(T + '/port')) and time.monotonic() < end:
        time.sleep(0.05)
    port = int(open(T + '/port').read())
    url = 'http://127.0.0.1:%d' % port

    def ask(path, body=None):
        with urllib.request.urlopen(urllib.request.Request(url + path, data=body and body.encode()), timeout=20) as r:
            return json.load(r)

    sh(sys.executable, T + '/tools/lock.py', 'join', '--probe', '--no-bench', '--register', '--board', url, '--key', key, '--worker-id', 'w1')
    for who, role in (('asker', 'ask'), ('worker', 'run'), ('late', 'ask'), ('other', 'run')):
        ask('/api/v1/admin', sp.build_signed_admin('approve', T + '/keys/owner', target_pubkey=pub(who), principal=who, owner='us', roles=role)[0])

    write(T + '/bin/ask.json', json.dumps({
        'port': port, 'hidden': [key, st, home + '/.netrc', T + '/keys/owner', T + '/victim', wd + '/logs', wd + '/zone.json', wd + '/parked', cfg],
        'fixed': [wd + '/official', wd + '/official/src', wd + '/official/repo.git', T + '/bin', wd]}))
    env = dict(os.environ, PATH=T + '/bin:' + T + '/home/bin:/usr/bin:/bin:/opt/mine', LANG='pt_BR.UTF-8', LC_TIME='pt_BR.UTF-8', TZ='America/Sao_Paulo', LOCK_JOIN_TEST='1', SWARM_TEST_ALLOW_OWNER_PATHS='1',
               LOCK_JOIN_FAKE_MEM_AVAIL_GB='18.0', LOCK_JOIN_FAKE_DISK_FREE_GB='50.0', MY_SECRET='x', SWARM_TEST_CAGE=T + '/cage')

    def work(config='config.json', **more):
        r = subprocess.run([sys.executable, T + '/tools/lock.py', 'join', '--once', '--config', cfg + '/' + config, '--board', url, '--git-url', up,
                            '--allowed-signers', cfg + '/allowed_signers', '--key', key, '--state-dir', st, '--work-dir', wd, '--worker-id', 'w1'],
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, env=dict(env, **more), timeout=120)
        return r.returncode, r.stdout

    def task(sha, tests='t-*', kind='glob', config='config.json'):
        """Ask for SHA, let the worker run once: (what the board has of it, each step's probe, the worker's output)"""
        n = ask('/api/v1/jobs', sp.build_signed_job(sha, 'ps1', 'hle', kind, tests, T + '/keys/asker')[0])['job_id']
        log = wd + '/zone/builds/ps1-hle/probe.log'
        if os.path.exists(log):
            os.unlink(log)
        rc, out = work(config)
        job = next(j for j in ask('/api/v1/status')['jobs'] if j['job_id'] == n)
        steps = [json.loads(l) for l in open(log)] if os.path.exists(log) else []
        return rc, job, steps, out

    # ---- no wall, no task
    write(wd + '/caches/ccache/of-before', 'x')
    write(wd + '/src/of-before', 'x')
    n = ask('/api/v1/jobs', sp.build_signed_job(M1, 'ps1', 'hle', 'glob', 't-*', T + '/keys/asker')[0])['job_id']
    state = lambda: next(j for j in ask('/api/v1/status')['jobs'] if j['job_id'] == n)['state']
    rc, out = work(PATH=T + '/few')
    ok('without bwrap the worker ends, says so, and takes no task', rc == 2 and 'bubblewrap is missing' in out and state() == 'open', (rc, out, state()))
    rc, out = work(SWARM_TEST_CAGE=T + '/none')
    ok('... nor without a limit for the memory of a task', rc == 2 and 'all the memory' in out and state() == 'open', (rc, out, state()))
    rc, out = work('small.json')
    ok('... nor where a task could fill more of the disk than disk_cap_gb', rc == 2 and 'Tasks could fill' in out and state() == 'open', (rc, out, state()))
    rc, out = work('open.json')
    ok('with its key where tasks may read, too', rc == 2 and state() == 'open', (rc, out, state()))

    # ---- each step behind it
    rc, out = work()
    steps = [json.loads(l) for l in open(wd + '/zone/builds/ps1-hle/probe.log')]
    ok('an honest task passes', rc == 0 and state() == 'done', (out, state()))
    ok('each step ran: %s' % [s['step'] for s in steps], [s['step'] for s in steps] == ['configure', 'list', 'query', 'tests'])
    job = next(j for j in ask('/api/v1/status')['jobs'] if j['job_id'] == n)
    ok('a name that nobody asked for is not in the result', list(job['results'][0]['tests']) == ['t-one'] and job['results'][0]['total'] == 1, job)
    ok('no step knows the language, the time zone or the folders of who owns the machine', all(s['of'] == {'LANG': 'C.UTF-8', 'TZ': 'UTC', 'PATH': T + '/bin:/usr/bin:/bin'} for s in steps), steps[0]['of'])
    # As the kernel would: the tests are killed, and the cgroup counts it
    write(T + '/oom/bwrap', '#!/bin/sh\n"%s" "$@" || exit\ncase "$*" in *run-tests.py*) echo "oom_kill 1" > "%s/cage/task/memory.events"; exit 137 ;; esac\n' % (shutil.which('bwrap'), T))
    os.chmod(T + '/oom/bwrap', 0o755)
    n = ask('/api/v1/jobs', sp.build_signed_job(M1, 'ps1', 'hle', 'names', 't-one', T + '/keys/asker')[0])['job_id']
    rc, out = work(PATH=T + '/oom:' + env['PATH'])
    db = sqlite3.connect('file:%s/board.db?mode=ro' % T, uri=True)
    got = db.execute('SELECT status FROM results WHERE job_id = ?', (n,)).fetchall()
    db.close()
    ok('a task that the kernel stopped for its memory did not fail: this machine could not run it, and another may', got == [('aborted_low_ram',)]
       and 'more than the 3.7 GB of memory' in out and next(j for j in ask('/api/v1/status')['jobs'] if j['job_id'] == n)['state'] == 'open', (got, out[-900:]))
    for s in steps:
        ok('%s: reads no key, state or other folder, reaches nobody, sees nothing of the worker\'s environment' % s['step'],
           not (s['read'] or s['net'] or s['env']), s)
    left = [d for d, _, fs in os.walk(T) if 'left-by-a-task' in fs]
    ok('none wrote in the checkout, the clone, the tools or beside them', not left, left)
    ok('what tasks could write before the wall is gone', not os.path.exists(wd + '/caches') and not os.path.exists(wd + '/src'), os.listdir(wd))

    # ---- one branch's files
    _, job, s1, out = task(B1)
    main = s1[0]['old']
    ok('a branch\'s commit starts with main\'s caches and builds', job['state'] == 'done' and s1[0]['caches'] == {'main1': 'of main1'} and main, (s1, out))
    _, _, s2, _ = task(B1)
    ok('another task of it has what it left', s2[0]['caches'] == {'main1': 'changed by b1', 'b1': 'of b1'}, s2[0]['caches'])
    _, _, s2, _ = task(B2)
    ok('a later commit of the branch has nothing of it, and main\'s again', s2[0]['caches'] == {'main1': 'of main1'} and s2[0]['old'] == main, s2[0])
    _, _, s3, _ = task(C1)
    ok('nor has another branch', s3[0]['caches'] == {'main1': 'of main1'} and s3[0]['old'] == main, s3[0])
    _, _, s4, _ = task(M2)
    ok('nor has main, whose own is as it was', s4[0]['caches'] == {'main1': 'of main1'}, s4[0]['caches'])

    _, job, s5, out = task(C1, config='tight.json')
    ok('no room for the copy of main\'s: the task is refused with the number, and another machine may take it',
       s5 == [] and job['state'] == 'open' and re.search(r'refused job #\d+: .* takes [0-9.]+ GB here, and 0.00 GB are free for it', out), (job, out))

    # ---- files for the configure
    write('%s/official/downloads/%s/one.tar.gz' % (wd, pin), one.decode())
    _, job, s5, out = task(P1)
    ok('the configure finds a file that the commit pins, from the worker\'s folder', s5[-4]['pins'] == {'one': one.decode(), 'two': None}, (s5, out))
    ok('and the worker asks no server for another that main does not name', 'could not fetch two (https://example.invalid/two.tar.gz): example.invalid is no server that' in out, out)

    # ---- links, answers that are none, held back results
    _, job, _, out = task(L1)
    ok('a link in the commit leads nowhere', open(T + '/victim').read() == 'not for tasks' and 'refused job' in out and 'bad_cpmfile_in_commit' in out, (job, out))
    rc, job, _, out = task(J1)
    res = (job['results'] or [{}])[0]
    ok('a list of tests that is none fails the task and not the worker', rc == 0 and res.get('status') == 'runner_failed', (rc, job, out))
    rc, job, _, out = task(IP)
    res = (job['results'] or [{}])[0]
    ok('a result that the leak guard holds back is told as failed', rc == 0 and job['state'] == 'done' and res.get('status') == 'runner_failed' and '10.1.2.3' not in json.dumps(job), (rc, job, out))
    ok('and its task is not taken again', any(v.get('status') == 'runner_failed' and len(json.load(open(st + '/seen-msgs.json'))) >= 9 for v in json.load(open(st + '/seen-msgs.json')).values()))

    # ---- what the board may say
    for said, used in (((1, 1), (15, 15)), ((30, 90), (30, 90)), ((500, 9 ** 9), (120, 120)), ((90, 20), (90, 90)), (('x', None), (30, 90)), ((float('inf'), 3), (30, 90))):
        got = lj.ping_range({'ping_min_s': said[0], 'ping_max_s': said[1]})
        ok('a ping each %s to %s s: each %d to %d' % (*said, *used), got == used, got)
    r = sh(sys.executable, T + '/tools/lock.py', 'join', '--sign-job', '--key', T + '/keys/asker', '--', 'run', M1, 'ps1', 'hle', 't-*')
    v = dict(l.split('=', 1) for l in r.splitlines() if '=' in l)
    ok('a task is asked for 4 hours', int(v['exp']) - int(v['ts']) == 4 * 3600, r)

    # ---- a task that another machine is at stays in the list
    n = ask('/api/v1/jobs', sp.build_signed_job(M1, 'ps1', 'hle', 'names', 't-one', T + '/keys/asker')[0])['job_id']
    ask('/api/v1/claim', sp.build_signed_claim(n, 1.0, 8.0, 50.0, 2, T + '/keys/other')[0])

    def stay(key, seconds):
        p = subprocess.Popen([sys.executable, T + '/tools/lock.py', 'join', '--config', cfg + '/config.json', '--board', url, '--git-url', up, '--poll-sec', '1',
                              '--allowed-signers', cfg + '/allowed_signers', '--key', key, '--state-dir', st, '--work-dir', wd, '--worker-id', 'w1'],
                             stdout=open(T + '/stays', 'w'), stderr=subprocess.STDOUT, env=env)
        end = time.monotonic() + 60
        while 'started worker' not in open(T + '/stays').read() and time.monotonic() < end and p.poll() is None:
            time.sleep(0.1)
        time.sleep(seconds)
        p.terminate()
        p.wait(60)
        return open(T + '/stays').read()

    out = stay(key, 6)
    ok('a worker asks for it once, and not at each look', out.count('claim job #%d declined (409: not_available)' % n) == 1, out)

    # ---- a board that answers nonsense
    signed = sp.build_signed_job(M1, 'ps1', 'hle', 'names', 't-one', T + '/keys/asker')[0]
    good = {'jobs': {'jobs': [{'job_id': 7, 'est_weight_s': 1.0, 'raw_signed': signed}]}, 'revoked': {'raw_signed': ''}, 'weights': {}, 'ping': {}}
    says = {}

    class Odd(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            self.rfile.read(int(self.headers.get('Content-Length') or 0))
            name = self.path.split('?')[0].rsplit('/', 1)[1]
            code, body = (200, json.dumps(good[name]).encode()) if name in says['but'] else says['this']
            if code:
                self.send_response(code)
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
            self.wfile.write(body)
        do_POST = do_GET

        def log_message(self, *a):
            pass

    odd = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Odd)
    threading.Thread(target=odd.serve_forever, daemon=True).start()
    real_url, url = url, 'http://127.0.0.1:%d' % odd.server_port
    for what, this in (('a list', (200, b'[]')), ('a number', (200, b'7')), ('null', (200, b'null')), ('a list in a list, without end', (200, b'[' * 200000)),
                       ('an empty table', (200, b'{}')), ('a lease that is none', (200, b'{"lease_id": ["x"]}')), ('a lease with a path', (200, b'{"lease_id": "../../../x"}')),
                       ('tasks that are none', (200, b'{"jobs": [7, {"job_id": Infinity}, {"job_id": 1, "est_weight_s": []}, {"job_id": 2, "raw_signed": 5}], "speeds": [1]}')),
                       ('nothing', (200, b'')), ('an error that is a list', (500, b'[1]')), ('an error that is a table', (403, b'{"error": {"a": "\\u001b[2J"}}')), ('no HTTP', (0, b'hello\r\n\r\n'))):
        for but in ((), ('jobs', 'revoked', 'weights', 'ping')) + (('jobs', 'revoked', 'ping'),) * (what == 'tasks that are none'):
            says.update(this=this, but=but)
            rc, out = work()
            ok('a board that answers %s%s: the worker goes on' % (what, ' to a claim' if 'weights' in but else ' to a claim and to who is how fast' if but else ''),
               rc == 0 and 'Traceback' not in out and '\x1b' not in out and ('claim job #7' in out or 'job #7 without a lease' in out or not but), (rc, out[-900:]))
    odd.shutdown()
    url = real_url

    out = stay(T + '/keys/nobody', 4)
    ok('a worker whose key the board does not take says so', out.count('does not take its pings (403: untrusted_signer)') == 1, out)

    # ---- revoked keys
    def admin(*a):
        r = subprocess.run([sys.executable, T + '/tools/lock.py', 'join', '--sign-admin', '--key', T + '/keys/owner', '--board', url, *a],
                           stdout=subprocess.PIPE, text=True)
        return r.returncode, json.loads(r.stdout)

    def board_says(raw):
        """what a board of ill will shows from now on"""
        db = sqlite3.connect(T + '/board.db', timeout=20)
        with db:
            db.execute('DELETE FROM revoked')
            if raw is not None:
                db.execute('INSERT INTO revoked VALUES (1, ?, ?)', (int(raw.split('\nts=')[1].split()[0]), raw))
            db.execute("UPDATE keys SET status = 'approved'")
            db.execute("UPDATE jobs SET state = 'open' WHERE job_id = ?", (n,))
            db.execute('DELETE FROM seen_msgs')
        db.close()

    late, gone = sp.pubkey_fingerprint(pub('late')), 'SHA256:' + 'A' * 43
    rc, said = admin('--action', 'revoke', '--target-fp', gone)
    first = ask('/api/v1/revoked')['raw_signed']
    ok('a key that the board never saw can be revoked', rc == 0 and gone in first, said)
    n = ask('/api/v1/jobs', sp.build_signed_job(M1, 'ps1', 'hle', 'names', 't-one', T + '/keys/late')[0])['job_id']
    rc, said = admin('--action', 'revoke', '--target-fp', late)
    newer = ask('/api/v1/revoked')['raw_signed']
    ok('revoking a key adds it to the signed list, and ends its tasks', rc == 0 and gone in newer and late in newer and state() == 'cancelled', (said, state()))
    board_says(newer)
    rc, out = work()
    ok('a worker leaves the task of a revoked key, also when the board offers it', rc == 0 and 'ignoring job #%d: the key that asks for it is revoked' % n in out and state() == 'open', out)
    for what, raw in (('no list', None), ('an older one', first)):
        board_says(raw)
        rc, out = work()
        ok('and when the board then shows %s' % what, 'the key that asks for it is revoked' in out and state() == 'open', out)
    board_says(sp.build_signed_revoked([], T + '/keys/late', now=int(time.time()) + 100)[0])
    rc, out = work()
    ok('and a list that somebody else signed', "not of the board's owner" in out and 'the key that asks for it is revoked' in out and state() == 'open', out)
    board_says(newer)
    for name, body, want in (('an older list', first, 409), ('a list that somebody else signed', sp.build_signed_revoked([], T + '/keys/late')[0], 403)):
        try:
            got = ask('/api/v1/revoked', body) and 200
        except urllib.error.HTTPError as e:
            got = e.code
        ok('the board takes not %s' % name, got in (want, 400), got)
    rc, said = admin('--action', 'approve', '--target-pubkey', pub('late'), '--principal', 'late', '--owner', 'us', '--roles', 'ask')
    rc2, out = work()
    ok('approved again it counts again', rc == 0 and late not in ask('/api/v1/revoked')['raw_signed'] and state() == 'done', (said, out))
finally:
    board.terminate()
    board.wait()
print('%d failed' % len(bad))
sys.exit(1 if bad else 0)
PY
python3 "$T/run.py" "$TOOLS" "$T"
