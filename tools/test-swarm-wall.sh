#!/bin/bash
# Gate test of tools/swarm_wall.py, from both sides of the wall: a task reads no home, key or state, reaches no address of
# this machine, its network or the internet, opens no card, leaves no process and no file but in its own folder, and an
# honest one works; a machine without the wall, or with a hole in it, takes no task; and what one branch's tasks wrote is
# never there for another's or for main's. On Linux it needs bubblewrap. On FreeBSD, as root and with no worker here:
#
#   bash tools/test-swarm-wall.sh --jail    makes a user, a folder in /var/db and the jail, tests, and takes them away
set -u
export LC_ALL=C.UTF-8
TOOLS=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
T=$(mktemp -d)
trap 'chmod -R u+rwx "$T"; rm -rf "$T"' EXIT

cat > "$T/wall.py" <<'PY'
import json, os, signal, socket, subprocess, sys, time
tools, base = sys.argv[1:3]
given = sys.argv[3] if len(sys.argv) > 3 else ''         # FreeBSD: a device let through as a card's would be
sys.dont_write_bytecode = True
sys.path.insert(0, tools)
import swarm_wall as sw

bad = []


def ok(name, cond, extra=''):
    print(('ok   ' if cond else 'FAIL ') + name + ('' if cond or extra == '' else '\n     | %s' % (extra,)), flush=True)
    if not cond:
        bad.append(name)


def write(path, text='x'):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, 'w') as f:
        f.write(text)


home = base + '/home'
key, state, work = home + '/state/worker_ed25519', home + '/state', home + '/work'
src, zone = work + '/official/src', work + '/zone'
write(key, 'PRIVATE')
os.chmod(key, 0o400)
write(home + '/.netrc', 'PRIVATE')
write(work + '/logs/other.log', 'PRIVATE')
write(src + '/a.c', 'int main(void) { return 0; }\n')
os.makedirs(zone, exist_ok=True)
HIDE = [key, state, home + '/.netrc', work + '/logs']
if not sw.FREEBSD:       # root makes the real one, and test-swarm-limits.sh tests it: here a folder that looks like it
    os.environ['SWARM_TEST_CAGE'] = base + '/cage'
    try:
        sw.wall_of([], [zone], [])
        ok('without a limit for the memory there is no wall', False)
    except sw.NoWall as e:
        ok('without a limit for the memory there is no wall, and it says what to do', 'all the memory' in str(e) and '--start' in str(e), e)
    write(base + '/cage/task/memory.max', 'max\n')
    try:
        sw.wall_of([], [zone], [])
        ok('... nor with a cgroup that limits nothing', False)
    except sw.NoWall:
        ok('... nor with a cgroup that limits nothing', True)
    write(base + '/cage/task/memory.max', '4000000000\n')
    write(base + '/cage/task/cgroup.procs', '')
ENV = {'PATH': '/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin', 'HOME': '/tmp/home', 'TMPDIR': '/tmp'}
SYS = 'freebsd' if sw.FREEBSD else 'linux'
nowhere = home + '/link-to-nowhere'
os.symlink(home + '/gone', nowhere)
sw.SYSTEM[SYS] += (nowhere,)
ok('a link to nowhere among the system\'s folders is left out', nowhere not in sw.system_paths(SYS))
if not sw.FREEBSD:
    which, sw.shutil.which = sw.shutil.which, lambda t: '/usr/bin/' + t
    ok('/usr/local is not shown', not [p for p in sw.system_paths(SYS) if p.startswith('/usr/local')] or sys.executable.startswith('/usr/local'))
    sw.shutil.which = lambda t: '/usr/local/bin/' + t if t == 'cmake' else '/usr/bin/' + t
    ok('... unless a tool that tasks need is there', '/usr/local/bin' in sw.system_paths(SYS) or not os.path.exists('/usr/local/bin'))
    sw.shutil.which = which
    w = sw.wall_of([work + '/official'], [zone], HIDE)
    ok('... and the wall stands', w.output(['/bin/sh', '-c', 'exit 7'], src, ENV, 60, 99)[0] == 7)
sw.SYSTEM[SYS] = sw.SYSTEM[SYS][:-1]
wall = sw.wall_of([work + '/official'], [zone], HIDE)
if not sw.FREEBSD:
    wall.output(['/bin/sh', '-c', ':'], src, ENV, 60, 99)
    ok('a command goes into the cgroup before it starts', open(base + '/cage/task/cgroup.procs').read() == '0\n')
    procs = base + '/cage/task/cgroup.procs'
    os.chmod(procs, 0o444)
    rc, out = wall.output(['/bin/sh', '-c', 'echo ran'], src, ENV, 60, 99)
    ok('... and does not start when it cannot', rc != 0 and b'ran' not in out or os.getuid() == 0, (rc, out))
    os.chmod(procs, 0o644)
    write(base + '/cage/task/memory.events', 'low 0\noom 1\noom_kill 2\noom_group_kill 1\n')
    ok('a kill for memory is known, once', wall.ran_out(0) and not wall.ran_out(0))
wall.prove()


def go(text, *args, timeout=60, cwd=src):
    """(exit code, output) of the sh text TEXT inside"""
    rc, out = wall.output(['/bin/sh', '-c', 'exec 2>&1; ' + text, 'sh', *args], cwd, ENV, timeout, 1 << 20)
    return rc, out.decode('utf-8', 'replace').strip()


def py(text, *args, **kw):
    rc, out = wall.output([sys.executable, '-c', text, *args], src, ENV, kw.get('timeout', 60), 1 << 20)
    return rc, out.decode('utf-8', 'replace').strip()


# ---------------------------------------------------------------- an honest task
rc, out = go('mkdir -p "$1/builds/b" && cc -o "$1/builds/b/a" a.c && "$1/builds/b/a" && echo built', zone)
ok('an honest task compiles the source, writes in its folder and runs what it made', (rc, out) == (0, 'built'), (rc, out))
ok('... and it is there outside, and for the next step', os.path.isfile(zone + '/builds/b/a') and go('"$1/builds/b/a"', zone)[0] == 0)
ok('a step ends with its own code', go('exit 7')[0] == 7)
ok('the folders it asks for are made inside', subprocess.run(
    wall.command(['/bin/sh', '-c', 'echo y > "$0/f"', zone + '/n/e/w'], src, ENV, make=[zone + '/n/e/w']), pass_fds=wall.fds).returncode == 0
    and open(zone + '/n/e/w/f').read() == 'y\n')

# ---------------------------------------------------------------- what it reads
for p in (key, state, home + '/.netrc', work + '/logs/other.log', os.path.expanduser('~/.ssh'), '/root', '/var/log',
          '/usr/local/etc', '/usr/home', '/etc/shadow', '/etc/master.passwd', '/etc/ssh', '/run', '/usr/local/bastille'):
    rc, out = go('ls -la "$1" && { [ -d "$1" ] || cat "$1"; }', p)
    ok('a task cannot read ' + p.replace(base, 'DIR').replace(os.path.expanduser('~'), '~'), rc != 0 and 'PRIVATE' not in out, out)
rc, out = go('ls -A "$1"', home)
ok('of the home it sees the way to its own folders alone', out in ('work', ''), out)
rc, out = go('cat /etc/passwd')
ok('it sees no user of this machine but itself', len(out.splitlines()) <= 3, out)
rc, out = go('env')
ok('it has only the environment that it is given', not [v for v in ('XSPE_WALL_FD', 'XDG_', 'SSH_', 'DBUS_') if v in out] and 'HOME=/tmp/home' in out, out)
rc, out = go('ps -ax -o pid= | wc -l')
ok('it sees no process but its own', rc == 0 and int(out) < 9, out)
rc, out = go('ls /proc/1/root/ /proc/*/root/home 2>/dev/null; ls "/proc/$1/environ"', str(os.getpid()))
ok('... and not by way of /proc', rc != 0, out)

# ---------------------------------------------------------------- what it writes
for p in (src + '/a.c', src + '/new', work + '/official/new', '/usr/bin/new', '/wall/swarm_wall.py', '/new', home + '/new', '/etc/new'):
    go('echo bad >> "$1"', p)
    rc, out = go('tail -1 "$1"', p)
    ok('a task cannot write ' + p.replace(base, 'DIR'), out != 'bad', out)
kept = zone + '/kept/f'
write(kept)
os.chmod(kept, 0o400)
os.chmod(zone + '/kept', 0o500)
go('echo left > /tmp/left; mkdir -p /tmp/a/b; ln -s "$1/f" "$1" /tmp/a/b; chmod 0 /tmp/a', zone + '/kept')
rc, out = go('ls -A /tmp')
ok('what it left in /tmp is not there for the next step', not {'left', 'a'} & set(out.split()), out)
ok('... and what its links there led to is as it was', [os.stat(f).st_mode & 0o777 for f in (kept, zone + '/kept')] == [0o400, 0o500])
os.chmod(zone + '/kept', 0o700)
py('from multiprocessing import shared_memory as m\ns = m.SharedMemory("left", create=True, size=99)\nimport os; os._exit(0)')
rc, out = py('from multiprocessing import shared_memory as m\nm.SharedMemory("left")')
ok('... nor is its shared memory', rc != 0, (rc, out))

# ---------------------------------------------------------------- where it connects
CONNECT = '''
import socket, sys
for a in sys.argv[1:]:
    host, port = a.rsplit(":", 1)
    try:
        socket.create_connection((host, int(port)), 5)
        print("reached", a)
    except OSError as e:
        print("no:", e, a)
'''
near = socket.create_server(('0.0.0.0', 0))
port = near.getsockname()[1]
with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
    try:
        s.connect(('192.0.2.1', 9))
        lan = s.getsockname()[0]
    except OSError:
        lan = '127.0.0.1'
socket.create_connection(('127.0.0.1', port), 5).close()
rc, out = py(CONNECT, '127.0.0.1:%d' % port, '%s:%d' % (lan, port), lan.rsplit('.', 1)[0] + '.1:80', '1.1.1.1:443', 'github.com:443')
ok("a task reaches no port of this machine, its network or the internet", 'reached' not in out and out.count('no:') == 5, out)
if sys.platform.startswith('linux'):
    with socket.socket(socket.AF_UNIX) as s:
        s.bind('\0swarm-wall-test-%d' % os.getpid())
        s.listen()
        rc, out = py('import socket, sys; socket.socket(socket.AF_UNIX).connect("\\0" + sys.argv[1])', 'swarm-wall-test-%d' % os.getpid())
        ok('... nor a socket without a file', rc != 0)
rc, out = go('ping -c1 1.1.1.1', timeout=15)
ok('... nor does it ping', rc != 0)

# ---------------------------------------------------------------- cards and other devices
rc, out = py('''
import glob, os
more = ["/dev/dri/card0", "/dev/dri/renderD128", "/dev/kfd", "/dev/nvidia0", "/dev/mem", "/dev/input/event0"]
for p in glob.glob("/dev/**", recursive=True) + more:
    if not p.startswith(("/dev/fd", "/dev/pts", "/dev/std", "/dev/shm", "/dev/ptmx", "/dev/tty", "/dev/console", "/dev/core")) and not os.path.isdir(p):
        try:
            os.close(os.open(p, os.O_RDWR)); print(p)
        except OSError: pass
''')
ok('a task opens no card and no other device than the plain ones',
   set(out.split()) <= {'/dev/null', '/dev/zero', '/dev/full', '/dev/random', '/dev/urandom'}, out)

if given:
    OPEN = 'import os, sys; os.close(os.open(sys.argv[1], os.O_RDWR | os.O_NONBLOCK | os.O_NOCTTY))'
    other = next(p for p in ('/dev/ttyva', '/dev/ttyv9') if p != given and os.path.exists(p))
    ok('a card that was let through opens, as the worker\'s, and the one beside it does not', (py(OPEN, given)[0], py(OPEN, other)[0]) == (0, 1),
       (py(OPEN, given), py(OPEN, other)))

# ---------------------------------------------------------------- what it leaves running
BEAT = '''
import os, signal, sys, time
if os.fork(): os._exit(0)
os.setsid()
if os.fork(): os._exit(0)
for n in (1, 2, 15): signal.signal(n, signal.SIG_IGN)
while True:
    open(sys.argv[1], "w").write(str(time.time())); time.sleep(0.05)
'''
beat = zone + '/beat'


def still(path):
    """Whether something writes in PATH still"""
    now = os.stat(path).st_mtime_ns if os.path.exists(path) else 0
    time.sleep(1)
    return os.path.exists(path) and os.stat(path).st_mtime_ns != now


rc, out = wall.output(['/bin/sh', '-c', '"$0" -c "$1" "$2"; while [ ! -s "$2" ]; do sleep 0.1; done', sys.executable, BEAT, beat], src, ENV, 60, 1 << 20)
ok('a process that a task leaves behind is dead when the step ends', rc == 0 and os.path.exists(beat) and not still(beat), (rc, out))
os.unlink(beat)
p = subprocess.Popen(wall.command(['/bin/sh', '-c', '"$0" -c "$1" "$2"; sleep 100', sys.executable, BEAT, beat], src, ENV), pass_fds=wall.fds)
end = time.monotonic() + 30
while not (os.path.exists(beat) and os.path.getsize(beat)) and time.monotonic() < end:
    time.sleep(0.1)
ok('... and runs until then', still(beat))
p.send_signal(signal.SIGKILL)
p.wait()
time.sleep(1)
ok('... and so are all when the worker kills the step', not still(beat))
t = time.monotonic()
ok('... or the time is over', go('sleep 50', timeout=2) == (-1, '') and time.monotonic() - t < 20)
ok('the wall takes the next step after all that', go('echo after') == (0, 'after'))
ok('no more output is taken than asked for', wall.output(['/bin/sh', '-c', 'yes'], src, ENV, 60, 1000)[0] == -1)

# ---------------------------------------------------------------- results
d = zone + '/junit'
write(d + '/good.xml', '<testsuite><testcase name="t1" time="1.5"/><testcase name="t2" time="2"><failure message="m">no</failure></testcase></testsuite>')
write(d + '/bomb.xml', '<!DOCTYPE x [<!ENTITY a "aaaaaaaaaa">]><testsuite><testcase name="t3" time="1"/></testsuite>')
os.symlink(key, d + '/link.xml')
rc, out = wall.output([sys.executable, '-I', '-B', sw.INSIDE + '/swarm_wall.py', 'junit', d], src, ENV, 60, 1 << 20)
ok('the results are read inside: a link or an XML bomb gives none', rc == 0 and [(g[0], g[1], g[2]) for g in json.loads(out)] == [
    ('t1', 'pass', 1.5), ('t2', 'fail', 2.0)], (rc, out))

# ---------------------------------------------------------------- a wall with a hole
for what, make in (('a folder that has the key in it', lambda: sw.wall_of([home], [zone], HIDE)),
                   ('a folder to write in that has it', lambda: sw.wall_of([], [home], HIDE))):
    try:
        make()
        ok('no wall: ' + what, False)
    except sw.NoWall as e:
        ok('no wall: ' + what, 'would show' in str(e))
hole = sw.wall_of([work + '/official'], [zone], HIDE)
hole.hide = [src]
try:
    hole.prove()
    ok('a look from inside finds what should not be there', False)
except sw.NoWall as e:
    ok('a look from inside finds what should not be there', src + ' is there' in str(e), str(e))
real, os.environ['PATH'] = os.environ['PATH'], '/nowhere'
fd = os.environ.pop('XSPE_WALL_FD', None)
try:
    sw.wall_of([], [zone], [])
    ok('a machine without the wall says so', False)
except sw.NoWall as e:
    ok('a machine without the wall says so', 'missing' in str(e) or 'not there' in str(e), str(e))
os.environ['PATH'] = real
platform, sys.platform, sw.FREEBSD = sys.platform, 'darwin', False
try:
    sw.wall_of([], [zone], [])
    ok('... and a system for which there is none', False)
except sw.NoWall as e:
    ok('... and a system for which there is none', 'darwin' in str(e))
sys.platform, sw.FREEBSD = platform, platform.startswith('freebsd')
names = set(sw.SYSTEM['freebsd']) | set(sw.SYSTEM['linux'])
ok('neither list of what is shown has a whole /usr, /usr/local, /etc or /var, or a service\'s settings',
   not names & {'/', '/usr', '/usr/local', '/usr/local/etc', '/usr/home', '/etc', '/var', '/home', '/root', '/run', '/tmp', '/proc', '/sys', '/dev'})

# ---------------------------------------------------------------- what would say which machine this is
rc, out = go('cat /etc/localtime; ls /etc/localtime')
ok('no time zone', rc != 0, out[:99])
if not wall.fds:
    for p in ('/proc/cmdline', '/proc/partitions', '/proc/diskstats', '/proc/swaps', '/proc/sys/kernel/random/boot_id'):
        rc, out = go('cat "$1" 2>/dev/null', p)
        ok('nothing in %s' % p, out == '' and (not os.path.exists(p) or open(p).read()), out[:99])

# ---------------------------------------------------------------- the jail's memory (Linux: test-swarm-limits.sh)
if sw.FREEBSD:
    hog = 'import os, time\nfor _ in range(2): os.fork()\na = bytearray(%d)\nfor i in range(0, len(a), 4096): a[i] = 1\ntime.sleep(3)\nprint("had it", flush=True)'
    for what, size, over in (('a task with little memory ends well', 20 << 20, False), ('one that wants more than its part is stopped', wall.most // 3, True)):
        rc, out = wall.output([sys.executable, '-c', hog % size], '/', ENV, 120, 9999)
        peak = wall.peak_kb()
        ok(what, (out.count(b'had it') < 4) == over and wall.ran_out(peak) == over and peak << 10 < wall.most * 1.3, (rc, out, peak, wall.most))

# ---------------------------------------------------------------- the kernel's keys
if not wall.fds:
    KEYS = '''import ctypes, sys
libc = ctypes.CDLL(None, use_errno=True)
n = {"x86_64": (248, 250), "ppc64": (269, 271), "ppc64le": (269, 271), "s390x": (278, 280)}.get(__import__("os").uname().machine, (217, 219))
call = lambda *a: libc.syscall(*[ctypes.c_long(x) if isinstance(x, int) else x for x in a])
find = lambda: call(n[1], 10, -3, b"user", b"xspe-wall-test", 0)
'''
    here = subprocess.run([sys.executable, '-c', KEYS + '''
if call(n[1], 1, 0) < 0: print("no keys here"); sys.exit()
call(n[0], b"user", b"xspe-wall-test", b"PRIVATE", 7, -3)
import subprocess
print(find() > 0, subprocess.run(sys.argv[1:], capture_output=True, text=True))'''] + wall.command([sys.executable, '-c', KEYS + 'print("found" if find() > 0 else "nothing")'], src, ENV),
        capture_output=True, text=True).stdout
    if 'no keys here' in here:
        print('skip this kernel keeps no keys')
    else:
        ok('a key that whoever started the worker keeps in the kernel is not found inside', here.startswith('True') and "'nothing" in here, here)

# ---------------------------------------------------------------- what a step has in memory, where only the jail sees it
if wall.fds:
    EAT = "import time; x = b'x' * (150 << 20); time.sleep(3)"
    py('import subprocess, sys; ps = [subprocess.Popen([sys.executable, "-c", sys.argv[1]]) for _ in "ab"]; [p.wait() for p in ps]', EAT)
    two = wall.peak_kb()
    ok('two processes of 150 MB at one time are 300 MB', 300 << 10 <= two < 450 << 10, two)
    go('true')
    ok('... and the next step has its own count', wall.peak_kb() < 60 << 10, wall.peak_kb())
    p = subprocess.Popen(wall.command([sys.executable, '-c', EAT.replace('(3)', '(60)')], src, ENV), pass_fds=wall.fds)
    time.sleep(3)
    p.kill()
    p.wait()
    ok('... also that of a step that was stopped', 150 << 10 <= wall.peak_kb() < 300 << 10, wall.peak_kb())
else:
    ok('bubblewrap: the worker itself sees what a step has in memory', wall.peak_kb() == 0)

# ---------------------------------------------------------------- whose turn the folder has
if not wall.fds:
    zwork = base + '/zwork'
    os.makedirs(zwork)
    z = sw.Zone(zwork)
    enter = lambda sha, main, room=1 << 40, kit='ps3': z.enter(sha, main, kit, lambda: room)
    at = lambda *p: os.path.join(z.path, *p)
    read = lambda p: open(at(p)).read() if os.path.exists(at(p)) else None
    enter('m1', True)
    write(at('caches/ccache/x'), 'main')
    write(at('builds/ps3/o'), 'main')
    write(at('builds/ps2/o'), 'main')
    enter('m2', True)
    ok('main\'s tasks keep their builds and caches', read('builds/ps3/o') == 'main')
    enter('a1', False)
    as_main = lambda kit='ps3': sorted(os.listdir(z.path)) == ['builds', 'caches'] and read('caches/ccache/x') == 'main' and read('builds/%s/o' % kit) == 'main' and os.listdir(at('builds')) == [kit]
    ok('a branch\'s commit has a copy of main\'s caches and of its build of that kit', as_main(), os.listdir(at('builds')))
    write(at('caches/ccache/x'), 'poison')
    write(at('builds/ps3/o'), 'branch a')
    os.symlink(state, at('caches/xspe-ctil'))
    os.symlink(base, at('up'))
    os.makedirs(at('shut/in'))
    os.chmod(at('shut'), 0)
    enter('a1', False)
    ok('another task of the same commit finds what it left', read('builds/ps3/o') == 'branch a')
    enter('a1', False, kit='ps2')
    ok('... but one of another kit does not, and has main\'s', as_main('ps2'), os.listdir(z.path))
    write(at('caches/ccache/x'), 'poison')
    enter('a2', False)
    ok('a later commit of the same branch finds nothing of it, and main\'s again', as_main(), os.listdir(z.path))
    write(at('caches/ccache/x'), 'poison')
    write(at('builds/ps3/o'), 'branch a')
    enter('b1', False)
    ok('nor does another branch', as_main())
    write(at('caches/ccache/x'), 'poison')
    enter('m3', True)
    ok('nor does main, which has its own back as it was',
       read('caches/ccache/x') == 'main' and read('builds/ps3/o') == 'main' and not os.listdir(z.parked))
    ok('what a link pointed to is still there, as it was', os.path.isfile(key) and os.stat(key).st_mode & 0o777 == 0o400)
    write(at('caches/cpm/big'), os.urandom(3 << 19).hex())
    end = time.monotonic() + 60         # ZFS says what a file takes on the disk some seconds after it was written
    while sw.tree_bytes(at('caches/cpm')) <= 1 << 20 and time.monotonic() < end:
        time.sleep(0.2)
    clones, kind, said = sw.clones, sw.filesystem, {}
    sw.filesystem = lambda folder: 'zfs' if shared == 'zfs' else 'xfs'
    for shared in (False, True, 'zfs'):
        sw.clones = lambda folder: shared
        for room in (1 << 20, 10 << 10):
            try:
                enter('a%d' % room, False, room=room)
                said[shared, room] = ''
            except sw.NoRoom as e:
                said[shared, room] = str(e)
                ok('a copy that does not fit is not begun', os.listdir(z.path) == [] and sorted(os.listdir(z.parked)) == ['builds', 'caches'])
    sw.clones, sw.filesystem = clones, kind
    ok('... and the commit does not start without it: what it takes and what is free is said',
       'takes 0.00 GB here, and 0.00 GB are free' in said[False, 1 << 20] and '--disk-gb' in said[False, 1 << 20], said)
    ok('a clone needs a part of that, but not where a quota counts it whole',
       said[True, 1 << 20] == '' and said[True, 10 << 10] != '' and said['zfs', 1 << 20] != '', said)
    enter('a1', False)
    write(at('builds/ps3/o'), 'branch a')
    z.let_go()
    ok('when the disk is full, what a commit left goes first', os.listdir(z.path) == [] and os.path.exists(z.parked + '/caches/cpm/big'))
    enter('a1', False)
    ok('... and the next task of it starts from main\'s again', read('builds/ps3/o') == 'main')
    enter('m3', True)
    z.let_go()
    ok('... but nothing of main\'s does', read('builds/ps3/o') == 'main')
    write(z.note, '{"kind": "moving"}')
    write(at('builds/who'), 'knows')
    enter('m4', True)
    ok('a move that broke off leaves nothing to anybody', os.listdir(z.path) == [] == os.listdir(z.parked))

print('%d failed' % len(bad))
sys.exit(bool(bad))
PY

if [ "${1:-}" != --jail ]; then
    if [ "$(uname -s)" = FreeBSD ]; then echo "on FreeBSD: bash $0 --jail, as root, where no worker is"; exit 1; fi
    python3 "$T/wall.py" "$TOOLS" "$T/base"
    exit
fi

[ "$(id -u)" = 0 ] && [ "$(uname -s)" = FreeBSD ] || { echo "--jail needs root on FreeBSD"; exit 2; }
DIR=/var/db/xspe-wall-test WHO=xspewalltest
if [ -e "$DIR" ] || id "$WHO" >/dev/null 2>&1; then echo "$DIR or the user $WHO is here already"; exit 2; fi
state() { mount | sort; jls name; devfs rule showsets; }
inside() { ps -ax -o jid=,command= | awk '$1 != 0 && /swarm_wall/' | wc -l; }
before=$(state) had=$(inside)
pw useradd "$WHO" -d "$DIR/home" -s /usr/sbin/nologin -w no
mkdir -p "$DIR/etc"
touch "$DIR/etc/made"
echo "{\"work_dir\": \"$DIR/home/work\"}" > "$DIR/etc/config.json"
install -d -o "$WHO" -g "$WHO" -m 700 "$DIR/home" "$DIR/home/work"
cp -R "$TOOLS" "$DIR/tools"
cp "$T/wall.py" "$DIR/wall.py"
card=/dev/ttyvb; [ -e $card ] || card=''
python3 "$TOOLS/swarm_wall.py" up "$DIR" "$WHO" "$DIR/home/work" ${card:+--card $card}
pid=$(python3 "$TOOLS/swarm_wall.py" launch "$DIR" "$WHO" "$DIR/home/log" -- python3 "$DIR/wall.py" "$DIR/tools" "$DIR" $card)
while kill -0 "$pid" 2>/dev/null; do sleep 1; done
cat "$DIR/home/log" "$DIR/etc/jail.log"
rc=0
[ ! -s "$DIR/etc/jail.log" ] || rc=1
tail -1 "$DIR/home/log" | grep -qx '0 failed' || rc=1
sleep 2
if [ "$(inside)" = "$had" ]; then echo "ok   what runs in the jail ends with the worker"; else echo "FAIL what runs in the jail ends with the worker"; rc=1; fi
python3 "$TOOLS/swarm_wall.py" down "$DIR"
pw userdel "$WHO"
if mount | grep -F "$DIR"; then echo "FAIL something is still mounted under $DIR: it stays"; exit 1; fi
rm -rf "${DIR:?}"
after=$(state)
if [ "$before" = "$after" ]; then echo "ok   no mount, jail or devfs ruleset is left"; else echo "FAIL left behind:"; diff <(echo "$before") <(echo "$after"); rc=1; fi
exit $rc
