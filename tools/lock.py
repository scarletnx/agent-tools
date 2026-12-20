#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""lock.py: unified, cross-platform machine lock & distributed LAN build/test entrypoint.

One CLI for local machine locks (Linux, FreeBSD, macOS, Windows) and LAN offload via shared-test.py:

  Local machine lock modes (same contract as lock.sh):
    lock.py build CMD...          smart auto-placement across local & LAN hosts (spills over automatically
                                  when local is busy/blocked or a LAN host has more free capacity, for
                                  offloadable xspe builds/tests/ctil; pass --local to force local)
    lock.py measure CMD...        exclusive CPU lock (waits for builds to drain)
    lock.py gpu CMD...            exclusive GPU lock, then shared CPU lock (with deadlock-free backoff)
    lock.py play CMD...           alias for gpu with LOCK_LABEL="a person watches: ..."
    lock.py gpu-shared CMD...     shared GPU lock + shared CPU lock (correctness tests)
    lock.py gpu-measure CMD...    exclusive CPU lock, then exclusive GPU lock
    lock.py route [CMD...]        live parallel host scoring table & routing decision (dry-run)
    lock.py status | line | watch | busy | wait-free MIN | notice MIN | slots [N|auto] | hold --pid PID
    lock.py speedup | pause | resume | rerun | requeue ...  (Linux full engine via lock.sh)

  Remote offload & LAN cache modes (delegated in-process to shared-test.py):
    lock.py test SHA [NAME... | -R RE | --range A..B | --tests-from-file F] [...]
    lock.py remote [--host auto|popola|devola|zero|poco] [--src DIR | --sha SHA] [--target T...] [-R RE] [--cmd SH]
    lock.py cache-server [--bind 127.0.0.1] [--port 17842] [--crsh-sock PATH] [...]
    lock.py cache-sync <host|all> [--push | --pull | --both] [--namespaces search,ctil] [...]
    lock.py poco-ctil [--serial cf8a5797] [--bin ARM64_CTIL] [--src DIR] [--workers 8] -- [CTIL_ARGS...]

  Global flags (before the mode):
    --local           pin `build` to the local machine (also via env LOCK_LOCAL=1)
    --host HOST       pin a machine: local, auto (smart auto-route), popola, devola, zero, or poco
    --remote[=HOST]   force remote offload of `build` to HOST (default: auto) via shared-test.py build
                      (also via env LOCK_REMOTE=auto|popola|devola|zero|poco)
    --spillover       accepted alias (smart auto-routing & spillover is now default on `lock.py build`;
                      enables spillover when calling `lock.sh --spillover build ...` or `LOCK_AUTO_ROUTE=1`)
    --portable        force the pure-Python cross-platform lock engine even on Linux
                      (also via env LOCK_ENGINE=python; automatic on FreeBSD, macOS, Windows)

Exit codes: command's exit status; 2 on refused argument/config; 3 on disk floor / busy timeout / host error.
"""
import contextlib, ctypes, errno, glob, importlib.util, json, os, re, shlex, shutil, signal, subprocess, sys, time

if sys.platform != 'win32':
    import fcntl

HERE = os.path.dirname(os.path.realpath(__file__))
LOCK_SH = os.path.join(HERE, 'lock.sh')
SHARED_TEST_PY = os.path.join(HERE, 'shared-test.py')

LEVEL_RANK = {'urgent': 4, 'high': 3, 'medium': 2, 'low': 1}
LEVELS_STR = 'urgent, high, medium, low'
SHARED_TEST_SUBCMDS = ('test', 'remote', 'cache-server', 'cache-sync', 'poco-ctil')
LINUX_ONLY_CMDS = ('speedup', 'pause', 'resume', 'rerun', 'requeue', '_cmd', '_lane', '_hold', '_gpu', '_gpus')


class Refused(Exception):
    """refused argument or config -> exit 2"""


class FloorRefused(Exception):
    """disk floor or busy refusal -> exit 3"""


# ---------------------------------------------------------------- cross-platform OS primitives

if sys.platform == 'win32':
    class _OVERLAPPED(ctypes.Structure):
        _fields_ = [
            ('Internal', ctypes.c_void_p),
            ('InternalHigh', ctypes.c_void_p),
            ('Offset', ctypes.c_uint32),
            ('OffsetHigh', ctypes.c_uint32),
            ('hEvent', ctypes.c_void_p),
        ]

    _kernel32 = ctypes.windll.kernel32
    _LOCKFILE_FAIL_IMMEDIATELY = 0x00000001
    _LOCKFILE_EXCLUSIVE_LOCK = 0x00000002
    _PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
    _STILL_ACTIVE = 259


def os_flock_try(fd, exclusive=True):
    """Non-blocking OS advisory file lock on FD (shared or exclusive). Returns True if acquired, False if contended."""
    if sys.platform == 'win32':
        import msvcrt
        h = msvcrt.get_osfhandle(fd)
        flags = _LOCKFILE_FAIL_IMMEDIATELY | (_LOCKFILE_EXCLUSIVE_LOCK if exclusive else 0)
        ov = _OVERLAPPED()
        ok = _kernel32.LockFileEx(ctypes.c_void_p(h), ctypes.c_uint32(flags), ctypes.c_uint32(0),
                                  ctypes.c_uint32(1), ctypes.c_uint32(0), ctypes.byref(ov))
        return bool(ok)
    op = (fcntl.LOCK_EX if exclusive else fcntl.LOCK_SH) | fcntl.LOCK_NB
    try:
        fcntl.flock(fd, op)
        return True
    except BlockingIOError:
        return False
    except OSError as e:
        if e.errno in (errno.EAGAIN, errno.EACCES, errno.EWOULDBLOCK):
            return False
        raise


def os_flock_unlock(fd):
    """Release OS advisory lock on FD."""
    if sys.platform == 'win32':
        import msvcrt
        h = msvcrt.get_osfhandle(fd)
        ov = _OVERLAPPED()
        _kernel32.UnlockFileEx(ctypes.c_void_p(h), ctypes.c_uint32(0), ctypes.c_uint32(1),
                               ctypes.c_uint32(0), ctypes.byref(ov))
        return
    with contextlib.suppress(OSError):
        fcntl.flock(fd, fcntl.LOCK_UN)


def pid_alive(pid):
    """Cross-platform process existence check."""
    try:
        pid = int(pid)
    except (TypeError, ValueError):
        return False
    if pid <= 0:
        return False
    if sys.platform == 'win32':
        h = _kernel32.OpenProcess(_PROCESS_QUERY_LIMITED_INFORMATION, False, pid)
        if not h:
            return False
        try:
            code = ctypes.c_uint32(0)
            if not _kernel32.GetExitCodeProcess(h, ctypes.byref(code)):
                return False
            return code.value == _STILL_ACTIVE
        finally:
            _kernel32.CloseHandle(h)
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False


def ncpu():
    v = os.environ.get('LOCK_NCPU', '').strip()
    if v:
        if not re.match(r'^[1-9][0-9]*$', v):
            raise Refused("LOCK_NCPU=%r is not a positive integer" % v)
        return int(v)
    return max(1, os.cpu_count() or 1)


def loadavg_1m():
    try:
        return os.getloadavg()[0]
    except (AttributeError, OSError):
        return 0.0


def oneline(text, max_len=100):
    s = re.sub(r'\s+', ' ', (text or '')).strip()
    return s[:max_len]


def fmt_span(secs):
    secs = max(0, int(secs))
    if secs < 60:
        return '%ds' % secs
    if secs < 3600:
        return '%dm%02ds' % (secs // 60, secs % 60)
    return '%dh%02dm' % (secs // 3600, (secs % 3600) // 60)


def check_disk_floor(cwd=None):
    """Cross-platform LOCK_DISK_FLOOR_GB check (default 20 GB; 0 off). Raises Refused (2) or FloorRefused (3)."""
    raw = os.environ.get('LOCK_DISK_FLOOR_GB')
    if raw is None or raw == '':
        floor = 20
    else:
        if not re.match(r'^[0-9]+$', raw):
            raise Refused("LOCK_DISK_FLOOR_GB=%r is not a whole number of gigabytes (0 off)" % raw)
        floor = int(raw)
    if floor == 0:
        return
    paths_env = os.environ.get('LOCK_DISK_PATHS')
    if paths_env is not None and paths_env.strip():
        paths = [os.path.expanduser(p) for p in paths_env.split(os.pathsep) if p.strip()]
    else:
        paths = [os.environ.get('CLAUDE_CODE_TMPDIR') or os.path.expanduser('~')]
        cur = os.path.abspath(cwd or os.getcwd())
        while True:
            envf = os.path.join(cur, '.claude', 'skills.env')
            if os.path.isfile(envf):
                try:
                    for line in open(envf, errors='replace'):
                        m = re.match(r'^\s*BUILD_AREA\s*=\s*(.+?)\s*$', line)
                        if m:
                            paths.append(os.path.expanduser(m.group(1).strip('"\'')))
                            break
                except OSError:
                    pass
                break
            parent = os.path.dirname(cur)
            if parent == cur:
                break
            cur = parent
    for p in paths:
        if not os.path.exists(p):
            raise Refused('LOCK_DISK_PATHS names %s, which is not there' % p)
        free_gb = int(shutil.disk_usage(p).free // (1024 ** 3))
        if free_gb < floor:
            raise FloorRefused(
                'refused: %s has %d GB free, under the floor of %d GB (LOCK_DISK_FLOOR_GB): '
                'free space first' % (p, free_gb, floor))


def parse_positive_int(name, val, lo=1, hi=999):
    if not re.match(r'^[0-9]+$', str(val)):
        raise Refused("%s=%r is not a whole number from %d to %d" % (name, val, lo, hi))
    n = int(val)
    if n < lo or n > hi:
        raise Refused("%s=%r is not a whole number from %d to %d" % (name, val, lo, hi))
    return n


# ---------------------------------------------------------------- Cross-platform portable lock engine

class PortableLockEngine:
    """Pure-Python cross-platform machine lock (Linux, FreeBSD, macOS, Windows).

    Uses OS-level advisory file locks (fcntl.flock on POSIX with FD_CLOEXEC; kernel32 LockFileEx on Windows)
    plus lightweight JSON state files under CLAUDE_LOCK_DIR for priority ordering, build slots, status, line,
    busy, notices, and automatic stale-record cleanup.
    """

    def __init__(self, lockdir=None):
        default_dir = os.path.join(os.path.expanduser('~'), '.local', 'state', 'claude-locks')
        self.dir = os.path.abspath(lockdir or os.environ.get('CLAUDE_LOCK_DIR') or default_dir)
        self.who_dir = os.path.join(self.dir, 'who')
        self.state_dir = os.path.join(self.dir, 'py-state')
        self.slots_dir = os.path.join(self.dir, 'slots')
        self.notices_dir = os.path.join(self.dir, 'notices')
        self.slotn_file = os.path.join(self.dir, 'build-slots')
        self.prios_file = os.path.join(self.dir, 'priorities')
        self.cpu_lock_path = os.path.join(self.dir, 'cpu.lock')
        self.gpu_lock_path = os.path.join(self.dir, 'gpu.lock')
        for d in (self.dir, self.who_dir, self.state_dir, self.slots_dir, self.notices_dir):
            os.makedirs(d, exist_ok=True)
        for f in (self.cpu_lock_path, self.gpu_lock_path):
            if not os.path.exists(f):
                open(f, 'a').close()
        self.pid = os.getpid()
        self.watched_prefix = os.environ.get('LOCK_WATCHED', 'a person watches')
        self._open_fds = []

    def _open_lockfile(self, path):
        f = open(path, 'a+b')
        # Ensure child processes / background daemons NEVER inherit lock descriptors
        with contextlib.suppress(OSError):
            os.set_inheritable(f.fileno(), False)
        return f

    def _state_path(self, pid=None):
        return os.path.join(self.state_dir, '%d.json' % (pid if pid is not None else self.pid))

    def _who_path(self, pid=None):
        return os.path.join(self.who_dir, str(pid if pid is not None else self.pid))

    def _write_json(self, path, data):
        tmp = '%s.%d.tmp' % (path, self.pid)
        with open(tmp, 'w', encoding='utf-8') as f:
            json.dump(data, f)
        os.replace(tmp, path)

    def _write_state(self, data):
        self._write_json(self._state_path(), data)
        # Keep who/<pid> compatibility for external readers
        tmp = '%s.%d.tmp' % (self._who_path(), self.pid)
        with open(tmp, 'w', encoding='utf-8') as f:
            f.write(data.get('label', '') + '\n')
        os.replace(tmp, self._who_path())

    def _requeue_path(self, pid=None):
        return os.path.join(self.state_dir, '%d.requeue' % (pid if pid is not None else self.pid))

    def _release_locks(self):
        for f in list(self._open_fds):
            with contextlib.suppress(OSError):
                os_flock_unlock(f.fileno())
                f.close()
        self._open_fds.clear()

    def _cleanup_self(self):
        self._release_locks()
        for p in (self._state_path(), self._who_path(), self._requeue_path()):
            with contextlib.suppress(OSError):
                os.unlink(p)

    def _live_states(self):
        """Return list of live request dicts, reaping any dead-PID state files."""
        out = []
        for path in glob.glob(os.path.join(self.state_dir, '*.json')):
            try:
                with open(path, encoding='utf-8') as f:
                    d = json.load(f)
            except (OSError, ValueError):
                continue
            pid = d.get('pid')
            if not pid_alive(pid):
                with contextlib.suppress(OSError):
                    os.unlink(path)
                with contextlib.suppress(OSError):
                    os.unlink(self._who_path(pid))
                continue
            out.append(d)
        return out

    def choose_level(self, label):
        env_p = os.environ.get('LOCK_PRIORITY', '').strip()
        if env_p:
            if env_p not in LEVEL_RANK:
                raise Refused("LOCK_PRIORITY=%r is not a level (%s)" % (env_p, LEVELS_STR))
            return env_p
        best_len, best_lv = -1, 'medium'
        if os.path.isfile(self.prios_file):
            try:
                for line in open(self.prios_file, encoding='utf-8', errors='replace'):
                    line = line.strip()
                    if not line or line.startswith('#'):
                        continue
                    parts = line.rsplit(None, 1)
                    if len(parts) == 2 and parts[1] in LEVEL_RANK and label.startswith(parts[0]):
                        if len(parts[0]) > best_len:
                            best_len, best_lv = len(parts[0]), parts[1]
            except OSError:
                pass
        return best_lv

    def slots_count(self):
        env_s = os.environ.get('LOCK_BUILD_SLOTS', '').strip()
        if env_s:
            return parse_positive_int('LOCK_BUILD_SLOTS', env_s, 1, 999), 'env'
        if os.path.isfile(self.slotn_file):
            try:
                raw = open(self.slotn_file, encoding='utf-8').read().strip()
                if raw:
                    return parse_positive_int(self.slotn_file, raw, 1, 999), 'file'
            except OSError:
                pass
        c = max(1, int(round(0.8 * ncpu())))
        return c, 'default'

    def _effective_rank(self, d):
        r = LEVEL_RANK.get(d.get('level', 'medium'), 2)
        if d.get('stage') == 'final':
            r = max(r, 4)
        return r

    def _watched_active(self, states):
        if not self.watched_prefix:
            return False
        for d in states:
            if d.get('pid') == self.pid:
                continue
            if d.get('mode') in ('gpu', 'gpu-measure') and d.get('label', '').startswith(self.watched_prefix):
                return True
        return False

    def _outranked(self, states, lock_name, my_kind, my_rank, my_since):
        """True if another waiting request for LOCK_NAME should go before this one."""
        for d in states:
            if d.get('pid') == self.pid:
                continue
            if d.get('waiting_for') != lock_name:
                continue
            their_kind = d.get('want_kind', 'shared')
            their_rank = self._effective_rank(d)
            their_since = d.get('asked', 0.0)
            # Shared gives way to waiting exclusive of >= rank (unless deferring); exclusive gives way to higher rank or earlier FIFO
            if my_kind == 'shared' and their_kind == 'exclusive' and d.get('status') != 'defers' and their_rank >= my_rank:
                return True
            if my_kind == 'exclusive':
                if their_rank > my_rank:
                    return True
                if their_rank == my_rank and their_kind == 'exclusive' and d.get('status') != 'defers' and (their_since, d['pid']) < (my_since, self.pid):
                    return True
        return False

    def _patience_seconds(self):
        raw = os.environ.get('LOCK_PATIENCE', '5').strip()
        if not raw:
            raw = '5'
        try:
            v = float(raw)
        except ValueError:
            raise Refused("LOCK_PATIENCE=%r is not a number of minutes from 0 to 999999; unset, it is 5" % raw)
        if v < 0 or v > 999999:
            raise Refused("LOCK_PATIENCE=%r is not a number of minutes from 0 to 999999; unset, it is 5" % raw)
        return v * 60.0

    def _measure_requeue_params(self):
        after = parse_positive_int('LOCK_MEASURE_REQUEUE_AFTER',
                                   os.environ.get('LOCK_MEASURE_REQUEUE_AFTER', '90').strip() or '90', 0, 86400)
        qmin = parse_positive_int('LOCK_MEASURE_REQUEUE_QUEUE',
                                  os.environ.get('LOCK_MEASURE_REQUEUE_QUEUE', '2').strip() or '2', 0, 999)
        util = parse_positive_int('LOCK_MEASURE_REQUEUE_UTIL',
                                  os.environ.get('LOCK_MEASURE_REQUEUE_UTIL', '60').strip() or '60', 0, 100)
        return after, qmin, util

    def _measure_requeue_check(self, state, asked_at, last_at):
        """If this waiting exclusive measure has waited >= LOCK_MEASURE_REQUEUE_AFTER behind shared build holders
        and either >= LOCK_MEASURE_REQUEUE_QUEUE builds yield or CPUs busy < LOCK_MEASURE_REQUEUE_UTIL% of NCPU,
        requeue eligible shared build holders (never urgent, watched game, or requeued >= 2)."""
        after, qmin, util = self._measure_requeue_params()
        if after <= 0:
            return last_at
        now = time.time()
        if (now - asked_at) < after:
            return last_at
        if last_at is not None and (now - last_at) < after:
            return last_at

        states = self._live_states()
        if any((d.get('holds') or {}).get('cpu') == 'exclusive' for d in states if d.get('pid') != self.pid):
            return last_at
        shared_holders = [d for d in states if d.get('pid') != self.pid
                          and (d.get('holds') or {}).get('cpu') == 'shared']
        if not shared_holders:
            return last_at

        yielding = sum(1 for d in states if d.get('pid') != self.pid
                       and d.get('mode') == 'build' and d.get('waiting_for') in ('cpu', 'slot'))
        total_cpus = ncpu()
        raw_busy = os.environ.get('LOCK_MEASURE_CPU_BUSY', '').strip()
        busy = float(raw_busy) if raw_busy else loadavg_1m()
        trig_q = (qmin > 0 and yielding >= qmin)
        trig_u = (util > 0 and busy < (util * total_cpus) / 100.0)
        if not (trig_q or trig_u):
            return last_at

        pf = self._open_lockfile(os.path.join(self.dir, 'preempt.lock'))
        try:
            if not os_flock_try(pf.fileno(), exclusive=True):
                return last_at
            waited_s = int(now - asked_at)
            did = 0
            for d in shared_holders:
                if d.get('mode') != 'build' or d.get('status') != 'running':
                    continue
                if self._effective_rank(d) >= 4:
                    continue
                if self.watched_prefix and d.get('label', '').startswith(self.watched_prefix):
                    continue
                if int(d.get('requeues', 0)) >= 2:
                    continue
                cpid = int(d.get('child_pid') or 0)
                if not cpid or not pid_alive(cpid):
                    continue
                rpath = self._requeue_path(d['pid'])
                if os.path.exists(rpath):
                    continue
                note = "measure '%s' waiting %ds (%d queued, %.1f/%d CPUs busy)" % (
                    state.get('label', 'measure'), waited_s, yielding, busy, total_cpus)
                with open(rpath, 'w', encoding='utf-8') as rf:
                    json.dump({'measure_pid': self.pid, 'note': note}, rf)
                print("lock.py: measure waiting %ds with %d queued and %.1f/%d CPUs busy; "
                      "requeuing shared holder pid %d '%s' so measure can finish" % (
                          waited_s, yielding, busy, total_cpus, d['pid'], d.get('label', '')),
                      file=sys.stderr, flush=True)
                with contextlib.suppress(OSError):
                    os.kill(cpid, signal.SIGTERM)
                did += 1
            return time.time() if did > 0 else last_at
        finally:
            os_flock_unlock(pf.fileno())
            pf.close()

    def _wait_for_measure_claim(self, measure_pid):
        """After a measure-triggered requeue, wait (with no locks or waiting_for mark) until the
        preempting measure has claimed CPU and started running, or exited. Prevents a high-priority
        requeued holder from jumping ahead of or outranking a medium measure that just preempted it."""
        if not measure_pid:
            return
        mpath = self._state_path(measure_pid)
        while pid_alive(measure_pid):
            if not os.path.isfile(mpath):
                break
            try:
                with open(mpath, encoding='utf-8') as mf:
                    md = json.load(mf)
            except (OSError, ValueError):
                break
            if md.get('status') == 'running':
                break
            time.sleep(0.05)

    def _take_lock(self, state, lock_name, path, exclusive, timeout=None):
        """Acquire OS lock on PATH with priority/fairness yielding. Returns open file object or None on timeout."""
        kind = 'exclusive' if exclusive else 'shared'
        my_rank = self._effective_rank(state)
        my_since = state['asked']
        deadline = (time.time() + timeout) if timeout is not None else None
        asked_at = time.time()
        mreq_last = None
        patience_s = self._patience_seconds() if (lock_name == 'cpu' and exclusive) else 0.0
        deferred = False
        f = self._open_lockfile(path)
        try:
            while True:
                states = self._live_states()
                if lock_name == 'cpu' and exclusive and not deferred and patience_s > 0.0:
                    if (time.time() - asked_at) >= patience_s:
                        has_shared = any((d.get('holds') or {}).get('cpu') == 'shared' for d in states if d.get('pid') != self.pid)
                        has_excl = any((d.get('holds') or {}).get('cpu') == 'exclusive' for d in states if d.get('pid') != self.pid)
                        if has_shared and not has_excl:
                            deferred = True
                if not deferred and self._outranked(states, lock_name, kind, my_rank, my_since):
                    state['waiting_for'] = lock_name
                    state['want_kind'] = kind
                    state['status'] = 'yields'
                    self._write_state(state)
                else:
                    state['waiting_for'] = lock_name
                    state['want_kind'] = kind
                    state['status'] = 'defers' if deferred else 'waits'
                    self._write_state(state)
                    if os_flock_try(f.fileno(), exclusive=exclusive):
                        # Re-check fairness once acquired (race guard)
                        if not self._outranked(self._live_states(), lock_name, kind, my_rank, my_since):
                            state['waiting_for'] = ''
                            state['status'] = 'holds'
                            state.setdefault('holds', {})[lock_name] = kind
                            self._write_state(state)
                            self._open_fds.append(f)
                            return f
                        os_flock_unlock(f.fileno())
                    elif not deferred and lock_name == 'cpu' and exclusive and state.get('mode') in ('measure', 'gpu-measure'):
                        mreq_last = self._measure_requeue_check(state, asked_at, mreq_last)
                if deadline is not None and time.time() >= deadline:
                    f.close()
                    return None
                time.sleep(0.05)
        except BaseException:
            with contextlib.suppress(OSError):
                os_flock_unlock(f.fileno())
                f.close()
            raise

    def _take_slot(self, state):
        """Acquire a numbered build slot file under slots/ respecting LOCK_BUILD_SLOTS and priority."""
        my_rank = self._effective_rank(state)
        my_since = state['asked']
        while True:
            nslots, _ = self.slots_count()
            states = self._live_states()
            if self._watched_active(states):
                state['waiting_for'] = 'watched'
                state['status'] = 'waits'
                self._write_state(state)
                time.sleep(0.1)
                continue
            # Check if a higher-priority (or earlier equal-priority) build is waiting for a slot
            ahead = any(
                d.get('pid') != self.pid and d.get('waiting_for') == 'slot'
                and (self._effective_rank(d), -d.get('asked', 0.0), -d.get('pid', 0))
                > (my_rank, -my_since, -self.pid)
                for d in states
            )
            state['waiting_for'] = 'slot'
            state['want_kind'] = 'slot'
            state['status'] = 'yields' if ahead else 'waits'
            self._write_state(state)
            if not ahead:
                for k in range(1, nslots + 1):
                    sf = self._open_lockfile(os.path.join(self.slots_dir, 'slot-%d.lock' % k))
                    if os_flock_try(sf.fileno(), exclusive=True):
                        state['slot'] = k
                        state['waiting_for'] = ''
                        self._write_state(state)
                        self._open_fds.append(sf)
                        return sf
                    sf.close()
            time.sleep(0.05)

    def _compute_jobs(self, mode):
        """Compute LOCK_JOBS & build parallelism env vars (matching lock.sh semantics)."""
        total_cpus = ncpu()
        if mode in ('measure', 'gpu-measure'):
            computed = total_cpus
        else:
            states = [d for d in self._live_states() if d.get('pid') != self.pid and d.get('status') == 'running']
            used = sum(int(d.get('jobs') or 1) for d in states)
            even = max(1, (total_cpus + len(states)) // (len(states) + 1))
            computed = max(even, total_cpus - used)
            computed = max(1, min(total_cpus, computed))

        env = dict(os.environ)
        caller_jobs = env.get('LOCK_JOBS', '').strip()
        if caller_jobs:
            jobs = parse_positive_int('LOCK_JOBS', caller_jobs, 1, 999)
        else:
            jobs = computed
            env['LOCK_JOBS'] = str(jobs)
        for k, val in (
            ('CMAKE_BUILD_PARALLEL_LEVEL', str(jobs)),
            ('CTEST_PARALLEL_LEVEL', str(jobs)),
            ('MAKEFLAGS', '-j%d' % jobs),
        ):
            if not env.get(k, '').strip():
                env[k] = val
        return jobs, env

    def _run_child(self, cmd, env, state, mode):
        """Run CMD with signal forwarding and nice on POSIX, keeping locks held until exit."""
        state['status'] = 'running'
        state['running_since'] = time.time()
        self._write_state(state)

        nice_val = 0
        if mode in ('build', 'gpu-shared'):
            raw_nice = os.environ.get('LOCK_NICE', '0').strip()
            if raw_nice and re.match(r'^-?[0-9]+$', raw_nice):
                nice_val = int(raw_nice)

        kwargs = {'env': env, 'close_fds': True}
        if sys.platform != 'win32':
            def _preexec():
                if nice_val:
                    with contextlib.suppress(OSError):
                        os.nice(nice_val)
            kwargs['preexec_fn'] = _preexec

        proc = subprocess.Popen(cmd, **kwargs)
        state['child_pid'] = proc.pid
        self._write_state(state)

        prev_handlers = {}
        def _fwd(signum, frame):
            with contextlib.suppress(OSError):
                proc.send_signal(signum)

        for sig_name in ('SIGTERM', 'SIGINT', 'SIGHUP'):
            sig = getattr(signal, sig_name, None)
            if sig is not None:
                with contextlib.suppress(OSError, ValueError):
                    prev_handlers[sig] = signal.signal(sig, _fwd)
        try:
            return proc.wait()
        finally:
            for sig, h in prev_handlers.items():
                with contextlib.suppress(OSError, ValueError):
                    signal.signal(sig, h)

    def run_mode(self, mode, cmd):
        if not cmd:
            raise Refused('%s requires a command' % mode)
        if cmd[0].startswith('-'):
            raise Refused("%s '%s': no option goes after the mode, the command comes first" % (mode, cmd[0]))
        check_disk_floor()

        label = oneline(os.environ.get('LOCK_LABEL') or ' '.join(cmd))
        level = self.choose_level(label)
        stage = os.environ.get('LOCK_STAGE', '').strip()
        if stage and stage != 'final':
            raise Refused("LOCK_STAGE=%r is not 'final'" % stage)

        if mode in ('measure', 'gpu-measure'):
            self._measure_requeue_params()
        state = {
            'pid': self.pid, 'mode': mode, 'label': label, 'level': level, 'stage': stage,
            'asked': time.time(), 'status': 'starting', 'waiting_for': '', 'want_kind': '',
            'holds': {}, 'slot': 0, 'jobs': 0, 'child_pid': 0, 'requeues': 0,
        }
        self._write_state(state)
        try:
            if mode == 'build':
                while True:
                    self._take_slot(state)
                    self._take_lock(state, 'cpu', self.cpu_lock_path, exclusive=False)
                    jobs, env = self._compute_jobs(mode)
                    state['jobs'] = jobs
                    if not env.get('MACHINE_LOCK_MODE'):
                        env['MACHINE_LOCK_MODE'] = mode
                    rc = self._run_child(cmd, env, state, mode)
                    rpath = self._requeue_path()
                    if os.path.isfile(rpath):
                        note = ''
                        measure_pid = 0
                        with contextlib.suppress(OSError):
                            raw = open(rpath, encoding='utf-8', errors='replace').read().strip()
                            os.unlink(rpath)
                            try:
                                rdata = json.loads(raw)
                                note = str(rdata.get('note', ''))
                                measure_pid = int(rdata.get('measure_pid') or 0)
                            except (ValueError, AttributeError, TypeError):
                                note = raw
                        state['requeues'] = int(state.get('requeues', 0)) + 1
                        state['holds'] = {}
                        state['slot'] = 0
                        state['child_pid'] = 0
                        state['waiting_for'] = ''
                        state['want_kind'] = ''
                        state['status'] = 'requeued'
                        self._release_locks()
                        self._write_state(state)
                        print('lock.py: requeued (%s); waiting to restart cleanly' % (note or 'measure'),
                              file=sys.stderr, flush=True)
                        if measure_pid:
                            self._wait_for_measure_claim(measure_pid)
                        else:
                            time.sleep(0.15)
                        continue
                    return rc
            elif mode == 'measure':
                self._take_lock(state, 'cpu', self.cpu_lock_path, exclusive=True)
            elif mode == 'gpu-measure':
                self._take_lock(state, 'cpu', self.cpu_lock_path, exclusive=True)
                self._take_lock(state, 'gpu', self.gpu_lock_path, exclusive=True)
            elif mode in ('gpu', 'gpu-shared'):
                gpu_excl = (mode == 'gpu')
                backoff = float(os.environ.get('GPU_CPU_WAIT', '10'))
                while True:
                    gf = self._take_lock(state, 'gpu', self.gpu_lock_path, exclusive=gpu_excl)
                    cf = self._take_lock(state, 'cpu', self.cpu_lock_path, exclusive=False, timeout=backoff)
                    if cf is not None:
                        break
                    # Avoid deadlock with gpu-measure holding CPU & waiting for GPU
                    os_flock_unlock(gf.fileno())
                    gf.close()
                    if gf in self._open_fds:
                        self._open_fds.remove(gf)
                    state.get('holds', {}).pop('gpu', None)
                    self._write_state(state)
                    time.sleep(0.2)
            else:
                raise Refused('unknown mode %r' % mode)

            jobs, env = self._compute_jobs(mode)
            state['jobs'] = jobs
            if not env.get('MACHINE_LOCK_MODE'):
                env['MACHINE_LOCK_MODE'] = mode
            return self._run_child(cmd, env, state, mode)
        finally:
            self._cleanup_self()

    def hold_pid(self, target_pid):
        if not pid_alive(target_pid):
            raise Refused('hold --pid %d: no such process' % target_pid)
        label = oneline(os.environ.get('LOCK_LABEL') or ('hold --pid %d' % target_pid))
        state = {
            'pid': self.pid, 'mode': 'hold', 'label': label, 'level': self.choose_level(label),
            'stage': '', 'asked': time.time(), 'status': 'starting', 'waiting_for': '',
            'want_kind': 'shared', 'holds': {}, 'slot': 0, 'jobs': 0, 'child_pid': target_pid,
        }
        self._write_state(state)
        try:
            self._take_lock(state, 'cpu', self.cpu_lock_path, exclusive=False)
            state['status'] = 'running'
            self._write_state(state)
            print('held', flush=True)
            while pid_alive(target_pid):
                time.sleep(0.5)
            return 0
        finally:
            self._cleanup_self()

    def _active_notices(self, skip_label=None):
        now = time.time()
        out = []
        for path in sorted(glob.glob(os.path.join(self.notices_dir, '*.json'))):
            try:
                d = json.load(open(path, encoding='utf-8'))
            except (OSError, ValueError):
                continue
            if d.get('until', 0) <= now:
                with contextlib.suppress(OSError):
                    os.unlink(path)
                continue
            if skip_label and d.get('label') == skip_label:
                continue
            out.append(d)
        return out

    def cmd_notice(self, minutes_s):
        try:
            mins = float(minutes_s)
            if mins < 0:
                raise ValueError
        except ValueError:
            raise Refused('notice %r: expected non-negative minutes' % minutes_s)
        label = oneline(os.environ.get('LOCK_LABEL') or ('pid-%d' % self.pid))
        key = re.sub(r'[^A-Za-z0-9._-]', '_', label)[:64] or 'default'
        path = os.path.join(self.notices_dir, key + '.json')
        if mins == 0:
            with contextlib.suppress(FileNotFoundError):
                os.unlink(path)
            return 0
        self._write_json(path, {'label': label, 'until': time.time() + mins * 60.0})
        return 0

    def cmd_slots(self, arg=None):
        if arg is None:
            n, src = self.slots_count()
            print('%d (%s, %d CPUs)' % (n, src, ncpu()))
            return 0
        if arg == 'auto':
            with contextlib.suppress(FileNotFoundError):
                os.unlink(self.slotn_file)
            n, src = self.slots_count()
            print('%d (%s)' % (n, src))
            return 0
        n = parse_positive_int('slots', arg, 1, 999)
        with open(self.slotn_file, 'w', encoding='utf-8') as f:
            f.write('%d\n' % n)
        print('%d (file)' % n)
        return 0

    def cmd_busy(self):
        states = self._live_states()
        lines = []
        for d in states:
            m = d.get('mode', '')
            if m in ('measure', 'gpu', 'gpu-measure'):
                lines.append('%s %s: %s' % (m, d.get('status', ''), d.get('label', '')))
        skip = oneline(os.environ.get('LOCK_LABEL', '')) or None
        for n in self._active_notices(skip_label=skip):
            lines.append('notice until %s: %s' % (time.strftime('%H:%M:%S', time.localtime(n['until'])), n['label']))
        for l in lines:
            print(l)
        return 0 if lines else 1

    def cmd_wait_free(self, minutes_s):
        try:
            mins = float(minutes_s)
            if mins < 0:
                raise ValueError
        except ValueError:
            raise Refused('wait-free %r: expected non-negative minutes' % minutes_s)
        end = time.time() + mins * 60.0
        while True:
            states = self._live_states()
            skip = oneline(os.environ.get('LOCK_LABEL', '')) or None
            blockers = [d for d in states if d.get('mode') in ('measure', 'gpu', 'gpu-measure')]
            notices = self._active_notices(skip_label=skip)
            if not blockers and not notices:
                return 0
            if time.time() >= end:
                for d in blockers:
                    print('busy: %s %s (%s)' % (d['mode'], d['status'], d['label']), file=sys.stderr)
                for n in notices:
                    print('busy: notice %s' % n['label'], file=sys.stderr)
                return 3
            time.sleep(min(2.0, max(0.1, end - time.time())))

    def format_line(self):
        states = self._live_states()
        nslots, _ = self.slots_count()
        cpu_holders = [d for d in states if 'cpu' in (d.get('holds') or {})]
        cpu_waiters = [d for d in states if d.get('waiting_for') == 'cpu']
        gpu_holders = [d for d in states if 'gpu' in (d.get('holds') or {})]
        gpu_waiters = [d for d in states if d.get('waiting_for') == 'gpu']
        slot_holders = [d for d in states if d.get('slot', 0) > 0]
        slot_waiters = [d for d in states if d.get('waiting_for') in ('slot', 'watched')]

        if not cpu_holders:
            cpu_part = 'cpu free'
        elif len(cpu_holders) == 1:
            h = cpu_holders[0]
            x = ' x' if h['holds']['cpu'] == 'exclusive' else ''
            cpu_part = 'cpu %s%s' % (h['label'], x)
        else:
            cpu_part = 'cpu %d shared' % len(cpu_holders)
        if cpu_waiters:
            cpu_part += ' +%d' % len(cpu_waiters)

        parts = [cpu_part]
        if slot_holders or slot_waiters:
            sp = 'builds %d/%d' % (len(slot_holders), nslots)
            if slot_waiters:
                sp += ' +%d' % len(slot_waiters)
            parts.append(sp)

        if not gpu_holders:
            gpu_part = 'gpu free'
        elif len(gpu_holders) == 1:
            h = gpu_holders[0]
            x = ' x' if h['holds']['gpu'] == 'exclusive' else ''
            gpu_part = 'gpu %s%s' % (h['label'], x)
        else:
            gpu_part = 'gpu %d shared' % len(gpu_holders)
        if gpu_waiters:
            gpu_part += ' +%d' % len(gpu_waiters)
        parts.append(gpu_part)
        return ' | '.join(parts)

    def format_status(self):
        now = time.time()
        states = self._live_states()
        nslots, src = self.slots_count()
        lines = [
            'Machine: %s, %d CPUs, load %.2f (engine: python)' % (sys.platform, ncpu(), loadavg_1m()),
            'CPU:',
        ]
        cpu_items = [d for d in states if 'cpu' in (d.get('holds') or {}) or d.get('waiting_for') == 'cpu']
        if not cpu_items:
            lines.append('  free')
        for d in cpu_items:
            if 'cpu' in (d.get('holds') or {}):
                lines.append('  HOLDS  %-9s %-6s pid %-7d %s (%s, jobs=%d)' % (
                    d['holds']['cpu'], d.get('level', 'medium'), d['pid'], d['label'],
                    fmt_span(now - d.get('asked', now)), d.get('jobs', 0)))
            else:
                lines.append('  %-6s %-9s %-6s pid %-7d %s (%s)' % (
                    d.get('status', 'waits'), d.get('want_kind', 'shared'), d.get('level', 'medium'),
                    d['pid'], d['label'], fmt_span(now - d.get('asked', now))))
        lines.append('Build slots (%d, %s):' % (nslots, src))
        slot_items = [d for d in states if d.get('slot', 0) > 0 or d.get('waiting_for') in ('slot', 'watched')]
        if not slot_items:
            lines.append('  free')
        for d in slot_items:
            if d.get('slot', 0) > 0:
                lines.append('  HOLDS  slot %-2d   %-6s pid %-7d %s (%s, jobs=%d)' % (
                    d['slot'], d.get('level', 'medium'), d['pid'], d['label'],
                    fmt_span(now - d.get('asked', now)), d.get('jobs', 0)))
            else:
                lines.append('  %-6s %-9s %-6s pid %-7d %s (%s)' % (
                    d.get('status', 'waits'), d.get('waiting_for', 'slot'), d.get('level', 'medium'),
                    d['pid'], d['label'], fmt_span(now - d.get('asked', now))))
        lines.append('GPU:')
        gpu_items = [d for d in states if 'gpu' in (d.get('holds') or {}) or d.get('waiting_for') == 'gpu']
        if not gpu_items:
            lines.append('  free')
        for d in gpu_items:
            if 'gpu' in (d.get('holds') or {}):
                lines.append('  HOLDS  %-9s %-6s pid %-7d %s (%s)' % (
                    d['holds']['gpu'], d.get('level', 'medium'), d['pid'], d['label'],
                    fmt_span(now - d.get('asked', now))))
            else:
                lines.append('  %-6s %-9s %-6s pid %-7d %s (%s)' % (
                    d.get('status', 'waits'), d.get('want_kind', 'exclusive'), d.get('level', 'medium'),
                    d['pid'], d['label'], fmt_span(now - d.get('asked', now))))
        notices = self._active_notices()
        if notices:
            lines.append('Notices:')
            for n in notices:
                lines.append('  until %s  %s' % (time.strftime('%H:%M:%S', time.localtime(n['until'])), n['label']))
        return '\n'.join(lines)


# ---------------------------------------------------------------- shared-test.py bridge & smart LAN auto-routing

def _load_shared_test():
    if not os.path.isfile(SHARED_TEST_PY):
        raise Refused('shared-test.py not found at %s' % SHARED_TEST_PY)
    sys.dont_write_bytecode = True
    spec = importlib.util.spec_from_file_location('shared_test_mod', SHARED_TEST_PY)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def local_build_saturated(line_text):
    """True when `lock.sh line` / `lock.py line` shows local build slots full, waiting, or an exclusive CPU/watched GPU hold."""
    if not line_text:
        return False
    m = re.search(r'builds (\d+)/(\d+)(?: \+(\d+))?', line_text)
    if m:
        held, cap, waiting = int(m.group(1)), int(m.group(2)), int(m.group(3) or 0)
        if held >= cap or waiting > 0:
            return True
    if re.search(r'(?:^|\| )cpu .+ x(?: \+\d+)?(?: \||$)', line_text):
        return True
    # Also detect waiting exclusive measure on CPU (`cpu <holder> +1` when builds wait or explicit exclusive wait)
    watched = os.environ.get('LOCK_WATCHED', 'a person watches')
    if watched and re.search(r'(?:^|\| )gpu ' + re.escape(watched), line_text):
        return True
    return False


def _probe_local_line(use_portable):
    if use_portable or sys.platform != 'linux' or not os.path.isfile(LOCK_SH):
        return PortableLockEngine().format_line()
    env = dict(os.environ, LOCK_FROM_PY='1', LOCK_SH_FROM_PY='1')
    r = subprocess.run(['bash', LOCK_SH, 'line'], env=env, capture_output=True, text=True, timeout=10)
    return r.stdout.strip() if r.returncode == 0 else ''


def is_xspe_tree(path):
    """True if PATH looks like an xspe source tree."""
    return bool(path) and (
        os.path.isfile(os.path.join(path, 'tools', 'ci', 'run-tests.py'))
        or os.path.isfile(os.path.join(path, 'tools', 'ctil', 'CMakeLists.txt'))
    )


def find_xspe_root(start_path):
    """Walk upward from START_PATH to locate the enclosing xspe source tree, or None."""
    cur = os.path.abspath(start_path)
    if os.path.isfile(cur):
        cur = os.path.dirname(cur)
    while True:
        if is_xspe_tree(cur):
            return cur
        parent = os.path.dirname(cur)
        if parent == cur:
            return None
        cur = parent


def read_cmake_cache(build_dir):
    """Extract (src_dir, machine) from BUILD_DIR/CMakeCache.txt, or (None, None)."""
    cache = os.path.join(os.path.abspath(build_dir), 'CMakeCache.txt')
    if not os.path.isfile(cache):
        return None, None
    src, machine = None, 'ps3'
    try:
        for line in open(cache, encoding='utf-8', errors='replace'):
            if line.startswith('CMAKE_HOME_DIRECTORY:'):
                src = line.split('=', 1)[1].strip()
            elif line.startswith('XSPE_MACHINE:'):
                val = line.split('=', 1)[1].strip()
                if val:
                    machine = val
    except OSError:
        return None, None
    return src, machine


LOCAL_ONLY_TOOLS = frozenset((
    'adb', 'perf', 'gdb', 'lldb', 'valgrind', 'strace', 'ltrace', 'xrandr', 'xdotool',
))
REMOTE_ENV_SKIP = frozenset((
    'XSPE_CTIL_WORKERS', 'XSPE_CTIL_CACHE', 'XSPE_SEARCH_CACHE', 'CCACHE_DIR',
    'CCACHE_REMOTE_STORAGE', 'CPM_SOURCE_CACHE', 'MAKEFLAGS',
    'CMAKE_BUILD_PARALLEL_LEVEL', 'CTEST_PARALLEL_LEVEL', 'LOCK_JOBS',
))


def _is_truthy(val):
    return str(val or '').strip().lower() in ('1', 'on', 'true', 'yes')


def _check_local_only_env(env_map):
    """Return refusal reason string if ENV_MAP contains local-only variables, else None."""
    for k, v in env_map.items():
        if k == 'XSPE_ACCEPT' and _is_truthy(v):
            return 'XSPE_ACCEPT=ON writes local goldens'
        if k in ('DISPLAY', 'WAYLAND_DISPLAY', 'ASAN_OPTIONS', 'LSAN_OPTIONS', 'LD_PRELOAD'):
            return '%s requires local execution' % k
        if '/.gemini/' in v:
            return '%s references local .gemini scratch path' % k
        if v.startswith('/tmp/') or v == '/tmp':
            return '%s references local /tmp path' % k
    return None


def _has_external_local_path(tokens, allowed_roots):
    """Return offending path if TOKENS reference /.gemini/ or a /tmp/ path outside ALLOWED_ROOTS."""
    roots = [os.path.abspath(r) for r in allowed_roots if r]
    for tok in tokens:
        if '/.gemini/' in tok:
            return tok
        # Inspect path-like substrings (handles -I/tmp/foo, --file=/tmp/foo, @/tmp/foo, /tmp/foo)
        cand = tok
        if cand.startswith('@'):
            cand = cand[1:]
        elif '=' in cand and cand.startswith('-'):
            cand = cand.split('=', 1)[1]
        if cand == '/tmp' or cand.startswith('/tmp/'):
            cabs = os.path.abspath(cand)
            if not any(cabs == r or cabs.startswith(r + os.sep) for r in roots):
                return cand
    return None


def _unwrap_env_prefix(cmd):
    """Peel leading `env KEY=VAL ...` prefix from CMD.
    Returns (extra_env, rest_cmd, err_reason)."""
    if not cmd or os.path.basename(cmd[0]) != 'env':
        return {}, list(cmd or ()), None
    extra = {}
    i = 1
    while i < len(cmd):
        tok = cmd[i]
        if tok == '--':
            i += 1
            break
        if tok.startswith('-'):
            return {}, list(cmd), 'env flags (%s) stay local' % tok
        if '=' in tok and not tok.startswith('='):
            k, v = tok.split('=', 1)
            extra[k] = v
            i += 1
            continue
        break
    if i >= len(cmd):
        return extra, [], 'env without command'
    err = _check_local_only_env(extra)
    if err:
        return extra, cmd[i:], err
    return extra, cmd[i:], None


def classify_build_cmd(cmd, cwd=None, _extra_env=None):
    """Classify whether `lock.py build CMD...` is safely remote-offloadable without breaking local callers.

    Returns dict: {offloadable, kind, reason, src, machine, targets, ctest_regex, ctil_args, extra_env, cmd}.
    Safe-by-default: local-only shell snippets, /tmp/ or .gemini scratch paths, XSPE_ACCEPT=ON,
    adb/perf/DISPLAY, and standalone local binary artifact builds stay on `local`.
    """
    cwd = os.path.abspath(cwd or os.getcwd())
    extra_env = dict(_extra_env or {})
    base = {
        'offloadable': False, 'kind': 'local', 'reason': 'not a recognized offloadable xspe build/test command',
        'src': None, 'machine': os.environ.get('LOCK_REMOTE_MACHINE', 'ps3'),
        'targets': [], 'ctest_regex': None, 'ctil_args': [], 'extra_env': extra_env, 'cmd': list(cmd or ()),
    }
    if not cmd:
        base['reason'] = 'empty command'
        return base

    # 0. Global local-only environment & token guards
    if _is_truthy(os.environ.get('XSPE_ACCEPT', '')):
        base['reason'] = 'XSPE_ACCEPT=ON writes local goldens'
        return base
    if any('/.gemini/' in tok for tok in cmd):
        base['reason'] = 'references local .gemini scratch path'
        return base

    # 1. Unwrap leading `env KEY=VAL ...` prefix
    if os.path.basename(cmd[0]) == 'env':
        env_p, rest, env_err = _unwrap_env_prefix(cmd)
        if env_err:
            base['reason'] = env_err
            return base
        merged_env = dict(extra_env)
        merged_env.update(env_p)
        return classify_build_cmd(rest, cwd=cwd, _extra_env=merged_env)

    exe = os.path.basename(cmd[0])
    if exe in LOCAL_ONLY_TOOLS:
        base['reason'] = '%s requires local execution' % exe
        return base

    # 1b. Explicit env source override (caller opted into remote execution context)
    env_src = os.environ.get('LOCK_REMOTE_SRC', '').strip()
    if env_src:
        base.update({'offloadable': True, 'kind': 'explicit', 'reason': 'LOCK_REMOTE_SRC set',
                     'src': os.path.abspath(env_src)})
        return base

    # 2. Pure-Lisp `ctil --eval ...` (eligible for Poco F8 ARM64 8c OR Linux/FreeBSD LAN hosts!)
    if exe in ('ctil', 'ctil1', 'ctil2', 'ctil3') and '--eval' in cmd[1:]:
        if '--emit' in cmd[1:] or '-o' in cmd[1:] or '--cache-verify' in cmd[1:]:
            base['reason'] = 'ctil writes local emitted output'
            return base
        src = find_xspe_root(cwd)
        if not src:
            for tok in cmd[1:]:
                if tok.endswith('.lisp'):
                    src = find_xspe_root(os.path.join(cwd, tok))
                    if src:
                        break
        if not src:
            base['reason'] = 'ctil inputs not inside an xspe tree'
            return base
        ext = _has_external_local_path(cmd[1:], [src])
        if ext:
            base['reason'] = 'ctil references local path (%s)' % ext
            return base
        rel_args = []
        i = 1
        while i < len(cmd):
            tok = cmd[i]
            if tok == '--cache' and i + 1 < len(cmd):
                # Drop local cache path; remote/poco uses its own cache
                i += 2
                continue
            if tok.startswith('@'):
                base['reason'] = 'ctil response file (@FILE) references local build paths'
                return base
            if tok.endswith('.lisp') or os.path.sep in tok:
                cand = os.path.abspath(os.path.join(cwd, tok))
                if cand == src or cand.startswith(src + os.sep):
                    rel_args.append(os.path.relpath(cand, src))
                elif tok.startswith('-'):
                    rel_args.append(tok)
                else:
                    base['reason'] = 'ctil references file outside xspe tree (%s)' % tok
                    return base
            else:
                rel_args.append(tok)
            i += 1
        base.update({'offloadable': True, 'kind': 'ctil', 'reason': 'pure-Lisp ctil --eval in xspe tree',
                     'src': src, 'ctil_args': rel_args})
        return base

    # 3. `ctest --test-dir <B> ...`
    if exe == 'ctest':
        bdir, regex = None, None
        i = 1
        while i < len(cmd):
            tok = cmd[i]
            if tok == '--test-dir' and i + 1 < len(cmd):
                bdir = cmd[i + 1]; i += 2; continue
            if tok.startswith('--test-dir='):
                bdir = tok.split('=', 1)[1]; i += 1; continue
            if tok in ('-R', '--tests-regex') and i + 1 < len(cmd):
                regex = cmd[i + 1]; i += 2; continue
            if tok.startswith('--output-junit'):
                base['reason'] = 'ctest writes local --output-junit path'
                return base
            i += 1
        if bdir is None and os.path.isfile(os.path.join(cwd, 'CMakeCache.txt')):
            bdir = cwd
        if bdir:
            babs = os.path.abspath(os.path.join(cwd, bdir))
            src, mach = read_cmake_cache(babs)
            if src and is_xspe_tree(src):
                ext = _has_external_local_path(cmd[1:], [src, babs])
                if ext:
                    base['reason'] = 'ctest references local path (%s)' % ext
                    return base
                if regex:
                    base.update({'offloadable': True, 'kind': 'ctest', 'reason': 'xspe ctest -R',
                                 'src': src, 'machine': mach, 'ctest_regex': regex})
                    return base
                base['reason'] = 'ctest without -R regex (run locally or use lock.py test)'
                return base
        base['reason'] = 'ctest outside an xspe CMake build directory'
        return base

    # 4. `python3 tools/ci/run-tests.py --build <B> ...`
    if (exe.startswith('python') and len(cmd) >= 2 and cmd[1].endswith('run-tests.py')) or exe == 'run-tests.py':
        if '--accept' in cmd:
            base['reason'] = 'run-tests.py --accept writes local goldens'
            return base
        bdir = None
        for idx, tok in enumerate(cmd):
            if tok == '--build' and idx + 1 < len(cmd):
                bdir = cmd[idx + 1]
                break
            if tok.startswith('--build='):
                bdir = tok.split('=', 1)[1]
                break
        if bdir:
            babs = os.path.abspath(os.path.join(cwd, bdir))
            src, mach = read_cmake_cache(babs)
            if src and is_xspe_tree(src):
                ext = _has_external_local_path(cmd[1:], [src, babs])
                if ext:
                    base['reason'] = 'run-tests.py references local path (%s)' % ext
                    return base
                base.update({'offloadable': True, 'kind': 'run-tests', 'reason': 'xspe run-tests.py',
                             'src': src, 'machine': mach})
                return base

    # 5. `ninja -C <B> ...` or `cmake --build <B> ...`
    if exe in ('ninja', 'cmake'):
        bdir, targets = None, []
        if exe == 'ninja':
            i = 1
            while i < len(cmd):
                tok = cmd[i]
                if tok == '-C' and i + 1 < len(cmd):
                    bdir = cmd[i + 1]; i += 2; continue
                if tok.startswith('-C') and len(tok) > 2:
                    bdir = tok[2:]; i += 1; continue
                if tok in ('-j', '-l', '-k', '-f', '-t') and i + 1 < len(cmd):
                    i += 2; continue
                if tok.startswith('-'):
                    i += 1; continue
                targets.append(tok); i += 1
        elif '--build' in cmd[1:]:
            i = 1
            while i < len(cmd):
                tok = cmd[i]
                if tok == '--build' and i + 1 < len(cmd):
                    bdir = cmd[i + 1]; i += 2; continue
                if tok == '--target' and i + 1 < len(cmd):
                    targets.append(cmd[i + 1]); i += 2; continue
                if tok.startswith('--target='):
                    targets.append(tok.split('=', 1)[1]); i += 1; continue
                i += 1
        if bdir is None and os.path.isfile(os.path.join(cwd, 'CMakeCache.txt')):
            bdir = cwd
        if bdir:
            babs = os.path.abspath(os.path.join(cwd, bdir))
            src, mach = read_cmake_cache(babs)
            if src and is_xspe_tree(src):
                ext = _has_external_local_path(cmd[1:], [src, babs])
                if ext:
                    base['reason'] = '%s references local path (%s)' % (exe, ext)
                    return base
                allow_compile = os.environ.get('LOCK_AUTO_OFFLOAD_COMPILE', '').strip() in ('1', 'true', 'yes')
                is_check_only = bool(targets) and all(
                    t.startswith(('check', 'test', 'ci_')) or t.endswith(('_check', '_verify')) for t in targets)
                if allow_compile or is_check_only:
                    base.update({'offloadable': True, 'kind': 'ninja', 'reason': 'xspe check/build target',
                                 'src': src, 'machine': mach, 'targets': targets})
                    return base
                base['reason'] = 'compiles local artifacts in %s (use --remote or lock.py remote to offload)' % bdir
                return base

    # 6. Clean `bash -c` / `sh -c` wrapper running [set -e;] [export ...] [build &&] ctest -R / run-tests.py
    if exe in ('bash', 'sh') and len(cmd) >= 3 and cmd[-2] in ('-c', '-lc'):
        script_str = cmd[-1].strip()
        if script_str and not re.search(r'[><|`]|(?:\$\()|(?:\$\{)|(?:\$[A-Za-z_])', script_str):
            segs = [s.strip() for s in re.split(r'(?:&&|;|\n)+', script_str) if s.strip()]
            if segs:
                parsed = []
                shell_env = dict(extra_env)
                ok_all = True
                for s in segs:
                    try:
                        toks = shlex.split(s)
                    except ValueError:
                        ok_all = False
                        break
                    if not toks:
                        continue
                    if toks[0] == 'set' and all(t in ('-e', '-u', '-eu', '-eou', '-euo', '-o', 'pipefail') for t in toks[1:]):
                        continue
                    if toks[0] == 'export' and len(toks) >= 2 and all('=' in t and not t.startswith('=') for t in toks[1:]):
                        for t in toks[1:]:
                            k, v = t.split('=', 1)
                            shell_env[k] = v
                        env_err = _check_local_only_env(shell_env)
                        if env_err:
                            base['reason'] = env_err
                            return base
                        continue
                    if os.path.basename(toks[0]) == 'env':
                        ep, toks, env_err = _unwrap_env_prefix(toks)
                        if env_err or not toks:
                            ok_all = False
                            break
                        shell_env.update(ep)
                    sub_exe = os.path.basename(toks[0])
                    if sub_exe in ('ctest', 'ninja', 'cmake', 'ctil', 'ctil1', 'ctil2', 'ctil3', 'run-tests.py') or (
                        sub_exe.startswith('python') and len(toks) >= 2 and toks[1].endswith('run-tests.py')
                    ):
                        parsed.append((sub_exe, toks))
                    else:
                        ok_all = False
                        break
                if ok_all and parsed and (parsed[-1][0] == 'ctest' or parsed[-1][0] == 'run-tests.py' or parsed[-1][0].startswith('python')):
                    cinfo = classify_build_cmd(parsed[-1][1], cwd=cwd, _extra_env=shell_env)
                    if cinfo.get('offloadable') and cinfo.get('kind') in ('ctest', 'run-tests'):
                        same_src = True
                        pre_targets = []
                        for sub_exe, toks in parsed[:-1]:
                            if sub_exe in ('ninja', 'cmake'):
                                bdir = None
                                i = 1
                                while i < len(toks):
                                    t = toks[i]
                                    if t in ('-C', '--build', '-B') and i + 1 < len(toks):
                                        bdir = toks[i + 1]; i += 2; continue
                                    if t == '--target' and i + 1 < len(toks):
                                        pre_targets.append(toks[i + 1]); i += 2; continue
                                    if t.startswith('--target='):
                                        pre_targets.append(t.split('=', 1)[1]); i += 1; continue
                                    i += 1
                                if not bdir:
                                    same_src = False; break
                                babs = os.path.abspath(os.path.join(cwd, bdir))
                                s2, _ = read_cmake_cache(babs)
                                if s2 != cinfo['src'] or _has_external_local_path(toks[1:], [cinfo['src'], babs]):
                                    same_src = False; break
                            else:
                                same_src = False; break
                        if same_src:
                            if pre_targets:
                                cinfo['targets'] = pre_targets
                            cinfo['reason'] = 'shell-wrapped xspe build && %s' % cinfo['kind']
                            return cinfo

    return base


def procs_running_now():
    """Current runnable processes from /proc/stat (minus self), or 0 if unavailable."""
    pstat = os.environ.get('LOCK_PROC_STAT', '/proc/stat')
    try:
        for line in open(pstat, encoding='utf-8', errors='replace'):
            if line.startswith('procs_running '):
                return max(0, int(line.split()[1]) - 1)
    except (OSError, ValueError, IndexError):
        pass
    return 0


def score_local_host(local_line, local_ncpu, local_load, ws_cfg=None, procs_running=None):
    """Score the local machine for auto-placement. Drops to 0.0 when blocked by measure, watched game,
    full/queued build slots, or a saturated CPU gate."""
    cap = min(int(local_ncpu), int((ws_cfg or {}).get('cap') or local_ncpu))
    speed = float((ws_cfg or {}).get('speed', 1.0))
    blocked = local_build_saturated(local_line)
    gate_blocked = False
    if not blocked and procs_running is not None:
        rmax = max(1, int(1.5 * int(local_ncpu)))
        if int(procs_running) >= rmax:
            blocked = True
            gate_blocked = True
    if blocked:
        free_cpus = 0.0
        score = 0.0
        status = 'cpu-gate' if gate_blocked else 'blocked'
    else:
        free_cpus = max(0.0, float(cap) - float(local_load))
        score = free_cpus * speed
        status = 'free' if free_cpus >= 0.5 else 'busy'
    return {
        'name': 'local', 'os': sys.platform, 'ncpu': int(local_ncpu), 'cap': cap,
        'load': round(float(local_load), 2), 'free': round(free_cpus, 2), 'speed': speed,
        'score': round(score, 2), 'blocked': blocked, 'status': status, 'line': local_line,
    }


def score_remote_host(name, cfg, probe_ent, min_free_mb=2048, need_linux=False, active_jobs=0):
    """Score one remote host from its live probe entry.
    Penalizes score to 0.0 when the host already holds offload.lock or has an active local offload lease."""
    speed = float(cfg.get('speed', 1.0))
    if not probe_ent or not probe_ent.get('ok'):
        return {
            'name': name, 'os': '?', 'ncpu': 0, 'cap': int(cfg.get('cap') or 0),
            'load': 0.0, 'free': 0.0, 'speed': speed, 'score': 0.0, 'free_mb': 0,
            'status': 'unreachable',
        }
    p = probe_ent['probe']
    hos = p.get('os', 'linux')
    free_mb = int(p.get('free_mb', 0))
    ncpu_r = int(p.get('ncpu', 1))
    cap = min(ncpu_r, int(cfg.get('cap') or ncpu_r))
    load = float(p.get('load', 0.0))
    if need_linux and hos != 'linux':
        return {
            'name': name, 'os': hos, 'ncpu': ncpu_r, 'cap': cap, 'load': round(load, 2),
            'free': 0.0, 'speed': speed, 'score': 0.0, 'free_mb': free_mb, 'status': 'os!=linux',
        }
    if free_mb < min_free_mb:
        return {
            'name': name, 'os': hos, 'ncpu': ncpu_r, 'cap': cap, 'load': round(load, 2),
            'free': 0.0, 'speed': speed, 'score': 0.0, 'free_mb': free_mb,
            'status': 'low-disk(%dM)' % free_mb,
        }
    if p.get('offload_busy') or int(active_jobs or 0) > 0:
        why = 'offload-locked' if p.get('offload_busy') else ('active=%d' % int(active_jobs))
        return {
            'name': name, 'os': hos, 'ncpu': ncpu_r, 'cap': cap, 'load': round(load, 2),
            'free': 0.0, 'speed': speed, 'score': 0.0, 'free_mb': free_mb,
            'status': 'busy(%s)' % why,
        }
    free_cpus = max(0.0, float(cap) - load)
    score = free_cpus * speed
    return {
        'name': name, 'os': hos, 'ncpu': ncpu_r, 'cap': cap, 'load': round(load, 2),
        'free': round(free_cpus, 2), 'speed': speed, 'score': round(score, 2), 'free_mb': free_mb,
        'status': 'free' if free_cpus >= 0.5 else 'busy',
    }


def should_pullback(elapsed_s, pullback_after, local_row, remote_score):
    """True when an auto-spilled remote run has run >= PULLBACK_AFTER and main PC is now free & faster."""
    if pullback_after <= 0 or elapsed_s < pullback_after:
        return False
    if local_row.get('blocked'):
        return False
    return local_row.get('score', 0.0) > float(remote_score) or local_row.get('free', 0.0) >= 2.0


def run_remote_with_pullback(chosen, remote_args, remote_score, use_portable, ws_cfg=None):
    """Run an auto-spilled remote job in a child process; if it exceeds LOCK_REMOTE_PULLBACK_AFTER (default 120s)
    and main PC becomes free/faster, cleanly terminate the remote job (releasing remote offload.lock) and return
    None so the caller runs locally. Returns int exit code when the remote job completes on its own."""
    pullback_after = parse_positive_int(
        'LOCK_REMOTE_PULLBACK_AFTER',
        os.environ.get('LOCK_REMOTE_PULLBACK_AFTER', '120').strip() or '120', 0, 86400)
    poll_s = parse_positive_int(
        'LOCK_REMOTE_PULLBACK_POLL',
        os.environ.get('LOCK_REMOTE_PULLBACK_POLL', '15').strip() or '15', 1, 300)

    if pullback_after <= 0:
        st = _load_shared_test()
        return st.main(remote_args)

    cmd = [sys.executable, SHARED_TEST_PY] + list(remote_args)
    kwargs = {'start_new_session': True} if sys.platform != 'win32' else {}
    proc = subprocess.Popen(cmd, **kwargs)
    started = time.time()
    next_check = started + pullback_after

    def _stop_child():
        if proc.poll() is not None:
            return
        with contextlib.suppress(OSError):
            proc.send_signal(signal.SIGTERM)
        try:
            proc.wait(timeout=8)
        except subprocess.TimeoutExpired:
            with contextlib.suppress(OSError):
                proc.kill()
            with contextlib.suppress(OSError):
                proc.wait(timeout=3)

    try:
        while True:
            rc = proc.poll()
            if rc is not None:
                return rc
            now = time.time()
            if now >= next_check:
                line = _probe_local_line(use_portable)
                local_row = score_local_host(line, ncpu(), loadavg_1m(), ws_cfg, procs_running=procs_running_now())
                if should_pullback(now - started, pullback_after, local_row, remote_score):
                    print("lock.py: remote %s slow (>=%ds) and main PC is free (%s, score %.1f); "
                          "pulling back to local" % (chosen, int(now - started), line or 'free', local_row['score']),
                          file=sys.stderr, flush=True)
                    _stop_child()
                    return None
                next_check = now + poll_s
            time.sleep(min(0.5, max(0.05, next_check - time.time())))
    except KeyboardInterrupt:
        _stop_child()
        raise


def choose_optimal_host(local_row, remote_rows, cmd_info, locality_bonus=1.5):
    """Decide optimal host ('local' or a remote name) from scored rows & cmd classification.
    Returns (chosen_name, reason, all_rows)."""
    rows = [local_row] + list(remote_rows)
    if not cmd_info.get('offloadable'):
        return 'local', 'local-only: ' + cmd_info.get('reason', 'not offloadable'), rows
    eligible = [r for r in remote_rows if r['score'] > 0]
    eligible.sort(key=lambda r: (-r['score'], -r['free'], -r.get('free_mb', 0), r['name']))
    if not eligible:
        return 'local', 'no free LAN host available', rows
    best = eligible[0]
    if local_row.get('blocked'):
        return best['name'], 'local blocked (%s); spilling to %s (score %.1f)' % (
            local_row.get('line') or local_row.get('status') or 'busy', best['name'], best['score']), rows
    # When local CPU load is already high (>= 67% of cap, e.g. >= 8 on 12 CPUs), drop locality bonus so idle LAN wins
    eff_bonus = 0.0 if local_row.get('load', 0.0) >= max(2.0, 0.67 * max(1, local_row.get('cap', 1))) else locality_bonus
    if best['score'] > local_row['score'] + eff_bonus:
        return best['name'], '%s has higher free capacity (score %.1f vs local %.1f)' % (
            best['name'], best['score'], local_row['score']), rows
    return 'local', 'local optimal (score %.1f vs best LAN %s %.1f)' % (
        local_row['score'], best['name'], best['score']), rows


def _build_cmd_to_remote_args(host, cmd, cmd_info=None):
    """Translate `lock.py build CMD...` into `shared-test.py build` or `poco-ctil` arguments."""
    if not cmd:
        raise Refused('build requires a command')
    info = cmd_info or classify_build_cmd(cmd)
    if host == 'poco':
        pargs = ['poco-ctil']
        if info.get('src'):
            pargs += ['--src', info['src']]
        pargs += ['--'] + (info['ctil_args'] if info.get('ctil_args') else list(cmd))
        return pargs

    args = ['build', '--host', host]
    src = info.get('src') or os.environ.get('LOCK_REMOTE_SRC', '').strip()
    if src:
        args += ['--src', src]
    mach = (info.get('machine') if info.get('offloadable') else '') or os.environ.get('LOCK_REMOTE_MACHINE', '').strip()
    if mach:
        args += ['--machine', mach]
    if os.environ.get('LOCK_REMOTE_NO_CONFIGURE'):
        args += ['--no-configure']

    safe_env = {k: v for k, v in (info.get('extra_env') or {}).items() if k not in REMOTE_ENV_SKIP}
    env_pref = ('env ' + ' '.join('%s=%s' % (k, shlex.quote(v)) for k, v in sorted(safe_env.items())) + ' ') if safe_env else ''

    kind = info.get('kind')
    if kind == 'ctest' and info.get('ctest_regex'):
        for t in (info.get('targets') or []):
            args += ['--target', t]
        if src and os.path.isfile(os.path.join(src, 'tools', 'ci', 'run-tests.py')):
            args += ['--cmd', env_pref + 'python3 tools/ci/run-tests.py --build "$BUILD" -R %s' % shlex.quote(info['ctest_regex'])]
        else:
            args += ['--ctest-regex', info['ctest_regex']]
    elif kind == 'ctil' and info.get('ctil_args'):
        args += ['--target', 'ctil', '--cmd',
                 env_pref + '"$BUILD/tools/ctil/ctil" ' + ' '.join(shlex.quote(x) for x in info['ctil_args'])]
    elif kind == 'ninja' and info.get('targets'):
        for t in info['targets']:
            args += ['--target', t]
    elif kind == 'run-tests':
        for t in (info.get('targets') or []):
            args += ['--target', t]
        rewritten = []
        skip = False
        for tok in info.get('cmd') or cmd:
            if skip:
                rewritten.append('"$BUILD"')
                skip = False
                continue
            if tok == '--build':
                rewritten.append('--build'); skip = True; continue
            if tok.startswith('--build='):
                rewritten.append('--build="$BUILD"'); continue
            rewritten.append(shlex.quote(tok))
        args += ['--cmd', env_pref + ' '.join(rewritten)]
    else:
        args += ['--cmd', env_pref + ' '.join(shlex.quote(x) for x in cmd)]
    return args


def evaluate_auto_route(cmd, use_portable, include_poco=None):
    """Live parallel probe of local + LAN hosts (and Poco F8 for ctil) + optimal host decision.
    Returns (chosen, reason, rows, cmd_info, elapsed_ms)."""
    t0 = time.perf_counter()
    info = classify_build_cmd(cmd) if cmd else {'offloadable': True, 'kind': 'probe', 'reason': 'route inspection'}
    line = _probe_local_line(use_portable)

    st = _load_shared_test()
    hfile = st.default_hosts_file()
    ws_cfg, remotes = None, {}
    if os.path.isfile(hfile):
        try:
            cfg = st.load_hosts(hfile)
            for k, v in cfg['hosts'].items():
                if v.get('ssh'):
                    remotes[k] = v
                elif ws_cfg is None:
                    ws_cfg = v
        except Exception:
            pass

    local_row = score_local_host(line, ncpu(), loadavg_1m(), ws_cfg, procs_running=procs_running_now())
    if not info['offloadable'] or not remotes:
        chosen, reason, rows = choose_optimal_host(local_row, [], info)
        return chosen, reason, rows, info, (time.perf_counter() - t0) * 1000.0

    ttl = float(os.environ.get('LOCK_PROBE_TTL', '0'))
    probed = st.probe_remote_hosts_cached(remotes, ttl=ttl, timeout=3.5)
    min_free = float(os.environ.get('LOCK_REMOTE_MIN_FREE_MB', '2048'))
    remote_rows = [
        score_remote_host(k, v, probed.get(k), min_free_mb=min_free, active_jobs=st.remote_active_count(k))
        for k, v in remotes.items()
    ]

    want_poco = (info.get('kind') in ('ctil', 'probe')) if include_poco is None else include_poco
    if want_poco:
        poco_ent = st.probe_poco_cached(ttl=ttl)
        if poco_ent.get('ok'):
            remote_rows.append(score_remote_host('poco', {'cap': 8, 'speed': 1.1}, poco_ent, min_free_mb=512))

    chosen, reason, rows = choose_optimal_host(local_row, remote_rows, info)
    return chosen, reason, rows, info, (time.perf_counter() - t0) * 1000.0


def format_route_table(chosen, reason, rows, elapsed_ms):
    lines = ['%-8s %-13s %4s %5s %6s %5s %6s  %s' % ('HOST', 'OS', 'CAP', 'LOAD', 'FREE', 'SPD', 'SCORE', 'STATUS')]
    for r in rows:
        mark = '*' if r['name'] == chosen else ' '
        lines.append('%s%-7s %-13s %4d %5.2f %6.2f %5.2f %6.2f  %s' % (
            mark, r['name'], str(r.get('os', '?'))[:13], r['cap'], r['load'], r['free'],
            r['speed'], r['score'], r['status']))
    lines.append('decision: %s (%s; probed in %.0f ms)' % (chosen, reason, elapsed_ms))
    return '\n'.join(lines)


# ---------------------------------------------------------------- CLI dispatch

def parse_global_flags(argv):
    """Peel leading global flags (--local, --host HOST, --remote[=HOST], --spillover, --portable) before the mode.
    Returns (target_host, spillover, portable, rest) where target_host is:
      None (default: smart auto-route for build), 'local' (--local / LOCK_LOCAL=1),
      'auto' (--remote), or '<name>' (--remote=HOST / --host HOST / LOCK_REMOTE=HOST)."""
    target_host = os.environ.get('LOCK_REMOTE', '').strip() or None
    if os.environ.get('LOCK_LOCAL', '').strip() in ('1', 'true', 'yes', 'on') or \
       os.environ.get('LOCK_NO_AUTO_SPILL', '').strip() in ('1', 'true', 'yes', 'on') or \
       os.environ.get('LOCK_AUTO_ROUTE', '').strip() in ('0', 'false', 'no', 'off'):
        target_host = 'local'
    spillover = os.environ.get('LOCK_SPILLOVER', '').strip() in ('1', 'true', 'yes', 'on')
    portable = (os.environ.get('LOCK_ENGINE', '').strip().lower() == 'python') or (sys.platform != 'linux')
    rest = list(argv)
    while rest:
        a = rest[0]
        if a == '--local':
            target_host = 'local'
            rest.pop(0)
        elif a == '--host':
            if len(rest) < 2:
                raise Refused('--host requires a machine name (local, auto, popola, devola, zero, poco)')
            val = rest[1].strip()
            target_host = None if val == 'auto' else val
            rest = rest[2:]
        elif a.startswith('--host='):
            val = a.split('=', 1)[1].strip()
            target_host = None if val in ('', 'auto') else val
            rest.pop(0)
        elif a == '--remote':
            target_host = 'auto'
            rest.pop(0)
        elif a.startswith('--remote='):
            target_host = a.split('=', 1)[1].strip() or 'auto'
            rest.pop(0)
        elif a == '--spillover':
            spillover = True
            rest.pop(0)
        elif a == '--portable':
            portable = True
            rest.pop(0)
        elif a in ('-h', '--help'):
            print(__doc__)
            sys.exit(0)
        else:
            break
    return target_host, spillover, portable, rest


def main(argv=None):
    if argv is None:
        argv = sys.argv[1:]
    try:
        target_host, spillover, portable, rest = parse_global_flags(argv)
        if not rest:
            print(__doc__, file=sys.stderr)
            return 2
        mode, tail = rest[0], rest[1:]

        # 1. Direct shared-test.py subcommands (test, remote, cache-server, cache-sync, poco-ctil)
        if mode in SHARED_TEST_SUBCMDS:
            st = _load_shared_test()
            if mode == 'test':
                return st.main(tail)
            if mode == 'remote':
                return st.main(['build'] + tail)
            return st.main([mode] + tail)

        # 2. Live host-scoring inspection (`lock.py route [CMD...]`)
        if mode == 'route':
            chosen, reason, rows, _, ms = evaluate_auto_route(tail, portable)
            print(format_route_table(chosen, reason, rows, ms))
            return 0

        # 3. `play` convenience alias -> `gpu` with watched-game label prefix
        if mode == 'play':
            if not tail:
                raise Refused('play requires a command')
            watched = os.environ.get('LOCK_WATCHED', 'a person watches')
            if not os.environ.get('LOCK_LABEL'):
                os.environ['LOCK_LABEL'] = '%s: %s' % (watched, oneline(' '.join(tail), 70))
            mode = 'gpu'

        # 4. Smart routing & explicit remote pin for `build`
        if mode == 'build':
            if not tail:
                raise Refused('build requires a command')
            if tail[0].startswith('-'):
                raise Refused("build '%s': no option goes after the mode, the command comes first" % tail[0])
            if target_host and target_host != 'local':
                st = _load_shared_test()
                return st.main(_build_cmd_to_remote_args(target_host, tail))
            if target_host is None:
                # Default smart auto-placement & automatic LAN spillover (unless --local / LOCK_LOCAL=1)
                chosen, reason, rows, info, ms = evaluate_auto_route(tail, portable)
                if chosen != 'local':
                    print('lock.py: auto-routing %s to %s (%s; %.0f ms)' % (
                        info.get('kind', 'build'), chosen, reason, ms), file=sys.stderr, flush=True)
                    rscore = next((r['score'] for r in rows if r['name'] == chosen), 0.0)
                    rargs = _build_cmd_to_remote_args(chosen, tail, cmd_info=info)
                    rc = run_remote_with_pullback(chosen, rargs, rscore, portable)
                    if rc is not None:
                        if rc in (3, 127, 255):
                            print('lock.py: remote %s failed with infrastructure exit %d; falling back to local' % (
                                chosen, rc), file=sys.stderr, flush=True)
                        else:
                            return rc
                    # Pulled back or infrastructure fallback: fall through to local lock execution!
                elif rows and rows[0].get('blocked') and not info.get('offloadable'):
                    print('lock.py: local busy, staying local (%s)' % reason, file=sys.stderr, flush=True)

        # 5. On Linux (unless --portable / LOCK_ENGINE=python), delegate local lock modes to lock.sh
        #    so 100% of Linux /proc/locks, PSI stall watch, taskset CPU split, rerun/requeue work identically.
        if not portable and sys.platform == 'linux' and os.path.isfile(LOCK_SH):
            env = dict(os.environ, LOCK_FROM_PY='1', LOCK_SH_FROM_PY='1')
            os.execvpe('bash', ['bash', LOCK_SH, mode] + tail, env)

        # 6. Cross-platform pure-Python engine (FreeBSD, macOS, Windows, or Linux --portable)
        if mode in LINUX_ONLY_CMDS:
            raise Refused("mode '%s' requires the Linux /proc/locks engine (not available under --portable / %s)" % (
                mode, sys.platform))

        eng = PortableLockEngine()
        if mode in ('build', 'measure', 'gpu', 'gpu-shared', 'gpu-measure'):
            return eng.run_mode(mode, tail)
        if mode == 'status':
            if tail:
                raise Refused('status takes no arguments')
            print(eng.format_status())
            return 0
        if mode == 'line':
            if tail:
                raise Refused('line takes no arguments')
            print(eng.format_line())
            return 0
        if mode == 'busy':
            if tail:
                raise Refused('busy takes no arguments')
            return eng.cmd_busy()
        if mode == 'wait-free':
            if len(tail) != 1:
                raise Refused('wait-free requires MINUTES')
            return eng.cmd_wait_free(tail[0])
        if mode == 'notice':
            if len(tail) != 1:
                raise Refused('notice requires MINUTES')
            return eng.cmd_notice(tail[0])
        if mode == 'slots':
            if len(tail) > 1:
                raise Refused('slots takes at most one argument ([N|auto])')
            return eng.cmd_slots(tail[0] if tail else None)
        if mode == 'hold':
            if len(tail) != 2 or tail[0] != '--pid' or not re.match(r'^[0-9]+$', tail[1]):
                raise Refused('hold requires --pid PID')
            return eng.hold_pid(int(tail[1]))
        if mode == 'watch':
            try:
                while True:
                    sys.stdout.write('\033[2J\033[H' + eng.format_status() + '\n')
                    sys.stdout.flush()
                    time.sleep(2)
            except KeyboardInterrupt:
                return 0
        raise Refused("unknown mode '%s'" % mode)

    except Refused as e:
        print('lock.py: %s' % e, file=sys.stderr)
        return 2
    except FloorRefused as e:
        print('lock.py: %s' % e, file=sys.stderr)
        return 3
    except KeyboardInterrupt:
        return 130


if __name__ == '__main__':
    sys.exit(main())
