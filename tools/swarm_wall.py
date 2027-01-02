#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""swarm_wall.py: the wall around a swarm task. What a commit says to run (its CMake files, compiles and tests) sees the
system's programs, the commit's own files and one folder to write in. Nothing else is there: no home, no key of the
worker's, no network, no card but the one allowed; and no process of it is left after a step.

Linux: bubblewrap, a new one for each step. FreeBSD: one jail. Root makes it (swarm-join.sh --start) and starts two
programs, the worker outside and `serve` inside, with a socket between them that nobody else has; nothing of root's stays
on the machine itself. A machine with neither has no wall, and its worker takes no task. Nor does one where a task could
take all the memory or fill the disk: the kernel keeps them to a part of each (a cgroup, or rctl for the jail; and a
filesystem of the worker's own, of the size that the machine's owner gave).

The worker (lock_join.py) uses wall_of(), Wall.command(), Wall.prove() and Zone. The commands here are for swarm-join.sh
(as root) and for the wall itself (client; serve, in, junit and look run inside):

    swarm_wall.py disk DIR USER GB [--busy]                           DIR/home on a filesystem of GB (--busy: a worker runs)
    swarm_wall.py disk-down DIR                                       and away with it
    swarm_wall.py copies FOLDER                                       say what a copy of main's caches costs there
    swarm_wall.py cage DIR USER                                       Linux: make the cgroup that tasks run in
    swarm_wall.py cage-down DIR                                       and take it away
  FreeBSD:

    swarm_wall.py up DIR USER WORK [--card NODE]... [--ro PATH]...    make the jail; DIR/etc/made gets what is made
    swarm_wall.py launch DIR USER LOG -- WORKER...                    start `serve` in it, and the worker with the socket
    swarm_wall.py down DIR                                            take the jail and its mounts away
"""
import glob
import json
import os
import pwd
import re
import shutil
import signal
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.realpath(__file__))
FREEBSD = sys.platform.startswith('freebsd')

# What a task may read of the system, each path by itself: all of /usr would bring /usr/local/etc, /usr/home and a
# server's other jails with it. A * is for what has the system's or a version's name.
SYSTEM = {
    'linux': ('/bin', '/sbin', '/lib', '/lib32', '/lib64', '/usr/bin', '/usr/sbin', '/usr/lib', '/usr/lib32', '/usr/lib64',
              '/usr/libexec', '/usr/include', '/usr/share', '/usr/*-linux-*',
              '/etc/ld.so.cache', '/etc/ld.so.conf', '/etc/ld.so.conf.d', '/etc/alternatives', '/etc/clang', '/etc/fonts',
              '/etc/vulkan', '/sys/devices/system/cpu', '/sys/devices/system/node'),
    'freebsd': ('/bin', '/sbin', '/lib', '/libexec', '/usr/bin', '/usr/sbin', '/usr/lib', '/usr/lib32', '/usr/libexec',
                '/usr/include', '/usr/libdata', '/usr/share', '/usr/local/bin', '/usr/local/sbin', '/usr/local/lib',
                '/usr/local/libexec', '/usr/local/include', '/usr/local/share', '/usr/local/llvm*'),
}
# On Linux what somebody put in /usr/local is his own, and no task's business, unless one of these is there.
LOCAL = ('/usr/local/bin', '/usr/local/sbin', '/usr/local/lib', '/usr/local/lib64', '/usr/local/libexec', '/usr/local/include',
         '/usr/local/share')
TOOLS = ('python3', 'git', 'cmake', 'ctest', 'ninja', 'cc', 'c++', 'ccache')
# Of /proc: how this machine starts, what its disks are called, and which start of it this is. No build reads them.
HIDDEN_PROC = ('/proc/cmdline', '/proc/partitions', '/proc/diskstats', '/proc/mdstat', '/proc/swaps', '/proc/sys/kernel/random/boot_id')
INSIDE = '/wall'                 # where this file and shared-test.py are, inside
OWN = ('swarm_wall.py', 'shared-test.py')
TMP_SHARE = 4                    # /tmp, inside, is memory: at most this part of the machine's
PROCS_A_CPU = 256                # the most processes a task may have, for each processor
CAGE = '/sys/fs/cgroup/xspe-swarm'
NEAR = 0.9                       # a task in the jail that failed with this part of its memory in use ran out of it
REQUEST_MAX = 1 << 20            # a request to `serve`: a command and a folder
WALL_GONE = 97                   # what `client` ends with when nobody answers


class NoWall(Exception):
    """This machine has no wall, or one with a hole: no task runs here."""


def system_paths(kind):
    # exists, not lexists: a link to nowhere, which a system has after a package went, can be mounted by neither wall
    have = SYSTEM[kind]
    if kind == 'linux' and any(is_under(os.path.realpath(t), '/usr/local') or t.startswith('/usr/local/')
                               for t in [sys.executable] + [shutil.which(t) or '' for t in TOOLS]):
        have += LOCAL
    return [p for pat in have for p in (sorted(glob.glob(pat)) if '*' in pat else [pat]) if os.path.exists(p)]


def memory_bytes():
    return os.sysconf('SC_PAGE_SIZE') * os.sysconf('SC_PHYS_PAGES')


def is_under(path, folder):
    return path == folder or path.startswith(folder.rstrip('/') + '/')


def remove(path):
    """Delete PATH and all in it, also what a task made unreadable or undeletable. A link goes, not what it points to."""
    try:
        mode = os.lstat(path).st_mode
    except FileNotFoundError:
        return
    if stat.S_ISDIR(mode):
        # the system's own tools: they take a tree of any depth, and follow no link in it
        for tool in ((['chflags', '-R', '0'],) if FREEBSD else ()) + (['chmod', '-R', 'u+rwx'], ['rm', '-rf']):
            subprocess.run(tool + [path], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if os.path.lexists(path):
            raise OSError('%s cannot be deleted' % path)
    else:
        os.unlink(path)


# ---------------------------------------------------------------- the wall, as the worker sees it

class Wall:
    """RO and WRITE: the folders a task sees beside the system, at the same paths as outside. HIDE: what must not be there"""
    fds = ()

    def __init__(self, ro, write, hide, cards=()):
        self.ro, self.write, self.hide, self.cards = list(ro), list(write), list(hide), list(cards)
        for p in self.ro + self.write:
            for h in self.hide:
                if is_under(h, p):
                    raise NoWall('%s would show %s to every task' % (p, h))

    def shows(self, path):
        return any(is_under(path, p) for p in system_paths('freebsd' if FREEBSD else 'linux') + self.ro)

    def command(self, argv, cwd, env, make=()):
        """What to start, outside, so that ARGV runs inside; MAKE: folders to make first. They are made inside, because
        what a task left there may be a link."""
        return self._command([sys.executable, '-I', '-B', INSIDE + '/swarm_wall.py', 'in', *make, '--', *argv], cwd, env)

    def output(self, argv, cwd, env, timeout, most):
        """(exit code, output of at most MOST bytes) of ARGV inside"""
        p = subprocess.Popen(self.command(argv, cwd, env), stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                             stderr=subprocess.DEVNULL, pass_fds=self.fds, start_new_session=True)
        end = time.monotonic() + timeout
        got = bytearray()
        try:
            os.set_blocking(p.stdout.fileno(), False)
            while time.monotonic() < end and len(got) <= most:
                part = p.stdout.read(1 << 20)
                if part == b'':
                    return p.wait(timeout=30), bytes(got)
                if part:
                    got += part
                else:
                    time.sleep(0.02)
            return -1, b''
        finally:
            try:
                os.killpg(p.pid, signal.SIGKILL)
            except OSError:
                pass
            p.wait()
            p.stdout.close()

    def prove(self):
        """Look from inside. Raises NoWall when something is there that should not be, or nothing runs at all."""
        with socket.socket() as s:
            s.bind(('127.0.0.1', 0))
            s.listen(1)
            ask = {'hide': self.hide, 'ro': self.ro + [INSIDE, '/usr/bin'], 'write': self.write, 'port': s.getsockname()[1],
                   'cards': self.cards}
            p = subprocess.run(self.command([sys.executable, '-I', '-B', INSIDE + '/swarm_wall.py', 'look', json.dumps(ask)], '/', {}),
                               stdin=subprocess.DEVNULL, capture_output=True, text=True, pass_fds=self.fds, timeout=120)
        if p.returncode != 0 or not p.stdout.startswith('['):
            raise NoWall('nothing runs in it: ' + (((p.stderr or p.stdout).strip().splitlines() or ['exit %d' % p.returncode])[-1])[:300]
                         + self.why_not())
        holes = json.loads(p.stdout)
        if holes:
            raise NoWall('it has holes: ' + '; '.join(holes))

    def why_not(self):
        return ''

    def peak_kb(self):
        """The most memory that the last command's processes had at one time, where the worker cannot see them itself"""
        return 0

    def ran_out(self, _peak_kb):
        """Whether the kernel stopped something of the last command for its memory. Then it says nothing of the commit."""
        return False


class Bubblewrap(Wall):
    def __init__(self, *args, **kw):
        super().__init__(*args, **kw)
        self.bwrap = shutil.which('bwrap')
        if not self.bwrap:
            raise NoWall('bubblewrap is missing (the package is called bubblewrap): a task runs behind it or not at all')
        self.cage = os.environ.get('SWARM_TEST_CAGE', CAGE)
        try:
            with open(self.cage + '/task/memory.max', encoding='ascii') as f:
                self.most = int(f.read())
        except (OSError, ValueError):       # not there, or "max"
            raise NoWall('nothing keeps a task from taking all the memory: start the worker with swarm-join.sh --start, which '
                         'makes the cgroup %s for it' % self.cage) from None
        self.kills = self._kills()

    def _kills(self):
        try:
            with open(self.cage + '/task/memory.events', encoding='ascii') as f:
                return sum(int(n) for k, n in (ln.split() for ln in f) if k == 'oom_kill')
        except OSError:
            return 0

    def ran_out(self, _peak_kb):
        was, self.kills = self.kills, self._kills()
        return self.kills > was

    def why_not(self):
        on = '/proc/sys/kernel/apparmor_restrict_unprivileged_userns'
        if os.path.exists(on) and open(on).read().strip() == '1':
            return ('. This system lets no ordinary user make a user namespace: give bwrap an AppArmor profile with "userns,", '
                    'or set kernel.apparmor_restrict_unprivileged_userns=0')
        return ''

    def _command(self, argv, cwd, env):
        a = [self.bwrap, '--unshare-user', '--unshare-ipc', '--unshare-pid', '--unshare-net', '--unshare-uts',
             '--unshare-cgroup-try', '--disable-userns', '--cap-drop', 'ALL', '--die-with-parent', '--new-session',
             '--hostname', 'wall', '--clearenv']
        for k, v in sorted(env.items()):
            a += ['--setenv', k, v]
        a += ['--proc', '/proc', '--dev', '/dev', '--size', str(memory_bytes() // TMP_SHARE), '--tmpfs', '/tmp']
        for p in HIDDEN_PROC:
            a += ['--ro-bind', '/dev/null', p] * os.path.exists(p)
        for p in system_paths('linux'):
            a += ['--symlink', os.readlink(p), p] if os.path.islink(p) and p.count('/') == 1 else ['--ro-bind', p, p]
        for name in OWN:
            a += ['--ro-bind', os.path.join(HERE, name), INSIDE + '/' + name]
        for node in self.cards:
            a += ['--dev-bind', node, node]
            # libdrm finds the card's numbers by way of /sys/dev/char
            dev = '/sys/dev/char/%d:%d' % (os.major(os.stat(node).st_rdev), os.minor(os.stat(node).st_rdev))
            pci = os.path.realpath(dev + '/device')
            a += ['--ro-bind', pci, pci, '--symlink', os.path.realpath(dev), dev]
        for p in self.ro:
            a += ['--ro-bind', p, p]
        for p in self.write:
            a += ['--bind', p, p]
        # Into the cage first: what does not get there does not run
        return (['/bin/sh', '-c', 'echo 0 > "$0" && exec "$@"', self.cage + '/task/cgroup.procs'] + a
                + ['--remount-ro', '/', '--chdir', cwd, '--'] + argv)


class Jail(Wall):
    def __init__(self, *args, **kw):
        super().__init__(*args, **kw)
        fd = os.environ.get('XSPE_WALL_FD', '')
        if not fd.isdigit():
            raise NoWall('the jail for the tasks is not there: start the worker with swarm-join.sh --start')
        self.fds = (int(fd),)
        self.most = int(os.environ['XSPE_WALL_MEMORY'])

    def _command(self, argv, cwd, env):
        return [sys.executable, '-I', '-B', os.path.join(HERE, 'swarm_wall.py'), 'client', str(self.fds[0]), cwd, '--',
                '/usr/bin/env', '-i'] + ['%s=%s' % kv for kv in sorted(env.items())] + argv

    def peak_kb(self):
        mine, theirs = socket.socketpair()
        with mine, theirs, socket.socket(fileno=os.dup(self.fds[0])) as line:
            try:
                socket.send_fds(line, [b'?'], [theirs.fileno()])
                theirs.close()
                mine.settimeout(120)         # it answers when the last command and all that it started is gone
                return struct.unpack('>q', mine.recv(8, socket.MSG_WAITALL))[0]
            except (OSError, struct.error) as e:
                raise NoWall('the jail does not say what the last command had in memory: %s' % e)

    def ran_out(self, peak_kb):
        return peak_kb * 1024 > self.most * NEAR        # rctl kills, and tells nobody


def wall_of(ro, write, hide, cards=()):
    if sys.platform.startswith('linux'):
        return Bubblewrap(ro, write, hide, cards)
    if FREEBSD:
        return Jail(ro, write, hide, cards)
    raise NoWall('there is no wall for %s yet: tasks run on Linux and FreeBSD' % sys.platform)


# ---------------------------------------------------------------- the folder that tasks write in

class NoRoom(Exception):
    """The copy that a commit starts from does not fit"""


class Zone:
    """WORK/zone, the one folder a task can write in (its builds and caches), and whose turn it has. What main's tasks left
    is never there for a branch's to change: it is parked beside, where no task sees it. A commit of a branch starts from a
    copy of it, and what its tasks leave is there for that same commit and kit alone: a later commit of the same branch may
    be somebody else's, and a library or a ccache entry that an earlier one left would be in its result."""
    KEEP = ('caches/cpm', 'caches/xspe-search', 'caches/xspe-deps', 'caches/xspe-ctil', 'caches/ccache', 'builds/%s')

    def __init__(self, work):
        self.path = os.path.join(work, 'zone')
        self.parked = os.path.join(work, 'parked')
        self.note = os.path.join(work, 'zone.json')

    def _write(self, kind, sha='', kit=''):
        with open(self.note + '.new', 'w', encoding='ascii') as f:
            json.dump({'kind': kind, 'sha': sha, 'kit': kit}, f)
        os.replace(self.note + '.new', self.note)

    def _was(self):
        try:
            with open(self.note, encoding='ascii') as f:
                was = json.load(f)
        except (OSError, ValueError):
            return {}
        return was if isinstance(was, dict) else {}

    @staticmethod
    def _empty(path):
        for name in os.listdir(path):
            remove(os.path.join(path, name))

    @staticmethod
    def _move(a, b):
        for name in os.listdir(a):
            os.rename(os.path.join(a, name), os.path.join(b, name))

    def enter(self, sha, on_main, kit, room):
        """Make it ready for a task of SHA that builds in builds/KIT. ROOM(): the bytes a copy may take. Raises NoRoom"""
        for d in (self.path, self.parked):
            os.makedirs(d, 0o700, exist_ok=True)
        was = self._was()
        kind = was.get('kind')
        want = 'main' if on_main else 'branch'
        if kind not in ('main', 'branch', 'none'):       # new, or ended halfway through a move: nobody knows whose it is
            self._empty(self.path)
            self._empty(self.parked)
            kind = 'none'
        if kind == 'main' and want == 'branch':
            self._write('moving')
            self._move(self.path, self.parked)
            kind = 'none'
        elif kind == 'branch' and (want == 'main' or (was.get('sha'), was.get('kit')) != (sha, kit)):
            kind = 'none'
        if kind == 'none':
            self._write('none')
            self._empty(self.path)
            if want == 'main':
                self._write('moving')
                self._move(self.parked, self.path)
            else:
                self._copy(kit, room)
        self._write(want, *(() if want == 'main' else (sha, kit)))

    def let_go(self):
        """What a commit of a branch left goes: it is of use for more tasks of that one commit"""
        if self._was().get('kind') == 'branch':
            self._write('none')
            self._empty(self.path)

    def _copy(self, kit, room):
        names = [n.replace('%s', kit) for n in self.KEEP]
        names = [n for n in names if is_folder(self.parked, *n.split('/')) and os.listdir(os.path.join(self.parked, n))]
        shared = clones(self.path)
        size = sum(tree_bytes(os.path.join(self.parked, n)) for n in names)
        # A clone takes its names and dates, 2 % where it was measured; but a quota of ZFS counts it whole
        need, free = size // 20 if shared and filesystem(self.path) != 'zfs' else size, room()
        if need > free:
            raise NoRoom("a branch's commit starts from a copy of main's caches and build, which takes %.2f GB here, and %.2f GB are "
                         'free for it: this worker needs more disk (swarm-join.sh --disk-gb)' % (need / 2**30, max(0, free) / 2**30))
        for name in names:
            to = os.path.join(self.path, name)
            os.makedirs(os.path.dirname(to), 0o700, exist_ok=True)
            subprocess.run(['cp', '-a'] + ['--reflink=auto'] * (shared and not FREEBSD) + [os.path.join(self.parked, name), to], check=True)


def clones(folder):
    """Whether a copy in FOLDER shares its blocks with what it was made from until one of them changes (a reflink)"""
    if FREEBSD:
        try:
            return os.pathconf(folder, 69) > 0      # _PC_CLONE_BLKSIZE, of FreeBSD 15: cp asks for it by itself
        except (OSError, ValueError):
            return False
    with tempfile.TemporaryDirectory(dir=folder) as d:
        with open(d + '/a', 'wb') as f:
            f.write(bytes(1 << 16))
        return subprocess.run(['cp', '--reflink=always', d + '/a', d + '/b'], stderr=subprocess.DEVNULL).returncode == 0


def filesystem(folder):
    """The name of its kind: xfs, ext4, zfs, ufs..."""
    return subprocess.run(['df', '-PT', folder], stdout=subprocess.PIPE, text=True, check=True).stdout.split('\n')[1].split()[1]


def copies(folder):
    """For who lends the machine: what each commit of a branch costs it before it begins, as it was measured once"""
    kind, shared = filesystem(folder), clones(folder)
    return "Each commit of a branch starts from a copy of main's caches. On this filesystem (%s) " % kind + (
        'it is a clone: about 10 s for 5 GB, and hardly any disk, but the quota counts it whole.' if shared and kind == 'zfs' else
        'it is a clone: about 12 s for 5 GB, and hardly any disk.' if shared else
        'it is a whole one: about 1.5 minutes for 5 GB, and as much disk again. A ZFS dataset with a quota, mounted there before the '
        'set-up, makes clones.' if FREEBSD else
        'it is a whole one: about 3 to 4.5 minutes for 5 GB, and as much disk again. XFS makes clones: with mkfs.xfs here (xfsprogs), '
        'set it up again with another --disk-gb.')


def is_folder(top, *parts):
    """Whether TOP/PARTS... is a folder with no link on the way from TOP: what is in a zone, tasks made."""
    for p in parts:
        top = os.path.join(top, p)
        if not os.path.isdir(top) or os.path.islink(top):
            return False
    return True


def tree_bytes(path):
    """What PATH takes on the disk (du: it takes a tree of any depth, and follows no link)"""
    if not os.path.isdir(path):
        return 0
    out = subprocess.run(['du', '-sk', path], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True).stdout.split()
    return int(out[0]) * 1024 if out else 0


# ---------------------------------------------------------------- inside

KEYCTL = {'x86_64': 250, 'aarch64': 219, 'riscv64': 219, 'loongarch64': 219, 'ppc64': 271, 'ppc64le': 271, 's390x': 280}
JOIN, READ, MY_SESSION = 1, 11, -3


def keyctl(*args):
    """The Linux system call, for which libc has no name. -1 when it fails, as where the kernel keeps no keys"""
    import ctypes
    machine = os.uname().machine
    if machine not in KEYCTL or sys.maxsize < 1 << 32:
        sys.exit('swarm_wall.py does not know the number of keyctl on %s' % machine)
    return ctypes.CDLL(None).syscall(ctypes.c_long(KEYCTL[machine]), *[ctypes.c_long(a) for a in args])


def go_in(args):
    cut = args.index('--')
    if sys.platform.startswith('linux') and keyctl(JOIN, 0) < 0 and keyctl(READ, MY_SESSION, 0, 0) >= 0:
        sys.exit("the kernel's keys of whoever started the worker cannot be left behind")
    for d in args[:cut]:
        os.makedirs(d, 0o700, exist_ok=True)
    import resource
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    most = PROCS_A_CPU * (os.cpu_count() or 1)
    resource.setrlimit(resource.RLIMIT_NPROC, (most, most))
    argv = args[cut + 1:]
    try:
        os.execvp(argv[0], argv)
    except OSError as e:
        sys.exit('%s: %s' % (argv[0], e.strerror))


def look(ask):
    holes = [p + ' is there' for p in ask['hide'] if os.path.lexists(p)]
    for d, good in [(d, False) for d in ask['ro']] + [(d, True) for d in ask['write']]:
        try:
            fd = os.open(d + '/.wall', os.O_CREAT | os.O_WRONLY, 0o600)
            os.close(fd)
            os.unlink(d + '/.wall')
            can = True
        except OSError:
            can = False
        if can != good:
            holes.append('%s can%s be written' % (d, '' if can else 'not'))
    try:
        socket.create_connection(('127.0.0.1', ask['port']), 3).close()
        holes.append("the machine's own 127.0.0.1 answers")
    except OSError:
        pass
    for family, far in ((socket.AF_INET, '192.0.2.1'), (socket.AF_INET6, '2001:db8::1')):
        try:
            with socket.socket(family, socket.SOCK_DGRAM) as s:
                s.connect((far, 9))      # a datagram socket: this asks for the way there, and sends nothing
            holes.append('there is a way to %s' % far)
        except OSError:
            pass
    if sys.platform.startswith('linux') and keyctl(READ, MY_SESSION, 0, 0) > 0:
        holes.append("keys of the kernel's keyring can be read")
    for d in ('/dev/dri', '/dev/drm'):
        for name in os.listdir(d) if os.path.isdir(d) else ():
            at = os.path.realpath(d + '/' + name)
            if not os.path.isdir(at) and at not in [os.path.realpath(c) for c in ask['cards']]:
                try:
                    os.close(os.open(at, os.O_RDWR))
                    holes.append('the card %s opens' % at)
                except OSError:
                    pass
    print(json.dumps(holes))


def junit(folder, most=64 << 20):
    """FOLDER's JUnit files as JSON: [[test, status, seconds, output], ...]. They are read in here because a task wrote them"""
    import importlib.util
    spec = importlib.util.spec_from_file_location('shared_test', INSIDE + '/shared-test.py')
    st = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(st)
    got = []
    for path in sorted(glob.glob(glob.escape(folder) + '/*.xml')):
        try:
            with open(path, 'rb') as f:
                text = f.read(most)
            if b'<!DOCTYPE' not in text and b'<!ENTITY' not in text:
                got += [[n, s, t, o[:4000]] for n, s, t, o in st.parse_junit(text)]
        except Exception as e:
            print('%s: %s' % (path, e), file=sys.stderr)
    print(json.dumps(got))


# ---------------------------------------------------------------- FreeBSD: both ends of the socket

def client(fd, cwd, argv):
    """Have `serve` run ARGV, with this process's output. This process is the task to the worker: when it dies, so does
    all that runs in the jail, because its end of the socket closes."""
    try:
        mine, theirs = socket.socketpair()
        with socket.socket(fileno=fd) as line:
            socket.send_fds(line, [b'+'], [theirs.fileno(), 1, 2])
        theirs.close()
        text = json.dumps({'argv': argv, 'cwd': cwd}).encode()
        mine.sendall(struct.pack('>I', len(text)) + text)
        answer = b''
        while len(answer) < 4:
            part = mine.recv(4)
            if not part:
                break
            answer += part
    except OSError:
        answer = b''
    if len(answer) < 4:
        print('the jail does not answer', flush=True)
        return WALL_GONE
    rc = struct.unpack('>i', answer)[0]
    if rc < 0:
        signal.signal(-rc, signal.SIG_DFL)
        os.kill(os.getpid(), -rc)
    return rc


def serve(fd, uid, gid, roots):
    """The jail's own root: nothing that a task starts can signal it, trace it or outlive it. It reads a command and a
    folder, and nothing else, from the worker, runs the command as UID, and leaves nothing of it."""
    if subprocess.run(['sysctl', '-n', 'security.jail.jailed'], capture_output=True, text=True).stdout.strip() != '1':
        sys.exit('swarm_wall: serve kills every process that it can see, so it runs in a jail alone')
    line = socket.socket(fileno=fd)
    clean()
    peak = 0
    while True:
        try:
            msg, fds, _flags, _addr = socket.recv_fds(line, 1, 4)     # room for 3: FreeBSD drops an odd number that just fits
        except OSError:
            break
        if not msg:
            break
        try:
            if len(fds) == 3:
                with socket.socket(fileno=fds.pop(0)) as step:
                    rc, peak = serve_one(step, fds, uid, gid, roots)
                    clean()
                    try:
                        step.sendall(struct.pack('>i', rc))
                    except OSError:
                        pass
            elif len(fds) == 1:
                with socket.socket(fileno=fds.pop()) as who:
                    try:
                        who.sendall(struct.pack('>q', peak))
                    except OSError:
                        pass
        finally:
            for f in fds:
                os.close(f)
    clean()


def read_request(step, roots):
    step.settimeout(10)
    want, text = 4, b''
    while len(text) < want:
        part = step.recv(min(65536, want - len(text)))
        if not part:
            raise ValueError('it ends early')
        text += part
        if len(text) == 4 and want == 4:
            size = struct.unpack('>I', text)[0]
            if size > REQUEST_MAX:
                raise ValueError('%d bytes, and the most is %d' % (size, REQUEST_MAX))
            want += size
    ask = json.loads(text[4:])
    argv, cwd = ask['argv'], ask['cwd']
    if set(ask) != {'argv', 'cwd'} or not argv or not all(isinstance(a, str) and '\0' not in a for a in argv + [cwd]):
        raise ValueError('not a command and a folder')
    if cwd != '/' and not any(is_under(os.path.realpath(cwd), r) for r in roots):
        raise ValueError('%s is not in %s' % (cwd, ' or '.join(roots)))
    return argv, cwd


def jail_kb():
    """What all that runs in this jail has in memory, but for this process"""
    with subprocess.Popen(['ps', '-ax', '-o', 'pid=', '-o', 'rss='], stdout=subprocess.PIPE, text=True) as p:
        rows = [[int(x) for x in ln.split()] for ln in p.stdout]
    return sum(kb for pid, kb in rows if pid not in (os.getpid(), p.pid))


def serve_one(step, out, uid, gid, roots):
    """(what the command ended with, the most KB that it and what it started had at one time). Measured here, because a
    machine may let nobody outside see what runs in a jail (security.bsd.see_jail_proc=0)"""
    try:
        argv, cwd = read_request(step, roots)
    except (OSError, ValueError, KeyError, TypeError) as e:
        os.write(out[1], ('the jail refuses this request: %s\n' % e).encode())
        return 126, 0
    pid = os.fork()
    if pid == 0:
        try:
            os.setsid()
            null = os.open('/dev/null', os.O_RDONLY)
            for a, b in ((null, 0), (out[0], 1), (out[1], 2)):
                os.dup2(a, b)
            os.closerange(3, os.sysconf('SC_OPEN_MAX'))
            os.setgroups([])
            os.setgid(gid)
            os.setuid(uid)
            os.chdir(cwd)
            os.execve(argv[0], argv, {'PATH': '/usr/bin:/bin'})
        except BaseException as e:
            os.write(2, ('%s: %s\n' % (argv[0], e)).encode())
        finally:
            os._exit(126)
    step.settimeout(0.1)
    peak, look = 0, 0.0
    while True:
        done, status, used = os.wait4(pid, os.WNOHANG)
        if not done:
            if time.monotonic() >= look:
                peak, look = max(peak, jail_kb()), time.monotonic() + 0.3
            try:
                step.recv(1)         # a byte, or the end: the worker wants no more of it
                os.kill(pid, signal.SIGKILL)
                done, status, used = os.wait4(pid, 0)
            except socket.timeout:
                continue
        return os.waitstatus_to_exitcode(status), max(peak, used.ru_maxrss)


def clean():
    """Kill all that runs in this jail but this process, and empty what the tasks share: /tmp and shared memory."""
    for _ in range(600):
        try:
            os.kill(-1, signal.SIGKILL)
        except ProcessLookupError:
            break
        time.sleep(0.05)
    else:
        sys.exit('swarm_wall: a process does not end, so no other task runs in this jail')
    for name in os.listdir('/tmp'):
        remove('/tmp/' + name)
    out = subprocess.run(['posixshmcontrol', 'ls', '-n'], capture_output=True, text=True).stdout
    for path in [ln.split()[-1] for ln in out.splitlines() if ln.split()[-1:] and ln.split()[-1].startswith('/')]:
        subprocess.run(['posixshmcontrol', 'rm', path], capture_output=True)


# ---------------------------------------------------------------- as root: what a task may take of the disk and the memory

def run(*argv, **kw):
    return subprocess.run(argv, check=True, stdout=subprocess.PIPE, text=True, **kw).stdout


def made(folder, kind):
    with open(folder + '/etc/made', encoding='ascii') as f:
        return [ln.split(' ', 1)[1].strip() for ln in f if ln.startswith(kind + ' ')]


def note(folder, kind, value):
    if value not in made(folder, kind):
        with open(folder + '/etc/made', 'a', encoding='ascii') as f:
            f.write('%s %s\n' % (kind, value))


def unnote(folder, *kinds):
    path = folder + '/etc/made'
    with open(path, encoding='ascii') as f:
        keep = [ln for ln in f if ln.split(' ')[0] not in kinds]
    with open(path + '.new', 'w', encoding='ascii') as f:
        f.writelines(keep)
    os.replace(path + '.new', path)


def task_memory(folder):
    """The bytes that a task may have: all but what the machine's owner keeps free, and never less than half"""
    sys.path.insert(0, HERE)
    import lock_join
    with open(folder + '/etc/config.json', encoding='utf-8') as f:
        cfg = json.load(f)
    ram = lock_join.probe_ram()
    keep = cfg.get('ram_reserve_gb')
    if keep is None:
        keep = lock_join.default_ram_thresholds(ram['total_gb'], ram['swap_gb'])[0]
    return int(max(ram['total_gb'] - keep, ram['total_gb'] / 2) * 2**30)


def put(path, text):
    try:
        with open(path, 'w', encoding='ascii') as f:
            f.write(text)
    except OSError as e:
        sys.exit('swarm_wall: no limit for what tasks take of the memory, so nothing starts: "%s" into %s: %s' % (text, path, e.strerror))


def cage(folder, user, most=None):
    """The cgroup CAGE/task, which the worker's commands go into and which the kernel keeps to MOST bytes, and CAGE/worker for
    the worker. The user may move what is his into `task` and changes nothing else: the limits are root's."""
    top, who = os.path.dirname(CAGE), pwd.getpwnam(user)
    try:
        with open(top + '/cgroup.controllers', encoding='ascii') as f:
            lack = {'memory', 'pids'} - set(f.read().split())
    except OSError:
        sys.exit('swarm_wall: there are no cgroups of version 2 in %s (CONFIG_CGROUPS, and a mount of the type cgroup2): nothing '
                 'would keep a task from taking all the memory, so nothing starts' % top)
    if lack:
        sys.exit('swarm_wall: the cgroups here do not count: %s (the kernel was built or started without). Nothing would keep a '
                 'task from taking all of it, so nothing starts' % ' and '.join(sorted(lack)))
    most = most or task_memory(folder)
    note(folder, 'cgroup', CAGE)
    for d in (top, CAGE):
        os.makedirs(d, 0o755, exist_ok=True)
        put(d + '/cgroup.subtree_control', '+memory +pids')
    for d in ('worker', 'task'):
        os.makedirs(CAGE + '/' + d, 0o755, exist_ok=True)
    task = CAGE + '/task'
    put(task + '/memory.max', str(most))
    put(task + '/memory.oom.group', '1')
    put(task + '/pids.max', str(PROCS_A_CPU * (os.cpu_count() or 1)))
    if os.path.exists(task + '/memory.swap.max'):        # not with a kernel that counts no swap
        put(task + '/memory.swap.max', '0')
    for p in (CAGE, task):           # to move a process one must be able to write in both
        os.chown(p + '/cgroup.procs', who.pw_uid, who.pw_gid)


def cage_down(folder):
    for top in made(folder, 'cgroup'):
        for d in ('/task', '/worker', ''):
            for _ in range(50):       # a process that just ended is there for a moment
                try:
                    os.rmdir(top + d)
                except FileNotFoundError:
                    break
                except OSError:
                    time.sleep(0.1)
                    continue
                break
    unnote(folder, 'cgroup')


def as_user(user, *argv):
    who = pwd.getpwnam(user)
    subprocess.run(argv, check=True, cwd='/', user=who.pw_uid, group=who.pw_gid, extra_groups=[], env={'PATH': os.environ['PATH']})


def md_of(image):
    """FreeBSD: the device that IMAGE is, in a list; empty, and mdconfig fails, when it is none"""
    return subprocess.run(['mdconfig', '-l', '-f', image], capture_output=True, text=True).stdout.split()


# XFS first: its copies are clones. What makes none (an old xfsprogs), or a kernel without it, leaves the other.
LINUX_FS = (('mkfs.xfs', '-q', '-f', '-m', 'reflink=1'), ('mkfs.ext4', '-q', '-F', '-m', '0'))


def mount_image(image, where, new=False):
    if FREEBSD:
        dev = '/dev/' + (md_of(image) or [run('mdconfig', '-a', '-t', 'vnode', '-f', image).strip()])[0]
        if new:
            run('newfs', '-U', '-t', dev)
        run('mount', '-o', 'nosuid,noatime', dev, where)
        return
    for make in LINUX_FS if new else ((),):
        if make and not shutil.which(make[0]):
            continue
        try:
            if make:
                run(*make, image)
            run('mount', '-o', 'loop,nosuid,nodev,noatime,discard', image, where)
            return
        except (OSError, subprocess.CalledProcessError) as e:
            if make == LINUX_FS[-1] or not make:
                raise
            print('swarm_wall: %s, so the next kind of filesystem is tried' % e, file=sys.stderr)
    raise OSError('no ' + ' and no '.join(m[0] for m in LINUX_FS))


def unmount_image(image, where):
    if os.path.ismount(where):
        run('umount', where)
    for dev in md_of(image) if FREEBSD else ():
        run('mdconfig', '-d', '-u', dev)


def disk(folder, user, gb, busy=False):
    """DIR/home, all that the worker and its tasks write, as a filesystem of GB in the file DIR/home.img. One that somebody
    mounted there himself, a dataset with a quota say, is used as it is when it is not larger."""
    home, image, want = folder + '/home', folder + '/home.img', int(float(gb) * 2**30)
    who = pwd.getpwnam(user)
    if os.path.ismount(home) and not made(folder, 'image'):
        size = shutil.disk_usage(home).total
        if size > want * 1.1:
            sys.exit('swarm_wall: %s is a filesystem of %.1f GB, and tasks can fill all of it: give it a quota of %s GB, or say '
                     '--disk-gb %d' % (home, size / 2**30, gb, size / 2**30 + 1))
        os.chown(home, who.pw_uid, who.pw_gid)
        os.chmod(home, 0o700)
        return
    have = os.stat(image).st_size if made(folder, 'image') and os.path.exists(image) else -1
    if have == want:
        if not os.path.ismount(home):
            mount_image(image, home)
        return
    if busy:
        sys.exit('swarm_wall: %s GB is another limit than the one of now: --stop the worker first' % gb)
    left = shutil.disk_usage(folder).free + (os.stat(image).st_blocks * 512 if have >= 0 else 0)
    if left < want:
        sys.exit('swarm_wall: %s GB for the swarm, and %s has %.1f free: say less with --disk-gb' % (gb, folder, left / 2**30))
    # New, or of another size, or from before there was a limit: the key and the settings go over, the rest is built again
    new = image + '.new'
    unmount_image(new, home + '.new')
    remove(new)
    note(folder, 'image', image)
    with open(new, 'w') as f:
        os.chmod(f.fileno(), 0o600)
        f.truncate(want)
    os.makedirs(home + '.new', 0o755, exist_ok=True)
    try:
        mount_image(new, home + '.new', new=True)
    except (OSError, subprocess.CalledProcessError) as e:
        unmount_image(new, home + '.new')
        os.rmdir(home + '.new')
        remove(new)
        sys.exit('swarm_wall: no filesystem of %s GB can be made here (%s), so nothing would keep tasks from filling the disk. '
                 'Mount one of your own on %s: a partition, or a dataset with a quota' % (gb, e, home))
    os.chown(home + '.new', who.pw_uid, who.pw_gid)
    os.chmod(home + '.new', 0o700)
    if have >= 0 and not os.path.ismount(home):
        mount_image(image, home)
    if os.path.isdir(home + '/state'):
        as_user(user, 'cp', '-pPR', home + '/state', home + '.new/')     # as he: root follows no name in a folder of his
    unmount_image(image, home)
    unmount_image(new, home + '.new')
    os.rmdir(home + '.new')
    os.replace(new, image)
    remove(home)
    os.mkdir(home, 0o755)
    mount_image(image, home)


def disk_down(folder):
    for image in made(folder, 'image'):
        for p, where in ((image + '.new', folder + '/home.new'), (image, folder + '/home')):
            unmount_image(p, where)
            remove(p)
        remove(folder + '/home.new')
    unnote(folder, 'image')


# ---------------------------------------------------------------- FreeBSD: the jail, as root

def mounts_under(top):
    """The folders that something is mounted on at or under TOP, the last mounted first"""
    return [f[1] for f in (ln.split() for ln in run('mount', '-p').splitlines()) if is_under(f[1], top)][::-1]


def free_names():
    """(a jail's name, a devfs ruleset's number) that nobody here has"""
    jails = run('jls', '-d', 'name').split()
    used = set(run('devfs', 'rule', 'showsets').split())
    for path in ('/etc/devfs.rules', '/etc/defaults/devfs.rules'):
        if os.path.exists(path):
            used |= set(re.findall(r'^\[[^=\]]*=(\d+)\]', open(path).read(), re.M))
    return (next('xspewall%d' % n for n in range(1, 1000) if 'xspewall%d' % n not in jails),
            next(str(n) for n in range(5378, 65000) if str(n) not in used))


def jail_plan(root, work, cards, extra, tmp):
    """The jail's mounts: (kind, options, what, where)"""
    plan = [('nullfs', 'ro,nosuid', p, p) for p in system_paths('freebsd')]
    plan += [('nullfs', 'ro,nosuid', p, p) for p in extra]
    plan += [('nullfs', 'ro,nosuid', work + '/official', work + '/official'), ('nullfs', 'rw,nosuid', work + '/zone', work + '/zone'),
             ('tmpfs', 'rw,nosuid,mode=1777,size=%d' % tmp, 'tmpfs', '/tmp')]
    return [(k, o, a, root + b) for k, o, a, b in plan]


def up(folder, user, work, cards, extra):
    who = pwd.getpwnam(user)
    root = folder + '/wall'
    down(folder)
    if subprocess.run(['sysctl', '-n', 'kern.racct.enable'], capture_output=True, text=True).stdout.strip() != '1':
        sys.exit('swarm_wall: the kernel counts no jail\'s memory, so nothing would keep a task from taking all of it, and nothing '
                 'starts. Put kern.racct.enable=1 into /boot/loader.conf, and start the machine again')
    name, rules = free_names()
    note(folder, 'jail', name)
    note(folder, 'devfs', rules)
    os.makedirs(root, 0o755)
    # Of /etc only who the worker's user is, without a password; and where the ports' libraries are
    for d in ('/etc', '/var/run', '/dev', '/tmp', INSIDE):
        os.makedirs(root + d, 0o755)
    with open(root + '/etc/master.passwd', 'w') as f:
        os.chmod(f.fileno(), 0o600)
        f.write('root:*:0:0::0:0:root:/:/bin/sh\n%s:*:%d:%d::0:0:worker:/tmp:/bin/sh\n' % (user, who.pw_uid, who.pw_gid))
    run('pwd_mkdb', '-p', '-d', root + '/etc', root + '/etc/master.passwd')
    with open(root + '/etc/group', 'w') as f:
        f.write('wheel:*:0:\n%s:*:%d:\n' % (user, who.pw_gid))
    if os.path.exists('/var/run/ld-elf.so.hints'):
        shutil.copyfile('/var/run/ld-elf.so.hints', root + '/var/run/ld-elf.so.hints')
    for f in OWN:
        shutil.copyfile(os.path.join(HERE, f), root + INSIDE + '/' + f)
    for d in ('official', 'zone'):
        # as the worker: root follows no name in a folder of his
        subprocess.run(['install', '-d', '-m', '700', work + '/' + d], check=True, user=who.pw_uid, group=who.pw_gid, extra_groups=[])
    most = task_memory(folder)
    # /tmp counts for nobody: it gets half of what the processes leave
    for kind, opts, what, where in jail_plan(root, work, cards, extra, min(memory_bytes() // TMP_SHARE, (memory_bytes() - most) // 2)):
        os.makedirs(where, 0o755, exist_ok=True)
        run('mount', '-t', kind, '-o', opts, what, where)
    for rule in [['hide']] + [['path', p, 'unhide'] for p in ('null', 'zero', 'full', 'random', 'urandom', 'fd', 'fd/*', 'stdin',
                                                              'stdout', 'stderr')] + card_rules(cards, who.pw_uid):
        run('devfs', 'rule', '-s', rules, 'add', *rule)
    run('mount', '-t', 'devfs', '-o', 'ruleset=' + rules, 'devfs', root + '/dev')
    run('devfs', '-m', root + '/dev', 'rule', 'applyset')
    run('jail', '-c', 'name=' + name, 'path=' + root, 'host.hostname=wall', 'persist', 'vnet', 'children.max=0', 'enforce_statfs=2',
        'devfs_ruleset=' + rules, 'securelevel=3', 'sysvmsg=disable', 'sysvsem=disable', 'sysvshm=disable', 'allow.noset_hostname',
        'allow.nosysvipc', 'allow.noraw_sockets', 'allow.nochflags', 'allow.nomount', 'allow.noread_msgbuf')
    run('jexec', name, '/sbin/ifconfig', 'lo0', 'inet', '127.0.0.1/8', 'up')
    # memoryuse:deny refuses nothing in FreeBSD 15 (1.2 GB used under a limit of 0.5), and swapuse counts what a program only
    # reserves, which Lisp does by the GB. sigkill comes within a second.
    for rule in ('memoryuse:sigkill=%d' % most, 'maxproc:deny=%d' % (PROCS_A_CPU * os.cpu_count())):
        run('rctl', '-a', 'jail:%s:%s' % (name, rule))


def card_rules(cards, uid):
    """devfs: the render node of each card, by its real name and by its link in dri/. In the jail it is UID's: owners are
    of each /dev by itself."""
    rules = []
    for node in cards:
        for p in {os.path.relpath(node, '/dev'), os.path.relpath(os.path.realpath(node), '/dev')}:
            rules += [['path', os.path.dirname(p), 'unhide'], ['path', p, 'unhide', 'user', str(uid), 'mode', '600']]
    return rules


def down(folder):
    """Undo `up`, also a half one. Nothing is deleted under a mount: folders go by rmdir, which takes empty ones alone."""
    root = folder + '/wall'
    for name in made(folder, 'jail'):
        have = subprocess.run(['jls', '-j', name, 'path'], capture_output=True, text=True).stdout.strip()
        if have == root:
            subprocess.run(['rctl', '-r', 'jail:' + name], capture_output=True)
            run('jail', '-r', name)
        elif have:
            print('  the jail %s is not ours any more (%s): left as it is' % (name, have))
    for p in mounts_under(root):
        run('umount', p)
    if mounts_under(root):
        sys.exit('swarm_wall: still mounted: ' + ', '.join(mounts_under(root)))
    for n in made(folder, 'devfs'):
        subprocess.run(['devfs', 'rule', '-s', n, 'delset'], capture_output=True)
    for d, _dirs, files in os.walk(root, topdown=False):
        for f in files if d in (root + '/etc', root + '/var/run', root + INSIDE) else ():
            os.unlink(d + '/' + f)
        os.rmdir(d)
    unnote(folder, 'jail', 'devfs')


def launch(folder, user, log, worker):
    """Start `serve` in the jail and WORKER as USER, each with one end of a socket, and end: both run on without root."""
    who = pwd.getpwnam(user)
    name = made(folder, 'jail')[-1]
    with open(folder + '/etc/config.json') as f:
        work = json.load(f)['work_dir']
    ours, theirs = socket.socketpair()
    null = os.open('/dev/null', os.O_RDWR)
    said = os.open(folder + '/etc/jail.log', os.O_CREAT | os.O_WRONLY | os.O_TRUNC, 0o644)
    inside = subprocess.Popen(
        ['jexec', name, sys.executable, '-I', '-B', INSIDE + '/swarm_wall.py', 'serve', str(theirs.fileno()), str(who.pw_uid),
         str(who.pw_gid), work + '/official', work + '/zone'],
        stdin=null, stdout=said, stderr=said, pass_fds=(theirs.fileno(),), start_new_session=True, cwd='/',
        env={'PATH': '/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin', 'LANG': 'C.UTF-8'})
    theirs.close()
    time.sleep(0.5)
    if inside.poll() is not None:
        sys.exit('swarm_wall: nothing runs in the jail %s (exit %d): see %s/etc/jail.log' % (name, inside.returncode, folder))

    def as_user():
        os.initgroups(user, who.pw_gid)
        os.setgid(who.pw_gid)
        os.setuid(who.pw_uid)
        out = os.open(log, os.O_CREAT | os.O_WRONLY | os.O_APPEND | os.O_NOFOLLOW, 0o600)
        os.dup2(out, 1)
        os.dup2(out, 2)

    p = subprocess.Popen(worker, stdin=null, preexec_fn=as_user, pass_fds=(ours.fileno(),), start_new_session=True, cwd='/',
                         env={'HOME': who.pw_dir, 'TMPDIR': who.pw_dir + '/tmp', 'LANG': 'C.UTF-8', 'PATH': os.environ['PATH'],
                              'XSPE_WALL_FD': str(ours.fileno()), 'XSPE_WALL_MEMORY': str(task_memory(folder))})
    print(p.pid)


def main(args):
    do, args = args[0], args[1:]
    if do == 'in':
        go_in(args)
    elif do == 'look':
        look(json.loads(args[0]))
    elif do == 'junit':
        junit(args[0])
    elif do == 'client':
        return client(int(args[0]), args[1], args[3:])
    elif do == 'serve':
        serve(int(args[0]), int(args[1]), int(args[2]), args[3:])
    elif do == 'launch':
        launch(args[0], args[1], args[2], args[4:])
    elif do == 'up':
        cards, extra = ([b for a, b in zip(args[3::2], args[4::2]) if a == o] for o in ('--card', '--ro'))
        up(*args[:3], cards, extra)
    elif do == 'down':
        down(args[0])
    elif do == 'disk':
        disk(args[0], args[1], args[2], '--busy' in args[3:])
    elif do == 'disk-down':
        disk_down(args[0])
    elif do == 'copies':
        print(copies(args[0]))
    elif do == 'cage':
        cage(args[0], args[1])
    elif do == 'cage-down':
        cage_down(args[0])
    else:
        sys.exit(__doc__)
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:] or ['help']))
