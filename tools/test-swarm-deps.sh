#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Tests swarm_deps.py: only pinned files with their sum come, only from the internet and over https, and the cpmfile.json
# names them.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d)
trap 'rm -rf "${T:?}"' EXIT
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=test -addext subjectAltName=IP:127.0.0.1,DNS:localhost \
    -keyout "$T/key.pem" -out "$T/cert.pem" 2>/dev/null || { echo "FAIL openssl makes no certificate"; exit 1; }
export SSL_CERT_FILE=$T/cert.pem
python3 -B - "$HERE" "$T" <<'PY'
import hashlib, http.server, json, os, ssl, sys, threading, time, urllib.request
sys.path.insert(0, sys.argv[1])
T = sys.argv[2]
import swarm_deps as sd
bad = []
def ok(name, cond, extra=''):
    print(('ok   ' if cond else 'FAIL ') + name + ('' if cond else ' :: %s' % (extra,)))
    if not cond:
        bad.append(name)

served, asked = {}, []
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        asked.append(self.path)
        if self.path.startswith('/to/'):
            self.send_response(302)
            self.send_header('Location', self.path[4:])
            self.end_headers()
            return
        b = served.get(self.path)
        self.send_response(200 if b is not None else 404)
        self.send_header('Content-Length', str(len(b or b'')))
        self.end_headers()
        self.wfile.write(b or b'')
    def log_message(self, *a):
        pass
def serve(tls=True):
    s = http.server.ThreadingHTTPServer(('127.0.0.1', 0), H)
    if tls:
        c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        c.load_cert_chain(T + '/cert.pem', T + '/key.pem')
        s.socket = c.wrap_socket(s.socket, server_side=True)
    threading.Thread(target=s.serve_forever, daemon=True).start()
    return s.server_port
port, other, clear = serve(), serve(), serve(False)
base = 'https://127.0.0.1:%d' % port
here = urllib.request.build_opener(urllib.request.ProxyHandler({}))      # may ask this machine, as a worker may not
sd.time.sleep, sleep = lambda s: None, time.sleep
sha = lambda b, a='sha512': hashlib.new(a, b).hexdigest()
p = T + '/one/file'

# --- where it asks
served['/a'] = b'aaaa'
for url in (base + '/a', 'https://localhost:%d/a' % port, 'https://[::1]:%d/a' % port, 'https://[::ffff:127.0.0.1]:%d/a' % port, 'https://192.168.1.1/a', 'https://10.0.0.1/a',
            'https://169.254.169.254/a', 'https://100.64.0.1/a'):
    why = sd.download(url, p, 'sha512', '', 100)
    ok('asks nobody in this network: %s' % url.replace(str(port), 'PORT'), 'no address on the internet' in why and not asked and not os.path.exists(p), why)
real_names = sd.socket.getaddrinfo
for at, there in (('1.1.1.1', True), ('224.0.0.1', False), ('2606:4700::1111', True), ('fe80::1', False), ('fd00::1', False), ('fec0::1', False), ('ff02::1', False), ('::127.0.0.1', False),
                  ('64:ff9b::1.1.1.1', True), ('64:ff9b::127.0.0.1', False), ('64:ff9b::192.168.1.1', False), ('64:ff9b:1::1.1.1.1', False), ('2002:7f00:1::1', False), ('2002:c0a8:101::1', False)):
    sd.socket.getaddrinfo = lambda h, n, **k: [(10, 1, 6, '', (at, n))]
    got = sd.public_address('name.example', 443)
    ok('%s is %s' % (at, 'on the internet' if there else 'not: it may lead into this network'), bool(got) == there, got)
sd.socket.getaddrinfo = real_names
for url in ('file:///etc/passwd', 'ftp://example.org/a'):
    why = sd.download(url, p, 'sha512', '', 1 << 20)
    ok('takes no %s' % url.split(':')[0], why and not os.path.exists(p), why)
real = sd.public_address
sd.public_address = lambda h, n: [(2, 1, 6, ('127.0.0.1', n))] if n in (port, clear) else real(h, n)
ok('(the same with the address allowed does ask)', sd.download(base + '/a', p, 'sha512', sha(b'aaaa'), 100) == '' and open(p).read() == 'aaaa')
os.unlink(p)
asked.clear()
why = sd.download(base + '/to/https://127.0.0.1:%d/a' % other, p, 'sha512', '', 100)
ok('a server on the internet cannot send it there either', 'no address on the internet' in why and len(asked) == 1 and not os.path.exists(p), (why, asked))
asked.clear()
why = sd.download('http://127.0.0.1:%d/a' % clear, p, 'sha512', sha(b'aaaa'), 100)
ok('it asks over https alone', why and not asked and not os.path.exists(p), (why, asked))
sd.shutil.rmtree(T + '/one')
asked.clear()
why = sd.download(base + '/to/http://127.0.0.1:%d/a' % clear, p, 'sha512', sha(b'aaaa'), 100)
ok('and a server cannot send it to one without', why and len(asked) == 1 and not os.path.exists(p), (why, asked))
sd.shutil.rmtree(T + '/one')
sd.public_address = real

# --- what it keeps
ok('another sum: nothing stays', sd.download(base + '/a', p, 'sha512', sha(b'b'), 100, here).startswith('its sha512 is') and not os.listdir(T + '/one'))
ok('too long: nothing stays', sd.download(base + '/a', p, 'sha512', sha(b'aaaa'), 3, here).startswith('more than') and not os.listdir(T + '/one'))
ok('404: nothing stays', sd.download(base + '/none', p, 'sha512', '', 3, here) and not os.listdir(T + '/one'))

# --- the pins
log = []
new = lambda name='': sd.Deps(T + '/dl' + name, T + '/used.json', log.append, opener=here, plan_sets=base)
served.update({'/x/one.tar.gz': b'1' * 10, '/x/two.tar.gz': b'2' * 10, '/x/wrong.tar.gz': b'evil'})
pins = {
    'one': {'url': base + '/x/one.tar.gz', 'hash': sha(b'1' * 10), 'version': '1'},
    'two': {'url': base + '/x/two.tar.gz', 'hash': sha(b'2' * 10)},
    'wrong': {'url': base + '/x/wrong.tar.gz', 'hash': sha(b'good')},
    'tag': {'repo': 'o/r', 'version': 'v1', 'hash': 'a' * 128},
    'art': {'repo': 'o/r', 'version': 'v1', 'artifact': 'x.7z', 'git_host': 'codeberg.org', 'hash': 'b' * 128},
    'loose': {'url': base + '/x/one.tar.gz'},
    'local': {'url': 'file:///etc/passwd', 'hash': 'c' * 128},
    'system': {'package': 'Foo', 'min_version': '1'},
    'clear': {'url': 'http://127.0.0.1:%d/x/one.tar.gz' % clear, 'hash': 'd' * 128},
}
d = new()
out = json.loads(d.take_pins(json.dumps(pins)))
ok('each pinned url is a file of the folder', out['one']['url'] == 'file://' + T + '/dl/' + sha(b'1' * 10) + '/one.tar.gz')
ok('the rest of the entry stays', out['one']['version'] == '1' and out['system'] == pins['system'])
ok('what has no sum stays as it is', out['loose'] == pins['loose'] and out['local'] == pins['local'])
ok('and what has no https', out['clear'] == pins['clear'], out['clear'])
ok('a repository has the address that CPMUtil gives it', d.pins['a' * 128][1] == 'https://github.com/o/r/archive/v1.tar.gz'
   and d.pins['b' * 128][1] == 'https://codeberg.org/o/r/releases/download/v1/x.7z', d.pins)
served['/plan-sets/index.tsv'] = b''
served['/plan-sets/reads.tsv'] = b'r\n'
asked.clear()
d.fetch_known()
ok('at first only the lists of plan sets are asked for', sorted(asked) == ['/plan-sets/index.tsv', '/plan-sets/reads.tsv'], asked)
ok('a name that is not pinned, or not as a missing file, brings nothing',
   d.fetch_named('Downloading URL to %s %s\n' % ('d' * 128, sha(b'1' * 10))) == 0 and not os.path.exists(d.path(sha(b'1' * 10))))
line = lambda b, n: '-- Downloading file://%s/dl/%s/%s to /x\n' % (T, sha(b), n)
ok('what the output names comes', d.fetch_named(line(b'1' * 10, 'one.tar.gz')) == 1 and open(d.path(sha(b'1' * 10)), 'rb').read() == b'1' * 10
   and not os.path.exists(d.path(sha(b'2' * 10))))
ok('and once', d.fetch_named(line(b'1' * 10, 'one.tar.gz')) == 0)
asked.clear()
ok('with a wrong sum it does not', d.fetch_named(line(b'good', 'wrong.tar.gz')) == 0 and not os.path.exists(d.path(sha(b'good')))
   and any('wrong' in x and 'its sha512 is' in x for x in log), log)
ok('and is not asked for without end', d.fetch_named(line(b'good', 'wrong.tar.gz')) == 0 and len(asked) == sd.TRIES, asked)
e = new('2')
e.take_pins(json.dumps(pins))
e.fetch_known()
ok('the next time it is there before', os.path.exists(e.path(sha(b'1' * 10))) and not os.path.exists(e.path(sha(b'2' * 10))))
for text in ('[1]', '{"a": 3, "b": {"hash": 7}}', 'not json', '[' * 100000):
    try:
        new('3').take_pins(text)
        how = 'taken'
    except (ValueError, RecursionError) as x:
        how = type(x).__name__
    ok('a cpmfile.json %.12s ends in no other way' % text, True, how)

for url in ('https://example.org/..', 'https://example.org/.', 'https://example.org/../', 'https://example.org/a/..//', 'https://example.org/%2e%2e', 'https://example.org', 'https://'):
    e = new('3')
    try:
        e.take_pins(json.dumps({'x': {'url': url, 'hash': 'e' * 128}}))
        name = e.pins['e' * 128][2]
    except IndexError as x:
        name = repr(x)
    ok('%s names a file' % url, name not in ('', '.', '..') and '/' not in name and 'Error' not in name, name)

# --- plan sets
ar = b'plans of c' * 9
served['/plan-sets/index.tsv'] = b'c0ffee12\tps1-x86-64\t%s\t90\n' % sha(ar, 'sha256').encode() + b'c0ffee12\tbad\t%s\t4\n' % (b'0' * 64)
served['/plans-c0ffee12/ps1-x86-64.tar.xz'] = served['/plans-c0ffee12/bad.tar.xz'] = served['/plans-c0ffee12/none.tar.xz'] = ar
d.fetch_known()
pl = lambda n: 'file://%s/dl/plan-sets/plans-c0ffee12/%s.tar.xz could not be had\n' % (T, n)
ok('a plan set of the list comes, by its sum', d.fetch_named(pl('ps1-x86-64')) == 1 and open(T + '/dl/plan-sets/plans-c0ffee12/ps1-x86-64.tar.xz', 'rb').read() == ar, log)
ok('with another sum, or not in the list, it does not', d.fetch_named(pl('bad') + pl('none')) == 0 and len(os.listdir(T + '/dl/plan-sets/plans-c0ffee12')) == 1)
ok('a name that climbs out is no plan set', not sd.PLAN_RE.search('plan-sets/plans-c0ffee12/../../x.tar.xz'))

# --- while a configure runs
path = T + '/configure.log'
with sd.Watch(d, path) as w:
    with open(path, 'w') as f:
        f.write('-- hello\n' + line(b'2' * 10, 'two.tar.gz')[:60])
        f.flush()
        sleep(1)
        half = w.came
        f.write(line(b'2' * 10, 'two.tar.gz')[60:].rstrip())     # and no end of line
ok('it reads along, whole lines, and the last one', half == 0 and w.came == 1 and os.path.exists(d.path(sha(b'2' * 10))), (half, w.came))

# --- room
os.utime(os.path.dirname(d.path(sha(b'1' * 10))), (1, 1))
d.prune(lambda: len(os.listdir(T + '/dl')) <= 2)
ok('the longest not asked for goes first', not os.path.exists(d.path(sha(b'1' * 10))) and os.path.exists(d.path(sha(b'2' * 10))))
halt = sd.Deps(T + '/dl4', T + '/used4.json', log.append, stop=lambda: True, opener=here, plan_sets=base)
halt.take_pins(json.dumps(pins))
ok('a worker that stops fetches nothing more', halt.fetch_named(line(b'1' * 10, 'one.tar.gz').replace('/dl/', '/dl4/')) == 0 and not halt.failed)
print('%d failed' % len(bad))
sys.exit(1 if bad else 0)
PY
