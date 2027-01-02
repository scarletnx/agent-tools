#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""swarm_deps.py: what a configure of xspe downloads, fetched for it by the swarm worker, because a task has no network.

xspe pins each file it downloads in cpmfile.json, with its SHA-512. The worker keeps them in a folder that tasks can read
alone, by that sum, and gives the checkout a cpmfile.json that points there. What a machine, a mode and a system need is
only known by configuring, so the worker reads the configure's output while it runs: it names each file that is missing,
the worker fetches that one, if the commit pins it, and CMake tries again. The next task starts with all of them there.

The published plan sets come the same way. Their archives are pinned too (index.tsv has each one's SHA-256), index.tsv is
not: xspe proves each plan again before it takes it.

An address comes from the commit, so only public ones are asked, over https: nothing of the worker's own network. (The
few that xspe pins with http alone are read only by XSPE_REGEN=ON, which no task sets.)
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


def connect(host, port):
    last = OSError('%s has no address on the internet' % host)
    for fam, kind, proto, at in public_address(host, port):
        s = socket.socket(fam, kind, proto)
        s.settimeout(STALL_SEC)
        try:
            s.connect(at)            # the address that was looked at, not the name again
            return s
        except OSError as e:
            s.close()
            last = e
    raise last


class PublicHTTPS(http.client.HTTPSConnection):
    def connect(self):
        self.sock = ssl.create_default_context().wrap_socket(connect(self.host, self.port), server_hostname=self.host)


class Handler(urllib.request.HTTPSHandler):
    def https_open(self, req):
        return self.do_open(PublicHTTPS, req)


OPENER = urllib.request.OpenerDirector()
for h in (Handler(), urllib.request.HTTPRedirectHandler(), urllib.request.HTTPErrorProcessor(), urllib.request.HTTPDefaultErrorHandler(),
          urllib.request.UnknownHandler()):
    OPENER.add_handler(h)


def download(url, path, algorithm, digest, most, opener=None, stop=lambda: False):
    """URL into PATH when it has DIGEST (any file when that is ''), all or nothing. '' or why not"""
    part = path + '.part'
    os.makedirs(os.path.dirname(path), 0o700, exist_ok=True)
    try:
        req = urllib.request.Request(url, headers={'User-Agent': 'curl/8'})
        with (opener or OPENER).open(req, timeout=STALL_SEC) as r, open(part, 'wb') as f:
            have, size = hashlib.new(algorithm), 0
            while True:
                b = r.read(1 << 20)
                if not b:
                    break
                if stop():
                    return 'the worker stops'
                size += len(b)
                if size > most:
                    return 'more than the %d MB that are taken' % (most >> 20)
                have.update(b)
                f.write(b)
        if digest and have.hexdigest() != digest:
            return 'its %s is %s, not %s' % (algorithm, have.hexdigest(), digest)
        os.chmod(part, 0o444)
        os.replace(part, path)
        return ''
    except (OSError, ValueError, http.client.HTTPException) as e:
        return str(getattr(e, 'reason', '') or e) or type(e).__name__
    finally:
        if os.path.exists(part):
            os.unlink(part)


class Deps:
    """FOLDER: the files, each at <SHA-512>/<its name>; USED: where the worker keeps which entries it has needed"""

    def __init__(self, folder, used, log, stop=lambda: False, opener=None, plan_sets=PLAN_SETS):
        self.folder, self.used, self.log, self.stop, self.opener, self.plan_sets = folder, used, log, stop, opener, plan_sets
        self.pins = {}               # SHA-512: (key, url, name)
        self.failed = {}
        self.lock = threading.Lock()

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
            url = e.get('url')
            if not url and e.get('repo'):
                # cmake/cpmutil/CPMUtil.cmake, get_package_url
                url = 'https://%s/%s/%s' % (e.get('git_host', 'github.com'), e['repo'], (
                    'releases/download/%s/%s' % (e.get('version'), e['artifact']) if e.get('artifact') else 'archive/%s.tar.gz' % e.get('version')))
            if not str(url).startswith('https://'):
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
            if self.stop():
                return False
            time.sleep(2 * n)
            why = download(url, self.path(digest), 'sha512', digest, FILE_MOST, self.opener, self.stop)
            if not why:
                self.log('fetched %s for the configure' % key)
                return True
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
            why = download(self.plan_sets + '/' + name, self.folder + '/plan-sets/' + name, 'sha256', '', PLAN_MOST, self.opener, self.stop)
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
        why = download(self.plan_sets + name[len('plan-sets'):], path, 'sha256', digest, PLAN_MOST, self.opener, self.stop) if digest else 'not in the list'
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
