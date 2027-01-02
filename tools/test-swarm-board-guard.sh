#!/bin/bash
# Gate test of what tools/swarm_board.py refuses and hides: no ssh-keygen for a key that is not approved, a message seen
# before, one of an older version or a bad join beyond the address's share; what comes from an address, or in the name of a
# key, never keeps an approved key or the owner out, and a board that does not know of its proxy does not start; an IPv6 /64
# counts as one address; a join nobody approved goes after 72 hours and is in no public answer; no answer tells a machine
# whether another one checks its task, and no machine alone ends one; a machine's processor is the one that was approved; one
# machine's failure is never "verified"; a result is of the task that was signed and its sums add up; and the public answers
# hold no owner, no processor and no time finer than the hour. What the machines signed is there for who asks, and
# `lock.py join --check-results` takes nothing else for true. Who only holds a connection keeps nobody out.
set -u
export LC_ALL=C.UTF-8
TOOLS=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
python3 - "$TOOLS" "$T" <<'PY'
import json, os, re, signal, socket, subprocess, sys, threading, time, urllib.error, urllib.request


def late(*_):
    raise TimeoutError('the cases did not end in %d minutes: the line above is where they wait' % (LIMIT // 60))


LIMIT = int(os.environ.get('SWARM_TEST_LIMIT', 900))
signal.signal(signal.SIGALRM, late)
signal.alarm(LIMIT)

tools, tmp = sys.argv[1:]
sys.dont_write_bytecode = True
sys.path.insert(0, tools)
import swarm_board as sb
import swarm_proto as sp

bad = []


def ok(name, cond, extra=''):
    print(('ok   ' if cond else 'FAIL ') + name + ('' if cond or extra == '' else '\n     | %s' % (extra,)))
    if not cond:
        bad.append(name)


def key(name):
    path = os.path.join(tmp, name)
    subprocess.run(['ssh-keygen', '-q', '-t', 'ed25519', '-N', '', '-C', 't', '-f', path], check=True)
    pub = sp.normalize_pubkey(open(path + '.pub').read().strip())
    return path, pub, sp.pubkey_fingerprint(pub)


owner, owner_pub, _ = key('owner')
asker, asker_pub, asker_fp = key('asker')
w1, w1_pub, w1_fp = key('w1')
w2, w2_pub, w2_fp = key('w2')
w3, w3_pub, w3_fp = key('w3')
owners = os.path.join(tmp, 'owners')
open(owners, 'w').write('boss ' + owner_pub + '\n')

clock = [1_800_001_234]
runs = []       # one entry for each message that was given to ssh-keygen
board_sp = sb._load_proto()
real_b = board_sp._run_verify_with_file


def counted(*a, **k):
    runs.append(1)
    return real_b(*a, **k)


board_sp._run_verify_with_file = counted


def board(name, **kw):
    kw.setdefault('audit_rate', 0.0)
    kw.setdefault('owner_priority_sec', 0)
    kw.setdefault('max_joins_per_ip_day', 50)
    b = sb.SwarmBoard(os.path.join(tmp, name + '.db'), owners, clock=lambda: clock[0], **kw)
    post = b.handle_post_job

    def posting(txt, *a):
        r = post(txt, *a)
        posted[r[1]['job_id']] = sp.extract_envelope(txt, 'JOB')[3]
        return r

    b.handle_post_job = posting
    return b


posted = {}         # job_id: msg_id of the signed task, by which a result names it


def call(fn, *a, **k):
    try:
        return fn(*a, **k)
    except sb.BoardError as e:
        return e.status, e.to_dict()


PROFILE = {'os': 'linux', 'os_ver': '6.1', 'arch': 'x86_64', 'cpu': 'AMD Ryzen 9 5900X', 'isa': ['avx', 'avx2'], 'cores': 4,
           'threads': 8, 'load1': 0.1, 'ram_gb': 16.0, 'avail_ram_gb': 12.0, 'swap_gb': 0.0, 'disk_free_gb': 100.0,
           'disk_gb': 50.0, 'gpus': [], 'allowed_gpus': [], 'vulkan': False, 'quiet_utc': 'none', 'probe_tests': {}}


def join(b, k, pub, name, ip='192.0.2.1', **more):
    txt, _ = sp.build_signed_join(dict(PROFILE, worker=name, pubkey=pub, **more), k, now=clock[0])
    return call(b.handle_join, txt, ip), txt


def approve(b, pub, name, who, roles):
    txt, _ = sp.build_signed_admin('approve', owner, target_pubkey=pub, target_fp=sp.pubkey_fingerprint(pub),
                                   principal=name, owner=who, roles=roles, now=clock[0])
    r = call(b.handle_admin, txt)
    assert r[0] == 200, r


def ping(k, lease='none', job=0):
    return sp.build_signed_ping(lease, job, 0.0, 0.1, 8.0, 50.0, 30, k, now=clock[0])[0]


def job(k, tests='x', sha='a' * 40):
    return sp.build_signed_job(sha, 'ps3', 'hle', 'names', tests, k, now=clock[0])[0]


def result(k, lease, jid, tests, status='pass', **over):
    n = {s: sum(1 for v in tests.values() if v == s) for s in ('pass', 'fail', 'timeout', 'skipped', 'notrun')}
    f = {'lease_id': lease, 'job_id': jid, 'job_msg': posted[jid], 'sha': 'a' * 40, 'status': status, 'total': len(tests), 'passed': n['pass'],
         'failed': n['fail'] + n['timeout'], 'skipped': n['skipped'], 'notrun': n['notrun'], 'elapsed_s': 3.0,
         'peak_rss_mb': 100, 'log_sha256': '0' * 64}
    f.update(over)
    return sp.build_signed_result(f, {t: (s, 1.0) for t, s in tests.items()}, [], k, now=clock[0])[0]


def try_claim(b, k, jid):
    return call(b.handle_claim, sp.build_signed_claim(jid, 10.0, 8.0, 50.0, 2, k, now=clock[0])[0])


def claim(b, k, jid):
    r = try_claim(b, k, jid)
    assert r[0] == 200, r
    return r[1]['lease_id']


# ---------------------------------------------------------------- what costs an ssh-keygen
b = board('keys')
approve(b, asker_pub, 'annika', 'annika', 'ask')
approve(b, w1_pub, 'one', 'annika', 'run')
(code, _), _ = join(b, w2, w2_pub, 'two')
ok('a join of a new key waits for approval', code == 201, code)
runs.clear()
codes = [call(b.handle_ping, ping(w2), '192.0.2.9') for _ in range(40)]
ok('a key that waits for approval costs no ssh-keygen, however often it asks', not runs, len(runs))
ok('... and is told so', all(c[0] == 403 and c[1]['error'] == 'worker_pending' for c in codes), codes[-1])
approve(b, w2_pub, 'two', 'bobby', 'run')
code, r = call(b.handle_ping, ping(w2), '192.0.2.9')
ok('... and once approved it is heard at once', code == 200, r)

runs.clear()
code, r = call(b.handle_ping, ping(w3), '192.0.2.8')
ok('a key that nobody knows is refused', code == 403 and r['error'] == 'untrusted_signer', r)
ok('... without an ssh-keygen', not runs, len(runs))

txt = job(asker)
code, r = call(b.handle_post_job, txt, '192.0.2.7')
ok('an asker gives a task', code == 201, r)
runs.clear()
codes = [call(b.handle_post_job, txt, '192.0.2.66')[0] for _ in range(30)]
ok('the same task sent again costs no ssh-keygen (anybody can read it on the board)', not runs and set(codes) == {409},
   '%d, %s' % (len(runs), set(codes)))

b2 = board('joins', max_bad_sigs_per_ip_hour=5)
txt, _ = sp.build_signed_join(dict(PROFILE, worker='late', pubkey=w3_pub), w3, now=clock[0] - 4000)
runs.clear()
codes = [call(b2.handle_join, txt, '192.0.2.5')[0] for _ in range(30)]
ok('a join whose fields do not hold counts against its address', codes[-1] == 429 and len(runs) <= 5, '%s %d' % (codes[-1], len(runs)))

# ---------------------------------------------------------------- one address for many
b2 = board('tunnel', max_bad_sigs_per_ip_hour=5, max_joins_per_ip_day=3)
approve(b2, asker_pub, 'annika', 'annika', 'ask')
approve(b2, w1_pub, 'one', 'annika', 'run')
runs.clear()
for _ in range(40):
    call(b2.handle_ping, ping(w3))
    call(b2.handle_admin, sp.build_signed_admin('revoke', w3, target_fp=w1_fp, now=clock[0])[0])
    call(b2.handle_post_revoked, sp.build_signed_revoked([w1_fp], w3, now=clock[0])[0])
ok('strangers cost no ssh-keygen, also when they write as the owner', not runs, len(runs))
for i in range(10):
    call(b2.handle_join, join(b2, w3, w3_pub, 'late')[1].replace('cores=4', 'cores=%d' % (i + 5)))
ok('bad joins shut their address out of more joins', join(b2, w2, w2_pub, 'two')[0][0] == 429)
forged = lambda txt: txt.replace('load1=0.10', 'load1=0.20')
n = len(runs)
codes = [call(b2.handle_ping, forged(ping(w1)))[0] for _ in range(10)]
ok('a message that somebody else changed is refused', set(codes) == {403}, codes)
rows = b2.conn.execute("SELECT COUNT(*) FROM rate_limits WHERE bucket LIKE 'forged:%'").fetchone()[0]
ok('... and past the limit the board writes no more of them down', rows == 5, rows)
code, r = call(b2.handle_ping, ping(w1))
ok('... and after all that, from the same address, the approved key is heard', code == 200, r)
ok('... its join too', join(b2, w1, w1_pub, 'one')[0][0] == 200 and [join(b2, w1, w1_pub, 'one')[0][0] for _ in range(5)] == [200] * 5)
code, r = call(b2.handle_admin, sp.build_signed_admin('revoke', owner, target_fp=w1_fp, now=clock[0])[0])
ok('... and the owner', code == 200, r)
if hasattr(b2, 'narrow_door'):
    for _ in range(6):
        call(b2.handle_post_job, job(asker).replace('tests=x', 'tests=z'), '192.0.2.70')
    with b2.narrow_door:
        codes = [call(b2.handle_post_job, job(asker), ip)[0] for ip in ('192.0.2.70', '192.0.2.71')]
    ok('of a key in whose name an address sends bad ones, it sends one at a time, and other addresses as ever', codes == [503, 201], codes)


def start(*a, by=()):
    p = subprocess.Popen([sys.executable, *(by or [tools + '/swarm_board.py']), '--db', tmp + '/start.db', '--owners-signers', owners, '--allow-writable-for-test',
                          '--port', '0', *a], stderr=subprocess.PIPE, text=True)
    line = p.stderr.readline()
    if 'listening' in line:
        p.terminate()
    return p.wait(timeout=20), line


code, said = start()
ok('a board that is not told whether a proxy is before it does not start, and says what to write', code == 2 and '--trust-proxy-header NAME' in said and '--no-proxy' in said, said)
ok('... nor one that is told both', start('--no-proxy', '--trust-proxy-header', 'X-Real-IP')[0] == 2)
for a in (['--no-proxy'], ['--trust-proxy-header', 'X-Real-IP']):
    ok('it starts with ' + a[0], 'listening' in start(*a)[1])
p = subprocess.Popen([sys.executable, tools + '/swarm_board.py', '--db', tmp + '/start.db', '--owners-signers', owners, '--allow-writable-for-test',
                      '--port', '0', '--trust-proxy-header', 'X-Real-IP'], stderr=subprocess.PIPE, text=True)
at = re.search(r'http://[0-9.:]+', p.stderr.readline()).group()
for h in ({'X-Forwarded-For': '192.0.2.1'}, {'X-Real-IP': 'nobody'}, {'X-Real-IP': '192.0.2.1'}, {'X-Real-IP': '192.0.2.2'}):
    urllib.request.urlopen(urllib.request.Request(at + '/api/v1/health', headers=h), timeout=10).close()
p.terminate()
said = p.communicate(timeout=20)[1]
ok('its log says, once each, that a request came without the header and that one had it, and no address',
   said.count('without an address in X-Real-IP') == 1 == said.count('X-Real-IP says who asks') and '192.0.2.' not in said, said)
JAILED = '''import socket, sys
sys.dont_write_bytecode = True
sys.path.insert(0, %r)
import swarm_board as sb
class S(socket.socket):
    def getsockname(self):           # as in a FreeBSD jail that has an address and no network of its own
        return ('192.0.2.7',) + super().getsockname()[1:]
sb.socket.socket = S
sys.exit(sb.main(sys.argv[1:]))''' % tools
code, said = start('--no-proxy', by=('-c', JAILED))
ok('where 127.0.0.1 turns out to be an address that others reach, it does not start', code == 2 and 'got 192.0.2.7' in said, said)
ok('... unless that is wanted', 'listening' in start('--no-proxy', '--allow-non-loopback', by=('-c', JAILED))[1])

# ---------------------------------------------------------------- two lines of one name
two = os.path.join(tmp, 'two')
open(two, 'w').write('annika %s\nannika %s\n' % (w3_pub, asker_pub))
v = sp.parse_and_verify(job(w3), 'JOB', allowed_signers=two, now=clock[0])
ok('two keys of one name: the one that signed is the one that counts (a revoked old key stays revoked)', v['fp'] == w3_fp, (v['fp'], w3_fp, asker_fp))

# ---------------------------------------------------------------- an address
if not hasattr(sb, "rate_address"):
    sb.rate_address = str
ok('an IPv6 /64 is one address', sb.rate_address('2001:db8:1:2:aaaa::1') == sb.rate_address('2001:db8:1:2:bbbb::9'))
ok('... and another /64 is another', sb.rate_address('2001:db8:1:2::1') != sb.rate_address('2001:db8:1:3::1'))
ok('an IPv4 address stands for itself, also inside IPv6',
   sb.rate_address('203.0.113.7') == '203.0.113.7' == sb.rate_address('::ffff:203.0.113.7'))


class H(sb.SwarmRequestHandler):
    def __init__(self, xff, peer):
        self.headers = {'X-Forwarded-For': xff} if xff else {}
        self.client_address = (peer, 1)
        self.server = type('S', (), {'trust_proxy_header': 'X-Forwarded-For', 'say_once': lambda *_: None})()


ok('the board counts so what the proxy says and who connects',
   H('1.2.3.4, 2001:db8:5:6:7::8', '127.0.0.1')._client_ip() == H('', '2001:db8:5:6::1')._client_ip())

# ---------------------------------------------------------------- joins that nobody approves
b = board('old')
approve(b, w1_pub, 'one', 'annika', 'run')
join(b, w2, w2_pub, 'two')
approve(b, asker_pub, 'annika', 'annika', 'ask')
st = b.handle_get_status()[1]
ok('the public answer has the approved machine alone, not who waits or only asks', [m['name'] for m in st['machines']] == ['one'], st['machines'])
ok('... and the operator sees who waits', {m['name'] for m in b.get_local_status()['machines']} == {'one', 'two', 'annika'})
clock[0] += 71 * 3600
b.handle_get_status()
ok('a join waits 71 hours', len(b.get_local_status()['machines']) == 3)
clock[0] += 2 * 3600
b.handle_get_status()
ok('... and is gone after 72', sorted(m['name'] for m in b.get_local_status()['machines']) == ['annika', 'one'])

# ---------------------------------------------------------------- what two machines say of one task
P = {'t1': 'pass', 't2': 'pass'}


def both(name, a, c, sa='pass', sc='pass', before=lambda b: None):
    """The trust that a task gets from one's machine saying A and the other's saying C"""
    b = board(name, audit_rate=1.0, cross_owner_fallback_sec=0)
    approve(b, asker_pub, 'annika', 'annika', 'ask')
    for k, pub, n, who in ((w1, w1_pub, 'one', 'annika'), (w2, w2_pub, 'two', 'bobby')):
        join(b, k, pub, n)
        approve(b, pub, n, who, 'run')
    before(b)
    jid = call(b.handle_post_job, job(asker))[1]['job_id']
    for k, t, s in ((w1, a, sa), (w2, c, sc)):
        r = call(b.handle_post_result, result(k, claim(b, k, jid), jid, t, s))
        assert r[0] == 200, r
    st = b.get_local_status()
    return b, st['jobs'][0]['trust_state'], st


_, trust, _ = both('same', P, P)
ok('two machines that pass the same tests verify each other', trust == 'verified', trust)
for name, c, sc in (('fail', dict(P, only='fail'), 'fail'), ('timeout', dict(P, only='timeout'), 'fail'),
                    ('notrun', dict(P, only='notrun'), 'partial')):
    _, trust, _ = both('one-' + name, P, c, sc=sc)
    ok('a %s that one side alone has is never verified' % name, trust not in ('verified', 'verified_same_owner'), trust)
_, trust, _ = both('late', dict(P, t3='timeout'), dict(P, t3='pass'), sa='fail')
ok('a timeout here and a pass there is never verified', trust != 'verified', trust)
_, trust, st = both('words', P, P, sa='pass', sc='fail')
ok('the same tests with another verdict are never verified', trust != 'verified', trust)
ok('... and nobody is punished for it', all(m['state'] == 'approved' and not m['warn_count'] for m in st['machines']))
_, trust, _ = both('fails', dict(P, t3='fail'), dict(P, t3='fail'), 'fail', 'fail')
ok('the same failure on both is verified', trust == 'verified', trust)

# ---------------------------------------------------------------- what a machine says of its processor
said = {}


def other_isa(b):
    clock[0] += 1
    said['join'] = join(b, w2, w2_pub, 'two', isa=['avx', 'avx2', 'sve2'])[0]


isa_of = lambda st, n: next(m['caps'].get('isa') for m in st['machines'] if m['name'] == n)
b, trust, st = both('isa', dict(P, t3='pass'), dict(P, t3='fail'), sc='fail', before=other_isa)
ok('a machine that lies and says another processor is compared as the one that was approved', trust == 'disputed', trust)
ok('... and is told that its new one waits', said['join'][0] == 200 and 'approves this key again' in said['join'][1].get('note', ''), said['join'])
ok('... which the operator sees', isa_of(st, 'two') == ['avx', 'avx2'] and 'sve2' in json.dumps(st['machines']), st['machines'])
approve(b, w2_pub, 'two', 'bobby', 'run')
ok('... and takes by approving the key again', isa_of(b.get_local_status(), 'two') == ['avx', 'avx2', 'sve2'])
code, r = join(b, w3, w3_pub, 'three', isa=['avx', 'fast9'])[0]
ok('an extension that is none is refused', code == 400 and r['error'] == 'invalid_isa', r)

# ---------------------------------------------------------------- an older version
b = board('old')
approve(b, asker_pub, 'annika', 'annika', 'ask')
approve(b, w1_pub, 'one', 'annika', 'run')
kept = call(b.handle_post_job, job(asker, 'kept'))[1]['job_id']
left = call(b.handle_post_job, job(asker, 'left'))[1]['job_id']
claim(b, w1, left)
runs.clear()
new, board_sp.PROTO_VERSION, sp.PROTO_VERSION = sp.PROTO_VERSION, sp.PROTO_VERSION, '1'
old = {'join': lambda: join(b, w3, w3_pub, 'three')[0], 'ping': lambda: call(b.handle_ping, ping(w1)),
       'claim': lambda: try_claim(b, w1, kept), 'task': lambda: call(b.handle_post_job, job(asker))}
for what, send in old.items():
    clock[0] += 1
    code, r = send()
    ok('a %s of an older version is refused, with what to run' % what, code == 400 and r['error'] == 'unsupported_version'
       and 'swarm-join.sh --name' in r['detail'] and 'git pull' in r['detail'], r)
sp.PROTO_VERSION = new
ok('... without an ssh-keygen', not runs, len(runs))
b.conn.execute("UPDATE jobs SET raw_signed = replace(raw_signed, 'v=%s', 'v=1') WHERE job_id = ?" % new, (left,))
b.close()
b = board('old')
state = lambda jid: next(j['state'] for j in b.get_local_status()['jobs'] if j['job_id'] == jid)
ok('a board that starts on an older database ends the tasks that nobody can take any more', (state(left), state(kept)) == ('cancelled', 'open'), (state(left), state(kept)))

# ---------------------------------------------------------------- does a machine find out that it is checked?
def seen(b):
    st = b.handle_get_status()[1]
    st.pop('now')
    return json.dumps([b.handle_get_jobs(), st, b.handle_get_weights()], sort_keys=True)


w4, w4_pub, w4_fp = key('w4')
start, task = clock[0], job(asker)
logs = {}
for audit in (0.0, 1.0):
    clock[0] = start
    b = board('blind%d' % audit, audit_rate=audit)
    log = logs[audit] = []
    approve(b, asker_pub, 'annika', 'annika', 'ask')
    for pub, name, who in ((w1_pub, 'one', 'annika'), (w2_pub, 'two', 'annika'), (w3_pub, 'three', 'bobby'), (w4_pub, 'four', 'carl')):
        approve(b, pub, name, who, 'run')
    jid = call(b.handle_post_job, task)[1]['job_id']
    lease = claim(b, w1, jid)
    log.append(('the lists, once a machine has the task', seen(b)))
    log.append(('the same machine asking again', try_claim(b, w1, jid)))
    log.append(("the same owner's other machine asking", try_claim(b, w2, jid)))
    other = try_claim(b, w3, jid)
    ok('another owner\'s machine %s' % ('checks the task' if audit else 'is not needed'), other[0] == (200 if audit else 409), other)
    log.append(('the lists, with another machine at it too', seen(b)))
    for _ in range(4):
        clock[0] += 200
        for k, l in ((w1, lease), (w3, other[1].get('lease_id'))):
            assert not l or call(b.handle_ping, ping(k, l, jid))[0] == 200
    log.append(("the same owner's other machine asking later", try_claim(b, w2, jid)))
    if audit:
        call(b.handle_post_result, result(w3, other[1]['lease_id'], jid, {}, 'timeout'))
    log.append(('the lists, when another machine gave it back', seen(b)))
    if audit:
        call(b.handle_post_result, result(w4, claim(b, w4, jid), jid, P))
    log.append(('the lists, when another machine has answered', seen(b)))
    r = call(b.handle_post_result, result(w1, lease, jid, P))
    log.append(('the answer to its own result', (r[0], sorted(r[1]))))
for (what, a), (_, c) in zip(*logs.values()):
    ok('nothing tells a machine that it is checked: ' + what, a == c, '%.300s\n     | %.300s' % (a, c))
ok('... and it was checked', b.get_local_status()['jobs'][0]['trust_state'] == 'verified', b.get_local_status()['jobs'][0])

b = board('alone')
approve(b, asker_pub, 'annika', 'annika', 'ask')
approve(b, w1_pub, 'one', 'annika', 'run')
approve(b, w2_pub, 'two', 'bobby', 'run')
jid = call(b.handle_post_job, job(asker))[1]['job_id']
state = lambda: [j for j in b.get_local_status()['jobs'] if j['job_id'] == jid][0]['state']
again = []
for _ in range(3):
    r = try_claim(b, w1, jid)
    if r[0] == 200:
        call(b.handle_post_result, result(w1, r[1]['lease_id'], jid, {}, 'timeout'))
    again.append(try_claim(b, w1, jid)[0])
    clock[0] += 900
ok('one machine that always gives a task back does not end it', state() == 'open', state())
ok('... and has it again only after the others had their time', again == [409] * 3, again)
ok('... and the operator sees it', [m.get('tasks_without_verdict') for m in b.get_local_status()['machines'] if m['name'] == 'one'] == [1])
lease = try_claim(b, w2, jid)[1].get('lease_id', 'none')
call(b.handle_post_result, result(w2, lease, jid, {}, 'timeout'))
ok('two machines that do end it', state() == 'flagged', state())
jid = call(b.handle_post_job, job(asker, 'long'))[1]['job_id']
lease, held = claim(b, w1, jid), 0
while held < 9 * 3600 and call(b.handle_ping, ping(w1, lease, jid))[0] == 200:
    clock[0] += 200
    held += 200
ok('no machine holds a task for ever, however well it pings', held <= 5 * 3600, held)
clock[0] += 300
ok('... and then another one can have it', try_claim(b, w2, jid)[0] == 200)

# ---------------------------------------------------------------- sums
b = board('sums')
approve(b, asker_pub, 'annika', 'annika', 'ask')
approve(b, w1_pub, 'one', 'annika', 'run')
jid = call(b.handle_post_job, job(asker))[1]['job_id']
lease = claim(b, w1, jid)
for name, over in (('a total that is not the sum', {'total': 9}), ('more passes than the tests listed', {'total': 5, 'passed': 5}),
                   ('a failure that is counted and not listed', {'status': 'fail', 'passed': 1, 'failed': 1}),
                   ('tests left out that nobody counts', {'status': 'partial', 'total': 3, 'passed': 3})):
    f = dict(over)
    code, r = call(b.handle_post_result, result(w1, lease, jid, P, f.pop('status', 'pass'), **f))
    ok('a result is refused: ' + name, code == 400 and r['error'] == 'bad_sums', r)
code, r = call(b.handle_post_result, result(w1, lease, jid, P, job_msg='e' * 64))
ok('a result of another signed task is refused', code == 400 and r['error'] == 'job_mismatch', r)
code, r = call(b.handle_post_result, result(w1, lease, jid, P, 'partial', total=3, passed=3, truncated_count=1))
ok('a result that says what it left out is taken', code == 200, r)

# ---------------------------------------------------------------- who breaks a tie
for whose, third, says in (('the same owner', 'bobby', 'fail'), ('a third owner', 'carla', 'pass')):
    b = board('tie-' + third, audit_rate=1.0)
    approve(b, asker_pub, 'annika', 'annika', 'ask')
    for k, pub, n, who in ((w1, w1_pub, 'honest', 'annika'), (w2, w2_pub, 'liar', 'bobby'), (w3, w3_pub, 'late', third)):
        join(b, k, pub, n)
        approve(b, pub, n, who, 'run')
    for _ in range(2):
        jid = call(b.handle_post_job, job(asker))[1]['job_id']
        clock[0] += 700              # every owner had its time
        call(b.handle_post_result, result(w1, claim(b, w1, jid), jid, P))
        call(b.handle_post_result, result(w2, claim(b, w2, jid), jid, dict(P, t1='fail'), 'fail'))
        clock[0] += 700
        call(b.handle_post_result, result(w3, claim(b, w3, jid), jid, dict(P, t1=says), says))
    st = b.get_local_status()
    who = {m['name']: (m['state'], m['warn_count']) for m in st['machines']}
    trust = [(j['trust_state'], sorted(x['trust_state'] for x in j['results'])) for j in st['jobs']]
    if whose == 'the same owner':
        ok('two machines of one owner against one of another, two times: nobody is warned or suspended',
           who == dict.fromkeys(('annika', 'honest', 'liar', 'late'), ('approved', 0)), who)
        ok('... and both tasks wait for a person', trust == [('disputed', ['disputed'] * 3)] * 2 and len(st['disputes']) == 2, trust)
    else:
        ok('two machines of two owners against one, two times: who was alone is suspended',
           who == dict.fromkeys(('annika', 'honest', 'late'), ('approved', 0)) | {'liar': ('suspended', 2)}, who)
        ok('... and the tasks are verified', [t for t, _ in trust] == ['verified'] * 2, trust)

# ---------------------------------------------------------------- what a result is worth to who decides by it
b = board('worth', audit_rate=1.0, cross_owner_fallback_sec=0)
approve(b, asker_pub, 'annika', 'annika', 'ask')
for k, pub, n, who in ((w1, w1_pub, 'one', 'annika'), (w2, w2_pub, 'two', 'bobby'), (w3, w3_pub, 'three', 'annika')):
    join(b, k, pub, n)
    approve(b, pub, n, who, 'run')
httpd = sb.SwarmHTTPServer(('127.0.0.1', 0), b)
threading.Thread(target=httpd.serve_forever, daemon=True).start()
url = 'http://127.0.0.1:%d' % httpd.server_port
listed = tmp + '/workers'
with open(tmp + '/owner_signers', 'w') as f:
    f.write('dravee namespaces="xspe-swarm-revoked" ' + owner_pub + '\n')


def check(sha='a' * 40, workers=listed):
    p = subprocess.run([sys.executable, '-B', tools + '/lock.py', 'join', '--check-results', sha, '--board', url, '--workers', workers,
                        '--owner-signers', tmp + '/owner_signers'], capture_output=True, text=True)
    return p.returncode, p.stdout + p.stderr


def listing(*who):
    with open(listed, 'w') as f:
        f.write('# machines\n' + ''.join('%s %s %s\n' % w for w in who))


def answers(jid, *said):
    for k, tests, status in said:
        r = call(b.handle_post_result, result(k, claim(b, k, jid), jid, tests, status))
        assert r[0] == 200, r


ALL = ('one', 'annika', w1_pub), ('two', 'bobby', w2_pub), ('three', 'annika', w3_pub)
listing(*ALL)
jid = call(b.handle_post_job, job(asker))[1]['job_id']
answers(jid, (w1, P, 'pass'))
seen_now = b.handle_get_status('a' * 40)[1]['jobs'][0]
ok('the signed texts do not say that one machine has answered', seen_now['results'] == [] and 'signed' in seen_now, seen_now)
answers(jid, (w2, P, 'pass'))
rc, out = check()
ok('without a signed list of revoked keys nothing counts', rc == 2 and 'no signed list' in out, out)
post_revoked = lambda fps: call(b.handle_post_revoked, sp.build_signed_revoked(fps, owner, now=clock[0])[0])
clock[0] += 1
post_revoked([sp.pubkey_fingerprint(asker_pub)])
rc, out = check()
ok('two machines of two owners, whose signatures are right: it counts', rc == 0 and 'CHECKED pass  ps3 hle x' in out and 'one, of annika: pass, 2 of 2' in out, out)
ok('... and it says how many tasks there are and how many it judged', 'it has 1 task(s) of this commit; 1 judged here' in out, out)
honest = b.handle_get_status
for name, said in (('has one more', 2), ('does not say how many', None)):
    b.handle_get_status = lambda sha='': (200, dict(honest(sha)[1], jobs_in_all=said))
    rc, out = check()
    ok('a board that %s: nothing is decided, whatever the others are' % name, rc == 1 and 'CHECKED pass' in out and 'nothing is decided' in out, out)
b.handle_get_status = honest
ok('the status says who signed only when a commit is asked for', 'signed' not in json.dumps(b.handle_get_status()[1]))
code, r = call(b.handle_get_status, 'A' * 40)
ok('... and only a whole one', code == 400 and r['error'] == 'invalid_sha', r)
rc, out = check('b' * 40)
ok('a commit that has no task is not good', rc == 1 and 'no task of it' in out, out)
for name, who in (('a machine that is not in the list', ALL[:1]), ('two machines of one owner', (ALL[0], ('two', 'annika', w2_pub)))):
    listing(*who)
    rc, out = check()
    ok(name + ': a notice', rc == 1 and 'NOTICE   ps3 hle x' in out and 'no machines of two owners' in out, out)
listing(*ALL)
saved = b.conn.execute('SELECT result_id, raw_signed FROM results ORDER BY result_id').fetchall()


def lying(name, want, sql, *args):
    """What the command says when the board's own table says something else"""
    b.conn.execute(sql, args)
    b.conn.commit()
    rc, out = check()
    ok('a board that lies: ' + name, rc == 1 and 'CHECKED' not in out and want in out, out)
    for row in saved:
        b.conn.execute('UPDATE results SET raw_signed = ? WHERE result_id = ?', (row[1], row[0]))
    b.conn.commit()


ids = [row[0] for row in saved]
lease = 'f' * 32
lying('two times the same machine', 'no machines of two owners', 'UPDATE results SET raw_signed = ?', saved[0][1])
lying('a fail that it calls a pass', 'they do not say the same', 'UPDATE results SET raw_signed = ? WHERE result_id = ?',
      result(w2, lease, jid, {'t1': 'pass', 't2': 'fail'}, 'fail'), ids[1])
lying('a machine that passed other tests', 'they do not say the same', 'UPDATE results SET raw_signed = ? WHERE result_id = ?',
      result(w2, lease, jid, {'t1': 'pass', 't9': 'pass'}), ids[1])
lying('a result of another task', 'a result of another task', 'UPDATE results SET raw_signed = ? WHERE result_id = ?',
      result(w2, lease, jid, P, job_msg='e' * 64), ids[1])
lying('a key of its own', 'its key is not in the list', 'UPDATE results SET raw_signed = ? WHERE result_id = ?', result(asker, lease, jid, P), ids[1])
lying('a letter of the text', 'counts for nothing', "UPDATE results SET raw_signed = replace(raw_signed, 'total=2', 'total=3') WHERE result_id = ?", ids[1])
lying('no signature at all', 'counts for nothing', "UPDATE results SET raw_signed = '' WHERE result_id = ?", ids[1])
job_was = b.conn.execute('SELECT raw_signed FROM jobs').fetchone()[0]
lying('another task by the same number', 'a result of another task', 'UPDATE jobs SET raw_signed = ?', job(asker, 'other'))
b.conn.execute('UPDATE jobs SET raw_signed = ?', (job_was,))
b.conn.commit()
ok('(and with its own words again it counts)', check()[0] == 0)
# this board gives the second answer to another machine of the same owner at once (others: after 10 minutes)
approve(b, w1_pub, 'one', 'annika', 'ask,run')
jid = call(b.handle_post_job, job(w1, sha='c' * 40))[1]['job_id']
for k in (w1, w3):
    assert call(b.handle_post_result, result(k, claim(b, k, jid), jid, P, sha='c' * 40))[0] == 200
SAYS = 'only machines of one owner say this, and no other owner has confirmed it'
j = b.handle_get_status('c' * 40)[1]['jobs'][0]
ok('two machines of one owner agree: the task and both results say that nobody else confirmed it',
   j['trust_state'] == 'verified_same_owner' and [x.get('note') for x in [j] + j['results']] == [SAYS] * 3, j)
ok('... the operator reads it too', [x.get('note') for x in b.get_local_status()['jobs'] if x['job_id'] == jid] == [SAYS])
ok('... and a task that two owners checked does not say so', 'note' not in json.dumps(b.handle_get_status('a' * 40)[1]))
p = subprocess.run([sys.executable, '-B', tools + '/lock.py', 'join', '--status', '--board', url], capture_output=True, text=True)
ok('... nor does join --status keep it to itself', p.stdout.count(SAYS) == 1, p.stdout + p.stderr)
rc, out = check('c' * 40)
ok('... and it never counts', rc == 1 and 'CHECKED' not in out and 'no machines of two owners (%s)' % SAYS in out, out)
b.conn.execute('CREATE TEMP TABLE more AS SELECT * FROM jobs WHERE job_id = ?', (jid,))
for n in range(50):
    b.conn.execute("UPDATE more SET job_id = NULL, msg_id = ?, sha = ?", ('more%d' % n, 'c' * 40))
    b.conn.execute('INSERT INTO jobs SELECT * FROM more')
b.conn.commit()
rc, out = check('c' * 40)
ok('of 51 tasks it gets 50, and decides nothing', rc == 1 and 'it has 51 task(s) of this commit; 50 judged here' in out and 'nothing is decided' in out, out[-400:])
clock[0] += 1
post_revoked([sp.pubkey_fingerprint(asker_pub), sp.pubkey_fingerprint(w2_pub)])
rc, out = check()
ok('a key that was revoked since does not count', rc == 1 and 'two: its key is revoked' in out, out)
httpd.shutdown()
httpd.server_close()
b, was, clock[0] = board('noting'), clock[0], int(time.time())
httpd = sb.SwarmHTTPServer(('127.0.0.1', 0), b)
threading.Thread(target=httpd.serve_forever, daemon=True).start()
url = 'http://127.0.0.1:%d' % httpd.server_port
os.unlink(listed)
for n, who, pub in ALL:
    p = subprocess.run([sys.executable, '-B', tools + '/lock.py', 'join', '--sign-admin', '--action', 'approve', '--key', owner, '--board', url, '--workers', listed,
                        '--principal', n, '--owner', who, '--roles', 'run', '--target-pubkey', pub], capture_output=True, text=True)
ok('who approves a machine has it noted in the list', p.returncode == 0 and sorted(x for x in open(listed).read().splitlines() if x[0] != '#') == sorted(' '.join(a) for a in ALL),
   p.stdout + p.stderr)
rc, out = check()
ok('... and the board has its first signed list of revoked keys, without one in it', rc == 1 and 'no task of it' in out and b.conn.execute('SELECT COUNT(*) FROM revoked').fetchone()[0] == 1, out)
httpd.shutdown()
httpd.server_close()
clock[0] = was

# ---------------------------------------------------------------- connections that only hold a place, and a long history
b, _, _ = both('crowd', P, P)
httpd = sb.SwarmHTTPServer(('127.0.0.1', 0), b, max_workers=4)
threading.Thread(target=httpd.serve_forever, daemon=True).start()
url = 'http://127.0.0.1:%d' % httpd.server_port


def get(path='/api/v1/health'):
    try:
        with urllib.request.urlopen(url + path, timeout=10) as r:
            return r.status, json.load(r)
    except urllib.error.HTTPError as e:
        return e.code, {}


def connect(say=b''):
    s = socket.create_connection(('127.0.0.1', httpd.server_port))
    s.sendall(say)
    return s


POST = b'POST /api/v1/jobs HTTP/1.1\r\nContent-Length: 500\r\n\r\nhalf'
for name, say in (('say nothing', b''), ('say half of a head', b'GET /api/v1/st'), ('say half of a message', POST)):
    held = [connect(say) for _ in range(12)]
    time.sleep(0.3)
    t = time.monotonic()
    code, _ = get()
    ok('many that %s keep nobody out' % name, code == 200 and time.monotonic() - t < 3, (code, time.monotonic() - t))
    for s in held:
        s.close()
real_status, gate = b.handle_get_status, threading.Event()
b.handle_get_status = lambda sha='': (200, 'x' * (30 << 20))
held = [connect(b'GET /api/v1/status?sha=%s HTTP/1.1\r\n\r\n' % (b'a' * 40)) for _ in range(4)]
time.sleep(1)
ok('... nor do many that do not take their answer', get()[0] == 200)
for s in held:
    s.close()
time.sleep(0.5)
b.handle_get_status = lambda sha='': gate.wait(20) and (200, {})
held = [connect(b'GET /api/v1/status?sha=%s HTTP/1.1\r\n\r\n' % (b'a' * 40)) for _ in range(4)]
time.sleep(0.5)
ok('what the board is at work on is not hung up on: the next is told to come again', get()[0] == 503)
gate.set()
ok('... and the others have their answers', all(s.recv(99).startswith(b'HTTP/1.1 200') for s in held))
b.handle_get_status = real_status
cols = [r[1] for r in b.conn.execute('PRAGMA table_info(results)') if r[1] != 'result_id']
b.conn.execute("UPDATE results SET tests_json = ?", (json.dumps({'t%d' % i: ['pass', 1.0] for i in range(200)}),))
jcols = [r[1] for r in b.conn.execute('PRAGMA table_info(jobs)') if r[1] != 'job_id']
pick = lambda cols, other: ', '.join(other.get(c, c) for c in cols)
b.conn.execute('WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 3000) INSERT INTO jobs (%s) SELECT %s FROM jobs, n' % (
    ', '.join(jcols), pick(jcols, {'msg_id': "msg_id || i", 'state': "'done'"})))
b.conn.execute('INSERT INTO results (%s) SELECT %s FROM results, (SELECT job_id AS jid FROM jobs WHERE job_id > 1)' % (
    ', '.join(cols), pick(cols, {'job_id': 'jid', 'lease_id': 'lease_id || jid'})))
b.conn.commit()
t = time.monotonic()
st = b.handle_get_status()[1]
took = time.monotonic() - t
ok('the status reads the results of the tasks that it shows, and not of all 3000', took < 0.5 and len(st['jobs']) == 200 and all(len(j['results']) == 2 for j in st['jobs']), took)
asked = []
b.handle_get_status = lambda sha='': asked.append(1) or real_status(sha)
for _ in range(5):
    get('/api/v1/status')
ok('who asks again at once has the same answer', len(asked) == 1, asked)
clock[0] = int(time.time())
urllib.request.urlopen(urllib.request.Request(url + '/api/v1/ping', data=ping(w1).encode())).read()
get('/api/v1/status')
ok('... until a message was taken', len(asked) == 2, asked)
httpd.shutdown()
httpd.server_close()

# ---------------------------------------------------------------- what everybody may read
b, _, _ = both('public', P, P)
for what, got in (('status', b.handle_get_status()[1]), ('jobs', None)):
    if got is None:
        call(b.handle_post_job, job(asker, 'y'))
        got = b.handle_get_jobs()[1]
        ok('the open tasks are there for the workers', len(got['jobs']) == 1 and 'raw_signed' in got['jobs'][0])
    keys, times = set(), []

    def walk(v, name=''):
        if isinstance(v, dict):
            for k, x in v.items():
                keys.add(k)
                walk(x, k)
        elif isinstance(v, list):
            for x in v:
                walk(x, name)
        elif isinstance(v, int) and v > 10 ** 9 and name != 'now':
            times.append((name, v))
    walk(got)
    text = json.dumps(got)
    ok('public %s: no owner, no processor' % what,
       not [k for k in keys if k.endswith('_owner') or k in ('owner', 'cpu', 'isa', 'requester_principal')]
       and not [w for w in ('Ryzen', 'annika', 'bobby') if w in text], sorted(keys))
    ok('public %s: no time finer than the hour' % what, all(v % 3600 == 0 for _, v in times), times)
ok('the operator still sees them', 'Ryzen' in json.dumps(b.get_local_status()))

print('%d failed' % len(bad))
sys.exit(bool(bad))
PY
