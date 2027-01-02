#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""lock_join.py: zero-trust pull-only swarm worker (`lock.py join`).

Pulls OpenSSH-signed test jobs from `swarm_board.py`, re-verifies every job
locally against read-only `allowed_signers` (a compromised board cannot forge
a job), verifies official-branch SHA reachability in a local bare clone, runs
CPU-only tests via `shared-test.py` + `tools/ci/run-tests.py` at nice 20 under
FreeBSD ZFS-ARC-aware RAM and disk/cache budgets, renews claims with randomized
signed pings, and posts OpenSSH-signed sanitized results back to the board.

All that a commit says to run, runs behind swarm_wall.py's wall: without network,
home, key or another task's files. A machine without that wall takes no job.
What is in the work directory, by who writes it:
  official/   this program: the clone, the checkout, the files a configure downloads
              (swarm_deps.py). A task reads it.
  zone/       the tasks: builds and caches, of one branch at a time (swarm_wall.Zone)
  parked/, logs/, zone.json    this program. A task does not see them.
"""
import argparse
import errno
import fcntl
import glob
import hashlib
import http.client
import importlib.util
import json
import os
import platform
import pwd
import random
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import traceback
import urllib.error
import urllib.parse
import urllib.request

sys.dont_write_bytecode = True

HERE = os.path.dirname(os.path.realpath(__file__))
SHARED_TEST_PY = os.path.join(HERE, 'shared-test.py')
SWARM_PROTO_PY = os.path.join(HERE, 'swarm_proto.py')
CODE = ('lock.py', 'lock_join.py', 'swarm_proto.py', 'swarm_wall.py', 'swarm_deps.py', 'shared-test.py')

DEFAULT_DISK_CAP_GB = 60.0
DEFAULT_DISK_FLOOR_GB = 5.0
DEFAULT_CCACHE_CAP_GB = 10.0
DEFAULT_DOWNLOAD_CAP_GB = 4.0         # what one task may download for its configure
DEFAULT_SEARCH_CACHE_CAP_GB = 8.0
DEFAULT_CTIL_CACHE_CAP_GB = 8.0
DEFAULT_RAM_RESERVE_GB = 8.0
DEFAULT_RAM_ABORT_GB = 4.0
DEFAULT_KIT_GB = 4.5
DEFAULT_LANE_GB = 1.5
DEFAULT_POLL_SEC = 15
DEFAULT_TEST_TIMEOUT_SEC = 1800
DEFAULT_TASK_TIMEOUT_SEC = 7200
MAX_HTTP_RESPONSE_BYTES = 2 * 1024 * 1024
PING_LEAST_SEC, PING_MOST_SEC = 15, 120
NOT_NOW_SEC = 60, 600                # a task that the board did not give is asked for again after so long, at first and at most
TASK_DISK_LEFT_GB = 1.0              # a task that leaves less free is stopped
TASK_LOG_MOST = 1 << 30              # ... and one that prints more
TASK_OUTPUT_MOST = 128 << 20         # what is read of ctest's list and of the results
CONFIGURE_ROUNDS = 8                 # at most so often again, because files came that the last one had not
MAIN_REF = 'refs/remotes/origin/main'
LOOPBACK_HOSTS = frozenset(('127.0.0.1', 'localhost', '::1'))

VENDOR_ICD_PATTERNS = {
    '8086': ('*intel*', '*anv*'),
    '1002': ('*radeon*', '*amd*'),
    '10de': ('*nvidia*', '*nvk*'),
}
VULKAN_ICD_DIRS = ('/usr/share/vulkan/icd.d', '/usr/local/share/vulkan/icd.d', '/etc/vulkan/icd.d')

GPU_LABEL_WORDS = frozenset((
    'gpu', 'vulkan', 'vk', 'display', 'window', 'sdl', 'audio', 'hw', 'device', 'render',
))
GPU_NAME_RE = re.compile(r'(?:^|_)(?:gpu|vk|vulkan|sdl|window|audio|render)(?:_|$)', re.IGNORECASE)

CONFIG_KEYS = frozenset((
    'board_url', 'repo', 'git_url', 'worker_id', 'owner', 'work_dir', 'state_dir',
    'allowed_signers', 'owner_signers', 'key', 'disk_cap_gb', 'disk_floor_gb', 'ccache_cap_gb', 'download_cap_gb',
    'search_cache_cap_gb', 'ctil_cache_cap_gb', 'ram_reserve_gb', 'ram_abort_gb',
    'kit_default_gb', 'lane_default_gb', 'kit_mem_gb', 'max_cpus', 'poll_sec',
    'timeout_sec', 'task_timeout_sec', 'allow_gpu', 'quiet_utc', 'cmake_args',
    'run_as', 'wall_ro',
))

PREFERRED_PROBE_TESTS = ('xcc_ir', 'reject_locknever', 'rec_rv64_idiom')

GIT_SAFE_CONFIG = (
    '-c', 'core.hooksPath=/dev/null',
    '-c', 'filter.lfs.smudge=',
    '-c', 'filter.lfs.process=',
    '-c', 'filter.lfs.required=false',
    '-c', 'submodule.recurse=false',
    '-c', 'core.symlinks=false',
)


class Refused(Exception):
    """Refused argument, security check, or configuration -> exit 2."""


class DeferTask(Exception):
    """Transient resource shortfall (RAM/disk) -> defer without marking job done."""


_ST_MOD = None
_SP_MOD = None
_SW_MOD = None
_SD_MOD = None


def _load_mod(name, path):
    if not os.path.isfile(path):
        raise Refused('%s not found at %s' % (os.path.basename(path), path))
    sys.dont_write_bytecode = True
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _load_shared_test():
    global _ST_MOD
    if _ST_MOD is None:
        _ST_MOD = _load_mod('shared_test_mod', SHARED_TEST_PY)
    return _ST_MOD


def _load_proto():
    global _SP_MOD
    if _SP_MOD is None:
        _SP_MOD = _load_mod('swarm_proto_mod', SWARM_PROTO_PY)
    return _SP_MOD


def _load_wall():
    global _SW_MOD
    if _SW_MOD is None:
        _SW_MOD = _load_mod('swarm_wall', os.path.join(HERE, 'swarm_wall.py'))
    return _SW_MOD


def _load_deps():
    global _SD_MOD
    if _SD_MOD is None:
        _SD_MOD = _load_mod('swarm_deps', os.path.join(HERE, 'swarm_deps.py'))
    return _SD_MOD


def _is_test_mode():
    return os.environ.get('LOCK_JOIN_TEST') == '1'


def _log(msg):
    ts = time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())
    sys.stderr.write('[lock.py join %s] %s\n' % (ts, msg))
    sys.stderr.flush()


# ---------------------------------------------------------------- atomic JSON state & locks

def read_json(path, default):
    if not os.path.isfile(path):
        return default
    try:
        with open(path, 'r', encoding='utf-8') as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def atomic_write_json(path, obj, mode=0o600):
    parent = os.path.dirname(os.path.abspath(path))
    os.makedirs(parent, mode=0o700, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix='.tmp-', dir=parent)
    try:
        os.fchmod(fd, mode)
        with os.fdopen(fd, 'w', encoding='utf-8') as f:
            json.dump(obj, f, indent=2, sort_keys=True)
            f.write('\n')
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def acquire_worker_lock(state_dir):
    os.makedirs(state_dir, mode=0o700, exist_ok=True)
    lock_path = os.path.join(state_dir, 'join.lock')
    fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError as e:
        os.close(fd)
        if e.errno in (errno.EACCES, errno.EAGAIN):
            raise Refused('another lock.py join instance is already running (%s)' % lock_path)
        raise
    return fd


# ---------------------------------------------------------------- security & permission guards

def check_not_root():
    if hasattr(os, 'geteuid') and os.geteuid() == 0:
        raise Refused('refusing to run worker as root (uid 0); use a dedicated unprivileged user or jail')


def _allow_owner_paths_for_test():
    return _is_test_mode() and os.environ.get('SWARM_TEST_ALLOW_OWNER_PATHS') == '1'


def validate_board_url(url):
    """Refuse plain http:// unless host is loopback (127.0.0.1, localhost, ::1)."""
    if not isinstance(url, str) or not url.strip():
        raise Refused('board URL is required')
    parsed = urllib.parse.urlparse(url.strip())
    if parsed.scheme not in ('https', 'http') or not parsed.hostname:
        raise Refused('board URL must use https:// (or http:// on loopback only): %s' % url)
    if parsed.scheme == 'http' and parsed.hostname.lower() not in LOOPBACK_HOSTS:
        raise Refused('refusing plain http:// for non-loopback board host %r (use https://)' % parsed.hostname)
    return url.strip()


def check_readonly_path(path, label, check_parent=False, *, allow_owner_for_test=None,
                        euid=None, stat_fn=None, lstat_fn=None, access_fn=None):
    sp = _load_proto()
    allow_own = _allow_owner_paths_for_test() if allow_owner_for_test is None else bool(allow_owner_for_test)
    try:
        sp.check_readonly_path(
            path, label, check_parent=check_parent,
            allow_owner_for_test=allow_own, euid=euid,
            stat_fn=stat_fn, lstat_fn=lstat_fn, access_fn=access_fn,
        )
    except sp.ProtoError as pe:
        raise Refused(pe.detail)


def check_trust_and_code_readonly(allowed_signers, owner_signers, config_path=None):
    """Enforce read-only & non-worker-owned agent-tools, allowed_signers, owner_signers, config.json, and all ancestors to /."""
    check_readonly_path(HERE, 'agent-tools directory', check_parent=False)
    for fname in CODE:
        fpath = os.path.join(HERE, fname)
        if os.path.exists(fpath):
            check_readonly_path(fpath, fname, check_parent=False)
    check_readonly_path(allowed_signers, 'allowed_signers', check_parent=True)
    check_readonly_path(owner_signers, 'owner_signers (the key of the board\'s owner, whose list of revoked keys counts)', check_parent=True)
    if config_path and os.path.exists(config_path):
        check_readonly_path(config_path, 'config.json', check_parent=True)


# ---------------------------------------------------------------- Hardware / OS / RAM / ISA / Vulkan probe (`--probe`)

def parse_freebsd_ram_sysctl(kv):
    """Compute reclaimable RAM on FreeBSD 15.1 including ZFS ARC above c_min:
    avail = (v_free_count + v_inactive_count) * v_page_size + max(0, arc.size - arc.c_min)."""
    page = int(kv['vm.stats.vm.v_page_size'])
    free_pages = int(kv['vm.stats.vm.v_free_count'])
    inact_pages = int(kv['vm.stats.vm.v_inactive_count'])
    physmem = int(kv['hw.physmem'])
    swap_total = int(kv.get('vm.swap_total', 0))
    arc_size = int(kv.get('kstat.zfs.misc.arcstats.size', 0))
    arc_c_min = int(kv.get('kstat.zfs.misc.arcstats.c_min', 0))
    arc_reclaim = max(0, arc_size - arc_c_min)
    avail_bytes = (free_pages + inact_pages) * page + arc_reclaim
    if physmem > 0:
        avail_bytes = min(avail_bytes, physmem)
    gb = float(1024 ** 3)
    return {
        'avail_gb': avail_bytes / gb,
        'total_gb': physmem / gb,
        'swap_gb': swap_total / gb,
        'arc_reclaim_gb': arc_reclaim / gb,
    }


def parse_linux_zfs_arcstats(text):
    """Parse /proc/spl/kstat/zfs/arcstats and return reclaimable bytes max(0, size - c_min)."""
    vals = {}
    for line in text.splitlines():
        parts = line.split()
        if len(parts) >= 3 and parts[0] in ('size', 'c_min'):
            try:
                vals[parts[0]] = int(parts[2])
            except ValueError:
                pass
    if 'size' in vals and 'c_min' in vals:
        return max(0, vals['size'] - vals['c_min'])
    return 0


def _fbsd_bin(name, fallback):
    return shutil.which(name) or (fallback if os.path.exists(fallback) else name)


def probe_cores_and_threads():
    """Return (physical_cores, logical_threads) across Linux, FreeBSD, and macOS."""
    sp = _load_proto()
    if _is_test_mode() and os.environ.get('LOCK_JOIN_FAKE_CORES'):
        c = int(os.environ['LOCK_JOIN_FAKE_CORES'])
        t = int(os.environ.get('LOCK_JOIN_FAKE_THREADS', str(c)))
        return c, max(c, t)

    logical = os.cpu_count() or 1
    physical = 0

    if sys.platform.startswith('freebsd'):
        try:
            r = subprocess.run([_fbsd_bin('sysctl', '/sbin/sysctl'), '-n', 'kern.smp.cores', 'hw.ncpu'],
                               capture_output=True, text=True, env=sp.clean_env(), timeout=5)
            if r.returncode == 0:
                vals = [int(x) for x in r.stdout.split() if x.isdigit()]
                if len(vals) >= 2 and vals[0] > 0:
                    return vals[0], max(vals[0], vals[1])
        except (OSError, subprocess.SubprocessError, ValueError):
            pass
        return logical, logical

    if sys.platform == 'darwin':
        try:
            r = subprocess.run(['sysctl', '-n', 'hw.physicalcpu', 'hw.logicalcpu'],
                               capture_output=True, text=True, env=sp.clean_env(), timeout=5)
            if r.returncode == 0:
                vals = [int(x) for x in r.stdout.split() if x.isdigit()]
                if len(vals) >= 2 and vals[0] > 0:
                    return vals[0], max(vals[0], vals[1])
        except (OSError, subprocess.SubprocessError, ValueError):
            pass
        return logical, logical

    # Linux: count unique (physical id, core id) pairs in /proc/cpuinfo
    if os.path.isfile('/proc/cpuinfo'):
        try:
            pairs = set()
            phys_id = None
            core_id = None
            for line in open('/proc/cpuinfo', 'r', encoding='utf-8', errors='replace'):
                if not line.strip():
                    if phys_id is not None and core_id is not None:
                        pairs.add((phys_id, core_id))
                    phys_id = core_id = None
                    continue
                if ':' not in line:
                    continue
                k, v = line.split(':', 1)
                k = k.strip().lower()
                if k == 'physical id':
                    phys_id = v.strip()
                elif k == 'core id':
                    core_id = v.strip()
            if phys_id is not None and core_id is not None:
                pairs.add((phys_id, core_id))
            if pairs:
                physical = len(pairs)
        except OSError:
            pass
    if physical <= 0:
        # Fallback to sysfs topology
        try:
            pairs = set()
            for p in glob.glob('/sys/devices/system/cpu/cpu[0-9]*/topology/core_id'):
                tdir = os.path.dirname(p)
                cid = open(p).read().strip()
                pid_f = os.path.join(tdir, 'physical_package_id')
                pid = open(pid_f).read().strip() if os.path.isfile(pid_f) else '0'
                pairs.add((pid, cid))
            if pairs:
                physical = len(pairs)
        except OSError:
            pass
    if physical <= 0:
        physical = logical
    return physical, max(physical, logical)


def probe_ram():
    """Return {'avail_gb', 'total_gb', 'swap_gb', 'arc_reclaim_gb'} for FreeBSD 15.1, Linux, or macOS."""
    sp = _load_proto()
    if _is_test_mode():
        fake_sysctl = os.environ.get('LOCK_JOIN_FAKE_FREEBSD_SYSCTL')
        if fake_sysctl:
            kv = {}
            for line in fake_sysctl.splitlines():
                if '=' in line:
                    k, v = line.split('=', 1)
                    kv[k.strip()] = v.strip()
            return parse_freebsd_ram_sysctl(kv)
        fake_avail = os.environ.get('LOCK_JOIN_FAKE_MEM_AVAIL_GB')
        if fake_avail is not None:
            total = float(os.environ.get('LOCK_JOIN_FAKE_MEM_TOTAL_GB', '24.0'))
            return {'avail_gb': float(fake_avail), 'total_gb': total, 'swap_gb': 0.0, 'arc_reclaim_gb': 0.0}

    if sys.platform.startswith('freebsd'):
        base_keys = (
            'vm.stats.vm.v_page_size',
            'vm.stats.vm.v_free_count',
            'vm.stats.vm.v_inactive_count',
            'hw.physmem',
            'vm.swap_total',
        )
        sysctl_bin = _fbsd_bin('sysctl', '/sbin/sysctl')
        r = subprocess.run([sysctl_bin, '-n'] + list(base_keys), capture_output=True, text=True,
                           env=sp.clean_env(), timeout=10)
        if r.returncode != 0:
            raise Refused('FreeBSD sysctl memory probe failed')
        vals = [l.strip() for l in r.stdout.splitlines() if l.strip()]
        if len(vals) < len(base_keys):
            raise Refused('FreeBSD sysctl memory probe returned incomplete output')
        kv = dict(zip(base_keys, vals))
        arc_keys = ('kstat.zfs.misc.arcstats.size', 'kstat.zfs.misc.arcstats.c_min')
        ra = subprocess.run([sysctl_bin, '-n'] + list(arc_keys), capture_output=True, text=True,
                            env=sp.clean_env(), timeout=10)
        if ra.returncode == 0:
            avals = [l.strip() for l in ra.stdout.splitlines() if l.strip()]
            if len(avals) >= 2:
                kv[arc_keys[0]] = avals[0]
                kv[arc_keys[1]] = avals[1]
        return parse_freebsd_ram_sysctl(kv)

    if sys.platform == 'darwin':
        r = subprocess.run(['sysctl', '-n', 'hw.memsize'], capture_output=True, text=True,
                           env=sp.clean_env(), timeout=10)
        total_b = int(r.stdout.strip()) if r.returncode == 0 and r.stdout.strip().isdigit() else 0
        avail_b = total_b // 2
        vm = subprocess.run(['vm_stat'], capture_output=True, text=True, env=sp.clean_env(), timeout=10)
        if vm.returncode == 0:
            m_pg = re.search(r'page size of (\d+) bytes', vm.stdout)
            pg = int(m_pg.group(1)) if m_pg else 4096
            pages = 0
            for label in ('Pages free:', 'Pages inactive:', 'Pages speculative:'):
                m = re.search(re.escape(label) + r'\s+(\d+)', vm.stdout)
                if m:
                    pages += int(m.group(1))
            if pages > 0:
                avail_b = pages * pg
        gb = float(1024 ** 3)
        return {'avail_gb': avail_b / gb, 'total_gb': total_b / gb, 'swap_gb': 0.0, 'arc_reclaim_gb': 0.0}

    info = {}
    try:
        with open('/proc/meminfo', 'r', encoding='utf-8') as f:
            for line in f:
                if ':' not in line:
                    continue
                k, rest = line.split(':', 1)
                parts = rest.strip().split()
                if parts:
                    info[k] = int(parts[0])
    except OSError as e:
        raise Refused('cannot read /proc/meminfo: %s' % e)
    avail_kb = info.get('MemAvailable', info.get('MemFree', 0))
    total_kb = info.get('MemTotal', 0)
    swap_kb = info.get('SwapTotal', 0)
    arc_reclaim_b = 0
    if _is_test_mode() and os.environ.get('LOCK_JOIN_FAKE_LINUX_ZFS_ARC'):
        arc_reclaim_b = parse_linux_zfs_arcstats(os.environ['LOCK_JOIN_FAKE_LINUX_ZFS_ARC'])
    elif os.path.isfile('/proc/spl/kstat/zfs/arcstats'):
        try:
            arc_reclaim_b = parse_linux_zfs_arcstats(open('/proc/spl/kstat/zfs/arcstats', 'r', encoding='utf-8').read())
        except OSError:
            pass
    avail_bytes = avail_kb * 1024 + arc_reclaim_b
    total_bytes = total_kb * 1024
    if total_bytes > 0:
        avail_bytes = min(avail_bytes, total_bytes)
    gb = float(1024 ** 3)
    return {
        'avail_gb': avail_bytes / gb,
        'total_gb': total_bytes / gb,
        'swap_gb': (swap_kb * 1024) / gb,
        'arc_reclaim_gb': arc_reclaim_b / gb,
    }


def probe_os_and_arch():
    if _is_test_mode() and os.environ.get('LOCK_JOIN_FAKE_OS'):
        os_name = os.environ['LOCK_JOIN_FAKE_OS']
        os_ver = os.environ.get('LOCK_JOIN_FAKE_OS_VER', '15.1')
    elif sys.platform.startswith('freebsd'):
        os_name = 'freebsd'
        os_ver = platform.release()
    elif sys.platform == 'darwin':
        os_name = 'macos'
        os_ver = platform.mac_ver()[0] or platform.release()
    else:
        os_name = 'linux'
        os_ver = platform.release()
    m_ver = re.match(r'^(\d+(?:\.\d+){1,2}(?:-(?:RELEASE|STABLE|CURRENT|BETA\d*|RC\d*))?)', str(os_ver))
    if m_ver:
        os_ver = m_ver.group(1)
    else:
        os_ver = re.sub(r'[^A-Za-z0-9._-]+', '-', str(os_ver)).strip('-')[:32] or 'unknown'

    raw_arch = os.environ.get('LOCK_JOIN_FAKE_ARCH') if _is_test_mode() else None
    raw_arch = (raw_arch or platform.machine() or 'x86_64').lower()
    arch_map = {'amd64': 'x86_64', 'arm64': 'aarch64'}
    arch = arch_map.get(raw_arch, raw_arch)
    return os_name, os_ver, arch


def probe_cpu_model():
    sp = _load_proto()
    if _is_test_mode() and os.environ.get('LOCK_JOIN_FAKE_CPU'):
        return os.environ['LOCK_JOIN_FAKE_CPU']
    if sys.platform.startswith('freebsd'):
        try:
            r = subprocess.run([_fbsd_bin('sysctl', '/sbin/sysctl'), '-n', 'hw.model'], capture_output=True, text=True,
                               env=sp.clean_env(), timeout=5)
            if r.returncode == 0 and r.stdout.strip():
                return r.stdout.strip()
        except (OSError, subprocess.SubprocessError):
            pass
    if sys.platform == 'darwin':
        try:
            r = subprocess.run(['sysctl', '-n', 'machdep.cpu.brand_string'], capture_output=True, text=True,
                               env=sp.clean_env(), timeout=5)
            if r.returncode == 0 and r.stdout.strip():
                return r.stdout.strip()
        except (OSError, subprocess.SubprocessError):
            pass
    if os.path.isfile('/proc/cpuinfo'):
        try:
            with open('/proc/cpuinfo', 'r', encoding='utf-8', errors='replace') as f:
                for line in f:
                    low = line.lower()
                    if (low.startswith('model name') or low.startswith('hardware')) and ':' in line:
                        val = line.split(':', 1)[1].strip()
                        if val:
                            return val
        except OSError:
            pass
    return platform.processor() or platform.machine() or 'unknown'


def probe_isa_extensions():
    """Return sorted list of canonical CPU ISA extensions (e.g. ['avx', 'avx2', 'bmi2', 'fma', 'sse4_2'])."""
    sp = _load_proto()
    if _is_test_mode() and os.environ.get('LOCK_JOIN_FAKE_ISA') is not None:
        raw = os.environ['LOCK_JOIN_FAKE_ISA'].strip()
        return sorted(set(x for x in raw.split(',') if x and x != 'none'))

    found = set()
    if os.path.isfile('/proc/cpuinfo'):
        try:
            with open('/proc/cpuinfo', 'r', encoding='utf-8', errors='replace') as f:
                for line in f:
                    if line.startswith(('flags', 'Features')) and ':' in line:
                        tokens = set(line.split(':', 1)[1].lower().split())
                        for ext in sp.ISA_X86 + sp.ISA_ARM:
                            if ext in tokens:
                                found.add(ext)
                        if 'asimd' in tokens:
                            found.add('neon')
                        break
        except OSError:
            pass
        if found:
            return sorted(found)

    if sys.platform.startswith('freebsd'):
        # Parse /var/run/dmesg.boot feature lists (readable by unprivileged users)
        raw_text = ''
        for p in ('/var/run/dmesg.boot',):
            if os.path.isfile(p):
                try:
                    raw_text = open(p, 'r', encoding='utf-8', errors='replace').read()
                    break
                except OSError:
                    pass
        if not raw_text:
            try:
                r = subprocess.run([_fbsd_bin('dmesg', '/sbin/dmesg')], capture_output=True, text=True, env=sp.clean_env(), timeout=5)
                if r.returncode == 0:
                    raw_text = r.stdout
            except (OSError, subprocess.SubprocessError):
                pass
        for m in re.finditer(r'(?:Features\d*|Structured Extended Features\d*)=[^<]*<([^>]+)>', raw_text):
            for tok in m.group(1).split(','):
                norm = tok.strip().lower().replace('.', '_')
                if norm == 'aesni':
                    norm = 'aes'
                if norm in sp.ISA_X86:
                    found.add(norm)
        if 'aarch64' in (platform.machine() or '').lower() or 'arm64' in (platform.machine() or '').lower():
            found.add('neon')
        return sorted(found)

    if sys.platform == 'darwin':
        try:
            r = subprocess.run(
                ['sysctl', '-n', 'machdep.cpu.features', 'machdep.cpu.leaf7_features'],
                capture_output=True, text=True, env=sp.clean_env(), timeout=5,
            )
            if r.returncode == 0:
                tokens = set(t.lower().replace('.', '_') for t in r.stdout.split())
                for ext in sp.ISA_X86:
                    if ext in tokens:
                        found.add(ext)
        except (OSError, subprocess.SubprocessError):
            pass
        if platform.machine().lower() in ('arm64', 'aarch64'):
            found.add('neon')
    return sorted(found)


def parse_allow_gpu_list(val):
    """Validate allow_gpu as a list of lowercase PCI vendor:device IDs (e.g. ['8086:3e92']).
    Empty list = GPU disabled (default)."""
    sp = _load_proto()
    if not val:
        return []
    if isinstance(val, str):
        items = [x.strip().lower() for x in val.split(',') if x.strip()]
    elif isinstance(val, (list, tuple)):
        items = [str(x).strip().lower() for x in val if str(x).strip()]
    else:
        raise Refused('allow_gpu must be a list of vendor:device PCI IDs (e.g. ["8086:3e92"])')
    out = []
    for item in items:
        if not sp.PCI_ID_RE.match(item):
            raise Refused('invalid allow_gpu PCI ID %r (expected vvvv:dddd hex)' % (item,))
        if item not in out:
            out.append(item)
    return out


def parse_freebsd_pciconf_gpus(text):
    """Parse `pciconf -l` output for display controllers (class=0x03*) without opening DRM devices."""
    found = []
    for line in text.splitlines():
        if 'class=0x03' not in line.lower() and not line.lstrip().startswith('vgapci'):
            continue
        m_vd = re.search(r'vendor=0x([0-9a-fA-F]{4})\s+device=0x([0-9a-fA-F]{4})', line)
        if m_vd:
            pid = '%s:%s' % (m_vd.group(1).lower(), m_vd.group(2).lower())
            if pid not in found:
                found.append(pid)
            continue
        m_chip = re.search(r'chip=0x([0-9a-fA-F]{4})([0-9a-fA-F]{4})', line)
        if m_chip:
            # FreeBSD legacy pciconf chip=0xDDDDVVVV
            pid = '%s:%s' % (m_chip.group(2).lower(), m_chip.group(1).lower())
            if pid not in found:
                found.append(pid)
    return found


def probe_pci_gpus():
    """Enumerate display/GPU PCI vendor:device IDs strictly from PCI metadata (never opens /dev/dri or Vulkan)."""
    sp = _load_proto()
    if _is_test_mode() and os.environ.get('LOCK_JOIN_FAKE_PCI_GPUS') is not None:
        raw = os.environ['LOCK_JOIN_FAKE_PCI_GPUS'].strip()
        return [x.strip().lower() for x in raw.split(',') if x.strip() and sp.PCI_ID_RE.match(x.strip().lower())]

    found = []
    if sys.platform.startswith('freebsd'):
        try:
            r = subprocess.run([_fbsd_bin('pciconf', '/usr/sbin/pciconf'), '-l'], capture_output=True, text=True, env=sp.clean_env(), timeout=5)
            if r.returncode == 0:
                return parse_freebsd_pciconf_gpus(r.stdout)
        except (OSError, subprocess.SubprocessError):
            pass
        return found

    pci_root = '/sys/bus/pci/devices'
    if os.path.isdir(pci_root):
        for dev_dir in sorted(glob.glob(os.path.join(pci_root, '*'))):
            try:
                cls = open(os.path.join(dev_dir, 'class'), 'r', encoding='utf-8').read().strip().lower()
                if not cls.startswith('0x03'):
                    continue
                ven = open(os.path.join(dev_dir, 'vendor'), 'r', encoding='utf-8').read().strip().lower().removeprefix('0x')
                dev = open(os.path.join(dev_dir, 'device'), 'r', encoding='utf-8').read().strip().lower().removeprefix('0x')
                pid = '%s:%s' % (ven.zfill(4), dev.zfill(4))
                if sp.PCI_ID_RE.match(pid) and pid not in found:
                    found.append(pid)
            except OSError:
                pass
    return found


def probe_vulkan(allow_gpu=(), icd_dirs=VULKAN_ICD_DIRS):
    """Check hardware Vulkan availability ONLY when allow_gpu contains at least one PCI vendor:device ID
    matching a local PCI GPU. When allow_gpu is empty (default), NEVER opens DRM/GPU devices or vulkaninfo."""
    sp = _load_proto()
    allowed = parse_allow_gpu_list(allow_gpu)
    pci_gpus = probe_pci_gpus()
    if not allowed:
        return False, pci_gpus, [], 'disabled by default (set allow_gpu=["vendor:device"] in config.json to opt in)'
    matched = [g for g in pci_gpus if g in allowed]
    if not matched:
        return False, pci_gpus, [], 'none of allow_gpu (%s) present on PCI bus' % ','.join(allowed)
    if _is_test_mode() and os.environ.get('LOCK_JOIN_FAKE_VULKAN') is not None:
        v = os.environ['LOCK_JOIN_FAKE_VULKAN'] == '1'
        return v, pci_gpus, matched, 'probed (test)'
    vkinfo = shutil.which('vulkaninfo')
    if not vkinfo:
        return False, pci_gpus, matched, 'vulkaninfo not installed'
    if len(pci_gpus) > 1 and len(matched) != 1:
        return False, pci_gpus, matched, 'multi-GPU host requires pinning a single vendor:device in allow_gpu before Vulkan probe'
    icds = find_vendor_vulkan_icds(matched, icd_dirs=icd_dirs)
    icd_val = os.pathsep.join(icds) if icds else _no_vk_sentinel()
    try:
        probe_env = sp.clean_env({
            'MESA_VK_DEVICE_SELECT': matched[0] + '!',
            'VK_DRIVER_FILES': icd_val,
            'VK_ICD_FILENAMES': icd_val,
        })
        r = subprocess.run([vkinfo, '--summary'], capture_output=True, text=True, env=probe_env, timeout=10)
        if r.returncode != 0:
            return False, pci_gpus, matched, 'vulkaninfo returned rc=%d' % r.returncode
        hw = bool(re.search(r'PHYSICAL_DEVICE_TYPE_(?:DISCRETE|INTEGRATED)_GPU', r.stdout))
        return hw, pci_gpus, matched, ('allowed GPU(s) %s with Vulkan' % ','.join(matched) if hw else 'no hardware Vulkan device')
    except (OSError, subprocess.SubprocessError):
        return False, pci_gpus, matched, 'vulkaninfo failed'


def probe_load1():
    if _is_test_mode() and os.environ.get('LOCK_JOIN_FAKE_LOAD1') is not None:
        return float(os.environ['LOCK_JOIN_FAKE_LOAD1'])
    try:
        return float(os.getloadavg()[0])
    except OSError:
        return 0.0


def probe_disk_free_gb(path):
    if _is_test_mode() and os.environ.get('LOCK_JOIN_FAKE_DISK_FREE_GB') is not None:
        return float(os.environ['LOCK_JOIN_FAKE_DISK_FREE_GB'])
    p = path
    while p and not os.path.exists(p):
        parent = os.path.dirname(p)
        if parent == p:
            break
        p = parent
    free = shutil.disk_usage(p or '/').free
    image = pwd.getpwuid(os.getuid()).pw_dir + '.img'       # swarm-join.sh's: it grows on the machine's own disk
    if os.path.exists(image):
        free = min(free, shutil.disk_usage(os.path.dirname(image)).free)
    return free / float(1024 ** 3)


def run_probe_benchmarks(src_dir, build_dir, timeout_sec=120, allow_gpu=()):
    """Run up to 3 fast deterministic CPU-only tests on an already-configured build tree via ctest
    (without triggering a rebuild or touching GPU) to measure real wall-clock speed."""
    sp = _load_proto()
    st = _load_shared_test()
    if not build_dir or not os.path.isdir(build_dir):
        return {}
    sw = _load_wall()
    src_dir, build_dir = os.path.realpath(src_dir or build_dir), os.path.realpath(build_dir)
    try:
        wall = sw.wall_of([src_dir], [build_dir], [])
        wall.prove()
    except sw.NoWall as e:
        _log('no speed tests, they run behind the wall too: %s' % e)
        return {}
    bench_env = task_env(build_gpu_env_vars(allow_gpu, src_dir=src_dir))
    rc, out = wall.output(['ctest', '--test-dir', build_dir, '--show-only=json-v1'], build_dir, bench_env, 60, TASK_OUTPUT_MOST)
    if rc != 0:
        return {}
    try:
        show_only = json.loads(out)
    except ValueError:
        return {}
    props = st.props_of(show_only)
    cpu_names = [n for n in sorted(props) if not _is_gpu_or_serial_test(n, props[n])]
    chosen = [n for n in PREFERRED_PROBE_TESTS if n in cpu_names]
    for n in cpu_names:
        if len(chosen) >= 3:
            break
        if n not in chosen:
            chosen.append(n)
    if not chosen:
        return {}
    rx = '^(%s)$' % '|'.join(re.escape(n) for n in chosen)
    rc, out = wall.output(
        ['/bin/sh', '-c', 'mkdir /tmp/speed && ctest --test-dir "$0" -R "$1" -j 1 --timeout "$2" --output-junit /tmp/speed/a.xml >/dev/null; '
         'exec "$3" -I -B "$4" junit /tmp/speed', build_dir, rx, str(int(timeout_sec)), sys.executable, sw.INSIDE + '/swarm_wall.py'],
        build_dir, bench_env, timeout_sec * len(chosen) + 30, TASK_OUTPUT_MOST)
    try:
        return {str(n): round(float(t), 3) for n, s, t, _o in json.loads(out) if s == 'pass' and t > 0} if rc == 0 else {}
    except (ValueError, TypeError):
        return {}


def default_ram_thresholds(total_gb, swap_gb):
    """Derive cautious RAM reserve & abort thresholds when not explicitly configured.
    Machines with >=16 GB RAM or no swap get the strict 8.0 GB reserve / 4.0 GB abort defaults;
    smaller machines with swap scale proportionally so the defaults never exceed total RAM."""
    if total_gb >= 16.0 or swap_gb <= 0.0:
        return DEFAULT_RAM_RESERVE_GB, DEFAULT_RAM_ABORT_GB
    reserve = round(max(0.5, min(DEFAULT_RAM_RESERVE_GB, total_gb * 0.25)), 1)
    abort = round(max(0.25, min(DEFAULT_RAM_ABORT_GB, reserve * 0.5)), 2)
    return reserve, abort


def collect_probe_profile(worker_id='worker', work_dir=None, disk_cap_gb=DEFAULT_DISK_CAP_GB,
                          ram_reserve_gb=None, disk_floor_gb=DEFAULT_DISK_FLOOR_GB,
                          allow_gpu=(), quiet_utc='none', pubkey='', src_dir=None, build_dir=None,
                          no_bench=False, force_bench=False):
    sp = _load_proto()
    allowed_gpus = parse_allow_gpu_list(allow_gpu)
    os_name, os_ver, arch = probe_os_and_arch()
    ram = probe_ram()
    def_reserve, def_abort = default_ram_thresholds(ram['total_gb'], ram['swap_gb'])
    eff_reserve = float(ram_reserve_gb) if ram_reserve_gb is not None else def_reserve
    isa = probe_isa_extensions()
    cores, threads = probe_cores_and_threads()
    disk_target = work_dir or build_dir or os.path.expanduser('~')
    disk_free = probe_disk_free_gb(disk_target)
    offered_disk = min(float(disk_cap_gb), max(0.0, disk_free - float(disk_floor_gb)))
    vk_ok, pci_gpus, matched_gpus, vk_note = probe_vulkan(allow_gpu=allowed_gpus)
    forbidden = sp.build_forbidden_literals(paths=(work_dir, src_dir, build_dir, HERE))
    cpu = sp.sanitize_cpu_model(probe_cpu_model(), forbidden=forbidden)

    load1 = probe_load1()
    load_limit = threads / 2.0
    probe_tests = {}
    bench_note = ''
    if not no_bench and build_dir:
        if not force_bench and load1 > load_limit:
            bench_note = 'skipped (load1=%.2f > %.2f = threads/2; pass --force-bench to override)' % (load1, load_limit)
        else:
            probe_tests = run_probe_benchmarks(src_dir, build_dir, allow_gpu=allowed_gpus)
            if probe_tests:
                bench_note = 'from %d test%s (load1=%.2f)' % (
                    len(probe_tests), '' if len(probe_tests) == 1 else 's', load1,
                )
            else:
                bench_note = 'from 0 tests'

    return {
        'worker': worker_id,
        'pubkey': pubkey,
        'os': os_name,
        'os_ver': os_ver,
        'arch': arch,
        'cpu': cpu,
        'isa': isa,
        'cores': cores,
        'threads': threads,
        'load1': round(load1, 2),
        'ram_gb': round(ram['total_gb'], 2),
        'avail_ram_gb': round(ram['avail_gb'], 2),
        'arc_reclaim_gb': round(ram['arc_reclaim_gb'], 2),
        'swap_gb': round(ram['swap_gb'], 2),
        'disk_free_gb': round(disk_free, 2),
        'disk_gb': round(offered_disk, 2),
        'gpus': pci_gpus,
        'allowed_gpus': matched_gpus,
        'vulkan': vk_ok,
        'vulkan_note': vk_note,
        'quiet_utc': quiet_utc,
        'probe_tests': probe_tests,
        'bench_note': bench_note,
        'defaults': {
            'ram_reserve_gb': eff_reserve,
            'ram_abort_gb': def_abort,
            'disk_cap_gb': float(disk_cap_gb),
            'disk_floor_gb': float(disk_floor_gb),
            'allow_gpu': allowed_gpus,
            'quiet_utc': quiet_utc,
        },
    }


# ---------------------------------------------------------------- RAM/lane planner, Peak RSS, Disk & Cache LRU

def plan_ram_and_lanes(avail_gb, machine, has_kit, rss_history, cfg):
    """Guarantees: avail_gb - task_budget_gb >= ram_reserve_gb (default 8.0 GB)."""
    reserve = float(cfg['ram_reserve_gb'])
    kit_default = float(cfg['kit_default_gb'])
    lane_default = float(cfg['lane_default_gb'])
    kit_map = cfg.get('kit_mem_gb') or {}
    cfg_kit = float(kit_map.get(machine, 0.0)) if has_kit else 0.0

    hist_key = '%s:%s' % (machine, 'kit' if has_kit else 'nokit')
    observed_gb = float((rss_history.get(hist_key) or {}).get('peak_rss_gb', 0.0))
    learned_gb = observed_gb * 1.15 if observed_gb > 0.0 else 0.0

    base_gb = max(kit_default, cfg_kit, learned_gb) if has_kit else max(lane_default, learned_gb)
    headroom = avail_gb - reserve
    if headroom < base_gb:
        return 0, base_gb, (
            'insufficient RAM: %.2f GB available, need %.2f GB budget + %.2f GB reserve'
            % (avail_gb, base_gb, reserve)
        )

    max_cpus = int(cfg.get('max_cpus') or 0) or (os.cpu_count() or 1)
    extra = int(max(0.0, headroom - base_gb) // lane_default) if lane_default > 0 else 0
    lanes = max(1, min(max_cpus, 1 + extra))
    budget_gb = base_gb + (lanes - 1) * lane_default
    while lanes > 1 and (avail_gb - budget_gb) < reserve:
        lanes -= 1
        budget_gb = base_gb + (lanes - 1) * lane_default
    if (avail_gb - budget_gb) < reserve:
        return 0, budget_gb, 'RAM reserve guard triggered'
    return lanes, budget_gb, ''


def record_peak_rss(state_dir, machine, has_kit, peak_rss_kb):
    if peak_rss_kb <= 0:
        return
    path = os.path.join(state_dir, 'rss-history.json')
    hist = read_json(path, {})
    key = '%s:%s' % (machine, 'kit' if has_kit else 'nokit')
    peak_gb = round(peak_rss_kb / (1024.0 * 1024.0), 3)
    prev = hist.get(key) or {}
    hist[key] = {
        'peak_rss_gb': max(float(prev.get('peak_rss_gb', 0.0)), peak_gb),
        'last_rss_gb': peak_gb,
        'samples': int(prev.get('samples', 0)) + 1,
        'updated_at': int(time.time()),
    }
    atomic_write_json(path, hist, mode=0o600)


def measure_task_rss_kb(pid):
    """What PID and all that it started have in memory. What runs in a jail is not among them: Wall.peak_kb() has that."""
    sp = _load_proto()
    try:
        # one -o for each: to FreeBSD's ps all that is behind a = is the title of the first
        r = subprocess.run(['ps', '-ax', '-o', 'pid=', '-o', 'ppid=', '-o', 'rss='],
                           capture_output=True, text=True, env=sp.clean_env(), timeout=5)
        rows = [[int(x) for x in line.split()] for line in r.stdout.splitlines()]
    except (OSError, ValueError, subprocess.SubprocessError):
        return 0
    kids = {}
    for row in rows:
        kids.setdefault(row[1], []).append(row[0])
    tree, todo = set(), [pid]
    while todo:
        p = todo.pop()
        if p not in tree:
            tree.add(p)
            todo += kids.get(p, [])
    return sum(row[2] for row in rows if row[0] in tree)


def dir_size_bytes(path):
    return _load_wall().tree_bytes(path)


def used_bytes(work_dir):
    """What WORK_DIR takes of its disk. du counts twice what two files share (a clone), and the filesystem does not, but
    that may hold other things too."""
    return min(dir_size_bytes(work_dir), shutil.disk_usage(work_dir).used)


def _entry_lru_ts(path):
    try:
        st = os.lstat(path)
        return min(st.st_atime, st.st_mtime)
    except OSError:
        return 0.0


def _evict_dir_lru(dir_path, cap_bytes):
    evicted = []
    if not os.path.isdir(dir_path) or dir_size_bytes(dir_path) <= cap_bytes:
        return evicted
    items = []
    for root, _dirs, files in os.walk(dir_path):
        for fn in files:
            p = os.path.join(root, fn)
            items.append((_entry_lru_ts(p), p))
    items.sort(key=lambda x: x[0])
    cur = dir_size_bytes(dir_path)
    for _ts, p in items:
        if cur <= cap_bytes:
            break
        try:
            sz = os.lstat(p).st_blocks * 512
            os.unlink(p)
            cur -= sz
            evicted.append(p)
        except OSError:
            pass
    return evicted


def enforce_disk_budget(work_dir, cfg, active_build=None):
    """Enforce per-cache sub-caps (search, ctil, ccache) AND overall work-dir cap + free disk floor."""
    os.makedirs(work_dir, mode=0o700, exist_ok=True)
    gb = 1024 ** 3
    evicted = []

    # Per-cache sub-caps first
    sub_caps = (
        ('xspe-search', float(cfg.get('search_cache_cap_gb', DEFAULT_SEARCH_CACHE_CAP_GB))),
        ('xspe-ctil', float(cfg.get('ctil_cache_cap_gb', DEFAULT_CTIL_CACHE_CAP_GB))),
        ('ccache', float(cfg.get('ccache_cap_gb', DEFAULT_CCACHE_CAP_GB))),
    )
    # Tasks made what is in these: a link is no folder
    sw = _load_wall()
    tops = [t for t in (os.path.join(work_dir, 'zone'), os.path.join(work_dir, 'parked')) if os.path.isdir(t)]
    for top in tops:
        for sub, sub_gb in sub_caps:
            if sub_gb > 0 and sw.is_folder(top, 'caches', sub):
                evicted += _evict_dir_lru(os.path.join(top, 'caches', sub), int(sub_gb * gb))

    cap_bytes = int(float(cfg['disk_cap_gb']) * gb)
    floor_bytes = int(float(cfg['disk_floor_gb']) * gb)

    def _free_b():
        return int(probe_disk_free_gb(work_dir) * gb)

    def _need():
        return used_bytes(work_dir) > cap_bytes or _free_b() < floor_bytes

    if not _need():
        return evicted

    # 0. A branch's commit, before anything of main's
    sw.Zone(work_dir).let_go()
    if not _need():
        return evicted

    # 1. Old logs (keep newest 10)
    logs_dir = os.path.join(work_dir, 'logs')
    if os.path.isdir(logs_dir) and _need():
        entries = sorted((os.path.join(logs_dir, n) for n in os.listdir(logs_dir)), key=_entry_lru_ts)
        for p in entries[:-10]:
            if not _need():
                break
            try:
                if os.path.isdir(p) and not os.path.islink(p):
                    shutil.rmtree(p)
                else:
                    os.unlink(p)
                evicted.append(p)
            except OSError:
                pass

    # 2. Oldest cache files across all caches
    if _need():
        cfiles = []
        for top in tops:
            for sub in ('xspe-ctil', 'xspe-search', 'ccache'):
                if not sw.is_folder(top, 'caches', sub):
                    continue
                for root, _dirs, files in os.walk(os.path.join(top, 'caches', sub)):
                    for fn in files:
                        p = os.path.join(root, fn)
                        cfiles.append((_entry_lru_ts(p), p))
        cfiles.sort(key=lambda x: x[0])
        for _ts, p in cfiles:
            if not _need():
                break
            try:
                os.unlink(p)
                evicted.append(p)
            except OSError:
                pass

    # 3. Oldest inactive build dirs, and then downloads
    bdirs = []
    for top in tops:
        if sw.is_folder(top, 'builds'):
            bdirs += [os.path.join(top, 'builds', n) for n in os.listdir(os.path.join(top, 'builds'))]
    for p in sorted(bdirs, key=_entry_lru_ts):
        if not _need():
            break
        if p == active_build:
            continue
        try:
            sw.remove(p)
            evicted.append(p)
        except OSError as e:
            _log('disk: %s' % e)
    if _need():
        _load_deps().Deps(os.path.join(work_dir, 'official', 'downloads'), '', _log).prune(lambda: not _need())

    if used_bytes(work_dir) > cap_bytes:
        raise DeferTask('disk cap exceeded after LRU eviction (used %.2f GB > %.2f GB)' % (
            used_bytes(work_dir) / float(gb), cfg['disk_cap_gb']))
    if _free_b() < floor_bytes:
        raise DeferTask('disk floor unmet after LRU eviction (free %.2f GB < %.2f GB)' % (
            _free_b() / float(gb), cfg['disk_floor_gb']))
    return evicted


# ---------------------------------------------------------------- Git official-branch reachability & dynamic machines

def _git(args, cwd=None, timeout=300, work_dir=None):
    sp = _load_proto()
    extra = {}
    if work_dir:
        empty_home = os.path.join(work_dir, 'empty-home')
        os.makedirs(empty_home, mode=0o700, exist_ok=True)
        extra['HOME'] = empty_home
    eff_cwd = cwd or work_dir
    cmd = ['git'] + list(GIT_SAFE_CONFIG) + list(args)
    return subprocess.run(cmd, cwd=eff_cwd, capture_output=True, text=True,
                          env=sp.clean_env(extra), timeout=timeout)


def ensure_official_sha_and_checkout(work_dir, git_url, sha):
    """Fetch ONLY refs/heads/* from GIT_URL, verify SHA is reachable from an official branch via
    merge-base --is-ancestor, and checkout detached worktree. A symlink of the commit becomes a plain
    file with its target (core.symlinks=false): this program reads and deletes in the checkout, outside the wall."""
    repo_git = os.path.join(work_dir, 'official', 'repo.git')
    src_dir = os.path.join(work_dir, 'official', 'src')
    os.makedirs(os.path.dirname(repo_git), mode=0o700, exist_ok=True)

    if not os.path.isdir(repo_git):
        r = _git(['init', '--bare', repo_git], work_dir=work_dir)
        if r.returncode != 0:
            return None, None, 'git_init_failed'
    # for the git that runs inside, too: to it, the plain file is what the commit has
    _git(['--git-dir', repo_git, 'config', 'core.symlinks', 'false'], work_dir=work_dir)

    rf = _git(
        ['--git-dir', repo_git, 'fetch', '--prune', '--no-tags', '--',
         git_url, '+refs/heads/*:refs/remotes/origin/*'],
        timeout=600, work_dir=work_dir,
    )
    if rf.returncode != 0:
        err_tail = (rf.stderr or '').strip().splitlines()
        _log('git fetch failed (rc=%d): %s' % (rf.returncode, err_tail[-1][:200] if err_tail else ''))
        return None, None, 'git_fetch_failed'

    rt = _git(['--git-dir', repo_git, 'cat-file', '-t', sha], work_dir=work_dir)
    if rt.returncode != 0 or rt.stdout.strip() != 'commit':
        return None, None, 'sha_not_in_official_branches'

    rr = _git(
        ['--git-dir', repo_git, 'for-each-ref', '--format=%(refname)',
         '--contains', sha, 'refs/remotes/origin/'],
        work_dir=work_dir,
    )
    if rr.returncode != 0:
        return None, None, 'sha_reachability_check_failed'
    refs = [l.strip() for l in rr.stdout.splitlines() if l.strip().startswith('refs/remotes/origin/')]
    if not refs:
        return None, None, 'sha_not_reachable_from_official_branch'

    verified_ref = None
    for ref in refs:
        mb = _git(['--git-dir', repo_git, 'merge-base', '--is-ancestor', sha, ref], work_dir=work_dir)
        if mb.returncode == 0:
            verified_ref = ref
            break
    if not verified_ref:
        return None, None, 'sha_not_ancestor_of_official_branch'

    if os.path.isdir(src_dir) and os.path.exists(os.path.join(src_dir, '.git')):
        rc = _git(['checkout', '--detach', '--force', sha], cwd=src_dir, work_dir=work_dir)
        if rc.returncode == 0:
            _git(['clean', '-fdx'], cwd=src_dir, work_dir=work_dir)
            return src_dir, verified_ref, ''
        shutil.rmtree(src_dir, ignore_errors=True)
        _git(['--git-dir', repo_git, 'worktree', 'prune'], work_dir=work_dir)
    elif os.path.exists(src_dir):
        shutil.rmtree(src_dir, ignore_errors=True)

    rw = _git(['--git-dir', repo_git, 'worktree', 'add', '--detach', '--force', src_dir, sha],
              work_dir=work_dir)
    if rw.returncode != 0:
        return None, None, 'git_worktree_add_failed'
    return src_dir, verified_ref, ''


def discover_machines(src_dir):
    sp = _load_proto()
    found = set()
    sys_dir = os.path.join(src_dir, 'src', 'sys')
    if not os.path.isdir(sys_dir):
        return found
    for pat in (os.path.join(sys_dir, '*', 'machine.cmake'),
                os.path.join(sys_dir, '*', '*', 'machine.cmake')):
        for p in glob.glob(pat):
            rel = os.path.relpath(os.path.dirname(p), sys_dir).replace(os.sep, '/')
            if sp.MACHINE_RE.match(rel):
                found.add(rel)
    return found


# ---------------------------------------------------------------- Monitored child execution

def _child_preexec():
    os.setsid()
    try:
        os.nice(20)
    except OSError:
        pass


def run_monitored_cmd(argv, cwd, log_path, state_dir, cfg, deadline, stop_event, extra_env=None, pass_fds=()):
    """Run ARGV in its own session at nice 20 with 4 GB emergency RAM watchdog, peak RSS tracking,
    and SIGTERM/SIGKILL cleanup. It also ends when the disk or its output gets too full."""
    sp = _load_proto()
    ram_abort_gb = float(cfg['ram_abort_gb'])
    tick_sec = 0.2 if _is_test_mode() else 1.0
    active_file = os.path.join(state_dir, 'active.json')
    os.makedirs(os.path.dirname(log_path), mode=0o700, exist_ok=True)

    peak_rss_kb = 0
    abort_reason = ''

    with open(log_path, 'wb') as logf:
        proc = subprocess.Popen(
            argv, cwd=cwd, stdout=logf, stderr=subprocess.STDOUT,
            stdin=subprocess.DEVNULL, env=sp.clean_env(extra_env),
            preexec_fn=_child_preexec, pass_fds=pass_fds,
        )
        pgid = proc.pid
        atomic_write_json(active_file, {'pid': proc.pid, 'pgid': pgid, 'started': int(time.time())})

        def _kill_group():
            try:
                os.killpg(pgid, signal.SIGTERM)
            except OSError:
                pass
            end_grace = time.monotonic() + (1.0 if _is_test_mode() else 10.0)
            while time.monotonic() < end_grace:
                try:
                    wp, ws, ru = os.wait4(proc.pid, os.WNOHANG)
                    if wp == proc.pid:
                        return ws, ru
                except ChildProcessError:
                    return 0, None
                time.sleep(0.1)
            try:
                os.killpg(pgid, signal.SIGKILL)
            except OSError:
                pass
            try:
                _wp, ws, ru = os.wait4(proc.pid, 0)
                return ws, ru
            except ChildProcessError:
                return 0, None

        wstatus = None
        rusage = None
        try:
            while True:
                try:
                    wp, ws, ru = os.wait4(proc.pid, os.WNOHANG)
                except ChildProcessError:
                    wstatus, rusage = 0, None
                    break
                if wp == proc.pid:
                    wstatus, rusage = ws, ru
                    break

                rss_now = measure_task_rss_kb(proc.pid)
                if rss_now > peak_rss_kb:
                    peak_rss_kb = rss_now

                if stop_event[0]:
                    abort_reason = 'stopped_now'
                    wstatus, rusage = _kill_group()
                    break
                if time.monotonic() > deadline:
                    abort_reason = 'task_timeout'
                    wstatus, rusage = _kill_group()
                    break
                ram = probe_ram()
                if ram['avail_gb'] < ram_abort_gb:
                    abort_reason = 'aborted_low_ram'
                    _log('emergency abort: available RAM %.2f GB < %.2f GB' % (ram['avail_gb'], ram_abort_gb))
                    wstatus, rusage = _kill_group()
                    break
                free_gb = probe_disk_free_gb(log_path)
                if free_gb < TASK_DISK_LEFT_GB or os.path.getsize(log_path) > TASK_LOG_MOST:
                    abort_reason = 'aborted_disk'
                    _log('abort: %.2f GB of disk free, and %d MB of output' % (free_gb, os.path.getsize(log_path) >> 20))
                    wstatus, rusage = _kill_group()
                    break
                time.sleep(tick_sec)
        finally:
            # Always SIGKILL the entire child session so no orphan descendants survive
            try:
                os.killpg(pgid, signal.SIGKILL)
            except OSError:
                pass
            try:
                os.unlink(active_file)
            except OSError:
                pass

        rc = os.waitstatus_to_exitcode(wstatus) if wstatus is not None else -1
        proc.returncode = rc
        if rusage is not None:
            ru_kb = int(rusage.ru_maxrss)
            if sys.platform == 'darwin':
                ru_kb = ru_kb // 1024
            if ru_kb > peak_rss_kb:
                peak_rss_kb = ru_kb
        return rc, peak_rss_kb, abort_reason


def _is_gpu_or_serial_test(name, prop):
    if prop.get('RUN_SERIAL'):
        return True
    for lb in (prop.get('LABELS') or ()):
        low = str(lb).lower()
        for w in GPU_LABEL_WORDS:
            if w == low or ('_' + w) in low or (w + '_') in low:
                return True
    if GPU_NAME_RE.search(name):
        return True
    return False


def _sha256_files(paths):
    h = hashlib.sha256()
    for p in paths:
        if p and os.path.isfile(p):
            try:
                with open(p, 'rb') as f:
                    while True:
                        chunk = f.read(65536)
                        if not chunk:
                            break
                        h.update(chunk)
            except OSError:
                pass
    return h.hexdigest()


def _first_error_line(log_path):
    try:
        with open(log_path, 'rb') as f:
            f.seek(max(0, os.path.getsize(log_path) - 65536))
            lines = [l.strip() for l in f.read(65536).decode('utf-8', 'replace').splitlines() if l.strip()]
        for l in reversed(lines[-40:]):
            if any(w in l.lower() for w in ('error', 'fatal', 'failed', 'cmake error')):
                return l
        return lines[-1] if lines else ''
    except OSError:
        return ''


# ---------------------------------------------------------------- Board HTTP client & randomized lease pinger

def _board_call(board_url, path, body=None, most=MAX_HTTP_RESPONSE_BYTES):
    """(HTTP code, the answer). The answer is a table whatever the board sends; 0 when there is none, with why in 'error'"""
    validate_board_url(board_url)
    headers = {'User-Agent': 'xspe-lock-join/1'}
    if body is not None:
        headers['Content-Type'] = 'text/plain; charset=utf-8'
    req = urllib.request.Request(board_url.rstrip('/') + path, data=body, headers=headers)
    try:
        try:
            with urllib.request.urlopen(req, timeout=20) as resp:
                code, raw = resp.status, resp.read(most + 1)
        except urllib.error.HTTPError as e:
            code, raw = e.code, e.read(most + 1)
        if len(raw) > most:
            return 0, {'error': 'response_too_large'}
        try:
            got = json.loads(raw.decode('utf-8', errors='replace'))
        except (ValueError, RecursionError):
            got = None
        if not isinstance(got, dict):
            got = {'error': 'http_%d' % code}
            code = 0 if code == 200 else code
        if 'error' in got:
            got['error'] = ascii(got['error']).strip("'")[:200]
        return code, got
    except (OSError, ValueError, http.client.HTTPException) as e:
        return 0, {'error': str(e) if isinstance(e, ValueError) else type(e).__name__}


def board_get_json(board_url, path, most=MAX_HTTP_RESPONSE_BYTES):
    return _board_call(board_url, path, most=most)


def board_post_signed(board_url, path, signed_text):
    return _board_call(board_url, path, signed_text.encode('utf-8'))


class RevokedKeys:
    """The keys that the board's owner has revoked: a list that he signs and the board passes on. The worker keeps the
    newest that it has seen, so a board cannot hide it again behind an older one, or none."""

    def __init__(self, board_url, owner_signers, path):
        self.board_url, self.owner_signers, self.path = board_url, owner_signers, path
        self.ts, self.fps, self.raw, self.said = 0, frozenset(), '', ''
        raw = read_json(path, {}).get('raw')
        if raw:
            self._say(self._take(raw))

    def _say(self, text):
        if text and text != self.said:
            _log(text)
        self.said = text

    def _take(self, raw):
        """'' or what is wrong with RAW"""
        try:
            got = _load_proto().parse_and_verify(raw, 'REVOKED', allowed_signers=self.owner_signers, check_ts=False)['parsed']
        except _load_proto().ProtoError as e:
            return 'a list of revoked keys that is not of the board\'s owner: %s' % e.detail
        if got['ts'] < self.ts:
            return 'the board shows an older list of revoked keys than before: the newer one counts'
        if got['ts'] > self.ts:
            self.ts, self.fps, self.raw = got['ts'], frozenset(got['revoked']), raw
            atomic_write_json(self.path, {'raw': raw})
            _log('%d key(s) are revoked' % len(self.fps))
        return ''

    def refresh(self):
        """Ask the board. False when no task may be taken: who knows what is revoked now?"""
        code, data = board_get_json(self.board_url, '/api/v1/revoked')
        raw = data.get('raw_signed') if code == 200 else None
        if not isinstance(raw, str):
            self._say('no task is taken: the board does not say which keys are revoked (HTTP %d %s)' % (
                code, data.get('error', '')))
            return False
        if not raw and self.ts:
            self._say('the board shows no list of revoked keys any more: the one from before counts')
        elif raw and raw != self.raw:
            self._say(self._take(raw))
        else:
            self._say('')
        return True


def ping_range(answer):
    """(least, most) seconds between pings, as the board's ANSWER to a claim says, within what it may say: neither a
    flood nor silence until the lease is over"""
    sp = _load_proto()
    try:
        got = [int(answer.get('ping_min_s', sp.PING_MIN_SEC)), int(answer.get('ping_max_s', sp.PING_MAX_SEC))]
    except (ValueError, TypeError, OverflowError):
        got = [sp.PING_MIN_SEC, sp.PING_MAX_SEC]
    used = [min(max(s, PING_LEAST_SEC), PING_MOST_SEC) for s in got]
    if used != got:
        _log('the board asks for a ping each %d to %d s, it gets one each %d to %d' % (*got, *used))
    return used[0], max(used)


class LeasePinger:
    """Background thread sending signed randomized-interval PINGs with fresh nonces."""

    def __init__(self, board_url, key_path, work_dir, lease_id, job_id, ping_min_s, ping_max_s):
        self.board_url = board_url
        self.key_path = key_path
        self.work_dir = work_dir
        self.lease_id = lease_id
        self.job_id = job_id
        self.ping_min_s = max(1, int(ping_min_s))
        self.ping_max_s = max(self.ping_min_s, int(ping_max_s))
        self.t0 = time.monotonic()
        self._stop = threading.Event()
        self._thread = None

    def start(self):
        self._thread = threading.Thread(target=self._run, daemon=True)
        self._thread.start()

    def stop(self):
        self._stop.set()
        if self._thread is not None:
            self._thread.join(timeout=5)

    def _run(self):
        sp = _load_proto()
        while not self._stop.is_set():
            interval = random.randint(self.ping_min_s, self.ping_max_s)
            if self._stop.wait(timeout=interval):
                break
            try:
                ram = probe_ram()
                free_d = probe_disk_free_gb(self.work_dir)
                armored, _mid = sp.build_signed_ping(
                    self.lease_id, self.job_id, time.monotonic() - self.t0,
                    probe_load1(), ram['avail_gb'], free_d, interval, self.key_path,
                )
                code, resp = board_post_signed(self.board_url, '/api/v1/ping', armored)
                if code != 200:
                    _log('lease ping returned %d: %s' % (code, resp.get('error', '')))
            except Exception as e:
                _log('lease ping error: %s' % type(e).__name__)


# ---------------------------------------------------------------- Quiet hours & capability matching

def in_quiet_hours(quiet_utc, now=None):
    if not quiet_utc or quiet_utc == 'none':
        return False
    m = re.match(r'^(\d\d):(\d\d)-(\d\d):(\d\d)$', quiet_utc)
    if not m:
        return False
    start_m = int(m.group(1)) * 60 + int(m.group(2))
    end_m = int(m.group(3)) * 60 + int(m.group(4))
    gm = time.gmtime(now)
    cur_m = gm.tm_hour * 60 + gm.tm_min
    if start_m <= end_m:
        return start_m <= cur_m < end_m
    return cur_m >= start_m or cur_m < end_m


def worker_satisfies_requires(requires, profile, allow_gpu=False):
    """Check whether this worker satisfies job's declarative `requires` tags."""
    os_name = profile['os']
    isa_set = set(profile.get('isa') or ())
    has_vk = bool(profile.get('vulkan')) and bool(allow_gpu)
    for tag in requires:
        if tag in ('linux', 'freebsd', 'macos') and os_name != tag:
            return False, 'requires os=%s' % tag
        if tag == 'avx512' and 'avx512f' not in isa_set:
            return False, 'requires avx512'
        if tag == 'no-avx512' and 'avx512f' in isa_set:
            return False, 'requires no-avx512'
        if tag == 'avx2' and 'avx2' not in isa_set:
            return False, 'requires avx2'
        if tag == 'neon' and 'neon' not in isa_set:
            return False, 'requires neon'
        if tag in ('vulkan', 'gpu') and not has_vk:
            return False, 'requires %s (GPU disabled or absent)' % tag
        if tag == 'no-vulkan' and has_vk:
            return False, 'requires no-vulkan'
    return True, ''


# ---------------------------------------------------------------- Job execution (reusing shared-test.py)

def tree_supports_gpu_devices(src_dir):
    """Return True if checked-out xspe tree knows XSPE_CTIL_GPU_DEVICES / CTIL_GPU_DEVICES."""
    if not src_dir or not os.path.isdir(src_dir):
        return False
    for rel in (os.path.join('tools', 'ctil', 'CMakeLists.txt'), os.path.join('tools', 'ctil', 'c', 'gpudisp.c')):
        p = os.path.join(src_dir, rel)
        if os.path.isfile(p):
            try:
                txt = open(p, 'r', encoding='utf-8', errors='replace').read()
                if 'XSPE_CTIL_GPU_DEVICES' in txt or 'CTIL_GPU_DEVICES' in txt:
                    return True
            except OSError:
                pass
    return False


def find_vendor_vulkan_icds(allow_gpu, icd_dirs=VULKAN_ICD_DIRS):
    """Find Vulkan ICD JSON files matching ONLY the allowed PCI vendor(s)."""
    allowed = parse_allow_gpu_list(allow_gpu)
    vendors = {g.split(':', 1)[0] for g in allowed}
    found = []
    for d in icd_dirs:
        if not os.path.isdir(d):
            continue
        for ven in sorted(vendors):
            for pat in VENDOR_ICD_PATTERNS.get(ven, ()):
                for p in sorted(glob.glob(os.path.join(d, pat + '.json'))):
                    if p not in found:
                        found.append(p)
    return found


def _no_vk_sentinel(work_dir=None):
    if work_dir:
        return os.path.join(os.path.abspath(work_dir), '.no-vk-icd-sentinel.json')
    return '/var/empty/xspe-no-vk-icd.json'


def build_gpu_env_vars(allow_gpu, src_dir=None, work_dir=None, icd_dirs=VULKAN_ICD_DIRS):
    """Build hard GPU isolation env vars for EVERY child process (including CMake configure!).
    - empty allow_gpu (or commit without XSPE_CTIL_GPU_DEVICES support):
        XSPE_CTIL_GPU_BACKENDS=none + VK_DRIVER_FILES/VK_ICD_FILENAMES=<nonexistent sentinel>
        so the Vulkan loader never scans system ICDs or opens /dev/dri!
    - non-empty allow_gpu on a supporting commit:
        XSPE_CTIL_GPU_DEVICES=<csv> + MESA_VK_DEVICE_SELECT=<first>! + vendor-narrowed VK_DRIVER_FILES/VK_ICD_FILENAMES."""
    allowed = parse_allow_gpu_list(allow_gpu)
    no_vk = _no_vk_sentinel(work_dir)
    if not allowed or (src_dir is not None and not tree_supports_gpu_devices(src_dir)):
        return {
            'XSPE_CTIL_GPU_BACKENDS': 'none',
            'VK_DRIVER_FILES': no_vk,
            'VK_ICD_FILENAMES': no_vk,
        }
    env = {
        'XSPE_CTIL_GPU_DEVICES': ','.join(allowed),
        'MESA_VK_DEVICE_SELECT': allowed[0] + '!',
    }
    icds = find_vendor_vulkan_icds(allowed, icd_dirs=icd_dirs)
    if icds:
        joined = os.pathsep.join(icds)
        env['VK_DRIVER_FILES'] = joined
        env['VK_ICD_FILENAMES'] = joined
    else:
        # Fail closed: never leave VK_DRIVER_FILES unset (which would scan all system ICDs!)
        env['VK_DRIVER_FILES'] = no_vk
        env['VK_ICD_FILENAMES'] = no_vk
    return env


def build_cmake_configure_args(src_dir, build_dir, caches_dir, machine, mode, lanes, cfg):
    """Build CMake configure argv identical to other FreeBSD hosts in shared-test.py,
    forcing -DXSPE_CTIL_GPU_BACKENDS=none whenever allow_gpu is empty OR the checked-out commit
    does not yet support XSPE_CTIL_GPU_DEVICES."""
    st = _load_shared_test()
    # DEBUG: then CPMUtil says what it downloads, which swarm_deps.py reads
    cmake_argv = ['cmake', '--log-level=DEBUG', '-S', src_dir, '-B', build_dir]
    cmake_argv += st.cmake_args_for(machine)
    cmake_argv += [
        '-DXSPE_MODE=' + mode,
        '-DXSPE_SEARCH_CACHE=' + os.path.join(caches_dir, 'xspe-search'),
        '-DXSPE_CTIL_CACHE=' + os.path.join(caches_dir, 'xspe-ctil'),
        '-DXSPE_DEPS_CACHE=' + os.path.join(caches_dir, 'xspe-deps'),
        '-DCPM_SOURCE_CACHE=' + os.path.join(caches_dir, 'cpm'),
        '-DXSPE_CTIL_WORKERS=' + str(lanes),
    ]
    cmake_argv += list(cfg.get('cmake_args') or ())
    allowed = parse_allow_gpu_list(cfg.get('allow_gpu'))
    if not allowed:
        cmake_argv.append('-DXSPE_CTIL_GPU_BACKENDS=none')
    elif os.path.isdir(src_dir) and not tree_supports_gpu_devices(src_dir):
        _log('commit does not support XSPE_CTIL_GPU_DEVICES; falling back to -DXSPE_CTIL_GPU_BACKENDS=none')
        cmake_argv.append('-DXSPE_CTIL_GPU_BACKENDS=none')
    else:
        cmake_argv.append('-DXSPE_CTIL_GPU_DEVICES=' + ','.join(allowed))
    return cmake_argv


def map_abort_status(abort_why):
    """Map internal run_monitored_cmd abort reasons onto swarm_proto ALLOWED_RESULT_STATUSES.
    Returns None for 'stopped_now' (caller must not post a result or poison seen-msgs.json)."""
    if abort_why == 'stopped_now':
        return None
    if abort_why == 'task_timeout':
        return 'timeout'
    if abort_why == 'aborted_low_ram':
        return 'aborted_low_ram'
    # 'aborted_disk' too: the board has no word of its own for it, and reads it in the result's first line
    return 'runner_failed'


TASK_HOME = '/tmp/home'               # inside, and new for each step
TASK_DIRS = {
    'HOME': TASK_HOME,
    'XDG_CACHE_HOME': TASK_HOME + '/.cache',
    'XDG_DATA_HOME': TASK_HOME + '/.local/share',
    'XDG_CONFIG_HOME': TASK_HOME + '/.config',
    'XDG_STATE_HOME': TASK_HOME + '/.local/state',
}


def task_env(extra, wall=None):
    """The environment inside the wall, whole: nothing of this program's comes in beside it, nor what language and time zone
    its owner has."""
    env = {k: v for k, v in _load_proto().clean_env(TASK_DIRS).items() if not k.startswith('LC_')}
    if wall:
        env['PATH'] = os.pathsep.join(p for p in env['PATH'].split(os.pathsep) if wall.shows(p))
    env.update(TMPDIR='/tmp', LANG='C.UTF-8', TZ='UTC', GIT_OPTIONAL_LOCKS='0', PYTHONDONTWRITEBYTECODE='1')
    env.update(extra)
    return env


def wrap_with_run_as(cmd, run_as, host_env=None):
    """(argv, environment) to start CMD, which begins with the wall, behind the optional run_as prefix (e.g. lock.sh), which
    stays outside and needs its caller's HOME. CMD's inside has its own environment either way."""
    if not run_as:
        return list(cmd), {}
    src_env = os.environ if host_env is None else host_env
    return list(run_as) + list(cmd), {k: src_env[k] for k in ('HOME', 'CLAUDE_LOCK_DIR', 'XDG_STATE_HOME', 'USER') if k in src_env}


def render_nodes(allow_gpu):
    """The device files of the allowed cards. On FreeBSD swarm-join.sh gave this user the one that it let through."""
    allowed = parse_allow_gpu_list(allow_gpu)
    nodes = []
    for node in sorted(glob.glob('/dev/dri/renderD*')) if allowed else ():
        if sys.platform.startswith('freebsd'):
            if os.stat(node).st_uid == os.getuid():
                nodes.append(node)
            continue
        try:
            dev = '/sys/class/drm/%s/device/' % os.path.basename(node)
            ids = ':'.join(open(dev + f).read().strip()[2:].lower() for f in ('vendor', 'device'))
        except OSError:
            continue
        if ids in allowed:
            nodes.append(node)
    return nodes


def wall_for(cfg):
    """The wall for this worker's tasks, looked at from inside. Raises swarm_wall.NoWall: then no task may run."""
    work, home = cfg['work_dir'], pwd.getpwuid(os.getuid()).pw_dir
    ro, write = [os.path.join(work, 'official')] + cfg['wall_ro'], [os.path.join(work, 'zone')]
    for d in (ro[0], write[0]):
        os.makedirs(d, mode=0o700, exist_ok=True)
    sw = _load_wall()
    size = shutil.disk_usage(work).total / 1024.0 ** 3
    if size > float(cfg['disk_cap_gb']) * 1.1:
        raise sw.NoWall('Tasks could fill a filesystem of %.1f GB, the one of %s, and disk_cap_gb is %g: swarm-join.sh gives the '
                        'worker one of that size' % (size, work, cfg['disk_cap_gb']))
    hide = [cfg['key'], cfg['state_dir'], os.path.join(work, 'logs'), os.path.join(work, 'parked')]
    for n in sorted(os.listdir(home)) if home != '/' and os.path.isdir(home) else ():
        p = os.path.join(home, n)
        if not any(sw.is_under(m, p) for m in ro + write):
            hide.append(p)
    wall = sw.wall_of(ro, write, hide, render_nodes(cfg['allow_gpu']))
    wall.prove()
    return wall


def drop_old_layout(work_dir):
    """Up to 2027-01 tasks wrote in all of the work directory, the clone too: nothing of then is used or kept."""
    for n in ('repo.git', 'src', 'builds', 'caches', 'sandbox-home'):
        p = os.path.join(work_dir, n)
        if os.path.lexists(p):
            _log('deleting %s: tasks of before the wall could write there' % p)
            _load_wall().remove(p)


def job_build_dir(work_dir, job):
    return os.path.join(work_dir, 'zone', 'builds', '%s-%s' % (job['machine'].replace('/', '_'), job['mode']))


def enter_zone(work_dir, job, cfg):
    """Make the folder that tasks write in ready for JOB: main's, or its commit's alone (swarm_wall.Zone). Returns '', or
    why this machine cannot do it."""
    sw = _load_wall()
    repo_git = os.path.join(work_dir, 'official', 'repo.git')

    on_main = _git(['--git-dir', repo_git, 'merge-base', '--is-ancestor', job['sha'], MAIN_REF], work_dir=work_dir).returncode == 0

    def room():
        free = probe_disk_free_gb(work_dir) - float(cfg['disk_floor_gb'])
        return int(min(free, float(cfg['disk_cap_gb']) - used_bytes(work_dir) / 1024.0 ** 3) * 1024 ** 3)

    try:
        sw.Zone(work_dir).enter(job['sha'], on_main, os.path.basename(job_build_dir(work_dir, job)), room)
    except sw.NoRoom as e:
        return str(e)
    except (OSError, subprocess.SubprocessError) as e:
        raise DeferTask('the folder for the task: %s' % e)
    return ''


def deps_for(work_dir, state_dir, src_dir, sha, why_stop, most_gb):
    """The files that the commit's configure downloads (swarm_deps.py), with the checkout's cpmfile.json pointing at them.
    None when the commit pins none."""
    sd = _load_deps()
    repo_git = os.path.join(work_dir, 'official', 'repo.git')
    r = _git(['--git-dir', repo_git, 'show', sha + ':cpmfile.json'], work_dir=work_dir)
    if r.returncode != 0:
        return None
    deps = sd.Deps(os.path.join(work_dir, 'official', 'downloads'), os.path.join(state_dir, 'deps-used.json'), _log,
                   why_stop, int(most_gb * (1 << 30)))
    main = _git(['--git-dir', repo_git, 'show', MAIN_REF + ':cpmfile.json'], work_dir=work_dir)
    if main.returncode == 0:
        deps.take_main(main.stdout)
    text = deps.take_pins(r.stdout)
    path = os.path.join(src_dir, 'cpmfile.json')
    with open(path, encoding='utf-8') as f:
        same = f.read() == text
    if not same:
        with open(path, 'w', encoding='utf-8') as f:
            f.write(text)
    # to git the checkout is the commit still: xspe asks it what of its own work a tree has
    _git(['update-index', '--assume-unchanged', 'cpmfile.json'], cwd=src_dir, work_dir=work_dir)
    deps.fetch_known()
    return deps


def deps_failed(deps):
    return ['download: %s: %s' % (deps.pins[d][0] if d in deps.pins else d, why) for d, why in deps.failed.items()] if deps else []


def read_results(wall, junit_dir, env):
    """{test: (status, seconds, output)} from run-tests.py's JUnit files, which a program inside reads"""
    st, sw = _load_shared_test(), _load_wall()
    rc, out = wall.output([sys.executable, '-I', '-B', sw.INSIDE + '/swarm_wall.py', 'junit', junit_dir], '/', env, 300, TASK_OUTPUT_MOST)
    got = {}
    try:
        for name, status, secs, text in json.loads(out) if rc == 0 else ():
            if name in got:
                status = st.worst(status, got[name][0])
            got[str(name)] = (str(status), float(secs), str(text))
    except (ValueError, TypeError):
        return {}
    return got


def execute_job(job, lease_id, job_id, cfg, profile, state_dir, work_dir, forbidden,
                dry_run=False, stop_event=None, wall=None):
    """Execute one locally-verified JOB using shared-test.py helpers. All that the commit brings runs behind WALL.
    Returns (result_dict, tests_map, fail_lines, refusal_reason_or_empty)."""
    if stop_event is None:
        stop_event = [False]
    sp = _load_proto()
    st = _load_shared_test()
    sw = _load_wall()
    if wall is None and not dry_run:
        raise sw.NoWall('no wall was given')
    t0 = time.monotonic()

    ram = probe_ram()
    rss_history = read_json(os.path.join(state_dir, 'rss-history.json'), {})
    pre_lanes, _pre_b, pre_why = plan_ram_and_lanes(
        ram['avail_gb'], job['machine'], has_kit=False, rss_history=rss_history, cfg=cfg)
    if pre_lanes == 0:
        raise DeferTask(pre_why)

    build_dir = job_build_dir(work_dir, job)
    enforce_disk_budget(work_dir, cfg, active_build=build_dir)

    src_dir, branch_ref, git_err = ensure_official_sha_and_checkout(work_dir, cfg['git_url'], job['sha'])
    if git_err:
        return None, {}, {}, [], git_err

    valid_machines = discover_machines(src_dir)
    if job['machine'] not in valid_machines:
        return None, {}, {}, [], 'unknown_machine_in_commit'

    caches_dir = os.path.join(work_dir, 'zone', 'caches')
    task_dirs = [build_dir] + [os.path.join(caches_dir, sub) for sub in ('xspe-search', 'xspe-ctil', 'xspe-deps', 'cpm', 'ccache')]
    job_env = task_env({
        'CCACHE_DIR': os.path.join(caches_dir, 'ccache'),
        'CCACHE_MAXSIZE': '%gG' % float(cfg.get('ccache_cap_gb', DEFAULT_CCACHE_CAP_GB)),
        **build_gpu_env_vars(cfg.get('allow_gpu'), src_dir=src_dir, work_dir=work_dir),
    }, wall)
    task_dirs += [TASK_DIRS[k] for k in TASK_DIRS]

    raw_cmake_argv = build_cmake_configure_args(
        src_dir, build_dir, caches_dir, job['machine'], job['mode'], pre_lanes, cfg,
    )
    deadline = t0 + float(cfg['task_timeout_sec'])
    logs_dir = os.path.join(work_dir, 'logs')
    os.makedirs(logs_dir, mode=0o700, exist_ok=True)
    tag = 'j%d-%s-%d' % (job_id, job['sha'][:10], int(time.time()))
    cfg_log = os.path.join(logs_dir, '%s-configure.log' % tag)
    run_log = os.path.join(logs_dir, '%s-run.log' % tag)

    if dry_run:
        _log('dry-run: verified job #%d %s (branch %s), machine=%s mode=%s lanes<=%d avail_ram=%.2fGB' % (
            job_id, job['sha'][:12], branch_ref, job['machine'], job['mode'], pre_lanes, ram['avail_gb']))
        return _mk_result(job, lease_id or 'dryrun000', job_id, 'pass', {}, t0, 0, ()), {}, {}, [], ''

    def run_step(argv, log_path):
        """One step of the task, inside: (exit code, peak KB, why it was stopped or '')"""
        cmd, outer_env = wrap_with_run_as(wall.command(argv, src_dir, job_env, make=task_dirs), cfg.get('run_as'))
        rc, rss, why = run_monitored_cmd(cmd, '/', log_path, state_dir, cfg, deadline, stop_event,
                                         extra_env=outer_env, pass_fds=wall.fds)
        if rc == sw.WALL_GONE and not why:
            wall.prove()            # raises when it is gone indeed, and the task did not just end with that number
        peak = max(rss, wall.peak_kb())
        if wall.ran_out(peak) and rc and not why:
            _log('the kernel stopped the task: it wanted more than the %.1f GB of memory that it may have' % (wall.most / 2**30))
            why = 'aborted_low_ram'
        return rc, peak, why

    why = enter_zone(work_dir, job, cfg)
    if why:
        return None, {}, {}, [], why
    try:
        deps = deps_for(work_dir, state_dir, src_dir, job['sha'],
                        lambda: 'the worker stops' if stop_event[0] else 'the time of the task is over' if time.monotonic() > deadline else '',
                        float(cfg.get('download_cap_gb', DEFAULT_DOWNLOAD_CAP_GB)))
    except (ValueError, RecursionError) as e:
        _log('job #%d: its cpmfile.json: %s' % (job_id, e))
        return None, {}, {}, [], 'bad_cpmfile_in_commit'
    if deps:
        raw_cmake_argv.append('-DXSPE_PLAN_SET_URL=' + deps.plan_url())
    peak_rss_kb = 0
    for n in range(CONFIGURE_ROUNDS):
        if os.path.exists(cfg_log):
            os.unlink(cfg_log)
        if deps:
            with _load_deps().Watch(deps, cfg_log) as watch:
                rc, rss, abort_why = run_step(raw_cmake_argv, cfg_log)
                deps.over = abort_why    # then no file is waited for
        else:
            rc, rss, abort_why = run_step(raw_cmake_argv, cfg_log)
        peak_rss_kb = max(peak_rss_kb, rss)
        if abort_why or not deps or not watch.came:
            break
        _log('%d file(s) came while it configured: once more' % watch.came)
    if abort_why:
        mapped = map_abort_status(abort_why)
        if mapped is None:
            return None, {}, {}, [], '__stopped_now__'
        return _mk_result(job, lease_id, job_id, mapped, {}, t0, peak_rss_kb, (cfg_log,)), {}, {}, [abort_why], ''
    if rc != 0:
        err = _first_error_line(cfg_log)
        return (_mk_result(job, lease_id, job_id, 'configure_failed', {}, t0, peak_rss_kb, (cfg_log,)),
                {}, {}, ['configure: ' + (err or 'exit %d' % rc)] + deps_failed(deps), '')

    ct_rc, ct_out = wall.output(['ctest', '--test-dir', build_dir, '--show-only=json-v1'], src_dir, job_env, 300, TASK_OUTPUT_MOST)
    if ct_rc != 0:
        return (_mk_result(job, lease_id, job_id, 'configure_failed', {}, t0, peak_rss_kb, (cfg_log,)),
                {}, {}, ['ctest: failed to list tests'], '')
    try:
        show_only = json.loads(ct_out)
    except ValueError:
        return (_mk_result(job, lease_id, job_id, 'configure_failed', {}, t0, peak_rss_kb, (cfg_log,)),
                {}, {}, ['ctest: invalid JSON'], '')

    props = st.props_of(show_only)
    notrun_reasons = {}
    matched, missing = sp.pick_tests(job['tests_kind'], job['tests'], props)
    notrun_reasons.update((n, 'unregistered') for n in missing)

    if not matched and not notrun_reasons:
        return (_mk_result(job, lease_id, job_id, 'runner_failed', {}, t0, peak_rss_kb, (cfg_log,)),
                {}, {}, ['no_matching_tests'], '')

    units = st.group_units(props, matched, gate=('xspe_ctest_scope',)) if matched else []

    kits = set()
    if units:
        nq_rc, nq_out = wall.output(['ninja', '-C', build_dir, '-t', 'query', 'kit'], src_dir, job_env, 300, TASK_OUTPUT_MOST)
        if nq_rc == 0:
            kits = st.kit_tests(show_only.get('tests', []), nq_out.decode('utf-8', 'replace'))

    kit_mem_cfg = float((cfg.get('kit_mem_gb') or {}).get(job['machine'], cfg['kit_default_gb']))
    for u in units:
        if kits.intersection(u.names):
            u.mem = kit_mem_cfg

    allow_gpu = bool(parse_allow_gpu_list(cfg.get('allow_gpu'))) and bool(profile.get('vulkan')) and tree_supports_gpu_devices(src_dir)
    ram = probe_ram()
    host_view = {
        'name': cfg['worker_id'],
        'gpu': allow_gpu,
        'speed': 1.0,
        'registered': set(props),
        'mem': ram['avail_gb'],
    }
    allowed_units = []
    for u in units:
        why = st.capable(u, host_view, int(cfg['timeout_sec']))
        if why:
            low = why.lower()
            reason = 'needs_gpu' if ('gpu' in low or 'run_serial' in low) else (
                'too_big' if 'kit' in low else ('too_long' if ('timeout' in low or 'longest' in low) else 'excluded')
            )
            for n in u.selected:
                notrun_reasons[n] = reason
            continue
        if not allow_gpu and any(_is_gpu_or_serial_test(n, props[n]) for n in u.names):
            for n in u.selected:
                notrun_reasons[n] = 'needs_gpu'
            continue
        allowed_units.append(u)

    if not allowed_units:
        # No runnable tests -> NEVER false-green; report every excluded test with its reason and runner_failed
        nr_map = {n: ('notrun', 0.0) for n in sorted(notrun_reasons)}
        trunc = max(0, len(nr_map) - sp.MAX_RESULT_TESTS)
        res = _mk_result(job, lease_id, job_id, 'runner_failed',
                         {n: ('notrun', 0.0, '') for n in nr_map}, t0, peak_rss_kb, (cfg_log,),
                         truncated_count=trunc)
        return res, nr_map, notrun_reasons, ['all_requested_tests_excluded'], ''

    has_kit = any(u.mem > 0.0 for u in allowed_units)
    ram = probe_ram()
    lanes, _budget, ram_why = plan_ram_and_lanes(
        ram['avail_gb'], job['machine'], has_kit=has_kit, rss_history=rss_history, cfg=cfg)
    if lanes == 0:
        raise DeferTask(ram_why)

    allowed_names = []
    seen_names = set()
    for u in allowed_units:
        for n in u.names:
            if n not in seen_names:
                seen_names.add(n)
                allowed_names.append(n)

    run_tests_py = os.path.join(src_dir, 'tools', 'ci', 'run-tests.py')
    if not os.path.isfile(run_tests_py):
        return None, {}, {}, [], 'missing_run_tests_py'

    junit_dir = os.path.join(build_dir, 'Testing', 'run-tests')
    raw_rt_argv = [
        '/bin/sh', '-c', 'rm -rf "$0"; exec "$@"', junit_dir,
        sys.executable, run_tests_py,
        '--build', build_dir,
        '--timeout', str(int(cfg['timeout_sec'])),
        '-j', str(lanes),
    ] + allowed_names
    rc, run_rss, abort_why = run_step(raw_rt_argv, run_log)
    peak_rss_kb = max(peak_rss_kb, run_rss)
    record_peak_rss(state_dir, job['machine'], has_kit, peak_rss_kb)

    if abort_why:
        mapped = map_abort_status(abort_why)
        if mapped is None:
            return None, {}, {}, [], '__stopped_now__'
        return _mk_result(job, lease_id, job_id, mapped, {}, t0, peak_rss_kb, (cfg_log, run_log)), {}, {}, [abort_why], ''

    # Only what was asked for: the name of any other would be a text of the task's own in the public answer
    got = read_results(wall, junit_dir, job_env)
    asked = {n for u in allowed_units for n in u.selected}
    if set(got) - asked:
        _log('job #%d: %d test(s) that nobody asked for are not in the result' % (job_id, len(set(got) - asked)))
    got = {n: v for n, v in got.items() if n in asked}

    if not got:
        # 0 tests actually ran -> NEVER report pass even if rc == 0!
        nr_map = {n: ('notrun', 0.0) for n in sorted(notrun_reasons)}
        trunc = max(0, len(nr_map) - sp.MAX_RESULT_TESTS)
        errs = ['run-tests: ' + (_first_error_line(run_log) or ('no junit results (exit %d)' % rc))]
        return (_mk_result(job, lease_id, job_id, 'runner_failed',
                           {n: ('notrun', 0.0, '') for n in nr_map}, t0, peak_rss_kb, (cfg_log, run_log),
                           truncated_count=trunc),
                nr_map, notrun_reasons, errs, '')

    # Any scheduled selected test missing from JUnit is reported as notrun
    for u in allowed_units:
        for n in u.selected:
            if n not in got and n not in notrun_reasons:
                notrun_reasons[n] = 'missing_junit'

    merged_got = dict(got)
    for n, rsn in notrun_reasons.items():
        if n not in merged_got:
            merged_got[n] = ('notrun', 0.0, rsn)

    tests_map = {n: (v[0], v[1]) for n, v in merged_got.items()}
    trunc_count = max(0, len(tests_map) - sp.MAX_RESULT_TESTS)

    fail_lines = []
    for name in sorted(merged_got):
        stt, _secs, out = merged_got[name]
        if stt in ('fail', 'timeout'):
            first = sp.sanitize_line(out, forbidden=forbidden, max_len=120)
            fail_lines.append('%s (%s): %s' % (name, stt, first or stt))

    any_fail = any(merged_got[n][0] in ('fail', 'timeout') for n in merged_got)
    any_notrun = any(merged_got[n][0] == 'notrun' for n in merged_got)
    if any_fail or rc != 0:
        overall = 'fail'
    elif any_notrun or trunc_count > 0:
        overall = 'partial'
    else:
        overall = 'pass'

    try:
        enforce_disk_budget(work_dir, cfg, active_build=build_dir)
    except DeferTask:
        pass

    return (_mk_result(job, lease_id, job_id, overall, merged_got, t0, peak_rss_kb, (cfg_log, run_log),
                       truncated_count=trunc_count),
            tests_map, notrun_reasons, fail_lines, '')


def _mk_result(job, lease_id, job_id, status, got, t0, peak_rss_kb, log_paths, truncated_count=0):
    passed = sum(1 for v in got.values() if v[0] == 'pass')
    failed = sum(1 for v in got.values() if v[0] in ('fail', 'timeout'))
    skipped = sum(1 for v in got.values() if v[0] == 'skipped')
    notrun = sum(1 for v in got.values() if v[0] == 'notrun')
    return {
        'lease_id': lease_id,
        'job_id': job_id,
        'job_msg': job['msg_id'],
        'sha': job['sha'],
        'status': status,
        'total': len(got),
        'passed': passed,
        'failed': failed,
        'skipped': skipped,
        'notrun': notrun,
        'truncated_count': int(truncated_count),
        'elapsed_s': round(time.monotonic() - t0, 2),
        'peak_rss_mb': int(round(peak_rss_kb / 1024.0)),
        'log_sha256': _sha256_files(log_paths),
    }


# ---------------------------------------------------------------- Subcommands (--probe, --setup, --stop, --sign-*)

def cmd_probe(args):
    sp = _load_proto()
    pubkey = ''
    key_path = args.key
    if not key_path and args.state_dir:
        cand = os.path.join(os.path.abspath(args.state_dir), 'worker_ed25519')
        if os.path.isfile(cand):
            key_path = cand
    if key_path and os.path.isfile(key_path + '.pub'):
        pubkey = sp.normalize_pubkey(open(key_path + '.pub', 'r', encoding='utf-8').read().strip())

    prof = collect_probe_profile(
        worker_id=args.worker_id or 'worker',
        work_dir=args.work_dir,
        disk_cap_gb=args.disk_cap_gb if args.disk_cap_gb is not None else DEFAULT_DISK_CAP_GB,
        ram_reserve_gb=args.ram_reserve_gb,
        disk_floor_gb=args.disk_floor_gb if args.disk_floor_gb is not None else DEFAULT_DISK_FLOOR_GB,
        allow_gpu=args.allow_gpu or (),
        quiet_utc=args.quiet_utc or 'none',
        pubkey=pubkey,
        src_dir=args.src,
        build_dir=args.build,
        no_bench=bool(args.no_bench),
        force_bench=bool(args.force_bench),
    )

    if args.sign or args.register:
        if not key_path:
            raise Refused('--sign / --register requires --key PRIVKEY')
        if not pubkey:
            raise Refused('public key %s.pub not found' % key_path)
        forbidden = sp.build_forbidden_literals(paths=(args.work_dir, args.src, args.build, HERE))
        armored, _mid = sp.build_signed_join(prof, key_path, forbidden=forbidden)
        if args.register:
            if not args.board:
                raise Refused('--register requires --board URL')
            code, resp = board_post_signed(args.board, '/api/v1/join', armored)
            print(json.dumps({'http': code, 'response': resp}, indent=2, sort_keys=True))
            return 0 if code in (200, 201) else 1
        sys.stdout.write(armored)
        return 0

    if args.json:
        print(json.dumps(prof, indent=2, sort_keys=True))
        return 0

    print('Swarm worker probe (%s):' % prof['worker'])
    print('  OS:          %s %s (%s)' % (prof['os'], prof['os_ver'], prof['arch']))
    print('  CPU:         %s' % prof['cpu'])
    print('  ISA:         %s' % (', '.join(prof['isa']) if prof['isa'] else 'none'))
    print('  Cores:       %d physical / %d logical' % (prof['cores'], prof['threads']))
    arc_note = ' (incl. %.2f GB ZFS ARC reclaimable)' % prof['arc_reclaim_gb'] if prof['arc_reclaim_gb'] > 0 else ''
    print('  RAM:         %.2f GB total, %.2f GB available%s, %.2f GB swap' % (
        prof['ram_gb'], prof['avail_ram_gb'], arc_note, prof['swap_gb']))
    print('  Disk:        %.2f GB free, %.2f GB offered (cap %.1f GB, floor %.1f GB)' % (
        prof['disk_free_gb'], prof['disk_gb'], prof['defaults']['disk_cap_gb'], prof['defaults']['disk_floor_gb']))
    print('  GPUs (PCI):  %s' % (', '.join(prof['gpus']) if prof['gpus'] else 'none'))
    print('  Vulkan/GPU:  %s (%s)' % ('yes' if prof['vulkan'] else 'no', prof['vulkan_note']))
    print('  Quiet UTC:   %s' % prof['quiet_utc'])
    ag = ','.join(prof['defaults']['allow_gpu']) if prof['defaults']['allow_gpu'] else 'none'
    print('  Defaults:    ram_reserve=%.1f GB, disk_cap=%.1f GB, disk_floor=%.1f GB, allow_gpu=%s' % (
        prof['defaults']['ram_reserve_gb'], prof['defaults']['disk_cap_gb'],
        prof['defaults']['disk_floor_gb'], ag))
    if prof['probe_tests']:
        print('  Bench tests: %s (%s)' % (
            ', '.join('%s=%.2fs' % (k, v) for k, v in sorted(prof['probe_tests'].items())),
            prof['bench_note'] or ('from %d tests' % len(prof['probe_tests'])),
        ))
    elif prof.get('bench_note'):
        print('  Bench tests: %s' % prof['bench_note'])
    return 0


def cmd_setup(args):
    sp = _load_proto()
    state_dir = os.path.abspath(args.state_dir)
    work_dir = os.path.abspath(args.work_dir)
    key_path = os.path.abspath(args.key or os.path.join(state_dir, 'worker_ed25519'))
    pub_path = key_path + '.pub'

    if os.path.exists(key_path) or os.path.exists(pub_path):
        raise Refused('signing key already exists at %s (refusing to overwrite)' % key_path)

    os.makedirs(state_dir, mode=0o700, exist_ok=True)
    os.chmod(state_dir, 0o700)
    os.makedirs(work_dir, mode=0o700, exist_ok=True)
    os.chmod(work_dir, 0o700)
    os.makedirs(os.path.dirname(key_path), mode=0o700, exist_ok=True)

    wid = args.worker_id or 'worker'
    r = subprocess.run(
        ['ssh-keygen', '-t', 'ed25519', '-N', '', '-C', 'xspe-swarm-%s' % wid, '-f', key_path],
        capture_output=True, text=True, env=sp.clean_env(), timeout=30,
    )
    if r.returncode != 0:
        raise Refused('ssh-keygen failed: %s' % r.stderr.strip())
    os.chmod(key_path, 0o600)
    os.chmod(pub_path, 0o644)

    pub = sp.normalize_pubkey(open(pub_path, 'r', encoding='utf-8').read().strip())
    fp = sp.pubkey_fingerprint(pub)
    print('Worker Ed25519 keypair generated:')
    print('  private key (0600, stays local): %s' % key_path)
    print('  fingerprint:                     %s' % fp)
    print('  public key:                      %s' % pub)
    print('')
    print('Next steps:')
    print('  1. Run `lock.py join --probe --register --board <URL> --key %s --worker-id %s` to submit a signed join.' % (key_path, wid))
    print('  2. Put trusted job signers in read-only <config-dir>/allowed_signers (owned by root, mode 0644).')
    print('  3. Ensure agent-tools directory and scripts are owned by root and read-only to the worker user.')
    return 0


def cmd_stop(args):
    state_dir = os.path.abspath(args.state_dir)
    os.makedirs(state_dir, mode=0o700, exist_ok=True)
    stop_path = os.path.join(state_dir, 'stop')
    with open(stop_path, 'w', encoding='utf-8') as f:
        f.write('%d\n' % int(time.time()))
    if not args.now:
        print('lock.py join: graceful stop requested (%s)' % stop_path)
        return 0

    signalled = []
    active = read_json(os.path.join(state_dir, 'active.json'), {})
    active_pgid = active.get('pgid')
    if isinstance(active_pgid, int) and active_pgid > 1:
        try:
            os.killpg(active_pgid, signal.SIGTERM)
            signalled.append('child pgid %d' % active_pgid)
        except OSError:
            pass
    pid_path = os.path.join(state_dir, 'worker.pid')
    if os.path.isfile(pid_path):
        try:
            wpid = int(open(pid_path, 'r', encoding='utf-8').read().strip())
            if wpid > 1:
                try:
                    wpgid = os.getpgid(wpid)
                    if wpgid == wpid:
                        os.killpg(wpgid, signal.SIGTERM)
                    else:
                        os.kill(wpid, signal.SIGTERM)
                    signalled.append('worker pid %d' % wpid)
                except OSError:
                    pass
        except (OSError, ValueError):
            pass
    print('lock.py join: immediate stop (%s)' % (', '.join(signalled) if signalled else 'sentinel written'))
    return 0


def cmd_sign_admin(args):
    sp = _load_proto()
    if not args.key:
        raise Refused('--sign-admin requires --key OWNER_PRIVKEY')
    if not args.action:
        raise Refused('--sign-admin requires --action approve|revoke|canary')
    pub = args.target_pubkey or ''
    if not pub and args.target_pubkey_file:
        pub = open(args.target_pubkey_file, 'r', encoding='utf-8').read().strip()
    armored, _mid = sp.build_signed_admin(
        args.action, args.key,
        target_fp=args.target_fp or '',
        target_pubkey=pub,
        principal=args.principal or '',
        owner=args.owner or '',
        roles=args.roles or '',
        job_id=args.job_id or 0,
        expected=args.expected or '',
        reason=args.reason or '',
    )
    if args.board:
        fp = args.target_fp or (pub and sp.pubkey_fingerprint(sp.normalize_pubkey(pub)))
        code, resp = board_post_signed(args.board, '/api/v1/admin', armored)
        said, good = {'http': code, 'response': resp}, code in (200, 201)
        # A revoked key that the board does not know may still be in some machine's allowed_signers
        if args.action == 'revoke' or (good and args.action == 'approve'):
            lcode, said['list'] = change_revoked(args.board, args.key, fp, args.action == 'revoke')
            good = lcode == 200 and (good or resp.get('error') == 'unknown_key')
        if args.workers and good and args.action == 'approve' and 'run' in args.roles.split(','):
            note_worker(args.workers, args.principal, args.owner, pub)
            said['noted_in'] = args.workers
        print(json.dumps(said, indent=2, sort_keys=True))
        return 0 if good else 1
    sys.stdout.write(armored)
    return 0


def change_revoked(board_url, key_path, fp, revoke):
    """Sign the board's list of revoked keys anew with FP in it, or without, for every worker to read: (HTTP code, answer)"""
    sp = _load_proto()
    code, data = board_get_json(board_url, '/api/v1/revoked')
    if code != 200:
        return code, data
    fps, ts = set(), 0
    if data.get('raw_signed'):
        with open(key_path + '.pub', encoding='utf-8') as f:
            pub = sp.normalize_pubkey(f.read().strip())
        try:
            old = sp.parse_and_verify(data['raw_signed'], 'REVOKED', pubkeys=[('owner', pub)], check_ts=False)['parsed']
        except sp.ProtoError as e:
            return 0, {'error': 'the list on the board is not signed by this key, so it was left as it is: %s' % e.detail}
        fps, ts = set(old['revoked']), old['ts']
    new = fps | {fp} if revoke else fps - {fp}
    if new == fps and ts:        # without a list on the board nothing counts: the first one is signed also when it is empty
        return 200, {'revoked': len(fps), 'changed': False}
    return board_post_signed(board_url, '/api/v1/revoked', sp.build_signed_revoked(new, key_path, now=max(int(time.time()), ts + 1))[0])


def cmd_sign_job(args):
    sp = _load_proto()
    if not args.key:
        raise Refused('--sign-job requires --key PRIVKEY')
    tokens = list(args.job_cmd or ())
    if tokens and tokens[0] == '--':
        tokens = tokens[1:]
    if len(tokens) != 5 or tokens[0] != 'run':
        raise Refused('--sign-job expects: -- run <40-hex-sha> <machine> <hle|mle|lle> <tests>, and <tests> is names with commas, or patterns with * and ?')
    _, sha, machine, mode, tests = tokens
    armored, _mid = sp.build_signed_job(
        sha, machine, mode, args.tests_kind or ('glob' if re.search('[*?]', tests) else 'names'), tests, args.key,
        requires=args.requires or 'none', worker=args.worker or 'any', ttl_sec=args.ttl_sec,
    )
    if args.board:
        code, resp = board_post_signed(args.board, '/api/v1/jobs', armored)
        print(json.dumps({'http': code, 'response': resp}, indent=2, sort_keys=True))
        return 0 if code in (200, 201) else 1
    sys.stdout.write(armored)
    return 0


def cmd_status(args):
    if not args.board:
        raise Refused('--status requires --board URL')
    validate_board_url(args.board)
    code, data = board_get_json(args.board, '/api/v1/status')
    if code != 200:
        sys.stderr.write('lock.py join: status failed (%d: %s)\n' % (code, data.get('error', '')))
        return 1
    if args.json:
        print(json.dumps(data, indent=2, sort_keys=True))
        return 0
    machines = data.get('machines') or []
    jobs = data.get('jobs') or []
    disputes = data.get('disputes') or []
    print('Swarm board status (%d machine(s), %d job(s), %d dispute(s)):' % (
        len(machines), len(jobs), len(disputes),
    ))
    for m in machines:
        name = m.get('name') or m.get('principal') or '?'
        state = m.get('state') or m.get('status') or '?'
        print('  machine %-16s state=%-10s speed=%.2f' % (name, state, float(m.get('speed', 1.0))))
    for j in jobs[:20]:
        print('  job #%-5s %-12s %s/%s state=%-14s trust=%s' % (
            j.get('job_id', '?'), str(j.get('sha', ''))[:10],
            j.get('machine', '?'), j.get('mode', '?'), j.get('state', '?'), j.get('trust_state', '?'),
        ))
        if j.get('trust_state') == 'verified_same_owner':
            print('       ' + _load_proto().SAME_OWNER)
    for d in disputes[:10]:
        print('  DISPUTE job #%s (%s) results=%d' % (
            d.get('job_id', '?'), d.get('state', '?'), len(d.get('results') or ()),
        ))
    return 0


# ---------------------------------------------------------------- What a result is worth

def read_workers(path):
    """{fingerprint: (name, owner, key)} of PATH: a line NAME OWNER ssh-ed25519 KEY for each machine that was approved"""
    sp = _load_proto()
    out = {}
    with open(path, encoding='utf-8') as f:
        for n, line in enumerate(f, 1):
            part = line.split()
            if not part or part[0].startswith('#'):
                continue
            if len(part) < 4 or not (sp.ID_RE.match(part[0]) and sp.ID_RE.match(part[1])):
                raise Refused('%s:%d: not NAME OWNER ssh-ed25519 KEY' % (path, n))
            pub = sp.normalize_pubkey(' '.join(part[2:4]))
            out[sp.pubkey_fingerprint(pub)] = (part[0], part[1], pub)
    return out


def note_worker(path, name, owner, pub):
    """Put an approved machine in PATH, for --check-results"""
    sp = _load_proto()
    new = sp.pubkey_fingerprint(sp.normalize_pubkey(pub))
    have = read_workers(path) if os.path.exists(path) else {}
    have[new] = (name, owner, sp.normalize_pubkey(pub))
    with open(path + '.new', 'w', encoding='utf-8') as f:
        f.write('# The machines that were approved: NAME OWNER KEY. lock.py join --check-results reads it\n'
                + ''.join('%s %s %s\n' % k for k in sorted(have.values())))
    os.replace(path + '.new', path)


def check_results(job, sha, workers, revoked):
    """What the signed texts of JOB (one of the board's status of SHA) prove, whatever the board says of them: (the status
    that machines of two owners agree on, or '' when it is a notice and no more; what it was; lines that say why)."""
    sp = _load_proto()
    _payload, f, _sig, job_msg, _raw = sp.extract_envelope(str(job.get('signed', '')), 'JOB')
    what = ascii('%s %s %s' % (f.get('machine'), f.get('mode'), f.get('tests')))[1:-1]
    if f.get('sha') != sha:
        return '', what, ['the task is of another commit']
    said, lines = {}, []
    for res in job.get('results') or ():
        try:
            got = sp.parse_and_verify(str(res.get('signed', '')), 'RESULT', pubkeys=[(name, pub) for name, _o, pub in workers.values()],
                                      check_ts=False)
        except sp.ProtoError as e:
            lines.append('a result that counts for nothing: %s' % ('its key is not in the list' if e.code == 'untrusted_signer' else e.code))
            continue
        name, owner, _pub = workers[got['fp']]
        p = got['parsed']
        if got['fp'] in revoked:
            lines.append('%s: its key is revoked' % name)
        elif p['job_msg'] != job_msg or p['sha'] != sha:
            lines.append('%s: a result of another task' % name)
        else:
            lines.append('%s, of %s: %s, %d of %d pass, %d fail, %d skipped, %d not run' % (
                name, owner, p['status'], p['passed'], p['total'], p['failed'], p['skipped'], p['notrun'] + p['truncated_count']))
            tests = tuple(sorted((n, t[0]) for n, t in p['tests'].items()))
            said.setdefault((p['status'], p['total'], p['passed'], p['failed'], p['skipped'], p['notrun'], p['truncated_count'], tests), {})[got['fp']] = owner
    if len(said) > 1:
        lines.append('they do not say the same')
    elif len(set(next(iter(said.values()), {}).values())) < 2:
        lines.append('no machines of two owners' + (' (%s)' % sp.SAME_OWNER if said and len(next(iter(said.values()))) > 1 else ''))
    else:
        return next(iter(said))[0], what, lines
    return '', what, lines


def cmd_check_results(args):
    """0 when each task that the board has of the commit was passed by machines of two owners; the signatures say so. How many
    tasks it has is the board's own word, and the newest are all that it sends: with one missing nothing is decided."""
    sp = _load_proto()
    if not (args.board and args.workers):
        raise Refused('--check-results SHA requires --board URL and --workers FILE (a line NAME OWNER ssh-ed25519 KEY for each approved machine)')
    workers = read_workers(args.workers)
    owner = args.owner_signers or os.path.join(HERE, 'swarm-owner')
    code, data = board_get_json(args.board, '/api/v1/revoked')
    if code != 200 or not data.get('raw_signed'):
        raise Refused('the board gives no signed list of revoked keys (%d %s): nothing it has can count' % (code, data.get('error', '')))
    gone = sp.parse_and_verify(data['raw_signed'], 'REVOKED', allowed_signers=owner, check_ts=False)['parsed']
    code, data = board_get_json(args.board, '/api/v1/status?sha=' + args.check_results, 32 << 20)
    if code != 200:
        raise Refused('the board does not answer: %d %s' % (code, data.get('error', '')))
    print('%s, with the keys of %s and the list of revoked ones of %s:' % (
        args.check_results, args.workers, time.strftime('%Y-%m-%d %H:%M UTC', time.gmtime(gone['ts']))))
    jobs, count = data.get('jobs') or [], data.get('jobs_in_all')
    good = bool(jobs)
    for job in jobs:
        try:
            status, what, lines = check_results(job, args.check_results, workers, set(gone['revoked']))
        except sp.ProtoError as e:
            status, what, lines = '', 'a task', ['its signed text cannot be read: %s' % e.code]
        good = good and status == 'pass'
        print('%s  %s' % ('CHECKED ' + status if status else 'NOTICE ', what))
        for line in lines:
            print('    ' + line)
    print('The board says that it has %s of this commit; %d judged here.' % (
        '%d task(s)' % count if isinstance(count, int) else 'an unknown number of tasks', len(jobs)))
    if count != len(jobs):
        print('Tasks are missing, and one of them may have failed: nothing is decided.')
        return 1
    print('Each of these passed on machines of two owners.' if good else 'This does not say that the commit is good%s.' % (
        '' if jobs else ': the board has no task of it'))
    return 0 if good else 1


# ---------------------------------------------------------------- Config & main worker loop

def load_config(args):
    sp = _load_proto()
    default_cfg_dir = '/usr/local/etc/xspe-join' if sys.platform.startswith('freebsd') else os.path.expanduser('~/.config/xspe-join')
    config_dir = os.path.abspath(args.config_dir or default_cfg_dir)
    config_path = os.path.abspath(args.config) if args.config else os.path.join(config_dir, 'config.json')

    cfg = {
        'board_url': '',
        'repo': 'scarletnx/xspe',
        'git_url': '',
        'worker_id': 'worker',
        'owner': '',
        'work_dir': os.path.expanduser('~/.cache/xspe-join'),
        'state_dir': os.path.expanduser('~/.local/state/xspe-join'),
        'allowed_signers': os.path.join(config_dir, 'allowed_signers'),
        'owner_signers': '',
        'key': '',
        'disk_cap_gb': DEFAULT_DISK_CAP_GB,
        'disk_floor_gb': DEFAULT_DISK_FLOOR_GB,
        'ccache_cap_gb': DEFAULT_CCACHE_CAP_GB,
        'download_cap_gb': DEFAULT_DOWNLOAD_CAP_GB,
        'search_cache_cap_gb': DEFAULT_SEARCH_CACHE_CAP_GB,
        'ctil_cache_cap_gb': DEFAULT_CTIL_CACHE_CAP_GB,
        'ram_reserve_gb': None,
        'ram_abort_gb': None,
        'kit_default_gb': DEFAULT_KIT_GB,
        'lane_default_gb': DEFAULT_LANE_GB,
        'kit_mem_gb': {},
        'max_cpus': 0,
        'poll_sec': DEFAULT_POLL_SEC,
        'timeout_sec': DEFAULT_TEST_TIMEOUT_SEC,
        'task_timeout_sec': DEFAULT_TASK_TIMEOUT_SEC,
        'allow_gpu': [],
        'quiet_utc': 'none',
        'cmake_args': [],
        'run_as': [],
        'wall_ro': [],
    }

    has_config = os.path.exists(config_path)
    if args.config and not has_config:
        raise Refused('config file not found: %s' % config_path)
    if has_config:
        try:
            user_cfg = json.load(open(config_path, 'r', encoding='utf-8'))
        except (OSError, ValueError) as e:
            raise Refused('invalid config.json: %s' % e)
        if not isinstance(user_cfg, dict):
            raise Refused('config.json must be a JSON object')
        unknown = sorted(set(user_cfg) - CONFIG_KEYS)
        if unknown:
            raise Refused('unknown config.json key(s): %s' % ', '.join(unknown))
        cfg.update(user_cfg)

    for k, v in (
        ('board_url', args.board),
        ('repo', args.repo),
        ('git_url', args.git_url),
        ('worker_id', args.worker_id),
        ('owner', args.owner),
        ('work_dir', args.work_dir),
        ('state_dir', args.state_dir),
        ('allowed_signers', args.allowed_signers),
        ('owner_signers', args.owner_signers),
        ('key', args.key),
        ('disk_cap_gb', args.disk_cap_gb),
        ('disk_floor_gb', args.disk_floor_gb),
        ('ram_reserve_gb', args.ram_reserve_gb),
        ('ram_abort_gb', args.ram_abort_gb),
        ('max_cpus', args.max_cpus),
        ('poll_sec', args.poll_sec),
        ('timeout_sec', args.timeout_sec),
        ('task_timeout_sec', args.task_timeout_sec),
        ('quiet_utc', args.quiet_utc),
    ):
        if v is not None:
            cfg[k] = v
    if args.allow_gpu is not None:
        cfg['allow_gpu'] = parse_allow_gpu_list(args.allow_gpu)
    else:
        cfg['allow_gpu'] = parse_allow_gpu_list(cfg.get('allow_gpu'))

    if not cfg['board_url']:
        raise Refused('--board URL is required (or set "board_url" in config.json)')
    cfg['board_url'] = validate_board_url(cfg['board_url'])
    if not cfg['git_url']:
        cfg['git_url'] = 'https://github.com/%s.git' % cfg['repo']
    if not sp.ID_RE.match(str(cfg['worker_id'])) or cfg['worker_id'] == 'any':
        raise Refused('invalid worker_id: %s' % cfg['worker_id'])
    if not sp.QUIET_UTC_RE.match(str(cfg['quiet_utc'])):
        raise Refused('invalid quiet_utc: %s' % cfg['quiet_utc'])
    if not isinstance(cfg['cmake_args'], list) or any(
            not isinstance(x, str) or not x or '\x00' in x for x in cfg['cmake_args']):
        raise Refused('config.json cmake_args must be a list of non-empty strings')
    if not isinstance(cfg['run_as'], list) or any(
            not isinstance(x, str) or not x or '\x00' in x for x in cfg['run_as']):
        raise Refused('config.json run_as must be a list of non-empty strings')
    if not isinstance(cfg['wall_ro'], list) or any(
            not isinstance(x, str) or not os.path.isabs(x) or os.path.realpath(x) != x for x in cfg['wall_ro']):
        raise Refused('config.json wall_ro must be a list of full paths without links: folders that tasks may read beside the system\'s')

    if cfg['ram_reserve_gb'] is None or cfg['ram_abort_gb'] is None:
        ram0 = probe_ram()
        def_res, def_ab = default_ram_thresholds(ram0['total_gb'], ram0['swap_gb'])
        if cfg['ram_reserve_gb'] is None:
            cfg['ram_reserve_gb'] = def_res
        if cfg['ram_abort_gb'] is None:
            cfg['ram_abort_gb'] = def_ab
    cfg['work_dir'] = os.path.abspath(os.path.expanduser(str(cfg['work_dir'])))
    cfg['state_dir'] = os.path.abspath(os.path.expanduser(str(cfg['state_dir'])))
    cfg['allowed_signers'] = os.path.abspath(os.path.expanduser(str(cfg['allowed_signers'])))
    cfg['owner_signers'] = os.path.abspath(os.path.expanduser(str(
        cfg['owner_signers'] or os.path.join(os.path.dirname(cfg['allowed_signers']), 'owner_signers'))))
    if not cfg['key']:
        cfg['key'] = os.path.join(cfg['state_dir'], 'worker_ed25519')
    else:
        cfg['key'] = os.path.abspath(os.path.expanduser(str(cfg['key'])))
    return cfg, (config_path if has_config else None)


def _prune_seen_msgs(seen_msgs, now):
    return {k: v for k, v in seen_msgs.items() if int(v.get('exp', 0)) >= now}


def _pending_results_dir(state_dir):
    d = os.path.join(state_dir, 'pending-results')
    os.makedirs(d, mode=0o700, exist_ok=True)
    return d


def flush_pending_results(state_dir, board_url, seen_msgs, seen_path):
    """Retry any signed results persisted before an earlier network/5xx POST failure."""
    pdir = _pending_results_dir(state_dir)
    for p in sorted(glob.glob(os.path.join(pdir, '*.json'))):
        rec = read_json(p, None)
        if not isinstance(rec, dict) or not rec.get('signed'):
            try:
                os.unlink(p)
            except OSError:
                pass
            continue
        rcode, rresp = board_post_signed(board_url, '/api/v1/results', rec['signed'])
        if rcode in (200, 201):
            if rec.get('msg_id') and rec.get('mark_seen', True):
                seen_msgs[rec['msg_id']] = {'exp': int(rec.get('exp', 0)), 'status': rec.get('status', 'done')}
                atomic_write_json(seen_path, seen_msgs)
            try:
                os.unlink(p)
            except OSError:
                pass
        elif rcode in (400, 403, 404, 409):
            # Terminal board refusal (e.g. lease already expired/closed); drop retry file
            _log('dropping pending result %s after terminal HTTP %d (%s)' % (
                os.path.basename(p), rcode, rresp.get('error', '')))
            try:
                os.unlink(p)
            except OSError:
                pass
        else:
            _log('retrying pending result %s later (HTTP %d)' % (os.path.basename(p), rcode))


def run_worker(args):
    sp = _load_proto()
    check_not_root()
    cfg, config_path = load_config(args)
    check_trust_and_code_readonly(cfg['allowed_signers'], cfg['owner_signers'], config_path=config_path)
    if not args.dry_run or os.path.exists(cfg['key']):
        sp.check_secret_file_0600(cfg['key'], 'signing key')

    state_dir = cfg['state_dir']
    work_dir = cfg['work_dir']
    os.makedirs(state_dir, mode=0o700, exist_ok=True)
    os.makedirs(work_dir, mode=0o700, exist_ok=True)

    lock_fd = acquire_worker_lock(state_dir)
    wall = None
    if not args.dry_run:
        drop_old_layout(work_dir)
        try:
            wall = wall_for(cfg)
        except _load_wall().NoWall as e:
            raise Refused('no task runs on this machine without the wall around it. %s' % e)
    pid_path = os.path.join(state_dir, 'worker.pid')
    stop_path = os.path.join(state_dir, 'stop')
    stop_event = [False]

    def _on_sigterm(_signum, _frame):
        stop_event[0] = True

    signal.signal(signal.SIGTERM, _on_sigterm)
    signal.signal(signal.SIGINT, _on_sigterm)
    try:
        os.nice(20)
    except OSError:
        pass

    profile = collect_probe_profile(
        worker_id=cfg['worker_id'], work_dir=work_dir,
        disk_cap_gb=cfg['disk_cap_gb'], ram_reserve_gb=cfg['ram_reserve_gb'],
        disk_floor_gb=cfg['disk_floor_gb'], allow_gpu=cfg['allow_gpu'],
        quiet_utc=cfg['quiet_utc'], no_bench=True,
    )
    _log('started worker=%s os=%s/%s isa=%s cores=%d/%d ram=%.1f/%.1fGB gpus=%s allow_gpu=%s reserve=%.1fGB disk_cap=%.1fGB' % (
        cfg['worker_id'], profile['os'], profile['arch'], ','.join(profile['isa']) or 'none',
        profile['cores'], profile['threads'], profile['avail_ram_gb'], profile['ram_gb'],
        ','.join(profile['gpus']) or 'none', ','.join(cfg['allow_gpu']) or 'none',
        cfg['ram_reserve_gb'], cfg['disk_cap_gb'],
    ))

    forbidden = sp.build_forbidden_literals(
        paths=(work_dir, state_dir, os.path.dirname(cfg['allowed_signers']), HERE),
    )

    try:
        with open(pid_path, 'w', encoding='utf-8') as f:
            f.write('%d\n' % os.getpid())
        seen_path = os.path.join(state_dir, 'seen-msgs.json')
        seen_msgs = _prune_seen_msgs(read_json(seen_path, {}), int(time.time()))
        next_idle_ping = 0.0
        ping_told = ''
        not_now = {}        # job id: (not before, how long that was), of the tasks that the board did not give
        revoked = RevokedKeys(cfg['board_url'], cfg['owner_signers'], os.path.join(state_dir, 'revoked.json'))

        while not stop_event[0]:
            if os.path.exists(stop_path):
                _log('stop sentinel present; exiting cleanly')
                try:
                    os.unlink(stop_path)
                except OSError:
                    pass
                return 0

            if not args.dry_run and time.monotonic() >= next_idle_ping:
                interval = random.randint(
                    1 if _is_test_mode() else sp.PING_MIN_SEC,
                    2 if _is_test_mode() else sp.PING_MAX_SEC,
                )
                try:
                    ram_now = probe_ram()
                    idle_txt, _imid = sp.build_signed_ping(
                        'none', 0, 0.0, probe_load1(), ram_now['avail_gb'],
                        probe_disk_free_gb(work_dir), interval, cfg['key'],
                    )
                    icode, iresp = board_post_signed(cfg['board_url'], '/api/v1/ping', idle_txt)
                    told = '' if icode == 200 else '%d: %s' % (icode, iresp.get('error', ''))
                except Exception as e:
                    icode, told = 0, type(e).__name__
                if told != ping_told:
                    _log('the board %s' % ('takes its pings' if not told else 'does not take its pings (%s)' % told))
                    ping_told = told
                if icode == 403:        # the key is not approved, or not any more: a question now and then is enough
                    interval = max(interval, NOT_NOW_SEC[1])
                next_idle_ping = time.monotonic() + interval

            if not args.dry_run:
                flush_pending_results(state_dir, cfg['board_url'], seen_msgs, seen_path)

            if in_quiet_hours(cfg['quiet_utc']):
                if args.once or args.dry_run:
                    _log('in quiet hours (%s); skipping' % cfg['quiet_utc'])
                    return 0
                time.sleep(min(60, max(1, int(cfg['poll_sec']))))
                continue

            code, data = board_get_json(cfg['board_url'], '/api/v1/jobs?status=open')
            did_task = False
            now = int(time.time())
            seen_msgs = _prune_seen_msgs(seen_msgs, now)

            if code == 200 and isinstance(data.get('jobs'), list) and data['jobs'] and revoked.refresh():
                wcode, weights_data = board_get_json(cfg['board_url'], '/api/v1/weights')
                my_speed = 1.0
                if wcode == 200:
                    try:
                        my_speed = float((weights_data.get('speeds') or {}).get(cfg['worker_id'], 1.0) or 1.0)
                    except (ValueError, TypeError, AttributeError):
                        my_speed = 1.0

                not_now = {j: v for j, v in not_now.items() if any(isinstance(i, dict) and i.get('job_id') == j for i in data['jobs'])}
                for item in data['jobs']:
                    if stop_event[0] or os.path.exists(stop_path):
                        break
                    if not isinstance(item, dict):
                        continue
                    try:
                        job_id = int(item.get('job_id', 0))
                        est_weight = float(item.get('est_weight_s', 30.0))
                    except (ValueError, TypeError, OverflowError):
                        _log('skipping job with malformed numeric field from board: %r' % (item.get('job_id'),))
                        continue
                    if job_id <= 0 or est_weight < 0:
                        _log('skipping job with out-of-range job_id/est_weight_s: %r' % (job_id,))
                        continue
                    raw_signed = item.get('raw_signed') or ''
                    if not isinstance(raw_signed, str):
                        continue

                    # Re-verify original requester signature locally against RO allowed_signers!
                    try:
                        verified = sp.parse_and_verify(
                            raw_signed, 'JOB',
                            allowed_signers=cfg['allowed_signers'], job_mode='execute', now=now,
                        )
                    except sp.ProtoError as pe:
                        _log('ignoring job #%d (%s)' % (job_id, pe.detail))
                        continue

                    if verified['fp'] in revoked.fps:
                        _log('ignoring job #%d: the key that asks for it is revoked' % job_id)
                        continue

                    msg_id = verified['msg_id']
                    job = dict(verified['parsed'], msg_id=msg_id)
                    if msg_id in seen_msgs or time.monotonic() < not_now.get(job_id, (0, 0))[0]:
                        continue
                    if job['worker'] != 'any' and job['worker'] != cfg['worker_id']:
                        continue
                    ok_req, req_why = worker_satisfies_requires(job['requires'], profile, allow_gpu=cfg['allow_gpu'])
                    if not ok_req:
                        continue

                    ram = probe_ram()
                    rss_hist = read_json(os.path.join(state_dir, 'rss-history.json'), {})
                    lanes, _b, ram_why = plan_ram_and_lanes(
                        ram['avail_gb'], job['machine'], has_kit=False, rss_history=rss_hist, cfg=cfg)
                    if lanes == 0:
                        _log('deferring job #%d: %s' % (job_id, ram_why))
                        continue

                    # Disk too: a claim that execute_job() then defers would take the job again at every poll
                    try:
                        enforce_disk_budget(work_dir, cfg, active_build=job_build_dir(work_dir, job))
                    except DeferTask as de:
                        _log('deferring job #%d: %s' % (job_id, de))
                        continue

                    est_s = max(1.0, est_weight / max(0.1, my_speed * max(1, lanes)))

                    if args.dry_run:
                        res, _tm, _nrr, _fl, ref = execute_job(
                            job, 'dryrun000', job_id, cfg, profile, state_dir, work_dir,
                            forbidden, dry_run=True, stop_event=stop_event,
                        )
                        if ref:
                            _log('dry-run refused job #%d: %s' % (job_id, ref))
                            continue
                        print(json.dumps(res, indent=2, sort_keys=True))
                        return 0

                    # Staggered claim backoff proportional to est_s + small jitter (skip in fast test mode)
                    if not _is_test_mode():
                        wait_s = min(15.0, est_s / 60.0) + random.uniform(0.1, 1.5)
                        if wait_s > 0.05:
                            time.sleep(wait_s)

                    claim_txt, _cmid = sp.build_signed_claim(
                        job_id, est_s, ram['avail_gb'], probe_disk_free_gb(work_dir), lanes, cfg['key'],
                    )
                    ccode, cresp = board_post_signed(cfg['board_url'], '/api/v1/claim', claim_txt)
                    if ccode != 200:
                        _log('claim job #%d declined (%d: %s)' % (job_id, ccode, cresp.get('error', '')))
                        if cresp.get('error') == 'not_available':
                            # A task stays in the list until it is over, and the board does not say why it is not for this
                            # machine: most often another one is at it. So ask again later, and later still.
                            wait = min(NOT_NOW_SEC[1], 2 * not_now.get(job_id, (0, NOT_NOW_SEC[0] / 2))[1])
                            not_now[job_id] = (time.monotonic() + wait, wait)
                        continue

                    # Guard against board swapping job payload between GET /jobs and POST /claim
                    if cresp.get('raw_signed') and cresp.get('raw_signed') != raw_signed:
                        _log('refusing job #%d: board swapped raw_signed payload on claim' % job_id)
                        continue

                    lease_id = cresp.get('lease_id')
                    if not isinstance(lease_id, str) or not sp.LEASE_ID_RE.match(lease_id):
                        _log('the board gives job #%d without a lease' % job_id)
                        continue
                    claimed_at = time.monotonic()
                    ping_min_s, ping_max_s = (1, 2) if _is_test_mode() else ping_range(cresp)

                    pinger = LeasePinger(
                        cfg['board_url'], cfg['key'], work_dir, lease_id, job_id, ping_min_s, ping_max_s,
                    )
                    pinger.start()
                    deferred_after_claim = False
                    notrun_reasons = {}
                    try:
                        res_dict, tests_map, notrun_reasons, fail_lines, refusal = execute_job(
                            job, lease_id, job_id, cfg, profile, state_dir, work_dir,
                            forbidden, dry_run=False, stop_event=stop_event, wall=wall,
                        )
                    except _load_wall().NoWall as e:
                        _log('the wall is gone, so this worker ends: %s' % e)
                        wall = None
                        res_dict, tests_map, notrun_reasons, fail_lines, refusal = None, {}, {}, [], 'no_wall'
                    except DeferTask as de:
                        _log('deferred job #%d after claim (not marking seen so it can retry): %s' % (job_id, de))
                        deferred_after_claim = True
                        res_dict = _mk_result(job, lease_id, job_id, 'aborted_low_ram', {}, claimed_at, 0, ())
                        tests_map, notrun_reasons, fail_lines, refusal = {}, {}, [str(de)], ''
                    except Exception as e:
                        # a list of tests or a result that is no such thing must not end the worker, nor come back at the next poll
                        _log('job #%d: %s' % (job_id, traceback.format_exc()))
                        res_dict = _mk_result(job, lease_id, job_id, 'runner_failed', {}, claimed_at, 0, ())
                        tests_map, notrun_reasons, fail_lines, refusal = {}, {}, ['worker: ' + type(e).__name__], ''
                    finally:
                        pinger.stop()

                    if refusal == '__stopped_now__':
                        _log('job #%d interrupted by --stop --now; skipping result post and seen-msgs so it can requeue' % job_id)
                        return 0

                    if refusal:
                        _log('refused job #%d: %s' % (job_id, refusal))
                        res_dict = _mk_result(job, lease_id, job_id, 'refused', {}, claimed_at, 0, ())
                        tests_map, notrun_reasons, fail_lines = {}, {}, [refusal]

                    # Persist signed result BEFORE POSTing so network/5xx failures retry cleanly!
                    mark_seen = not deferred_after_claim
                    signed = None
                    try:
                        signed = sp.build_signed_result(
                            res_dict, tests_map, fail_lines, cfg['key'],
                            notrun_reasons=notrun_reasons, forbidden=forbidden,
                        )
                    except sp.ProtoError as le:
                        # Without any result the board would give the same job out again, here too, for ever
                        _log('job #%d: its result is not sent (%s), only that it failed' % (job_id, le.detail))
                        res_dict = dict(res_dict, status='runner_failed', total=0, passed=0, failed=0, skipped=0, notrun=0, truncated_count=0)
                        mark_seen = True
                        try:
                            signed = sp.build_signed_result(res_dict, {}, ['result_withheld'], cfg['key'], forbidden=forbidden)
                        except sp.ProtoError as le2:
                            _log('job #%d: nor that (%s)' % (job_id, le2.detail))
                            seen_msgs[msg_id] = {'exp': int(job['exp']), 'status': 'withheld'}
                            atomic_write_json(seen_path, seen_msgs)
                    if signed:
                        pend_path = os.path.join(_pending_results_dir(state_dir), '%d-%s.json' % (job_id, msg_id[:12]))
                        atomic_write_json(pend_path, {
                            'job_id': job_id, 'msg_id': msg_id, 'exp': job['exp'],
                            'status': res_dict['status'], 'mark_seen': mark_seen,
                            'signed': signed[0],
                        })
                        flush_pending_results(state_dir, cfg['board_url'], seen_msgs, seen_path)
                    if wall is None:
                        return 2

                    did_task = True
                    break

            if args.once or args.dry_run:
                return 0
            if os.path.exists(stop_path):
                try:
                    os.unlink(stop_path)
                except OSError:
                    pass
                return 0
            if not did_task and not stop_event[0]:
                end_t = time.monotonic() + max(1, int(cfg['poll_sec']))
                while time.monotonic() < end_t and not stop_event[0]:
                    if os.path.exists(stop_path):
                        break
                    time.sleep(min(0.5, max(0.05, end_t - time.monotonic())))
    finally:
        try:
            os.unlink(pid_path)
        except OSError:
            pass
        try:
            os.close(lock_fd)
        except OSError:
            pass
    return 0


# ---------------------------------------------------------------- CLI

def build_parser():
    ap = argparse.ArgumentParser(
        prog='lock.py join',
        description='Zero-trust pull-only swarm worker & hardware/speed prober.',
    )
    ap.add_argument('--probe', action='store_true', help='Auto-probe OS/CPU/ISA/RAM(ZFS ARC)/disk/GPU & optional speed tests')
    ap.add_argument('--setup', action='store_true', help='Generate local Ed25519 worker keypair')
    ap.add_argument('--stop', action='store_true', help='Signal running worker to stop gracefully after current task')
    ap.add_argument('--now', action='store_true', help='With --stop: send SIGTERM immediately to worker and child group')
    ap.add_argument('--once', action='store_true', help='Process at most one job and exit')
    ap.add_argument('--dry-run', action='store_true', help='Verify queue & SHA reachability without claiming/executing')
    ap.add_argument('--sign-job', action='store_true', help='Sign a JOB block (and optionally POST to --board)')
    ap.add_argument('--sign-admin', action='store_true', help='Sign an ADMIN block (approve/revoke/canary)')
    ap.add_argument('--status', action='store_true', help='Fetch and print board status from --board')
    ap.add_argument('--check-results', metavar='SHA', help='Check the signatures of the results that --board has of a commit: '
                                                         'which of them machines of two owners agree on. Needs --workers')
    ap.add_argument('--workers', metavar='FILE', help='The approved machines, a line NAME OWNER ssh-ed25519 KEY each; '
                                                      '--sign-admin --action approve adds the machine that it approves')

    ap.add_argument('--json', action='store_true', help='With --probe: print JSON profile')
    ap.add_argument('--sign', action='store_true', help='With --probe: print signed JOIN envelope')
    ap.add_argument('--register', action='store_true', help='With --probe: POST signed JOIN to --board')
    ap.add_argument('--no-bench', action='store_true', help='With --probe: skip benchmark tests (hardware probe only)')
    ap.add_argument('--force-bench', action='store_true', help='With --probe: run speed tests even if load1 > threads/2')
    ap.add_argument('--src', help='With --probe: xspe source tree for speed benchmark tests')
    ap.add_argument('--build', help='With --probe: configured xspe build dir for speed benchmark tests')

    ap.add_argument('--board', help='Swarm board base URL (e.g. http://127.0.0.1:8787)')
    ap.add_argument('--config-dir', help='Read-only directory holding allowed_signers and optional config.json')
    ap.add_argument('--config', help='Explicit path to read-only config.json')
    ap.add_argument('--work-dir', help='Worker cache/checkout/build directory')
    ap.add_argument('--state-dir', help='Worker private state directory')
    ap.add_argument('--allowed-signers', help='Path to read-only OpenSSH allowed_signers file')
    ap.add_argument('--owner-signers', help='The same for the key of the board\'s owner, whose list of revoked keys counts '
                                            '(default: owner_signers beside allowed_signers)')
    ap.add_argument('--key', help='Path to Ed25519 private key (mode 0600)')
    ap.add_argument('--repo', help='GitHub OWNER/NAME (default: scarletnx/xspe)')
    ap.add_argument('--git-url', help='Override git fetch URL')
    ap.add_argument('--worker-id', help='Worker identity string (default: worker)')
    ap.add_argument('--owner', help='Owner identity string (for 60s priority window awareness)')

    ap.add_argument('--disk-cap-gb', type=float, help='Max disk usage under work-dir (default: 60)')
    ap.add_argument('--disk-floor-gb', type=float, help='Minimum free disk GB required (default: 5)')
    ap.add_argument('--ram-reserve-gb', type=float, help='RAM GB that must remain free after budget (default: 8)')
    ap.add_argument('--ram-abort-gb', type=float, help='Emergency watchdog abort threshold in GB (default: 4)')
    ap.add_argument('--max-cpus', type=int, help='Max parallel lanes (default: auto)')
    ap.add_argument('--poll-sec', type=int, help='Poll interval in seconds (default: 15)')
    ap.add_argument('--timeout-sec', type=int, help='Per-test timeout in seconds (default: 1800)')
    ap.add_argument('--task-timeout-sec', type=int, help='Whole-task wall timeout in seconds (default: 7200)')
    ap.add_argument('--allow-gpu', help='Comma-separated PCI vendor:device IDs allowed for GPU/Vulkan (default: none)')
    ap.add_argument('--quiet-utc', help='Quiet hours window in UTC: none or HH:MM-HH:MM')

    # --sign-admin options
    ap.add_argument('--action', choices=('approve', 'revoke', 'canary'), help='With --sign-admin: action')
    ap.add_argument('--target-fp', help='With --sign-admin: target key SHA256 fingerprint')
    ap.add_argument('--target-pubkey', help='With --sign-admin approve: target ssh-ed25519 pubkey string')
    ap.add_argument('--target-pubkey-file', help='With --sign-admin approve: path to target .pub file')
    ap.add_argument('--principal', help='With --sign-admin approve: principal/worker name')
    ap.add_argument('--roles', help='With --sign-admin approve: ask, run, or ask,run')
    ap.add_argument('--job-id', type=int, help='With --sign-admin canary: job_id')
    ap.add_argument('--expected', help='With --sign-admin canary: test:pass|fail,...')
    ap.add_argument('--reason', help='With --sign-admin: optional short reason')

    # --sign-job options
    ap.add_argument('--tests-kind', choices=('glob', 'names'),
                    help="what --sign-job's last word is: patterns in which * is any number of letters and ? is one, or names "
                         "(default: patterns when it has a * or a ?)")
    ap.add_argument('--requires', default='none', help='Comma-separated capability tags or none')
    ap.add_argument('--worker', default='any', help='Target worker ID or any')
    ap.add_argument('--ttl-sec', type=int, default=14400, help='Job expiry TTL in seconds (default 14400, max 259200)')
    ap.add_argument('job_cmd', nargs=argparse.REMAINDER, help='With --sign-job: -- run SHA MACHINE MODE TESTS')
    return ap


def main(argv=None):
    if argv is None:
        argv = sys.argv[1:]
    sp = _load_proto()
    try:
        args = build_parser().parse_args(argv)
        modes = sum(bool(x) for x in (args.probe, args.setup, args.stop, args.sign_job, args.sign_admin, args.status, args.check_results))
        if modes > 1:
            raise Refused('specify at most one of --probe, --setup, --stop, --sign-job, --sign-admin, --status, --check-results')
        if args.probe:
            return cmd_probe(args)
        if args.setup:
            args.state_dir = args.state_dir or os.path.expanduser('~/.local/state/xspe-join')
            args.work_dir = args.work_dir or os.path.expanduser('~/.cache/xspe-join')
            return cmd_setup(args)
        if args.stop:
            args.state_dir = args.state_dir or os.path.expanduser('~/.local/state/xspe-join')
            return cmd_stop(args)
        if args.sign_job:
            return cmd_sign_job(args)
        if args.sign_admin:
            return cmd_sign_admin(args)
        if args.status:
            return cmd_status(args)
        if args.check_results:
            return cmd_check_results(args)
        return run_worker(args)
    except (Refused, sp.ProtoError) as e:
        sys.stderr.write('lock.py join: %s\n' % e)
        return 2
    except KeyboardInterrupt:
        return 130


if __name__ == '__main__':
    sys.exit(main())
