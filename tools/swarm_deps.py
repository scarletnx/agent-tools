#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""swarm_deps.py: what a configure of xspe downloads, fetched for it by the swarm worker, because a task has no network.

xspe pins each file it downloads in cpmfile.json, with its SHA-512. The worker keeps them in a folder that tasks can read
alone, by that sum, and gives the checkout a cpmfile.json that points there. What a machine, a mode and a system need is
only known by configuring, so the worker reads the configure's output while it runs: it names each file that is missing,
the worker fetches that one, if the commit pins it, and CMake tries again. The next task starts with all of them there.

The published plan sets come the same way. Their archives are pinned too (index.tsv has each one's SHA-256), index.tsv is
not: xspe proves each plan again before it takes it.

An address comes from the commit, and who is asked sees the machine's own. So only the servers are asked that the
cpmfile.json of xspe's main names, over https, and on the internet: nothing of the worker's own network. Such a server may
send it on, for what main pins itself to anywhere on the internet (to a mirror), for the rest only to one of them or a
neighbour (github.com to codeload.github.com). A task has so many bytes and so much time, and its end is heard while a
server is silent. (The few that xspe pins with http alone are read only by XSPE_REGEN=ON, which no task sets.)

What stays open: a task chooses which files of those servers are asked for, and a server that counts downloads in public
says so to everybody.
"""
import hashlib
import http.client
import ipaddress
import json
import os
import re
import shutil
import socket
import ssl
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

PLAN_SETS = 'https://github.com/DraChimeraVee/xspe-ci/releases/download'     # XSPE_PLAN_SET_URL's default
PLAN_LISTS = ('plan-sets/index.tsv', 'plan-sets/reads.tsv')
PLAN_RE = re.compile(r'plan-sets/plans-[0-9a-f]{7,40}/[a-z0-9-]+\.tar\.xz')
PLAN_MOST = 64 << 20                 # xspe takes no larger one
FILE_MOST = 2 << 30
TASK_MOST = 4 << 30                  # one task's, all in all, if the owner says nothing else (download_cap_gb)
PINS_MOST = 4 << 20
STALL_SEC = 30                       # a server that sends nothing for so long is given up
TRIES = 3


UNICAST = ipaddress.ip_network('2000::/3')        # all that is given out of IPv6
SIX_TO_FOUR = ipaddress.ip_network('2002::/16')   # an IPv4 address of anybody's in it, and a gateway that goes there
NAT64 = ipaddress.ip_network('64:ff9b::/96')      # as the one before; a network without IPv4 reaches the rest by it


def on_the_internet(ip):
    if ip.version == 6:
        v4 = ip.ipv4_mapped or (ipaddress.ip_address(int(ip) & 0xffffffff) if ip in NAT64 else None)
        if not v4:
            return ip.is_global and ip in UNICAST and ip not in SIX_TO_FOUR
        ip = v4
    return ip.is_global and not ip.is_multicast


def public_address(host, port):
    """The addresses of HOST that are on the internet, and not in this machine or its network"""
    return [(fam, kind, proto, at) for fam, kind, proto, _n, at in socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)
            if on_the_internet(ipaddress.ip_address(at[0].split('%')[0]))]


class Refused(OSError):
    """It is not asked, and would not be another time"""


def kin(host):
    """The name that HOST shares with its neighbours. (co.uk is everybody's: with a short name there are none)"""
    part = host.split('.')
    return '.'.join(part[-2:]) if len(part) > 1 and len(part[-2]) > 3 and not part[-1].isdigit() else host


class PublicHTTPS(http.client.HTTPSConnection):
    def __init__(self, line, host, **how):
        super().__init__(host, **how)
        self.line = line

    def connect(self):
        self.sock = self.line.connect(self.host, self.port)


class Handler(urllib.request.HTTPSHandler):
    def __init__(self, line):
        super().__init__()
        self.line = line

    def https_open(self, req):
        return self.do_open(lambda host, **how: PublicHTTPS(self.line, host, **how), req)


class Line:
    """What one task may download: from the servers HOSTS, MOST bytes in all, and nothing more once WHY_STOP() says why"""

    def __init__(self, hosts=(), why_stop=lambda: '', most=TASK_MOST):
        self.hosts, self.why_stop, self.most, self.had = set(hosts), why_stop, most, 0
        self.sock, self.first, self.anywhere = None, True, False
        self.opener = urllib.request.OpenerDirector()
        for h in (Handler(self), urllib.request.HTTPRedirectHandler(), urllib.request.HTTPErrorProcessor(),
                  urllib.request.HTTPDefaultErrorHandler(), urllib.request.UnknownHandler()):
            self.opener.add_handler(h)

    def connect(self, host, port):
        name = host.lower()
        if name not in self.hosts and (self.first or not (self.anywhere or kin(name) in {kin(h) for h in self.hosts})):
            raise Refused('%s is no server that the cpmfile.json of main names' % host)
        self.first = False
        last = Refused('%s has no address on the internet' % host)
        for fam, kind, proto, at in public_address(host, port):
            if self.why_stop():
                break
            s = socket.socket(fam, kind, proto)
            s.settimeout(STALL_SEC)
            try:
                s.connect(at)        # the address that was looked at, not the name again
                self.sock = ssl.create_default_context().wrap_socket(s, server_hostname=host, do_handshake_on_connect=False)
                self.sock.do_handshake()
                return self.sock
            except OSError as e:
                s.close()
                last = e
        raise last

    def _cut(self, done):
        """Another thread, while a server is asked: it may be silent, or say a letter now and then"""
        while not done.wait(0.5):
            if self.sock and self.why_stop():
                try:
                    socket.socket.shutdown(self.sock, socket.SHUT_RDWR)
                except OSError:
                    pass

    def download(self, url, path, algorithm, digest, most, anywhere=False):
        """URL into PATH when it has DIGEST (any file when that is ''), all or nothing. ANYWHERE: its server may send it on
        to any other on the internet. '' or why not, and whether to ask again"""
        part = path + '.part'
        os.makedirs(os.path.dirname(path), 0o700, exist_ok=True)
        self.sock, self.first, self.anywhere = None, True, anywhere
        done = threading.Event()
        cut = threading.Thread(target=self._cut, args=(done,), daemon=True)
        cut.start()
        try:
            req = urllib.request.Request(url, headers={'User-Agent': 'curl/8'})
            with self.opener.open(req, timeout=STALL_SEC) as r, open(part, 'wb') as f:
                have, size = hashlib.new(algorithm), 0
                while True:
                    b = r.read1(1 << 16)
                    if self.why_stop():
                        return self.why_stop(), False
                    if not b:
                        break
                    size += len(b)
                    self.had += len(b)
                    if size > most:
                        return 'more than the %d MB that are taken' % (most >> 20), False
                    if self.had > self.most:
                        return 'more than the %d MB that one task may download' % (self.most >> 20), False
                    have.update(b)
                    f.write(b)
                if r.length:
                    return 'it ended %d bytes early' % r.length, True
            if digest and have.hexdigest() != digest:
                return 'its %s is %s, not %s' % (algorithm, have.hexdigest(), digest), True
            os.chmod(part, 0o444)
            os.replace(part, path)
            return '', False
        except (OSError, ValueError, http.client.HTTPException) as e:
            cause = getattr(e, 'reason', '')
            return self.why_stop() or str(cause or e) or type(e).__name__, not isinstance(cause, Refused)
        finally:
            done.set()
            cut.join()
            if os.path.exists(part):
                os.unlink(part)


def address_of(e):
    """Where the entry E of a cpmfile.json is, or ''. cmake/cpmutil/CPMUtil.cmake, get_package_url"""
    url = e.get('url')
    if not url and e.get('repo'):
        url = 'https://%s/%s/%s' % (e.get('git_host', 'github.com'), e['repo'], (
            'releases/download/%s/%s' % (e.get('version'), e['artifact']) if e.get('artifact') else 'archive/%s.tar.gz' % e.get('version')))
    return url if str(url).startswith('https://') else ''


class Deps:
    """FOLDER: the files, each at <SHA-512>/<its name>; USED: where the worker keeps which entries it has needed"""

    def __init__(self, folder, used, log, why_stop=lambda: '', most=TASK_MOST, plan_sets=PLAN_SETS):
        self.folder, self.used, self.log, self.plan_sets = folder, used, log, plan_sets
        self.over = ''               # why the task ended, if it did
        self.line = Line({urllib.parse.urlsplit(plan_sets).hostname}, lambda: self.over or why_stop(), most)
        self.pins = {}               # SHA-512: (key, url, name)
        self.mains = set()           # the addresses that main pins
        self.failed = {}
        self.lock = threading.Lock()

    def take_main(self, text):
        """TEXT, the cpmfile.json of main: its servers are those that are asked"""
        self.mains = {address_of(e) for e in json.loads(text).values() if isinstance(e, dict)} - {''}
        self.line.hosts |= {urllib.parse.urlsplit(url).hostname for url in self.mains}

    def take_pins(self, text):
        """TEXT, a cpmfile.json, with each url one of a file in the folder"""
        if len(text) > PINS_MOST:
            raise ValueError('cpmfile.json has %d bytes' % len(text))
        pins = json.loads(text)
        if not isinstance(pins, dict):
            raise ValueError('cpmfile.json is no table')
        self.pins, self.failed = {}, {}
        for key, e in pins.items():
            if not isinstance(e, dict) or not re.fullmatch('[0-9a-f]{128}', str(e.get('hash', ''))):
                continue
            url = address_of(e)
            if not url:
                continue
            name = re.sub('[^A-Za-z0-9._+-]', '_', url.rstrip('/').rsplit('/', 1)[-1])[-100:]
            if name in ('.', '..'):
                name = 'file'
            self.pins[e['hash']] = (key, url, name)
            e['url'] = 'file://' + self.path(e['hash'])
        return json.dumps(pins, indent=4) + '\n'

    def path(self, digest):
        return os.path.join(self.folder, digest, self.pins[digest][2])

    def plan_url(self):
        return 'file://' + self.folder + '/plan-sets'

    def fetch(self, digest):
        """True when the file came now"""
        key, url, _name = self.pins[digest]
        if os.path.exists(self.path(digest)) or digest in self.failed:
            return False
        for n in range(TRIES):
            if self.line.why_stop():
                return False
            time.sleep(2 * n)
            why, again = self.line.download(url, self.path(digest), 'sha512', digest, FILE_MOST, anywhere=url in self.mains)
            if not why:
                self.log('fetched %s for the configure' % key)
                return True
            if not again:
                break
        if self.line.why_stop():
            return False
        self.failed[digest] = why
        self.log('could not fetch %s (%s): %s' % (key, url, why))
        return False

    def fetch_known(self):
        """Before a configure: what earlier ones needed, and the lists of the published plan sets"""
        for digest, (key, _u, _n) in sorted(self.pins.items()):
            if key in self._used():
                self.fetch(digest)
        for name in PLAN_LISTS:
            # xspe asks for <url>/plan-sets/index.tsv, and for <url>/plans-<commit>/<name>.tar.xz
            why, _ = self.line.download(self.plan_sets + '/' + name, self.folder + '/plan-sets/' + name, 'sha256', '', PLAN_MOST)
            if why:
                self.log('no list of plan sets (%s): %s' % (name, why))

    def _used(self):
        try:
            with open(self.used, encoding='utf-8') as f:
                return set(json.load(f))
        except (OSError, ValueError):
            return set()

    def fetch_named(self, text):
        """Fetch what TEXT, a configure's output, says it has not. How many came"""
        came, keys = 0, set()
        with self.lock:
            for digest in dict.fromkeys(re.findall('[0-9a-f]{128}', text)):
                if digest in self.pins and self.folder + '/' + digest in text:
                    keys.add(self.pins[digest][0])
                    came += self.fetch(digest)
                    if os.path.exists(self.path(digest)):
                        os.utime(os.path.dirname(self.path(digest)))
            for name in dict.fromkeys(PLAN_RE.findall(text)):
                came += self._fetch_plans(name)
            if keys - self._used():
                with open(self.used + '.new', 'w', encoding='utf-8') as f:
                    json.dump(sorted(keys | self._used()), f)
                os.replace(self.used + '.new', self.used)
        return came

    def _fetch_plans(self, name):
        path = os.path.join(self.folder, name)
        if os.path.exists(path) or name in self.failed:
            return 0
        commit, file = name[len('plan-sets/plans-'):-len('.tar.xz')].split('/')
        digest = ''
        with open(self.folder + '/plan-sets/' + PLAN_LISTS[0], encoding='utf-8', errors='replace') as f:
            for line in f:
                part = line.rstrip('\r\n').split('\t')
                if part[:2] == [commit, file] and len(part) == 4:
                    digest = part[2]
        why = self.line.download(self.plan_sets + name[len('plan-sets'):], path, 'sha256', digest, PLAN_MOST)[0] if digest else 'not in the list'
        self.log('plan set %s of %s: %s' % (file, commit[:9], why or 'fetched'))
        if why:
            self.failed[name] = why
        return not why

    def prune(self, room):
        """Delete the files longest not asked for until ROOM() says that it is enough"""
        every = [os.path.join(self.folder, n) for n in os.listdir(self.folder)] if os.path.isdir(self.folder) else []
        for p in sorted(every, key=lambda p: os.lstat(p).st_mtime):
            if room():
                break
            shutil.rmtree(p)


class Watch:
    """While a configure writes LOG: fetch what it says it lacks. With Watch(...) as w: run it; w.came, how many came"""

    def __init__(self, deps, log):
        self.deps, self.path, self.came = deps, log, 0
        self.done = threading.Event()
        self.thread = threading.Thread(target=self._run, daemon=True)

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, *_):
        self.done.set()
        self.thread.join()

    def _run(self):
        at, rest = 0, ''
        while True:
            last = self.done.wait(0.5)
            if os.path.exists(self.path):
                with open(self.path, 'rb') as f:
                    f.seek(at)
                    b = f.read(8 << 20)
                at += len(b)
                text = rest + b.decode('utf-8', 'replace')
                whole, _, rest = text.rpartition('\n')
                rest = rest[-8192:]
                try:
                    self.came += self.deps.fetch_named(whole if not (last and not b) else text)
                except OSError as e:
                    self.deps.log('the files for the configure: %s' % e)
                if b:
                    continue
            if last:
                break
