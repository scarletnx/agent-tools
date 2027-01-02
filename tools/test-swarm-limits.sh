#!/bin/bash
# Gate test of what tools/swarm_wall.py makes as root so that no task takes the machine's disk or memory: the filesystem of
# the worker's home, which is full at its size and keeps the key when that changes, and on Linux the cgroup, where the kernel
# stops a task that wants more than its part and the worker goes on. All of it is taken away again. It needs root, or sudo in
# CI; without, it says so and tests nothing. On FreeBSD test-swarm-wall.sh --jail has the memory's part.
set -u
export LC_ALL=C.UTF-8 PATH=$PATH:/usr/sbin:/sbin
TOOLS=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
if [ "$(id -u)" != 0 ]; then
    [ -z "${CI:-}" ] || exec sudo -n env "PATH=$PATH" bash "$TOOLS/test-swarm-limits.sh"
    echo "skip test-swarm-limits.sh: it needs root, and CI runs it so"
    exit 0
fi
[ ! -e /sys/fs/cgroup/xspe-swarm ] || { echo "skip test-swarm-limits.sh: a worker of the swarm is set up here"; exit 0; }
D=$(mktemp -d /var/tmp/swarm-limits.XXXXXX)
chmod 755 "$D"; mkdir "$D/etc" "$D/tools"; cp "$TOOLS"/*.py "$D/tools/"    # CI's home is no place for the user nobody
 echo dir > "$D/etc/made"; echo '{"ram_reserve_gb": 1}' > "$D/etc/config.json"
python3 -B - "$D/tools" "$D" <<'PY'
import os, pwd, shutil, subprocess, sys, time
tools, D = sys.argv[1:]
sys.path.insert(0, tools)
import swarm_wall as sw

bad = []
MB, GB = 1 << 20, 1 << 30
who = pwd.getpwnam('nobody')
home = D + '/home'


def ok(name, cond, extra=''):
    print(('ok   ' if cond else 'FAIL ') + name + ('' if cond or extra == '' else '\n     | %s' % (extra,)), flush=True)
    if not cond:
        bad.append(name)


def as_he(do, cgroup=''):
    """What DO says, in a process of the worker's user"""
    r, w = os.pipe()
    pid = os.fork()
    if pid == 0:
        try:
            if cgroup:
                with open(cgroup + '/cgroup.procs', 'w') as f:
                    f.write('0')
            os.setgroups([])
            os.setgid(who.pw_gid)
            os.setuid(who.pw_uid)
            said = str(do())
        except BaseException as e:
            said = '%s: %s' % (type(e).__name__, e)
        os.write(w, said.encode()[:60000])
        os._exit(0)
    os.close(w)
    with os.fdopen(r) as f:
        said = f.read()
    os.waitpid(pid, 0)
    return said


def write(name, text):
    def do():
        with open(home + '/' + name, 'w') as f:
            f.write(text)
        return 'done'
    return do


def fill():
    n = 0
    try:
        with open(home + '/full', 'wb', 0) as f:
            while n < 3 * GB:
                n += f.write(bytes(MB))
    except OSError as e:
        return '%d %s' % (n, e.strerror)
    return '%d' % n


def mounts():
    return subprocess.run(['mount'], stdout=subprocess.PIPE, text=True).stdout


def refused(do):
    """What DO ends the program with"""
    try:
        do()
    except SystemExit as e:
        return str(e.code)
    return ''


was = mounts()
try:
    sw.disk(D, 'nobody', '1')
    ok('the home is a mount of its own, and the worker writes there', os.path.ismount(home) and as_he(write('a', 'x')) == 'done')
    free = shutil.disk_usage(D).free
    got = as_he(fill)
    ok('it is full at its size', 'No space left' in got and 0.85 * GB < int(got.split()[0]) <= GB, got)
    ok('... and the machine lost no more than that', free - shutil.disk_usage(D).free < 1.1 * GB, (free, shutil.disk_usage(D).free))
    as_he(lambda: os.unlink(home + '/full'))
    os.sync()
    sw.run('umount', home)
    sw.disk(D, 'nobody', '1')
    ok('after a reboot it is there again', as_he(lambda: open(home + '/a').read()) == 'x')
    as_he(lambda: os.mkdir(home + '/state', 0o700))
    as_he(write('state/key', 'PRIVATE'))
    said = refused(lambda: sw.disk(D, 'nobody', '1.5', busy=True))
    ok('another size waits for a worker that runs', '--stop the worker first' in said and as_he(lambda: open(home + '/a').read()) == 'x', said)
    sw.disk(D, 'nobody', '1.5')
    ok('with another size the state is there, and the rest not', as_he(lambda: sorted(set(os.listdir(home)) - {'lost+found', '.snap'})) == "['state']"
       and as_he(lambda: open(home + '/state/key').read()) == 'PRIVATE' and shutil.disk_usage(home).total > 1.2 * GB, as_he(lambda: os.listdir(home)))
    said = refused(lambda: sw.disk(D, 'nobody', '999999'))
    ok('more than there is, is refused', 'say less with --disk-gb' in said and os.path.ismount(home), said)

    want = 'ufs' if sw.FREEBSD else 'xfs' if shutil.which('mkfs.xfs') and sw.clones(home) else 'ext4'
    said = sw.copies(home)
    ok('--start says what a copy of the caches costs here (%s)' % want, sw.filesystem(home) == want and '(%s) it is a %s' % (want, 'clone' if want == 'xfs' else 'whole one') in said, said)
    if want == 'xfs':
        def big():
            with open(home + '/big', 'wb') as f:
                f.write(os.urandom(600 * MB))
            os.sync()
            free = shutil.disk_usage(home).free
            subprocess.run(['cp', '-a', '--reflink=auto', home + '/big', home + '/too'], check=True)
            os.sync()
            return free - shutil.disk_usage(home).free < 20 * MB
        ok('... and a clone takes next to none', as_he(big) == 'True')
        which, sw.shutil.which = shutil.which, lambda name: None if name == 'mkfs.xfs' else which(name)
        sw.disk(D, 'nobody', '1')
        ok('without mkfs.xfs it is ext4, where a copy is a whole one', sw.filesystem(home) == 'ext4' and not sw.clones(home) and 'XFS makes clones' in sw.copies(home), sw.copies(home))
        sw.shutil.which = which
        fs, sw.LINUX_FS = sw.LINUX_FS, (('false',), sw.LINUX_FS[1])
        sw.disk(D, 'nobody', '1.5')
        ok('... and also where mkfs.xfs cannot make one', sw.filesystem(home) == 'ext4')
        sw.LINUX_FS = fs

    if not sw.FREEBSD:
        sw.cage(D, 'nobody', 300 * MB)
        as_he(lambda: os.makedirs(home + '/work/zone'))
        hog = 'import os, time\nfor _ in range(2): os.fork()\na = bytearray(%d)\nfor i in range(0, len(a), 4096): a[i] = 1\ntime.sleep(3)\nprint("had it", flush=True)'

        def worker():
            wall = sw.wall_of([], [home + '/work/zone'], [home + '/state'])
            wall.prove()
            env, said = {'PATH': '/usr/bin:/bin'}, []
            for what in (['/usr/bin/env', 'python3', '-c', hog % (20 * MB)], ['/usr/bin/env', 'python3', '-c', hog % (150 * MB)],
                         ['/bin/sh', '-c', 'head -c 400M /dev/zero > /tmp/full && echo had it'], ['/bin/sh', '-c', 'echo had it']):
                rc, out = wall.output(what, '/', env, 60, 9999)
                said.append((rc == 0, b'had it' in out, wall.ran_out(0)))
            return said
        got = as_he(worker, sw.CAGE + '/worker')
        fine, killed = (True, True, False), (False, False, True)
        ok('four processes of 150 MB are stopped at 300, and so is a full /tmp; a small task is not', got == str([fine, killed, killed, fine]), got)

        def more():
            with open(sw.CAGE + '/task/memory.max', 'w') as f:
                f.write('max')
        ok('the worker cannot raise the limit', as_he(more).startswith('PermissionError'))

        def leave():
            for d in ('task', 'worker'):
                with open(sw.CAGE + '/%s/cgroup.procs' % d, 'w') as f:
                    f.write('0')
        got = as_he(leave, sw.CAGE + '/worker')
        ok('... and what went in does not come out', got.startswith('PermissionError') and 'worker' in got, got)
        sw.cage_down(D)
        ok('the cgroup goes away', not os.path.exists(sw.CAGE) and not sw.made(D, 'cgroup'))
finally:
    if not sw.FREEBSD:
        sw.cage_down(D)
    sw.disk_down(D)
ok('nothing stays mounted, and no file', mounts() == was and sorted(os.listdir(D)) == ['etc', 'home', 'tools'] and not os.listdir(home), (os.listdir(D), mounts()))
shutil.rmtree(D)
print('%d failed' % len(bad))
sys.exit(bool(bad))
PY
