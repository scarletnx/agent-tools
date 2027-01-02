#!/bin/bash
# Gate test of tools/swarm_proto.py, tools/lock_join.py (`lock.py join`), and tools/swarm_board.py:
# zero-trust OpenSSH ssh-keygen -Y envelopes, msg_id replay protection, clock-skew diagnostics,
# read-only code/trust enforcement, FreeBSD ZFS-ARC RAM + peak RSS + disk LRU, official-branch
# SHA reachability, dynamic machine.cmake allowlist, CPU-only RUN_SERIAL exclusion, sanitizer,
# --probe / --setup / --dry-run / --once / --stop [--now], and full live swarm_board.py lifecycle.
set -u
export LC_ALL=C.UTF-8
TOOLS=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
T=$(mktemp -d)
cleanup() {
    kill $(jobs -p) 2>/dev/null || true
    # Restore write bits on read-only test copies before rm -rf
    chmod -R u+w "$T" 2>/dev/null || true
    [ -n "${KEEP:-}" ] || rm -rf "$T"
}
trap cleanup EXIT

fail=0
check() {
    if eval "$2"; then
        echo "ok   $1"
    else
        echo "FAIL $1"
        [ -n "${out:-}" ] && echo "$out" | sed 's/^/     | /' | head -25
        fail=1
    fi
}
has() { grep -qF -- "$1" <<<"$2"; }
# Root makes the real cgroup (test-swarm-limits.sh): here a folder that looks like it
export SWARM_TEST_CAGE="$T/cage"
mkdir -p "$T/cage/task"; echo 4000000000 > "$T/cage/task/memory.max"; : > "$T/cage/task/cgroup.procs"

# Prepare a read-only copy of agent-tools for worker happy-path runs (mirrors root-owned RO deploy)
RO_TOOLS="$T/ro-tools"
mkdir -p "$RO_TOOLS"
for f in lock.py lock_join.py swarm_proto.py swarm_wall.py swarm_deps.py shared-test.py; do install -m 0444 "$TOOLS/$f" "$RO_TOOLS/"; done
chmod 0555 "$RO_TOOLS"

# ---------------------------------------------------------------- 1. swarm_proto, ZFS ARC, Peak RSS, Disk LRU, Sanitizer
out=$(python3 - "$TOOLS" "$T" <<'PY' 2>&1
import importlib.util, json, os, subprocess, sys, time
tools_dir, tmp = sys.argv[1], sys.argv[2]
sys.dont_write_bytecode = True
sys.path.insert(0, tools_dir)
import swarm_proto as sp
import lock_join as lj

bad = []
def ok(name, cond, extra=''):
    print(('ok   ' if cond else 'FAIL ') + name + ('' if cond or not extra else ' :: ' + extra))
    if not cond:
        bad.append(name)

# Ephemeral throwaway Ed25519 keys ONLY
k_owner = os.path.join(tmp, 'owner_ed25519')
k_req = os.path.join(tmp, 'req_ed25519')
k_worker = os.path.join(tmp, 'w1_ed25519')
k_evil = os.path.join(tmp, 'evil_ed25519')
for kp in (k_owner, k_req, k_worker, k_evil):
    subprocess.run(['ssh-keygen', '-t', 'ed25519', '-N', '', '-C', 'ephemeral', '-f', kp],
                   check=True, capture_output=True)
    os.chmod(kp, 0o600)

pub_owner = open(k_owner + '.pub').read().strip()
pub_req = open(k_req + '.pub').read().strip()
pub_worker = open(k_worker + '.pub').read().strip()

lf_fp = subprocess.run(['ssh-keygen', '-lf', k_worker + '.pub'], capture_output=True, text=True, check=True).stdout.split()[1]
ok('proto: pubkey_fingerprint matches ssh-keygen -lf', sp.pubkey_fingerprint(pub_worker) == lf_fp)

signers_file = os.path.join(tmp, 'unit_allowed_signers')
open(signers_file, 'w').write(
    'owner1 ' + sp.normalize_pubkey(pub_owner) + '\n'
    'req1 ' + sp.normalize_pubkey(pub_req) + '\n'
    'w1 ' + sp.normalize_pubkey(pub_worker) + '\n'
)

# All 7 envelopes roundtrip & msg_id = sha256(payload)
j_txt, j_mid = sp.build_signed_join({
    'worker': 'lizbox', 'pubkey': pub_worker, 'os': 'freebsd', 'os_ver': '15.1', 'arch': 'x86_64',
    'cpu': 'Intel i5-9600K', 'isa': ['avx2', 'fma'], 'cores': 6, 'ram_gb': 24.0,
    'swap_gb': 0.0, 'disk_gb': 60.0, 'vulkan': False, 'quiet_utc': '22:00-08:00',
    'probe_tests': {'rec_ppcflags': 1.25},
}, k_worker)
vj = sp.parse_and_verify(j_txt, 'JOIN', self_signed=True)
ok('proto: JOIN self-signed verifies & carries msg_id', vj['msg_id'] == j_mid and vj['parsed']['cores'] == 6)

# Refusal: JOIN signed by evil key claiming worker's pubkey
try:
    bad_j, _ = sp.format_envelope('JOIN', [
        ('v', '2'), ('ts', int(time.time())), ('nonce', sp.new_nonce()),
        ('worker', 'lizbox'), ('pubkey', sp.normalize_pubkey(pub_worker)),
        ('os', 'freebsd'), ('os_ver', '15.1'), ('arch', 'x86_64'),
        ('cpu', 'Intel i5'), ('isa', 'avx2'), ('cores', '6'),
        ('ram_gb', '24.0'), ('swap_gb', '0.0'), ('disk_gb', '60.0'),
        ('vulkan', '0'), ('quiet_utc', 'none'),
    ], k_evil)
    sp.parse_and_verify(bad_j, 'JOIN', self_signed=True)
    ok('proto: spoofed self-signed JOIN refused', False)
except sp.ProtoError:
    ok('proto: spoofed self-signed JOIN refused', True)

# ADMIN approve/revoke/canary
a_txt, _ = sp.build_signed_admin('approve', k_owner, target_pubkey=pub_worker, principal='w1', owner='liz', roles='run')
va = sp.parse_and_verify(a_txt, 'ADMIN', allowed_signers=signers_file)
ok('proto: ADMIN approve binds owner & roles', va['parsed']['owner'] == 'liz' and va['parsed']['roles'] == ['run'])

# JOB + wrong namespace + tampered payload + untrusted signer + seq rejected + clock skew + >3d exp + bad pattern
sha = 'a' * 40
job_txt, job_mid = sp.build_signed_job(sha, 'ps3', 'hle', 'glob', 'rec_ppc*', k_req, requires='no-avx512,freebsd')
vjob = sp.parse_and_verify(job_txt, 'JOB', allowed_signers=signers_file, job_mode='submit')
ok('proto: JOB verifies & has no seq', vjob['msg_id'] == job_mid and 'seq' not in vjob['fields'])

# Tampered payload refused
tampered = job_txt.replace('mode=hle', 'mode=lle')
try:
    sp.parse_and_verify(tampered, 'JOB', allowed_signers=signers_file)
    ok('proto: tampered JOB payload refused', False)
except sp.ProtoError:
    ok('proto: tampered JOB payload refused', True)

# Untrusted signer refused
evil_job, _ = sp.build_signed_job(sha, 'ps3', 'hle', 'glob', 'rec_ppc*', k_evil)
try:
    sp.parse_and_verify(evil_job, 'JOB', allowed_signers=signers_file)
    ok('proto: untrusted signer JOB refused', False)
except sp.ProtoError:
    ok('proto: untrusted signer JOB refused', True)

# Cross-namespace replay refused (RESULT sig stuffed into JOB envelope)
r_txt, _ = sp.build_signed_result({
    'lease_id': 'lease_12345678', 'job_id': 1, 'job_msg': 'e' * 64, 'sha': sha, 'status': 'pass',
    'total': 1, 'passed': 1, 'failed': 0, 'skipped': 0, 'notrun': 0,
    'elapsed_s': 1.5, 'peak_rss_mb': 200, 'log_sha256': 'c' * 64,
}, {'rec_ppcflags': ('pass', 1.5)}, [], k_worker)
sig_only = r_txt.split(sp.SIG_BEGIN, 1)[1]
ns_swap = job_txt.split(sp.SIG_BEGIN, 1)[0] + sp.SIG_BEGIN + sig_only
try:
    sp.parse_and_verify(ns_swap, 'JOB', allowed_signers=signers_file)
    ok('proto: wrong namespace signature refused', False)
except sp.ProtoError:
    ok('proto: wrong namespace signature refused', True)

# Clock skew diagnostic MUST contain board_ts= and msg_ts= and delta_s=
try:
    sp.parse_and_verify(job_txt, 'JOB', allowed_signers=signers_file, now=int(time.time()) + 500, job_mode='submit')
    ok('proto: clock skew refused with both timestamps', False)
except sp.ClockSkewError as ce:
    ok('proto: clock skew refused with both timestamps',
       'board_ts=' in ce.detail and 'msg_ts=' in ce.detail and 'delta_s=' in ce.detail, ce.detail)

# >3-day expiry refused
try:
    sp.build_signed_job(sha, 'ps3', 'hle', 'glob', 'rec_ppc*', k_req, ttl_sec=4 * 86400)
    ok('proto: exp > 3 days refused', False)
except sp.ProtoError as pe:
    ok('proto: exp > 3 days refused', pe.code == 'invalid_exp')

# Patterns are names with * and ?, and no expression is taken: matching costs next to nothing, whatever they are
def refusal(what, *args):
    try:
        what(*args)
    except sp.ProtoError as pe:
        return pe
    return None


for label, pattern in (
    ('leading-dash', '-R'), ('shell-semi', 'a;id'), ('backtick', 'a`id`'), ('cmdsubst', '$(id)'), ('expression', '(a|a)*$'),
    ('class', 'a[bc]*'), ('empty', 'a*,,b*'), ('too-long', 'a' * 129), ('too-many', ','.join('a%d*' % i for i in range(17))),
):
    pe = refusal(sp.build_signed_job, sha, 'ps3', 'hle', 'glob', pattern, k_req)
    ok('proto: bad pattern refused (%s)' % label, pe is not None and pe.code == 'invalid_tests', pe)
pe = refusal(sp.build_signed_job, sha, 'ps3', 'hle', 'regex', '^a$', k_req)
ok('proto: an expression is no kind of tests any more', pe is not None and pe.code == 'invalid_tests_kind', pe)
there = ('rec_a', 'rec_b', 'ab_rec', 'x1', 'x12')
got = sp.pick_tests('glob', ['rec_*', 'x?'], there)
ok('proto: patterns pick what they say', got == (['rec_a', 'rec_b', 'x1'], []), got)
got = sp.pick_tests('names', ['x1', 'rec_*'], there)
ok('proto: names are names, also with a * in them', got == (['x1'], ['rec_*']), got)
worst = time.process_time()
sp.pick_tests('glob', ['*a' * 63 + '*b', '?*' * 63 + 'b'], ['a' * 100 + str(i) for i in range(1000)])
worst = time.process_time() - worst
ok('proto: the worst patterns take no time for 1000 tests', worst < 2, worst)

# An older version is refused, and the answer says what to run
new = sp.PROTO_VERSION
sp.PROTO_VERSION = '1'
v1_txt = sp.build_signed_ping('none', 0, 0, 0.1, 10.0, 50.0, 30, k_worker)[0]
sp.PROTO_VERSION = new
pe = refusal(lambda: sp.parse_and_verify(v1_txt, 'PING', pubkeys=[('lizbox', pub_worker)]))
ok('proto: v=1 is refused, with what to run', pe is not None and pe.code == 'unsupported_version' and 'git pull' in pe.detail
   and 'swarm-join.sh --name' in pe.detail, pe)
pe = refusal(sp.parse_isa_csv, 'avx2,fast9')
ok('proto: an extension that no machine looks for is refused', pe is not None and pe.code == 'invalid_isa', pe)
ok('proto: those that they look for are not', sp.parse_isa_csv('avx2,avx') == ['avx', 'avx2'])

# Sanitizer: @everyone, @here, backticks, local paths, IPs, URLs
dirty = 'fail: @everyone @here <@123456> ```break``` /home/alice/xspe https://evil.example/a 10.0.0.5'
clean = sp.sanitize_line(dirty, forbidden=['/home/alice/xspe', 'mysecretbox'])
ok('sanitizer: scrubs mentions, backticks, paths, URLs, IPs',
   '@everyone' not in clean and '@here' not in clean and '<@123456>' not in clean
   and '`' not in clean and '/home/alice' not in clean and 'https://' not in clean and '10.0.0.5' not in clean,
   clean)
try:
    sp.assert_no_leaks('-----BEGIN XSPE SWARM RESULT-----\nfail_1=has `backtick`\n-----END XSPE SWARM RESULT-----\n')
    ok('sanitizer: fail-closed leak guard catches backtick', False)
except sp.LeakDetected:
    ok('sanitizer: fail-closed leak guard catches backtick', True)

# FreeBSD ZFS ARC reclaimable RAM: low free+inactive (2 GB), large reclaimable ARC (12 GB) -> 14 GB avail -> ALLOWED!
gb = 1024 ** 3
arc_ram = lj.parse_freebsd_ram_sysctl({
    'vm.stats.vm.v_page_size': '4096',
    'vm.stats.vm.v_free_count': str((1 * gb) // 4096),
    'vm.stats.vm.v_inactive_count': str((1 * gb) // 4096),
    'hw.physmem': str(24 * gb),
    'vm.swap_total': '0',
    'kstat.zfs.misc.arcstats.size': str(14 * gb),
    'kstat.zfs.misc.arcstats.c_min': str(2 * gb),
})
ok('freebsd ZFS ARC: reclaimable ARC added to avail_gb',
   abs(arc_ram['avail_gb'] - 14.0) < 0.05 and abs(arc_ram['arc_reclaim_gb'] - 12.0) < 0.05, str(arc_ram))

# Linux OpenZFS ARC parser (/proc/spl/kstat/zfs/arcstats)
lin_arc = lj.parse_linux_zfs_arcstats(
    'name type data\n'
    f'c_min 4 {2 * gb}\n'
    f'size 4 {10 * gb}\n'
)
ok('linux OpenZFS ARC: reclaimable bytes computed (8 GB)', lin_arc == 8 * gb, str(lin_arc))

# Physical cores + logical threads probe
phys_c, log_t = lj.probe_cores_and_threads()
ok('cores/threads: physical <= logical and both >= 1', phys_c >= 1 and log_t >= phys_c, f'{phys_c}/{log_t}')

# GPU safety: allow_gpu=[] MUST force -DXSPE_CTIL_GPU_BACKENDS=none + VK sentinel in env; PCI pciconf parser works
cm_none = lj.build_cmake_configure_args('/src', '/bld', '/cache', 'ps3', 'hle', 2, {'allow_gpu': [], 'cmake_args': []})
ok('gpu safety: allow_gpu=[] enforces -DXSPE_CTIL_GPU_BACKENDS=none',
   '-DXSPE_CTIL_GPU_BACKENDS=none' in cm_none and '-DXSPE_PLAN_SET=OFF' not in cm_none, str(cm_none))
env_none = lj.build_gpu_env_vars([], work_dir=tmp)
ok('gpu safety: allow_gpu=[] sets VK_DRIVER_FILES & VK_ICD_FILENAMES to nonexistent sentinel',
   env_none.get('XSPE_CTIL_GPU_BACKENDS') == 'none'
   and '.no-vk-icd-sentinel.json' in env_none.get('VK_DRIVER_FILES', '')
   and env_none.get('VK_ICD_FILENAMES') == env_none.get('VK_DRIVER_FILES'), str(env_none))

# Old commit without XSPE_CTIL_GPU_DEVICES falls back to none; supporting commit uses XSPE_CTIL_GPU_DEVICES + vendor ICDs
old_src = os.path.join(tmp, 'old-xspe')
new_src = os.path.join(tmp, 'new-xspe')
os.makedirs(os.path.join(old_src, 'tools', 'ctil'), exist_ok=True)
os.makedirs(os.path.join(new_src, 'tools', 'ctil'), exist_ok=True)
open(os.path.join(old_src, 'tools', 'ctil', 'CMakeLists.txt'), 'w').write('set(XSPE_CTIL_GPU_BACKENDS all)\n')
open(os.path.join(new_src, 'tools', 'ctil', 'CMakeLists.txt'), 'w').write('set(XSPE_CTIL_GPU_DEVICES "")\n')
cm_old = lj.build_cmake_configure_args(old_src, '/bld', '/cache', 'ps3', 'hle', 2, {'allow_gpu': ['8086:9bc8'], 'cmake_args': []})
ok('gpu safety: old commit without XSPE_CTIL_GPU_DEVICES falls back to -DXSPE_CTIL_GPU_BACKENDS=none',
   '-DXSPE_CTIL_GPU_BACKENDS=none' in cm_old and '-DXSPE_CTIL_GPU_DEVICES=8086:9bc8' not in cm_old, str(cm_old))
cm_allow = lj.build_cmake_configure_args(new_src, '/bld', '/cache', 'ps3', 'hle', 2, {'allow_gpu': ['8086:9bc8'], 'cmake_args': []})
ok('gpu safety: supporting commit with allow_gpu=[vendor:device] sets -DXSPE_CTIL_GPU_DEVICES & omits none',
   '-DXSPE_CTIL_GPU_BACKENDS=none' not in cm_allow and '-DXSPE_CTIL_GPU_DEVICES=8086:9bc8' in cm_allow, str(cm_allow))
fake_icd_dir = os.path.join(tmp, 'fake-icds')
os.makedirs(fake_icd_dir, exist_ok=True)
open(os.path.join(fake_icd_dir, 'intel_icd.x86_64.json'), 'w').write('{}')
open(os.path.join(fake_icd_dir, 'radeon_icd.x86_64.json'), 'w').write('{}')
env_allow = lj.build_gpu_env_vars(['8086:9bc8'], src_dir=new_src, work_dir=tmp, icd_dirs=(fake_icd_dir,))
ok('gpu safety: supporting commit narrows VK_DRIVER_FILES/VK_ICD_FILENAMES to allowed vendor ICD + MESA_VK_DEVICE_SELECT!',
   env_allow.get('XSPE_CTIL_GPU_DEVICES') == '8086:9bc8'
   and env_allow.get('MESA_VK_DEVICE_SELECT') == '8086:9bc8!'
   and 'intel_icd.x86_64.json' in env_allow.get('VK_DRIVER_FILES', '')
   and 'radeon_icd.x86_64.json' not in env_allow.get('VK_DRIVER_FILES', ''), str(env_allow))
empty_icd_dir = os.path.join(tmp, 'empty-icds')
os.makedirs(empty_icd_dir, exist_ok=True)
env_no_icd = lj.build_gpu_env_vars(['8086:9bc8'], src_dir=new_src, work_dir=tmp, icd_dirs=(empty_icd_dir,))
ok('gpu safety: missing vendor ICD fails closed to nonexistent VK_DRIVER_FILES/VK_ICD_FILENAMES sentinel',
   '.no-vk-icd-sentinel.json' in env_no_icd.get('VK_DRIVER_FILES', '')
   and env_no_icd.get('VK_ICD_FILENAMES') == env_no_icd.get('VK_DRIVER_FILES'), str(env_no_icd))

# Owner-walk trust check up to /
import stat as _stat
class _FakeSt:
    def __init__(self, m, u): self.st_mode = m; self.st_uid = u
def _st_owned_anc(p):
    if p == '/opt/owned': return _FakeSt(_stat.S_IFDIR | 0o755, 1000)
    if p.endswith('.txt'): return _FakeSt(_stat.S_IFREG | 0o444, 0)
    return _FakeSt(_stat.S_IFDIR | 0o755, 0)
try:
    sp.check_readonly_path('/opt/owned/sub/allowed_signers.txt', 'allowed_signers', check_parent=True, euid=1000,
                           stat_fn=_st_owned_anc, lstat_fn=_st_owned_anc)
    ok('trust walk: refuses ancestor directory owned by worker uid', False)
except sp.ProtoError as pe:
    ok('trust walk: refuses ancestor directory owned by worker uid', 'owned by the worker user' in pe.detail, pe.detail)
def _st_all_root(p):
    if p.endswith('.txt'): return _FakeSt(_stat.S_IFREG | 0o444, 0)
    return _FakeSt(_stat.S_IFDIR | 0o755, 0)
sp.check_readonly_path('/usr/local/etc/xspe/allowed_signers.txt', 'allowed_signers', check_parent=True, euid=1000,
                       stat_fn=_st_all_root, lstat_fn=_st_all_root)
ok('trust walk: accepts all root-owned non-writable ancestors up to /', True)

# False green rejected in swarm_proto, truncated_count + partial accepted, repo test name exempted from leak check
try:
    sp.validate_result_fields({
        'v': '2', 'ts': '1700000000', 'nonce': 'a'*32, 'lease_id': 'lease_12345678',
        'job_id': '1', 'job_msg': 'e'*64, 'sha': 'a'*40, 'status': 'pass', 'total': '2', 'passed': '1',
        'failed': '0', 'skipped': '0', 'notrun': '1', 'truncated_count': '0',
        'elapsed_s': '1.0', 'peak_rss_mb': '100', 'log_sha256': 'b'*64,
        't_1': 'cpu_pass pass 0.500', 't_2': 'gpu_vk_test notrun 0.000 needs_gpu',
    }, check_ts=False)
    ok('no false greens: status=pass with notrun>0 refused', False)
except sp.ProtoError as pe:
    ok('no false greens: status=pass with notrun>0 refused', pe.code == 'false_green')
try:
    sp.validate_result_fields({
        'v': '2', 'ts': '1700000000', 'nonce': 'a'*32, 'lease_id': 'lease_12345678',
        'job_id': '1', 'job_msg': 'e'*64, 'sha': 'a'*40, 'status': 'pass', 'total': '260', 'passed': '260',
        'failed': '0', 'skipped': '0', 'notrun': '0', 'truncated_count': '10',
        'elapsed_s': '1.0', 'peak_rss_mb': '100', 'log_sha256': 'b'*64,
        't_1': 'cpu_pass pass 0.500',
    }, check_ts=False)
    ok('no false greens: status=pass with truncated_count>0 refused', False)
except sp.ProtoError as pe:
    ok('no false greens: status=pass with truncated_count>0 refused', pe.code == 'false_green')

sp.assert_no_leaks(
    '-----BEGIN XSPE SWARM RESULT-----\nt_1=rec_ppcflags pass 0.500\ncpu=Intel i5\n-----END XSPE SWARM RESULT-----\n',
    forbidden=['rec', 'ppc'],
)
ok('sanitizer: repo test name exempted from username/hostname leak check', True)

# Plain http:// refused for non-loopback; default timeouts 1800/7200
ok('defaults: per-test timeout=1800s and task timeout=7200s',
   lj.DEFAULT_TEST_TIMEOUT_SEC == 1800 and lj.DEFAULT_TASK_TIMEOUT_SEC == 7200)
try:
    lj.validate_board_url('http://swarm.example.org:8787')
    ok('url guard: plain http:// non-loopback refused', False)
except lj.Refused:
    ok('url guard: plain http:// non-loopback refused', True)
ok('url guard: loopback http:// and remote https:// accepted',
   lj.validate_board_url('http://127.0.0.1:8787').startswith('http://')
   and lj.validate_board_url('https://swarm.example.org').startswith('https://'))

# run_monitored_cmd unconditional SIGKILL of orphan descendants in session
os.environ['LOCK_JOIN_TEST'] = '1'
os.environ['LOCK_JOIN_FAKE_MEM_AVAIL_GB'] = '18.0'
orphan_pid_file = os.path.join(tmp, 'orphan.pid')
rc_o, _rss_o, _ab_o = lj.run_monitored_cmd(
    [sys.executable, '-c',
     'import os, subprocess, sys; p = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"]); '
     f'open({orphan_pid_file!r}, "w").write(str(p.pid))'],
    tmp, os.path.join(tmp, 'orphan.log'), tmp, {'ram_abort_gb': 4.0}, time.monotonic() + 10, [False],
)
opid = int(open(orphan_pid_file).read().strip())
def _gone(pid):
    try:
        os.kill(pid, 0)
        return False
    except ProcessLookupError:
        return True
end_o = time.monotonic() + 20
while not _gone(opid) and time.monotonic() < end_o:
    time.sleep(0.05)
ok('process cleanup: run_monitored_cmd SIGKILLs orphan descendant in child pgid', _gone(opid))

ok('abort status mapping: task_timeout->timeout (allowed), stopped_now->None',
   lj.map_abort_status('task_timeout') == 'timeout'
   and lj.map_abort_status('task_timeout') in sp.ALLOWED_RESULT_STATUSES
   and lj.map_abort_status('stopped_now') is None)
fbsd_pci = lj.parse_freebsd_pciconf_gpus(
    'vgapci0@pci0:0:2:0:\tclass=0x030000 rev=0x03 hdr=0x00 vendor=0x8086 device=0x9bc8 subvendor=0x1028 subdevice=0x09a8\n'
    'vgapci1@pci0:1:0:0:\tclass=0x030000 chip=0x73df1002 rev=0xc1 hdr=0x00\n'
    'em0@pci0:0:31:6:\tclass=0x020000 vendor=0x8086 device=0x0d4d\n'
)
ok('gpu pci: FreeBSD pciconf -l parses vendor:device & legacy chip= without opening DRM',
   fbsd_pci == ['8086:9bc8', '1002:73df'], str(fbsd_pci))
try:
    lj.parse_allow_gpu_list(['not-a-pci-id'])
    ok('gpu pci: malformed allow_gpu PCI ID refused', False)
except lj.Refused:
    ok('gpu pci: malformed allow_gpu PCI ID refused', True)

cfg_ram = {'ram_reserve_gb': 8.0, 'kit_default_gb': 4.5, 'lane_default_gb': 1.5, 'kit_mem_gb': {}, 'max_cpus': 6}
lanes_arc, budget_arc, why_arc = lj.plan_ram_and_lanes(arc_ram['avail_gb'], 'ps3', True, {}, cfg_ram)
ok('freebsd ZFS ARC: task allowed with full ARC (not stuck)', lanes_arc >= 1 and (arc_ram['avail_gb'] - budget_arc) >= 8.0, why_arc)

# Low RAM (< 8 GB reserve after budget) -> deferred (lanes=0)
lanes_low, _, why_low = lj.plan_ram_and_lanes(9.0, 'ps3', True, {}, cfg_ram)
ok('ram guard: < 8 GB free after kit budget deferred', lanes_low == 0 and 'insufficient RAM' in why_low, why_low)

# Peak RSS learning persists & increases future budget
st_rss = os.path.join(tmp, 'rss-state')
lj.record_peak_rss(st_rss, 'ps3', False, 7 * 1024 * 1024)  # 7 GB measured
hist = lj.read_json(os.path.join(st_rss, 'rss-history.json'), {})
lanes_rss, budget_rss, _ = lj.plan_ram_and_lanes(15.0, 'ps3', False, hist, cfg_ram)
ok('peak RSS learner: persisted peak raises budget (7*1.15=8.05 GB > 7 GB headroom -> deferred)',
   lanes_rss == 0 and budget_rss >= 8.0, f'lanes={lanes_rss} budget={budget_rss}')

# Default RAM thresholds: 24 GB no-swap -> 8.0/4.0; 3.7 GB with swap -> scaled
ok('ram defaults: 24 GB no-swap gets 8.0/4.0', lj.default_ram_thresholds(24.0, 0.0) == (8.0, 4.0))
r_small, a_small = lj.default_ram_thresholds(3.72, 8.0)
ok('ram defaults: 3.7 GB with swap scales proportionally', 0.5 <= r_small <= 1.2 and a_small < r_small)

# Disk LRU oldest-first eviction + floor refusal
wd = os.path.join(tmp, 'lru-work')
os.makedirs(os.path.join(wd, 'zone', 'caches', 'xspe-search'), exist_ok=True)
os.makedirs(os.path.join(wd, 'zone', 'builds', 'old-build'), exist_ok=True)
os.makedirs(os.path.join(wd, 'zone', 'builds', 'active-build'), exist_ok=True)
old_c = os.path.join(wd, 'zone', 'caches', 'xspe-search', 'old.bin')
new_c = os.path.join(wd, 'zone', 'caches', 'xspe-search', 'new.bin')
open(old_c, 'wb').write(os.urandom(2 * 1024 * 1024))
open(new_c, 'wb').write(os.urandom(2 * 1024 * 1024))
os.utime(old_c, (1000, 1000))
os.utime(new_c, (2000, 2000))
open(os.path.join(wd, 'zone', 'builds', 'old-build', 'a.o'), 'wb').write(os.urandom(2 * 1024 * 1024))
open(os.path.join(wd, 'zone', 'builds', 'active-build', 'b.o'), 'wb').write(os.urandom(1024 * 1024))
# ZFS says what a file takes on the disk some seconds after it was written
end_d = time.monotonic() + 60
while lj.dir_size_bytes(wd) < 7 << 20 and time.monotonic() < end_d:
    time.sleep(0.2)
os.environ['LOCK_JOIN_TEST'] = '1'
os.environ['LOCK_JOIN_FAKE_DISK_FREE_GB'] = '50.0'
ev = lj.enforce_disk_budget(wd, {
    'disk_cap_gb': 0.0035, 'disk_floor_gb': 5.0,
    'search_cache_cap_gb': 0.003, 'ctil_cache_cap_gb': 1.0, 'ccache_cap_gb': 1.0,
}, active_build=os.path.join(wd, 'zone', 'builds', 'active-build'))
ok('disk LRU: oldest cache & inactive build evicted while active build kept',
   not os.path.exists(old_c) and os.path.exists(os.path.join(wd, 'zone', 'builds', 'active-build', 'b.o')))

os.environ['LOCK_JOIN_FAKE_DISK_FREE_GB'] = '1.0'
try:
    lj.enforce_disk_budget(wd, {'disk_cap_gb': 10.0, 'disk_floor_gb': 5.0})
    ok('disk floor: low free disk raises DeferTask', False)
except lj.DeferTask:
    ok('disk floor: low free disk raises DeferTask', True)

sys.exit(1 if bad else 0)
PY
)
rc=$?
echo "$out"
check "unit suite (proto, crypto, ZFS ARC, peak RSS, disk LRU, sanitizer)" '[ "$rc" -eq 0 ]'

# ---------------------------------------------------------------- 2. --setup, --probe, read-only & 0600 permission refusals
ST1="$T/st1"
WD1="$T/wd1"
out=$(python3 "$RO_TOOLS/lock.py" join --setup --state-dir "$ST1" --work-dir "$WD1" --worker-id testw1 2>&1)
rc=$?
check "--setup creates 0600 Ed25519 keypair" '[ "$rc" -eq 0 ] && [ -f "$ST1/worker_ed25519" ] && [ "$(stat -c %a "$ST1/worker_ed25519")" = "600" ] && has "SHA256:" "$out"'

out=$(python3 "$RO_TOOLS/lock.py" join --setup --state-dir "$ST1" --work-dir "$WD1" --worker-id testw1 2>&1)
rc=$?
check "--setup refuses to overwrite existing key" '[ "$rc" -eq 2 ] && has "refusing to overwrite" "$out"'

out=$(python3 "$RO_TOOLS/lock.py" join --probe --no-bench --json --worker-id testw1 2>&1)
rc=$?
check "--probe --no-bench --json succeeds & disables GPU by default" '[ "$rc" -eq 0 ] && has "\"vulkan\": false" "$out" && has "\"os\":" "$out"'

out=$(python3 "$RO_TOOLS/lock.py" join --probe --no-bench --sign --key "$ST1/worker_ed25519" --worker-id testw1 2>&1)
rc=$?
check "--probe --sign emits signed JOIN envelope" '[ "$rc" -eq 0 ] && has "-----BEGIN XSPE SWARM JOIN-----" "$out" && has "-----BEGIN SSH SIGNATURE-----" "$out"'

out=$(LOCK_JOIN_TEST=1 LOCK_JOIN_FAKE_CORES=4 LOCK_JOIN_FAKE_THREADS=8 LOCK_JOIN_FAKE_LOAD1=6.5 \
    python3 "$RO_TOOLS/lock.py" join --probe --build "$T" --worker-id testw1 2>&1)
rc=$?
check "--probe skips speed benchmark when load1 > threads/2" '[ "$rc" -eq 0 ] && has "skipped (load1=6.50 > 4.00 = threads/2" "$out"'

# Prepare read-only config dir with allowed_signers
CFG_RO="$T/cfg-ro"
mkdir -p "$CFG_RO"
printf 'req1 %s\n' "$(awk '{print $1, $2}' "$ST1/worker_ed25519.pub")" > "$CFG_RO/allowed_signers"
printf '{"worker_id": "testw1", "board_url": "http://127.0.0.1:1", "disk_cap_gb": 1e6}\n' > "$CFG_RO/config.json"
cp "$CFG_RO/allowed_signers" "$CFG_RO/owner_signers"
chmod 0444 "$CFG_RO/allowed_signers" "$CFG_RO/owner_signers" "$CFG_RO/config.json"
chmod 0555 "$CFG_RO"

# Refusal: worker refuses even 0444 agent-tools/allowed_signers when owned by current user (WITHOUT test bypass!)
out=$(python3 "$RO_TOOLS/lock.py" join --once --config-dir "$CFG_RO" --state-dir "$ST1" --work-dir "$WD1" 2>&1)
rc=$?
check "refusal: user-owned 0444 agent-tools/trust files refused without test bypass" '[ "$rc" -eq 2 ] && has "must not be owned by the worker user" "$out"'

# Refusal: writable agent-tools directory (even with owner-check test bypass!)
out=$(LOCK_JOIN_TEST=1 SWARM_TEST_ALLOW_OWNER_PATHS=1 python3 "$TOOLS/lock.py" join --once --config-dir "$CFG_RO" --state-dir "$ST1" --work-dir "$WD1" 2>&1)
rc=$?
check "refusal: writable agent-tools directory refused" '[ "$rc" -eq 2 ] && has "must be read-only" "$out"'

# Refusal: writable allowed_signers / parent dir
CFG_RW="$T/cfg-rw"
mkdir -p "$CFG_RW"
cp "$CFG_RO/allowed_signers" "$CFG_RW/allowed_signers"
chmod 0644 "$CFG_RW/allowed_signers"
out=$(LOCK_JOIN_TEST=1 SWARM_TEST_ALLOW_OWNER_PATHS=1 python3 "$RO_TOOLS/lock.py" join --once --board http://127.0.0.1:1 --config-dir "$CFG_RW" --state-dir "$ST1" --work-dir "$WD1" 2>&1)
rc=$?
check "refusal: writable allowed_signers refused" '[ "$rc" -eq 2 ] && has "must be read-only" "$out"'

# Refusal: 0444 allowed_signers inside a WRITABLE directory (rename attack!)
chmod 0444 "$CFG_RW/allowed_signers"
out=$(LOCK_JOIN_TEST=1 SWARM_TEST_ALLOW_OWNER_PATHS=1 python3 "$RO_TOOLS/lock.py" join --once --board http://127.0.0.1:1 --config-dir "$CFG_RW" --state-dir "$ST1" --work-dir "$WD1" 2>&1)
rc=$?
check "refusal: writable directory containing allowed_signers refused" '[ "$rc" -eq 2 ] && has "directory containing allowed_signers must be read-only" "$out"'

# Refusal: symlink to RO allowed_signers placed inside a WRITABLE directory
CFG_SYM="$T/cfg-sym"
mkdir -p "$CFG_SYM"
ln -s "$CFG_RO/allowed_signers" "$CFG_SYM/allowed_signers"
out=$(LOCK_JOIN_TEST=1 SWARM_TEST_ALLOW_OWNER_PATHS=1 python3 "$RO_TOOLS/lock.py" join --once --board http://127.0.0.1:1 --config-dir "$CFG_SYM" --state-dir "$ST1" --work-dir "$WD1" 2>&1)
rc=$?
check "refusal: symlink allowed_signers in writable dir refused" '[ "$rc" -eq 2 ] && has "must not be a symlink" "$out"'

# Refusal: writable config.json
CFG_RW2="$T/cfg-rw2"
mkdir -p "$CFG_RW2"
cp "$CFG_RO/config.json" "$CFG_RW2/config.json"
chmod 0644 "$CFG_RW2/config.json"
out=$(LOCK_JOIN_TEST=1 SWARM_TEST_ALLOW_OWNER_PATHS=1 python3 "$RO_TOOLS/lock.py" join --once --config "$CFG_RW2/config.json" --allowed-signers "$CFG_RO/allowed_signers" --state-dir "$ST1" --work-dir "$WD1" 2>&1)
rc=$?
check "refusal: writable config.json refused" '[ "$rc" -eq 2 ] && has "must be read-only" "$out"'

# Refusal: 0644 private key
chmod 0644 "$ST1/worker_ed25519"
out=$(LOCK_JOIN_TEST=1 SWARM_TEST_ALLOW_OWNER_PATHS=1 python3 "$RO_TOOLS/lock.py" join --once --config-dir "$CFG_RO" --state-dir "$ST1" --work-dir "$WD1" 2>&1)
rc=$?
chmod 0600 "$ST1/worker_ed25519"
check "refusal: 0644 private key refused" '[ "$rc" -eq 2 ] && has "insecure mode 0644" "$out"'

# Refusal: unknown config.json key
CFG_BAD="$T/cfg-bad"
mkdir -p "$CFG_BAD"
printf '{"bogus_key": 1}\n' > "$CFG_BAD/config.json"
cp "$CFG_RO/allowed_signers" "$CFG_BAD/allowed_signers"
cp "$CFG_RO/allowed_signers" "$CFG_BAD/owner_signers"
chmod 0444 "$CFG_BAD/config.json" "$CFG_BAD/allowed_signers" "$CFG_BAD/owner_signers"
chmod 0555 "$CFG_BAD"
out=$(LOCK_JOIN_TEST=1 SWARM_TEST_ALLOW_OWNER_PATHS=1 python3 "$RO_TOOLS/lock.py" join --once --config-dir "$CFG_BAD" --state-dir "$ST1" --work-dir "$WD1" 2>&1)
rc=$?
check "refusal: unknown config.json key refused" '[ "$rc" -eq 2 ] && has "unknown config.json key" "$out"'

# ---------------------------------------------------------------- 3. Git official-branch SHA reachability & dynamic machine.cmake
UPSTREAM="$T/upstream.git"
SEED="$T/seed-repo"
git init --bare -q "$UPSTREAM"
git init -q "$SEED"
git -C "$SEED" config user.email test@example.invalid
git -C "$SEED" config user.name Tester
mkdir -p "$SEED/src/sys/ps3" "$SEED/tools/ci"
echo "# ps3 machine" > "$SEED/src/sys/ps3/machine.cmake"
cat > "$SEED/CMakeLists.txt" <<'EOF'
cmake_minimum_required(VERSION 3.20)
project(fake_xspe NONE)
EOF
cat > "$SEED/tools/ci/run-tests.py" <<'EOF'
#!/usr/bin/env python3
import os, sys
build = sys.argv[sys.argv.index('--build') + 1]
tests = [a for a in sys.argv[1:] if not a.startswith('-') and a != build and not a.isdigit()]
jdir = os.path.join(build, 'Testing', 'run-tests')
os.makedirs(jdir, exist_ok=True)
open(os.path.join(build, 'ran.txt'), 'w').write('\n'.join(tests) + '\n')
cases = []
for n in tests:
    if 'fail' in n:
        cases.append(
            f'<testcase name="{n}" time="0.12" status="fail">'
            f'<failure message="Failed"/>'
            f'<system-out>@everyone ```break``` /home/secret/path 192.168.9.9 mismatch</system-out>'
            f'</testcase>'
        )
    else:
        cases.append(f'<testcase name="{n}" time="0.08" status="run"/>')
open(os.path.join(jdir, 'res.xml'), 'w').write('<testsuite>' + ''.join(cases) + '</testsuite>\n')
sys.exit(1 if any('fail' in n for n in tests) else 0)
EOF
chmod +x "$SEED/tools/ci/run-tests.py"
git -C "$SEED" add .
git -C "$SEED" commit -q -m "official main commit"
OFFICIAL_SHA=$(git -C "$SEED" rev-parse HEAD)
git -C "$SEED" push -q "$UPSTREAM" HEAD:refs/heads/main

# Create a PR-only commit pushed ONLY to refs/pull/99/head (NOT in refs/heads/*!)
git -C "$SEED" checkout -q -b pr-only
echo "pr change" > "$SEED/pr.txt"
git -C "$SEED" add pr.txt
git -C "$SEED" commit -q -m "PR-only commit"
PR_ONLY_SHA=$(git -C "$SEED" rev-parse HEAD)
git -C "$SEED" push -q "$UPSTREAM" HEAD:refs/pull/99/head

out=$(python3 - "$TOOLS" "$T/git-wd" "$UPSTREAM" "$OFFICIAL_SHA" "$PR_ONLY_SHA" <<'PY' 2>&1
import sys
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1])
import lock_join as lj
wd, url, ok_sha, pr_sha = sys.argv[2:6]
bad = []
def ok(name, cond, extra=''):
    print(('ok   ' if cond else 'FAIL ') + name + ('' if cond or not extra else ' :: ' + extra))
    if not cond: bad.append(name)

src, ref, err = lj.ensure_official_sha_and_checkout(wd, url, ok_sha)
ok('git: official refs/heads/main SHA accepted & checked out', src is not None and err == '' and ref.endswith('/main'), err)
machines = lj.discover_machines(src)
ok('machines: dynamic src/sys/*/machine.cmake discovers ps3 & rejects unknown',
   'ps3' in machines and 'bogusbox' not in machines, str(machines))

src2, ref2, err2 = lj.ensure_official_sha_and_checkout(wd, url, pr_sha)
ok('git: refs/pull/99/head SHA refused (not in refs/heads/*)', src2 is None and 'official_branch' in err2, err2)
sys.exit(1 if bad else 0)
PY
)
rc=$?
echo "$out"
check "git official-branch reachability & dynamic machine.cmake" '[ "$rc" -eq 0 ]'

# ---------------------------------------------------------------- 4. --stop, --stop --now, and concurrent join.lock refusal
ST_STOP="$T/st-stop"
WD_STOP="$T/wd-stop"
mkdir -p "$ST_STOP" "$WD_STOP"
cp "$ST1/worker_ed25519" "$ST_STOP/worker_ed25519"
chmod 0600 "$ST_STOP/worker_ed25519"

# Launch worker in background polling dead port, verify 2nd instance refused by join.lock, then --stop --now kills it fast
LOCK_JOIN_TEST=1 SWARM_TEST_ALLOW_OWNER_PATHS=1 python3 "$RO_TOOLS/lock.py" join \
    --config-dir "$CFG_RO" --state-dir "$ST_STOP" --work-dir "$WD_STOP" \
    --board http://127.0.0.1:1 --poll-sec 60 >/dev/null 2>&1 &
WPID=$!
for _ in $(seq 1 40); do [ -f "$ST_STOP/worker.pid" ] && break; sleep 0.05; done

out=$(LOCK_JOIN_TEST=1 SWARM_TEST_ALLOW_OWNER_PATHS=1 python3 "$RO_TOOLS/lock.py" join --once \
    --config-dir "$CFG_RO" --state-dir "$ST_STOP" --work-dir "$WD_STOP" --board http://127.0.0.1:1 2>&1)
rc=$?
check "concurrency: second worker refused by join.lock" '[ "$rc" -eq 2 ] && has "already running" "$out"'

t_start=$SECONDS
out=$(python3 "$RO_TOOLS/lock.py" join --stop --now --state-dir "$ST_STOP" 2>&1)
wait "$WPID" 2>/dev/null || true
elapsed=$((SECONDS - t_start))
check "--stop --now terminates worker within seconds" '[ "$elapsed" -le 5 ] && ! kill -0 "$WPID" 2>/dev/null'

# ---------------------------------------------------------------- 5. Full live swarm_board.py + lock.py join integration
# Fake cmake & ctest on PATH so worker runs full configure + ctest + run-tests.py pipeline locally
FAKE_BIN="$T/fake-bin"
mkdir -p "$FAKE_BIN"
cat > "$FAKE_BIN/cmake" <<'EOF'
#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
bdir = args[args.index('-B') + 1]
os.makedirs(bdir, exist_ok=True)
open(os.path.join(bdir, 'cmake_args.json'), 'w').write(json.dumps({
    'argv': args,
    'env_gpu_backends': os.environ.get('XSPE_CTIL_GPU_BACKENDS', ''),
    'env_vk_driver_files': os.environ.get('VK_DRIVER_FILES', ''),
    'env_vk_icd_filenames': os.environ.get('VK_ICD_FILENAMES', ''),
    'home': os.environ.get('HOME', ''),
}))
sys.exit(0)
EOF
cat > "$FAKE_BIN/run-as-wrapper" <<'EOF'
#!/bin/sh
echo "$HOME" >> "$(dirname "$0")/../run-as.log"
exec "$@"
EOF
chmod +x "$FAKE_BIN/run-as-wrapper"
cat > "$FAKE_BIN/ctest" <<'EOF'
#!/usr/bin/env python3
import json, sys
if '--show-only=json-v1' in sys.argv:
    print(json.dumps({
        'tests': [
            {'name': 'cpu_pass', 'command': ['true'], 'properties': []},
            {'name': 'cpu_fail', 'command': ['false'], 'properties': []},
            {'name': 'gpu_vk_test', 'command': ['true'], 'properties': [
                {'name': 'RUN_SERIAL', 'value': True},
                {'name': 'LABELS', 'value': ['vulkan', 'gpu']},
            ]},
        ]
    }))
    sys.exit(0)
sys.exit(0)
EOF
chmod +x "$FAKE_BIN/cmake" "$FAKE_BIN/ctest"

out=$(PATH="$FAKE_BIN:$PATH" LOCK_JOIN_TEST=1 python3 - "$TOOLS" "$RO_TOOLS" "$T" "$UPSTREAM" "$OFFICIAL_SHA" <<'PY' 2>&1
import json, os, signal, subprocess, sys, time, urllib.error, urllib.request


def late(*_):
    raise TimeoutError('the cases did not end in %d minutes: the line above is where they wait' % (LIMIT // 60))


LIMIT = int(os.environ.get('SWARM_TEST_LIMIT', 900))
signal.signal(signal.SIGALRM, late)
signal.alarm(LIMIT)

tools_dir, ro_tools, tmp, upstream, ok_sha = sys.argv[1:6]
sys.dont_write_bytecode = True
sys.path.insert(0, tools_dir)
import swarm_proto as sp

bad = []
def ok(name, cond, extra=''):
    print(('ok   ' if cond else 'FAIL ') + name + ('' if cond or not extra else ' :: ' + extra))
    if not cond:
        bad.append(name)

def gen_key(name):
    kp = os.path.join(tmp, 'live_' + name)
    subprocess.run(['ssh-keygen', '-t', 'ed25519', '-N', '', '-C', name, '-f', kp],
                   check=True, capture_output=True)
    os.chmod(kp, 0o600)
    pub = sp.normalize_pubkey(open(kp + '.pub').read().strip())
    return kp, pub, sp.pubkey_fingerprint(pub)

k_own, pub_own, fp_own = gen_key('owner')
k_req, pub_req, fp_req = gen_key('req')
k_w1, pub_w1, fp_w1 = gen_key('w1')
k_w1b, pub_w1b, fp_w1b = gen_key('w1b')
k_w2, pub_w2, fp_w2 = gen_key('w2')
k_w3, pub_w3, fp_w3 = gen_key('w3')

owners_rw = os.path.join(tmp, 'owners_rw')
open(owners_rw, 'w').write('owner1 ' + pub_own + '\n')
os.chmod(owners_rw, 0o644)

# Board MUST refuse user-owned 0444 owners_signers WITHOUT --skip-owner-check-for-test (even if ambient env var is set!)
owners_ro_tmp = os.path.join(tmp, 'owners_ro_owned')
open(owners_ro_tmp, 'w').write('owner1 ' + pub_own + '\n')
os.chmod(owners_ro_tmp, 0o444)
r_own_ref = subprocess.run(
    [sys.executable, os.path.join(tools_dir, 'swarm_board.py'),
     '--db', os.path.join(tmp, 'ref_own.db'), '--owners-signers', owners_ro_tmp, '--port', '0', '--no-proxy'],
    capture_output=True, text=True, env=dict(os.environ, SWARM_BOARD_SKIP_OWNER_CHECK='1'), timeout=10,
)
ok('board: refuses user-owned 0444 owners_signers without --skip-owner-check-for-test (ignores ambient env)', r_own_ref.returncode == 2, r_own_ref.stderr)

# Board MUST still refuse 0644 writable owners_signers even WITH --skip-owner-check-for-test
r_ref = subprocess.run(
    [sys.executable, os.path.join(tools_dir, 'swarm_board.py'),
     '--db', os.path.join(tmp, 'ref.db'), '--owners-signers', owners_rw, '--port', '0', '--no-proxy',
     '--skip-owner-check-for-test'],
    capture_output=True, text=True, timeout=10,
)
ok('board: refuses writable 0644 owners_signers even with --skip-owner-check-for-test', r_ref.returncode == 2, r_ref.stderr)

ro_cfg_dir = os.path.join(tmp, 'live-ro-cfg')
os.makedirs(ro_cfg_dir, exist_ok=True)
owners_ro = os.path.join(ro_cfg_dir, 'owners_signers')
allowed_ro = os.path.join(ro_cfg_dir, 'allowed_signers')
cfg_run_as = os.path.join(ro_cfg_dir, 'config.json')
open(owners_ro, 'w').write('owner1 ' + pub_own + '\n')
open(allowed_ro, 'w').write('req1 ' + pub_req + '\n')
open(os.path.join(ro_cfg_dir, 'owner_signers'), 'w').write('owner1 ' + pub_own + '\n')
os.chmod(os.path.join(ro_cfg_dir, 'owner_signers'), 0o444)
open(cfg_run_as, 'w').write(json.dumps({'run_as': [os.path.join(tmp, 'fake-bin', 'run-as-wrapper')],
                                       'wall_ro': [os.path.join(tmp, 'fake-bin')], 'disk_cap_gb': 1e6}) + '\n')
os.chmod(owners_ro, 0o444)
os.chmod(allowed_ro, 0o444)
os.chmod(cfg_run_as, 0o444)
os.chmod(ro_cfg_dir, 0o555)

def start_board(name, extra_args=()):
    db = os.path.join(tmp, f'board_{name}.db')
    pf = os.path.join(tmp, f'board_{name}.port')
    proc = subprocess.Popen(
        [sys.executable, os.path.join(tools_dir, 'swarm_board.py'),
         '--db', db, '--owners-signers', owners_ro, '--port', '0', '--no-proxy', '--port-file', pf,
         '--skip-owner-check-for-test',
         '--max-joins-per-ip-day', '50', '--max-jobs-per-key-hour', '100'] + list(extra_args),
        stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True,
    )
    end = time.monotonic() + 60            # a busy machine takes more than the 4 s of before
    while proc.poll() is None and time.monotonic() < end:
        if os.path.isfile(pf) and os.path.getsize(pf) > 0:
            port = int(open(pf).read().strip())
            return proc, f'http://127.0.0.1:{port}', db
        time.sleep(0.05)
    proc.kill()                            # its stderr has no end while it lives
    raise RuntimeError(f'board {name} failed to start: {proc.stderr.read()}')

def req_json(url, method='GET', body=None):
    data = body.encode('utf-8') if isinstance(body, str) else body
    hdrs = {'Content-Type': 'text/plain; charset=utf-8'} if data is not None else {}
    r = urllib.request.Request(url, data=data, headers=hdrs, method=method)
    try:
        with urllib.request.urlopen(r, timeout=15) as resp:
            code, got = resp.status, json.loads(resp.read().decode('utf-8'))
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read().decode('utf-8', errors='replace'))
    if url.endswith('/api/v1/jobs') and code == 201:
        posted[got['job_id']] = sp.extract_envelope(body, 'JOB')[3]
    return code, got

posted = {}         # job_id: msg_id of the signed job, by which a result names it
procs = []
try:
    # --- Board A: full single-machine worker cycle (join -> approve -> job -> claim -> ping -> result)
    pA, urlA, dbA = start_board('A', ['--audit-rate', '0', '--owner-priority-sec', '0'])
    procs.append(pA)

    code, h = req_json(urlA + '/api/v1/health')
    ok('board: /api/v1/health returns 200 ok', code == 200 and h.get('ok') is True)

    # Register worker w1 via `lock.py join --probe --no-bench --register`
    r_reg = subprocess.run(
        [sys.executable, os.path.join(ro_tools, 'lock.py'), 'join', '--probe', '--no-bench',
         '--register', '--board', urlA, '--key', k_w1, '--worker-id', 'w1'],
        capture_output=True, text=True, timeout=20,
    )
    ok('e2e: lock.py join --probe --register succeeds (201 pending)', r_reg.returncode == 0 and 'pending' in r_reg.stdout, r_reg.stdout + r_reg.stderr)

    # Approve req1 (ask, owner=dravee) & w1 (run, owner=dravee) via `lock.py join --sign-admin`
    for args_adm in (
        ['--action', 'approve', '--target-pubkey', pub_req, '--principal', 'req1', '--owner', 'dravee', '--roles', 'ask'],
        ['--action', 'approve', '--target-pubkey', pub_w1, '--principal', 'w1', '--owner', 'dravee', '--roles', 'run'],
    ):
        ra = subprocess.run(
            [sys.executable, os.path.join(ro_tools, 'lock.py'), 'join', '--sign-admin',
             '--key', k_own, '--board', urlA] + args_adm,
            capture_output=True, text=True, timeout=15,
        )
        ok('e2e: admin approve ' + args_adm[5], ra.returncode == 0, ra.stdout + ra.stderr)

    # Server-side sanitization: board rejects signed JOIN containing @everyone or URL
    evil_join, _ = sp.format_envelope('JOIN', [
        ('v', '2'), ('ts', int(time.time())), ('nonce', sp.new_nonce()),
        ('worker', 'badw'), ('pubkey', pub_w2),
        ('os', 'linux'), ('os_ver', '6.18'), ('arch', 'x86_64'),
        ('cpu', 'Intel @everyone https://evil.example/x'), ('isa', 'avx2'),
        ('cores', '4'), ('threads', '4'), ('ram_gb', '16.0'), ('swap_gb', '0.0'),
        ('disk_gb', '50.0'), ('vulkan', '0'), ('quiet_utc', 'none'),
    ], k_w2)
    c_ej, r_ej = req_json(urlA + '/api/v1/join', 'POST', evil_join)
    ok('board: rejects signed JOIN with @everyone / URL (server-side check_clean_text)',
       c_ej == 400 and r_ej.get('error') == 'leak_detected', str((c_ej, r_ej)))

    evil_res, _ = sp.format_envelope('RESULT', [
        ('v', '2'), ('ts', int(time.time())), ('nonce', sp.new_nonce()),
        ('lease_id', 'lease_deadbeef12'), ('job_id', '1'), ('job_msg', 'e' * 64), ('sha', ok_sha), ('status', 'fail'),
        ('total', '1'), ('passed', '0'), ('failed', '1'), ('skipped', '0'), ('notrun', '0'),
        ('elapsed_s', '1.0'), ('peak_rss_mb', '100'), ('log_sha256', 'a' * 64),
        ('fail_1', '@everyone https://evil.example/leak'),
    ], k_w1)
    c_er, r_er = req_json(urlA + '/api/v1/results', 'POST', evil_res)
    ok('board: rejects signed RESULT with @everyone / URL (server-side check_clean_text)',
       c_er == 400 and r_er.get('error') == 'leak_detected', str((c_er, r_er)))

    # Rightmost X-Forwarded-For IP selection (anti-spoofing)
    import swarm_board as sb_mod
    class _FakeH(sb_mod.SwarmRequestHandler):
        def __init__(self, xff):
            self.headers = {'X-Forwarded-For': xff}
            self.client_address = ('127.0.0.1', 12345)
            self.server = type('S', (), {'trust_proxy_header': 'X-Forwarded-For', 'say_once': lambda *_: None})()
    ok('board: X-Forwarded-For picks rightmost proxy-appended IP (not spoofed leftmost)',
       _FakeH('1.2.3.4, 203.0.113.7')._client_ip() == '203.0.113.7')

    # Submit signed JOB matching both cpu_pass AND gpu_vk_test -> worker MUST exclude gpu_vk_test and enforce -DXSPE_CTIL_GPU_BACKENDS=none!
    job_txt, _ = sp.build_signed_job(ok_sha, 'ps3', 'hle', 'names', 'cpu_pass,gpu_vk_test', k_req)
    c1, resp1 = req_json(urlA + '/api/v1/jobs', 'POST', job_txt)
    ok('e2e: signed JOB accepted (201)', c1 == 201 and resp1.get('job_id') == 1, str(resp1))

    # Replay exact same JOB blob -> refused (msg_id dedup!)
    c_dup, resp_dup = req_json(urlA + '/api/v1/jobs', 'POST', job_txt)
    ok('board: replayed JOB msg_id rejected (409)', c_dup == 409, str((c_dup, resp_dup)))

    # Clock-skew JOB -> 400 with BOTH board_ts= and msg_ts=
    skew_job, _ = sp.build_signed_job(ok_sha, 'ps3', 'hle', 'names', 'cpu_pass', k_req, now=int(time.time()) - 900)
    c_sk, resp_sk = req_json(urlA + '/api/v1/jobs', 'POST', skew_job)
    ok('board: clock-skew rejected with board_ts & msg_ts',
       c_sk == 400 and 'board_ts=' in str(resp_sk) and 'msg_ts=' in str(resp_sk), str(resp_sk))

    # --dry-run verifies job locally without claiming it
    st_w1 = os.path.join(tmp, 'live-st-w1')
    wd_w1 = os.path.join(tmp, 'live-wd-w1')
    env_w = dict(
        os.environ, LOCK_JOIN_TEST='1', SWARM_TEST_ALLOW_OWNER_PATHS='1',
        LOCK_JOIN_FAKE_MEM_AVAIL_GB='18.0', LOCK_JOIN_FAKE_DISK_FREE_GB='50.0',
    )
    r_dry = subprocess.run(
        [sys.executable, os.path.join(ro_tools, 'lock.py'), 'join', '--dry-run',
         '--config', cfg_run_as,
         '--board', urlA, '--git-url', upstream, '--allowed-signers', allowed_ro,
         '--key', k_w1, '--state-dir', st_w1, '--work-dir', wd_w1, '--worker-id', 'w1', '--owner', 'dravee'],
        capture_output=True, text=True, env=env_w, timeout=30,
    )
    ok('e2e: --dry-run verifies job without claiming', r_dry.returncode == 0 and '"job_id": 1' in r_dry.stdout, r_dry.stderr)

    # Under the free-disk floor no job is claimed: --dry-run and --once both say why and leave it open
    for how in ('--dry-run', '--once'):
        r_full = subprocess.run(
            [sys.executable, os.path.join(ro_tools, 'lock.py'), 'join', how,
             '--config', cfg_run_as,
             '--board', urlA, '--git-url', upstream, '--allowed-signers', allowed_ro,
             '--key', k_w1, '--state-dir', st_w1, '--work-dir', wd_w1, '--worker-id', 'w1', '--owner', 'dravee'],
            capture_output=True, text=True, env=dict(env_w, LOCK_JOIN_FAKE_DISK_FREE_GB='1.0'), timeout=30,
        )
        _, st_full = req_json(urlA + '/api/v1/status')
        j_full = next((j for j in st_full.get('jobs', []) if j['job_id'] == 1), {})
        ok('e2e: %s with the disk full defers the job without claiming it' % how,
           r_full.returncode == 0 and 'deferring job #1: disk floor unmet' in r_full.stderr
           and j_full.get('state') == 'open' and not j_full.get('results'), r_full.stderr + str(j_full))

    # Real worker `--once`: claims, sends ping, runs fake cmake/ctest/run-tests.py under run_as, posts signed result!
    r_run = subprocess.run(
        [sys.executable, os.path.join(ro_tools, 'lock.py'), 'join', '--once',
         '--config', cfg_run_as,
         '--board', urlA, '--git-url', upstream, '--allowed-signers', allowed_ro,
         '--key', k_w1, '--state-dir', st_w1, '--work-dir', wd_w1, '--worker-id', 'w1', '--owner', 'dravee'],
        capture_output=True, text=True, env=env_w, timeout=40,
    )
    ok('e2e: lock.py join --once completes job cleanly', r_run.returncode == 0, r_run.stderr)

    # Verify -DXSPE_CTIL_GPU_BACKENDS=none, VK sentinel env, run_as wrapper, AND gpu_vk_test excluded -> status=partial!
    cm_rec = json.load(open(os.path.join(wd_w1, 'zone', 'builds', 'ps3-hle', 'cmake_args.json')))
    ran_tests = open(os.path.join(wd_w1, 'zone', 'builds', 'ps3-hle', 'ran.txt')).read().splitlines()
    ok('e2e GPU safety + run_as: -DXSPE_CTIL_GPU_BACKENDS=none, VK_DRIVER_FILES/VK_ICD_FILENAMES sentinel, run_as wrapper, gpu_vk_test excluded',
       '-DXSPE_CTIL_GPU_BACKENDS=none' in cm_rec['argv']
       and cm_rec['env_gpu_backends'] == 'none'
       and '.no-vk-icd-sentinel.json' in cm_rec['env_vk_driver_files']
       and cm_rec['env_vk_icd_filenames'] == cm_rec['env_vk_driver_files']
       and cm_rec['home'] == '/tmp/home' and open(os.path.join(tmp, 'run-as.log')).read().split() == [os.environ['HOME']] * 2
       and ran_tests == ['cpu_pass'],
       f'argv={cm_rec} ran={ran_tests}')

    # No False Greens: job #1 matched cpu_pass + gpu_vk_test (excluded needs_gpu) -> status MUST be partial (not pass)!
    _, stA = req_json(urlA + '/api/v1/status')
    j1 = next((j for j in stA.get('jobs', []) if j['job_id'] == 1), {})
    r1_rec = (j1.get('results') or [{}])[0]
    ok('e2e no false greens: job #1 with excluded GPU test recorded status=partial & notrun=1',
       j1.get('state') == 'done' and r1_rec.get('status') == 'partial' and r1_rec.get('notrun') == 1, str(j1))

    # Public /api/v1/status privacy: machines entries expose ONLY {name, state, speed}!
    m_pub = stA.get('machines', [{}])[0]
    ok('board privacy: public GET /api/v1/status exposes ONLY {name, state, speed}',
       set(m_pub.keys()) == {'name', 'state', 'speed'}, str(m_pub))

    # lock.py join --status --board URL + local swarm_board.py --db --status
    r_st_cli = subprocess.run(
        [sys.executable, os.path.join(ro_tools, 'lock.py'), 'join', '--status', '--board', urlA],
        capture_output=True, text=True, timeout=15,
    )
    ok('cli: lock.py join --status works against minimal public /status', r_st_cli.returncode == 0 and 'w1' in r_st_cli.stdout, r_st_cli.stdout + r_st_cli.stderr)
    r_db_st = subprocess.run(
        [sys.executable, os.path.join(tools_dir, 'swarm_board.py'), '--db', dbA, '--status'],
        capture_output=True, text=True, timeout=15,
    )
    ok('board: local --db --status shows full operator details (fp, owner)',
       r_db_st.returncode == 0 and 'dravee' in r_db_st.stdout and 'SHA256:' in r_db_st.stdout, r_db_st.stdout[:200])

    # Duplicate approved worker name rejected (409 duplicate_worker_name)
    dup_adm, _ = sp.build_signed_admin('approve', k_own, target_pubkey=pub_w1b, principal='w1', owner='dravee', roles='run')
    c_dn, r_dn = req_json(urlA + '/api/v1/admin', 'POST', dup_adm)
    ok('board: duplicate approved worker name returns 409 duplicate_worker_name',
       c_dn == 409 and r_dn.get('error') == 'duplicate_worker_name', str((c_dn, r_dn)))

    # Pending-results persistence & retry when POST initially fails!
    # Also verify mark_seen=False (RAM-deferred claim) does NOT add msg_id to seen-msgs.json!
    import lock_join as lj_mod
    pend_st = os.path.join(tmp, 'pend-retry-st')
    os.makedirs(pend_st, exist_ok=True)
    j_pend_txt, _ = sp.build_signed_job(ok_sha, 'ps3', 'hle', 'names', 'cpu_pass', k_req)
    _, rj_p = req_json(urlA + '/api/v1/jobs', 'POST', j_pend_txt)
    _, cl_p = req_json(urlA + '/api/v1/claim', 'POST', sp.build_signed_claim(rj_p['job_id'], 5.0, 12.0, 40.0, 2, k_w1)[0])
    res_p_txt, res_p_mid = sp.build_signed_result({
        'lease_id': cl_p['lease_id'], 'job_id': rj_p['job_id'], 'job_msg': posted[rj_p['job_id']], 'sha': ok_sha, 'status': 'pass',
        'total': 1, 'passed': 1, 'failed': 0, 'skipped': 0, 'notrun': 0,
        'elapsed_s': 0.5, 'peak_rss_mb': 100, 'log_sha256': 'a' * 64,
    }, {'cpu_pass': ('pass', 0.5)}, [], k_w1)
    pfile = os.path.join(lj_mod._pending_results_dir(pend_st), 'retry.json')
    lj_mod.atomic_write_json(pfile, {'job_id': rj_p['job_id'], 'msg_id': res_p_mid, 'exp': int(time.time()) + 3600, 'status': 'pass', 'mark_seen': True, 'signed': res_p_txt})
    s_map = {}
    s_path = os.path.join(pend_st, 'seen-msgs.json')
    lj_mod.flush_pending_results(pend_st, 'http://127.0.0.1:1', s_map, s_path)
    kept_on_fail = os.path.isfile(pfile) and res_p_mid not in s_map
    lj_mod.flush_pending_results(pend_st, urlA, s_map, s_path)
    sent_on_retry = (not os.path.isfile(pfile)) and (res_p_mid in s_map)
    ok('worker retry: failed result POST persists and succeeds on retry', kept_on_fail and sent_on_retry)

    # 0 matching tests / all-excluded GPU-only job -> runner_failed (NEVER false green!)
    j_gpu_only, _ = sp.build_signed_job(ok_sha, 'ps3', 'hle', 'names', 'gpu_vk_test', k_req)
    _, rj_go = req_json(urlA + '/api/v1/jobs', 'POST', j_gpu_only)
    r_run_go = subprocess.run(
        [sys.executable, os.path.join(ro_tools, 'lock.py'), 'join', '--once',
         '--config', cfg_run_as,
         '--board', urlA, '--git-url', upstream, '--allowed-signers', allowed_ro,
         '--key', k_w1, '--state-dir', st_w1, '--work-dir', wd_w1, '--worker-id', 'w1', '--owner', 'dravee'],
        capture_output=True, text=True, env=env_w, timeout=40,
    )
    _, stA_go = req_json(urlA + '/api/v1/status')
    j_go_rec = next(j for j in stA_go['jobs'] if j['job_id'] == rj_go['job_id'])
    ok('e2e no false greens: GPU-only job with 0 runnable tests reports runner_failed (not pass)',
       r_run_go.returncode == 0 and j_go_rec['results'] and j_go_rec['results'][0]['status'] == 'runner_failed',
       f'{j_go_rec} rc={r_run_go.returncode} stderr={r_run_go.stderr}')

    # Submit failing job to test end-to-end sanitization (@everyone, backticks, local path, IP)
    job_fail_txt, _ = sp.build_signed_job(ok_sha, 'ps3', 'hle', 'names', 'cpu_fail', k_req)
    c2, resp2 = req_json(urlA + '/api/v1/jobs', 'POST', job_fail_txt)
    ok('e2e: failing job submitted', c2 == 201 and resp2.get('job_id', 0) >= 2)
    r_run2 = subprocess.run(
        [sys.executable, os.path.join(ro_tools, 'lock.py'), 'join', '--once',
         '--config', cfg_run_as,
         '--board', urlA, '--git-url', upstream, '--allowed-signers', allowed_ro,
         '--key', k_w1, '--state-dir', st_w1, '--work-dir', wd_w1, '--worker-id', 'w1', '--owner', 'dravee'],
        capture_output=True, text=True, env=env_w, timeout=40,
    )
    ok('e2e: worker handles failing test & posts sanitized result', r_run2.returncode == 0, r_run2.stderr)
    _, stA2 = req_json(urlA + '/api/v1/status')
    stA2_txt = json.dumps(stA2)
    ok('e2e sanitizer: @everyone, backticks, /home/secret, 192.168.9.9 absent from board status',
       '@everyone' not in stA2_txt and '`' not in stA2_txt and '/home/secret' not in stA2_txt and '192.168.9.9' not in stA2_txt,
       stA2_txt[:300])

    # RAM-deferred claim (mark_seen=False) does NOT poison seen-msgs.json (submitted last on urlA so it doesn't sit ahead of --once!)
    j_def_txt, _ = sp.build_signed_job(ok_sha, 'ps3', 'hle', 'names', 'cpu_pass', k_req)
    _, rj_d = req_json(urlA + '/api/v1/jobs', 'POST', j_def_txt)
    _, cl_d = req_json(urlA + '/api/v1/claim', 'POST', sp.build_signed_claim(rj_d['job_id'], 5.0, 12.0, 40.0, 2, k_w1)[0])
    res_d_txt, res_d_mid = sp.build_signed_result({
        'lease_id': cl_d['lease_id'], 'job_id': rj_d['job_id'], 'job_msg': posted[rj_d['job_id']], 'sha': ok_sha, 'status': 'aborted_low_ram',
        'total': 0, 'passed': 0, 'failed': 0, 'skipped': 0, 'notrun': 0,
        'elapsed_s': 0.1, 'peak_rss_mb': 0, 'log_sha256': '0' * 64,
    }, {}, ['low ram'], k_w1)
    pfile_d = os.path.join(lj_mod._pending_results_dir(pend_st), 'deferred.json')
    lj_mod.atomic_write_json(pfile_d, {'job_id': rj_d['job_id'], 'msg_id': res_d_mid, 'exp': int(time.time()) + 3600, 'status': 'aborted_low_ram', 'mark_seen': False, 'signed': res_d_txt})
    lj_mod.flush_pending_results(pend_st, urlA, s_map, s_path)
    ok('worker retry: RAM-deferred claim (mark_seen=False) does not poison seen-msgs.json',
       (not os.path.isfile(pfile_d)) and (res_d_mid not in s_map))

    # Oversized body >256 KiB rejected with 413
    c_big, _ = req_json(urlA + '/api/v1/jobs', 'POST', 'x' * (260 * 1024))
    ok('board: body > 256 KiB rejected with 413', c_big == 413, str(c_big))

    # --- Board B: owner priority, blind dual-run, 10-min same-owner fallback, subset comparison, ISA divergence, warn-1st/suspend-2nd, canary, revoke cancels open jobs
    pB, urlB, dbB = start_board('B', [
        '--audit-rate', '1.0', '--owner-priority-sec', '2',
        '--cross-owner-fallback-sec', '2', '--lease-ttl-sec', '30',
        '--ping-min-sec', '1', '--ping-max-sec', '2',
    ])
    procs.append(pB)

    def told(jid, db=dbB):
        """What the operator sees of a task: the machines themselves hear only that their result came"""
        out = subprocess.run([sys.executable, os.path.join(tools_dir, 'swarm_board.py'), '--db', db, '--status'],
                             capture_output=True, text=True, timeout=10).stdout
        j = next(j for j in json.loads(out)['jobs'] if j['job_id'] == jid)
        return {'job_state': j['state'], 'trust_state': j['trust_state']}

    def join_and_approve(kp, pub, name, owner, roles, isa_list):
        if 'run' in roles:
            jt, _ = sp.build_signed_join({
                'worker': name, 'pubkey': pub, 'os': 'linux', 'os_ver': '6.18', 'arch': 'x86_64',
                'cpu': 'Test CPU ' + name, 'isa': isa_list, 'cores': 4, 'threads': 8,
                'ram_gb': 16.0, 'swap_gb': 0.0, 'disk_gb': 50.0, 'vulkan': False, 'quiet_utc': 'none',
            }, kp)
            req_json(urlB + '/api/v1/join', 'POST', jt)
        at, _ = sp.build_signed_admin('approve', k_own, target_pubkey=pub, principal=name, owner=owner, roles=roles)
        c, _ = req_json(urlB + '/api/v1/admin', 'POST', at)
        assert c == 200

    join_and_approve(k_req, pub_req, 'req1', 'dravee', 'ask', ['avx2'])
    join_and_approve(k_w1, pub_w1, 'w1', 'dravee', 'run', ['avx2'])
    join_and_approve(k_w1b, pub_w1b, 'w1b', 'dravee', 'run', ['avx2'])
    join_and_approve(k_w2, pub_w2, 'w2', 'liz', 'run', ['avx2', 'avx512f'])
    join_and_approve(k_w3, pub_w3, 'w3', 'fuddles', 'run', ['avx2'])

    # 1. Owner priority window (2s): liz blocked (409), dravee allowed!
    jt1, _ = sp.build_signed_job(ok_sha, 'ps3', 'hle', 'names', 't1', k_req)
    _, rj1 = req_json(urlB + '/api/v1/jobs', 'POST', jt1)
    jid1 = rj1['job_id']

    # Verify blind dual-run: GET /jobs does not leak is_audit
    _, open_jobs = req_json(urlB + '/api/v1/jobs?status=open')
    j_entry = next(x for x in open_jobs['jobs'] if x['job_id'] == jid1)
    ok('board: GET /jobs is blind (no is_audit or expected leaked)',
       'is_audit' not in j_entry and 'expected' not in j_entry and 'slots_needed' not in j_entry)

    cl_liz, _ = sp.build_signed_claim(jid1, 10.0, 12.0, 40.0, 2, k_w2)
    c_prio, r_prio = req_json(urlB + '/api/v1/claim', 'POST', cl_liz)
    ok('board: 60s owner priority blocks other owner during window', c_prio == 409, str(r_prio))

    cl_w1, _ = sp.build_signed_claim(jid1, 10.0, 12.0, 40.0, 2, k_w1)
    c_ok1, r_ok1 = req_json(urlB + '/api/v1/claim', 'POST', cl_w1)
    ok('board: requester owner claims immediately during priority window', c_ok1 == 200)

    # 2. Cross-owner fallback (2s): w1b (same owner dravee) gets the second slot only after w1 answered and 2s more -> verified_same_owner!
    def try_w1b():
        return req_json(urlB + '/api/v1/claim', 'POST', sp.build_signed_claim(jid1, 10.0, 12.0, 40.0, 2, k_w1b)[0])

    def t1_pass(kp, lid):
        return req_json(urlB + '/api/v1/results', 'POST', sp.build_signed_result({
            'lease_id': lid, 'job_id': jid1, 'job_msg': posted[jid1], 'sha': ok_sha, 'status': 'pass',
            'total': 1, 'passed': 1, 'failed': 0, 'skipped': 0, 'notrun': 0,
            'elapsed_s': 1.0, 'peak_rss_mb': 100, 'log_sha256': 'a' * 64,
        }, {'t1': ('pass', 1.0)}, [], kp)[0])

    time.sleep(2.2)
    c_same_early, _ = try_w1b()
    ok('board: an owner\'s second machine gets no slot before the first has answered, however long it waits', c_same_early == 409)
    t1_pass(k_w1, r_ok1['lease_id'])
    c_same_early, _ = try_w1b()
    ok('board: ... nor right after', c_same_early == 409)
    time.sleep(2.2)
    c_same_ok, r_same_ok = try_w1b()
    ok('board: same-owner slot 2 allowed after fallback window', c_same_ok == 200, str(r_same_ok))
    _, rr = t1_pass(k_w1b, r_same_ok['lease_id'])
    ok('board: a machine hears of its result only that it came', set(rr) == {'ok', 'result_id'}, str(rr))
    ok('board: same-owner dual-run tagged verified_same_owner', told(jid1)['trust_state'] == 'verified_same_owner', str(told(jid1)))

    # 3. ISA divergence (avx2 vs avx2,avx512f): job marked isa_divergence, NEITHER worker suspended!
    jt2, _ = sp.build_signed_job(ok_sha, 'ps3', 'hle', 'names', 't2', k_req)
    _, rj2 = req_json(urlB + '/api/v1/jobs', 'POST', jt2)
    jid2 = rj2['job_id']
    time.sleep(2.1)
    _, l_a = req_json(urlB + '/api/v1/claim', 'POST', sp.build_signed_claim(jid2, 5.0, 12.0, 40.0, 2, k_w1)[0])
    _, l_b = req_json(urlB + '/api/v1/claim', 'POST', sp.build_signed_claim(jid2, 5.0, 12.0, 40.0, 2, k_w2)[0])
    req_json(urlB + '/api/v1/results', 'POST', sp.build_signed_result({
        'lease_id': l_a['lease_id'], 'job_id': jid2, 'job_msg': posted[jid2], 'sha': ok_sha, 'status': 'pass',
        'total': 1, 'passed': 1, 'failed': 0, 'skipped': 0, 'notrun': 0,
        'elapsed_s': 1.0, 'peak_rss_mb': 100, 'log_sha256': 'a' * 64,
    }, {'t2': ('pass', 1.0)}, [], k_w1)[0])
    _, r_div = req_json(urlB + '/api/v1/results', 'POST', sp.build_signed_result({
        'lease_id': l_b['lease_id'], 'job_id': jid2, 'job_msg': posted[jid2], 'sha': ok_sha, 'status': 'fail',
        'total': 1, 'passed': 0, 'failed': 1, 'skipped': 0, 'notrun': 0,
        'elapsed_s': 1.0, 'peak_rss_mb': 100, 'log_sha256': 'b' * 64,
    }, {'t2': ('fail', 1.0)}, ['t2: diff'], k_w2)[0])
    _, stB = req_json(urlB + '/api/v1/status')
    w2_rec = next(m for m in stB['machines'] if m['name'] == 'w2')
    r_div = told(jid2)
    ok('board: differing ISA disagreement flagged isa_divergence & NOT suspended',
       r_div.get('job_state') == 'isa_divergence' and w2_rec.get('state') == 'approved', str((r_div, w2_rec)))

    # 3b. One-sided / notrun subset comparison (Linux vs FreeBSD different subsets, shared test agrees -> NO false dispute!)
    jt_sub, _ = sp.build_signed_job(ok_sha, 'ps3', 'hle', 'glob', 'sub_*', k_req)
    _, rj_sub = req_json(urlB + '/api/v1/jobs', 'POST', jt_sub)
    jid_sub = rj_sub['job_id']
    time.sleep(2.1)
    _, ls1 = req_json(urlB + '/api/v1/claim', 'POST', sp.build_signed_claim(jid_sub, 5.0, 12.0, 40.0, 2, k_w1)[0])
    _, ls2 = req_json(urlB + '/api/v1/claim', 'POST', sp.build_signed_claim(jid_sub, 5.0, 12.0, 40.0, 2, k_w3)[0])
    req_json(urlB + '/api/v1/results', 'POST', sp.build_signed_result({
        'lease_id': ls1['lease_id'], 'job_id': jid_sub, 'job_msg': posted[jid_sub], 'sha': ok_sha, 'status': 'partial',
        'total': 3, 'passed': 2, 'failed': 0, 'skipped': 0, 'notrun': 1,
        'elapsed_s': 1.0, 'peak_rss_mb': 100, 'log_sha256': 'a' * 64,
    }, {'sub_common': ('pass', 0.4), 'sub_linux': ('pass', 0.3), 'sub_fbsd': ('notrun', 0.0)}, [], k_w1,
       notrun_reasons={'sub_fbsd': 'unregistered'})[0])
    _, r_sub = req_json(urlB + '/api/v1/results', 'POST', sp.build_signed_result({
        'lease_id': ls2['lease_id'], 'job_id': jid_sub, 'job_msg': posted[jid_sub], 'sha': ok_sha, 'status': 'partial',
        'total': 3, 'passed': 2, 'failed': 0, 'skipped': 0, 'notrun': 1,
        'elapsed_s': 1.0, 'peak_rss_mb': 100, 'log_sha256': 'b' * 64,
    }, {'sub_common': ('pass', 0.5), 'sub_fbsd': ('pass', 0.3), 'sub_linux': ('notrun', 0.0)}, [], k_w3,
       notrun_reasons={'sub_linux': 'unregistered'})[0])
    r_sub = told(jid_sub)
    ok('board: Linux/FreeBSD differing subsets agree on intersection without false dispute',
       r_sub.get('job_state') == 'done' and r_sub.get('trust_state') == 'verified', str(r_sub))

    # 3c. 0-overlap dual-run: pass vs partial(all notrun) AND disjoint fail vs pass MUST stay unverified (NEVER false verified!)
    def run_zero_overlap(name, t1_map, st1, t2_map, st2, nr2=None):
        jt, _ = sp.build_signed_job(ok_sha, 'ps3', 'hle', 'glob', name + '*', k_req)
        _, rj = req_json(urlB + '/api/v1/jobs', 'POST', jt)
        jid = rj['job_id']
        time.sleep(2.1)
        _, l1 = req_json(urlB + '/api/v1/claim', 'POST', sp.build_signed_claim(jid, 5.0, 12.0, 40.0, 2, k_w1)[0])
        _, l2 = req_json(urlB + '/api/v1/claim', 'POST', sp.build_signed_claim(jid, 5.0, 12.0, 40.0, 2, k_w3)[0])
        p1 = sum(1 for v in t1_map.values() if v[0] == 'pass')
        f1 = sum(1 for v in t1_map.values() if v[0] == 'fail')
        n1 = sum(1 for v in t1_map.values() if v[0] == 'notrun')
        req_json(urlB + '/api/v1/results', 'POST', sp.build_signed_result({
            'lease_id': l1['lease_id'], 'job_id': jid, 'job_msg': posted[jid], 'sha': ok_sha, 'status': st1,
            'total': len(t1_map), 'passed': p1, 'failed': f1, 'skipped': 0, 'notrun': n1,
            'elapsed_s': 1.0, 'peak_rss_mb': 100, 'log_sha256': 'a' * 64,
        }, t1_map, [], k_w1)[0])
        p2 = sum(1 for v in t2_map.values() if v[0] == 'pass')
        f2 = sum(1 for v in t2_map.values() if v[0] == 'fail')
        n2 = sum(1 for v in t2_map.values() if v[0] == 'notrun')
        _, r2 = req_json(urlB + '/api/v1/results', 'POST', sp.build_signed_result({
            'lease_id': l2['lease_id'], 'job_id': jid, 'job_msg': posted[jid], 'sha': ok_sha, 'status': st2,
            'total': len(t2_map), 'passed': p2, 'failed': f2, 'skipped': 0, 'notrun': n2,
            'elapsed_s': 1.0, 'peak_rss_mb': 100, 'log_sha256': 'b' * 64,
        }, t2_map, [], k_w3, notrun_reasons=nr2)[0])
        return told(jid)

    r_zo1 = run_zero_overlap(
        'zo1', {'zo1_a': ('pass', 0.4)}, 'pass',
        {'zo1_a': ('notrun', 0.0)}, 'partial', nr2={'zo1_a': 'needs_gpu'},
    )
    ok('board: 0-overlap pass vs partial(all notrun) stays unverified (no false verified)',
       r_zo1.get('job_state') == 'done' and r_zo1.get('trust_state') == 'unverified', str(r_zo1))
    r_zo2 = run_zero_overlap(
        'zo2', {'zo2_a': ('fail', 0.4)}, 'fail',
        {'zo2_b': ('pass', 0.4)}, 'pass',
    )
    ok('board: 0-overlap disjoint fail vs pass stays unverified (no false verified)',
       r_zo2.get('job_state') == 'done' and r_zo2.get('trust_state') == 'unverified', str(r_zo2))

    # 3d. Tie-breaker submitting partial all-notrun (corroborated=False) on disputed pass vs runner_failed MUST NOT verify or strike!
    k_w5, pub_w5, _ = gen_key('w5')
    join_and_approve(k_w5, pub_w5, 'w5', 'owner5', 'run', ['avx2'])
    jt_tb, _ = sp.build_signed_job(ok_sha, 'ps3', 'hle', 'names', 'ztb', k_req)
    _, rj_tb = req_json(urlB + '/api/v1/jobs', 'POST', jt_tb)
    jid_tb = rj_tb['job_id']
    time.sleep(2.1)
    _, ltb1 = req_json(urlB + '/api/v1/claim', 'POST', sp.build_signed_claim(jid_tb, 5.0, 12.0, 40.0, 2, k_w1)[0])
    _, ltb2 = req_json(urlB + '/api/v1/claim', 'POST', sp.build_signed_claim(jid_tb, 5.0, 12.0, 40.0, 2, k_w5)[0])
    req_json(urlB + '/api/v1/results', 'POST', sp.build_signed_result({
        'lease_id': ltb1['lease_id'], 'job_id': jid_tb, 'job_msg': posted[jid_tb], 'sha': ok_sha, 'status': 'pass',
        'total': 1, 'passed': 1, 'failed': 0, 'skipped': 0, 'notrun': 0,
        'elapsed_s': 0.5, 'peak_rss_mb': 100, 'log_sha256': 'a' * 64,
    }, {'ztb': ('pass', 0.5)}, [], k_w1)[0])
    req_json(urlB + '/api/v1/results', 'POST', sp.build_signed_result({
        'lease_id': ltb2['lease_id'], 'job_id': jid_tb, 'job_msg': posted[jid_tb], 'sha': ok_sha, 'status': 'runner_failed',
        'total': 0, 'passed': 0, 'failed': 0, 'skipped': 0, 'notrun': 0,
        'elapsed_s': 0.5, 'peak_rss_mb': 100, 'log_sha256': 'b' * 64,
    }, {}, ['runner err'], k_w5)[0])
    _, ltb3 = req_json(urlB + '/api/v1/claim', 'POST', sp.build_signed_claim(jid_tb, 5.0, 12.0, 40.0, 2, k_w3)[0])
    _, r_tb3 = req_json(urlB + '/api/v1/results', 'POST', sp.build_signed_result({
        'lease_id': ltb3['lease_id'], 'job_id': jid_tb, 'job_msg': posted[jid_tb], 'sha': ok_sha, 'status': 'partial',
        'total': 1, 'passed': 0, 'failed': 0, 'skipped': 0, 'notrun': 1,
        'elapsed_s': 0.5, 'peak_rss_mb': 100, 'log_sha256': 'c' * 64,
    }, {'ztb': ('notrun', 0.0)}, [], k_w3, notrun_reasons={'ztb': 'needs_gpu'})[0])
    r_tb3 = told(jid_tb)
    ok('board: all-notrun tie-breaker (corroborated=False) does not falsely verify or strike peer',
       r_tb3.get('job_state') == 'disputed' and r_tb3.get('trust_state') == 'disputed', str(r_tb3))

    # 4. Same-ISA 2-vs-1 tie-breaker: 1st mismatch WARNS (stays approved, names test), 2nd mismatch SUSPENDS!
    k_w4, pub_w4, _ = gen_key('w4')
    join_and_approve(k_w4, pub_w4, 'w4', 'owner4', 'run', ['avx2'])

    def run_same_isa_dispute(tname):
        jt, _ = sp.build_signed_job(ok_sha, 'ps3', 'hle', 'names', tname, k_req)
        _, rj = req_json(urlB + '/api/v1/jobs', 'POST', jt)
        jid = rj['job_id']
        time.sleep(2.1)
        _, l1 = req_json(urlB + '/api/v1/claim', 'POST', sp.build_signed_claim(jid, 5.0, 12.0, 40.0, 2, k_w1)[0])
        _, l2 = req_json(urlB + '/api/v1/claim', 'POST', sp.build_signed_claim(jid, 5.0, 12.0, 40.0, 2, k_w4)[0])
        req_json(urlB + '/api/v1/results', 'POST', sp.build_signed_result({
            'lease_id': l1['lease_id'], 'job_id': jid, 'job_msg': posted[jid], 'sha': ok_sha, 'status': 'pass',
            'total': 1, 'passed': 1, 'failed': 0, 'skipped': 0, 'notrun': 0,
            'elapsed_s': 1.0, 'peak_rss_mb': 100, 'log_sha256': 'd' * 64,
        }, {tname: ('pass', 1.0)}, [], k_w1)[0])
        _, r_d = req_json(urlB + '/api/v1/results', 'POST', sp.build_signed_result({
            'lease_id': l2['lease_id'], 'job_id': jid, 'job_msg': posted[jid], 'sha': ok_sha, 'status': 'fail',
            'total': 1, 'passed': 0, 'failed': 1, 'skipped': 0, 'notrun': 0,
            'elapsed_s': 1.0, 'peak_rss_mb': 100, 'log_sha256': 'e' * 64,
        }, {tname: ('fail', 1.0)}, [tname + ': lie'], k_w4)[0])
        return jid, told(jid)

    jid_tie1, r_disp1 = run_same_isa_dispute('ttie1')
    ok('board: same-ISA 2-way disagreement enters disputed state', r_disp1.get('job_state') == 'disputed', str(r_disp1))

    # While disputed slot 3 is unfilled: GET /status MUST redact peer results AND different-ISA worker MUST be rejected from claiming slot 3!
    _, st_disp = req_json(urlB + '/api/v1/status')
    j_disp = next(j for j in st_disp['jobs'] if j['job_id'] == jid_tie1)
    ok('board: GET /status hides peer results, and that there is a dispute, while disputed tie-breaker slot is open',
       j_disp.get('results') == [] and j_disp.get('state') == 'open' and 'disputed' not in json.dumps(j_disp)
       and jid_tie1 not in [d['job_id'] for d in st_disp['disputes']], str(j_disp))
    c_isa_cl, r_isa_cl = req_json(urlB + '/api/v1/claim', 'POST', sp.build_signed_claim(jid_tie1, 5.0, 12.0, 40.0, 2, k_w2)[0])
    ok('board: different-ISA worker blocked from claiming disputed tie-breaker slot',
       c_isa_cl == 409 and r_isa_cl.get('error') == 'not_available', str((c_isa_cl, r_isa_cl)))

    _, lt3 = req_json(urlB + '/api/v1/claim', 'POST', sp.build_signed_claim(jid_tie1, 5.0, 12.0, 40.0, 2, k_w3)[0])
    _, r_res1 = req_json(urlB + '/api/v1/results', 'POST', sp.build_signed_result({
        'lease_id': lt3['lease_id'], 'job_id': jid_tie1, 'job_msg': posted[jid_tie1], 'sha': ok_sha, 'status': 'pass',
        'total': 1, 'passed': 1, 'failed': 0, 'skipped': 0, 'notrun': 0,
        'elapsed_s': 1.0, 'peak_rss_mb': 100, 'log_sha256': 'f' * 64,
    }, {'ttie1': ('pass', 1.0)}, [], k_w3)[0])
    _, stB_t1 = req_json(urlB + '/api/v1/status')
    w4_t1 = next(m for m in stB_t1['machines'] if m['name'] == 'w4')
    j_t1 = next(j for j in stB_t1['jobs'] if j['job_id'] == jid_tie1)
    ok('board: 1st same-ISA 2-vs-1 mismatch warns worker (stays approved) & resolves job done/verified',
       w4_t1.get('state') == 'approved' and j_t1.get('state') == 'done' and j_t1.get('trust_state') == 'verified',
       str((r_res1, w4_t1, j_t1)))

    # 2nd same-ISA 2-vs-1 mismatch on w4 -> NOW suspended with test name in suspend_reason!
    jid_tie2, _ = run_same_isa_dispute('ttie2')
    _, lt3_2 = req_json(urlB + '/api/v1/claim', 'POST', sp.build_signed_claim(jid_tie2, 5.0, 12.0, 40.0, 2, k_w3)[0])
    _, r_res2 = req_json(urlB + '/api/v1/results', 'POST', sp.build_signed_result({
        'lease_id': lt3_2['lease_id'], 'job_id': jid_tie2, 'job_msg': posted[jid_tie2], 'sha': ok_sha, 'status': 'pass',
        'total': 1, 'passed': 1, 'failed': 0, 'skipped': 0, 'notrun': 0,
        'elapsed_s': 1.0, 'peak_rss_mb': 100, 'log_sha256': 'f' * 64,
    }, {'ttie2': ('pass', 1.0)}, [], k_w3)[0])
    _, stB_t2 = req_json(urlB + '/api/v1/status')
    w4_t2 = next(m for m in stB_t2['machines'] if m['name'] == 'w4')
    dbB_out = subprocess.run([sys.executable, os.path.join(tools_dir, 'swarm_board.py'), '--db', dbB, '--status'],
                             capture_output=True, text=True, timeout=10).stdout
    ok('board: 2nd same-ISA 2-vs-1 mismatch suspends minority worker & names test',
       w4_t2.get('state') == 'suspended' and 'ttie2' in dbB_out, str((r_res2, w4_t2)))

    # 5. Canary mismatch immediately suspends cheating worker!
    jt3, _ = sp.build_signed_job(ok_sha, 'ps3', 'hle', 'names', 't3', k_req)
    _, rj3 = req_json(urlB + '/api/v1/jobs', 'POST', jt3)
    jid3 = rj3['job_id']
    can_txt, _ = sp.build_signed_admin('canary', k_own, job_id=jid3, expected='t3:pass')
    c_can, _ = req_json(urlB + '/api/v1/admin', 'POST', can_txt)
    ok('board: owner registers canary ground truth', c_can == 200)
    time.sleep(2.1)
    _, l_cheat = req_json(urlB + '/api/v1/claim', 'POST', sp.build_signed_claim(jid3, 5.0, 12.0, 40.0, 2, k_w3)[0])
    _, r_cheat = req_json(urlB + '/api/v1/results', 'POST', sp.build_signed_result({
        'lease_id': l_cheat['lease_id'], 'job_id': jid3, 'job_msg': posted[jid3], 'sha': ok_sha, 'status': 'fail',
        'total': 1, 'passed': 0, 'failed': 1, 'skipped': 0, 'notrun': 0,
        'elapsed_s': 1.0, 'peak_rss_mb': 100, 'log_sha256': 'c' * 64,
    }, {'t3': ('fail', 1.0)}, ['t3: fake'], k_w3)[0])
    _, stB2 = req_json(urlB + '/api/v1/status')
    w3_rec = next(m for m in stB2['machines'] if m['name'] == 'w3')
    ok('board: canary mismatch suspends cheating worker immediately', w3_rec.get('state') == 'suspended', str((r_cheat, w3_rec)))

    # 6. Requester revocation atomically cancels all their open/disputed jobs!
    jt_rev, _ = sp.build_signed_job(ok_sha, 'ps3', 'hle', 'names', 'trev', k_req)
    _, rj_rev = req_json(urlB + '/api/v1/jobs', 'POST', jt_rev)
    rev_txt, _ = sp.build_signed_admin('revoke', k_own, target_fp=fp_req, reason='compromised')
    c_rev, r_rev = req_json(urlB + '/api/v1/admin', 'POST', rev_txt)
    ok('board: revoking requester cancels their open jobs atomically',
       c_rev == 200 and int(r_rev.get('cancelled_jobs', 0)) >= 1, str((c_rev, r_rev)))

    # 7. Stale lease expiry -> requeue -> 2 returns flagged + bad-signature per-IP 429 rate limit + test_timings last-20 cap!
    pC, urlC, dbC = start_board('C', [
        '--audit-rate', '0', '--owner-priority-sec', '0',
        '--lease-ttl-sec', '1', '--max-bad-sigs-per-ip-hour', '2',
    ])
    procs.append(pC)
    req_json(urlC + '/api/v1/admin', 'POST', sp.build_signed_admin('approve', k_own, target_pubkey=pub_req, principal='req1', owner='dravee', roles='ask')[0])
    req_json(urlC + '/api/v1/admin', 'POST', sp.build_signed_admin('approve', k_own, target_pubkey=pub_w1, principal='w1', owner='dravee', roles='run')[0])
    _, rj_fl = req_json(urlC + '/api/v1/jobs', 'POST', sp.build_signed_job(ok_sha, 'ps3', 'hle', 'names', 'tfl', k_req)[0])
    jfl = rj_fl['job_id']
    req_json(urlC + '/api/v1/admin', 'POST', sp.build_signed_admin('approve', k_own, target_pubkey=pub_w1b, principal='w1b', owner='dravee', roles='run')[0])

    def claim_c(kp):
        return req_json(urlC + '/api/v1/claim', 'POST', sp.build_signed_claim(jfl, 5.0, 12.0, 40.0, 1, kp)[0])[0]

    def state_c():
        return next(j for j in req_json(urlC + '/api/v1/status')[1]['jobs'] if j['job_id'] == jfl)

    c_cl1 = claim_c(k_w1)
    time.sleep(2.2)
    jfl_rec = state_c()
    ok('board: a machine that stops pinging gives the task back, and it stays open', c_cl1 == 200 and jfl_rec['state'] == 'open', str(jfl_rec))
    ok('board: ... and is not given it again at once', claim_c(k_w1) == 409)
    c_cl2 = claim_c(k_w1b)
    time.sleep(2.2)
    jfl_rec = state_c()
    ok('board: missed-ping lease returns of 2 machines mark job flagged',
       c_cl2 == 200 and jfl_rec.get('state') == 'flagged' and jfl_rec.get('returns', 0) == 2,
       str(jfl_rec))

    # Bad-signature per-IP rate limit -> 3rd bad sig gets 429, while verify_busy / verify_timeout MUST NOT count!
    sb_busy = sb_mod.SwarmBoard(dbC, owners_ro, max_bad_sigs_per_ip_hour=2)
    orig_pv = sb_busy.sp.parse_and_verify
    def _raise_busy(*a, **kw):
        raise sb_busy.sp.ProtoError('verify_busy', 'busy')
    sb_busy.sp.parse_and_verify = _raise_busy
    busy_codes = []
    busy_txt = sp.build_signed_join({
        'worker': 'busy', 'pubkey': pub_w3, 'os': 'linux', 'os_ver': '6.18', 'arch': 'x86_64', 'cpu': 'Test CPU', 'isa': ['avx2'], 'cores': 4,
        'ram_gb': 16.0, 'swap_gb': 0.0, 'disk_gb': 50.0, 'vulkan': False, 'quiet_utc': 'none'}, k_w3)[0]
    for _ in range(4):
        try:
            sb_busy._verify_msg(busy_txt, 'JOIN', client_ip='198.51.100.9')
        except sb_mod.BoardError as be:
            busy_codes.append((be.status, be.code))
    sb_busy.sp.parse_and_verify = orig_pv
    busy_cnt = sb_busy._count_rate('bad_sig_ip:198.51.100.9', 0)
    sb_busy.close()
    ok('board: verify_busy returns 503 and does NOT count against bad-sig rate limit',
       all(s == 503 and c == 'verify_busy' for s, c in busy_codes) and busy_cnt == 0,
       str((busy_codes, busy_cnt)))

    # Untrusted X-Forwarded-For logs a one-time warning when --trust-proxy-header is unset
    req_xff = urllib.request.Request(urlC + '/api/v1/health', headers={'X-Forwarded-For': '203.0.113.99'}, method='GET')
    with urllib.request.urlopen(req_xff, timeout=10) as _:
        pass
    with urllib.request.urlopen(req_xff, timeout=10) as _:
        pass
    # Terminate board C and check its stderr for startup trust_proxy_header log + exactly 1 untrusted forwarding warning
    pC.terminate()
    try:
        _, errC = pC.communicate(timeout=3)
    except subprocess.TimeoutExpired:
        pC.kill()
        _, errC = pC.communicate()
    procs.remove(pC)
    ok('board: logs trust_proxy_header at startup & warns once on untrusted X-Forwarded-For',
       'trust_proxy_header=none (using peer IP)' in errC
       and errC.count('ignoring forwarding header') == 1, errC)

    # Bad-signature per-IP rate limit -> 3rd bad join gets 429! (on a fresh mini-board D)
    pD, urlD, _dbD = start_board('D', ['--max-bad-sigs-per-ip-hour', '2'])
    procs.append(pD)
    bad_join = busy_txt.replace('\ncpu=Test CPU', '\ncpu=Best CPU')
    c_b1, _ = req_json(urlD + '/api/v1/join', 'POST', bad_join)
    c_b2, _ = req_json(urlD + '/api/v1/join', 'POST', bad_join)
    c_b3, r_b3 = req_json(urlD + '/api/v1/join', 'POST', bad_join)
    ok('board: bad-signature per-IP rate limit returns 429 after cap',
       c_b1 in (401, 403) and c_b2 in (401, 403) and c_b3 == 429, str((c_b1, c_b2, c_b3, r_b3)))

    # test_timings pruned to last 20 per (worker_fp, test_name)
    sb_tmp = sb_mod.SwarmBoard(dbC, owners_ro)
    with sb_tmp._lock:
        sb_tmp._begin_immediate()
        for i in range(25):
            sb_tmp._record_timing_and_prune('t_prune', fp_w1, 1.0 + i * 0.01, int(time.time()) + i)
        sb_tmp._commit()
        cnt = sb_tmp.conn.execute(
            'SELECT COUNT(*) FROM test_timings WHERE test_name = ? AND worker_fp = ?',
            ('t_prune', fp_w1),
        ).fetchone()[0]
    sb_tmp.close()
    ok('board: test_timings pruned to last 20 per (worker_fp, test_name)', cnt == 20, str(cnt))

    # Real-world 2-machine cycle regression checks:
    # (a) worker=<hostname> exempted from forbidden literal scan, while fail/cpu still caught
    sp.assert_no_leaks(
        'version=1\ntype=join\nworker=devola\ncpu=Intel Core i3\n-----BEGIN SSH SIGNATURE-----\n',
        forbidden=('devola',),
    )
    ok('proto: assert_no_leaks allows worker=<hostname> in explicit worker= field', True)
    # OS user named "runner" (e.g. GitHub Actions runner) or "linux"/"build" must NOT abort status=runner_failed / os=linux
    sp.assert_no_leaks(
        'XSPE-SWARM-RESULT-V1\nv=1\nstatus=runner_failed\nos=linux\ncpu=AMD EPYC\nfail_1=all_excluded\n-----BEGIN SSH SIGNATURE-----\n',
        forbidden=('runner', 'linux', 'build', 'status'),
    )
    ok('proto: assert_no_leaks allows closed protocol enum/key words (e.g. USER=runner with status=runner_failed)', True)
    caught_fail_leak = False
    try:
        sp.assert_no_leaks(
            'XSPE-SWARM-RESULT-V1\nv=1\nstatus=runner_failed\ncpu=AMD EPYC\nfail_1=runner leaked here\n-----BEGIN SSH SIGNATURE-----\n',
            forbidden=('runner',),
        )
    except sp.LeakDetected:
        caught_fail_leak = True
    ok('proto: assert_no_leaks still blocks forbidden user "runner" in free-form fail_1 value', caught_fail_leak)
    caught_cpu_leak = False
    try:
        sp.assert_no_leaks(
            'version=1\ntype=join\nworker=devola\ncpu=devola custom\n-----BEGIN SSH SIGNATURE-----\n',
            forbidden=('devola',),
        )
    except sp.LeakDetected:
        caught_cpu_leak = True
    ok('proto: assert_no_leaks still blocks forbidden hostname in non-worker fields', caught_cpu_leak)

    # (b) clean_env appends /usr/sbin:/sbin on FreeBSD so sysctl/dmesg/pciconf are found
    orig_plat = sp.sys.platform
    try:
        sp.sys.platform = 'freebsd16'
        ce = sp.clean_env()
        ce_parts = ce['PATH'].split(os.pathsep)
        ok('proto: clean_env includes /usr/sbin and /sbin on FreeBSD',
           '/usr/sbin' in ce_parts and '/sbin' in ce_parts, ce['PATH'])
    finally:
        sp.sys.platform = orig_plat

    # (c) run_as: the prefix, outside, has its caller's HOME/USER/CLAUDE_LOCK_DIR; what the task has is seen in its own
    #     environment, above ('home')
    import lock_join as lj_mod
    fake_caller = {'HOME': '/fake/owner-home', 'USER': 'owneruser', 'CLAUDE_LOCK_DIR': '/fake/locks', 'XDG_STATE_HOME': '/fake/owner-state',
                   'SECRET': 'x'}
    ok('run_as: outer wrapper sees caller HOME/USER/CLAUDE_LOCK_DIR/XDG_STATE_HOME, and nothing else of his',
       lj_mod.wrap_with_run_as(['a'], ['lock.sh', 'build'], host_env=fake_caller)
       == (['lock.sh', 'build', 'a'], {k: v for k, v in fake_caller.items() if k != 'SECRET'}))
    ok('run_as: without it nothing of the caller is there', lj_mod.wrap_with_run_as(['a'], [], host_env=fake_caller) == (['a'], {}))
finally:
    for p in procs:
        p.terminate()
        try:
            p.wait(timeout=3)
        except subprocess.TimeoutExpired:
            p.kill()

sys.exit(1 if bad else 0)
PY
)
rc=$?
echo "$out"
check "live swarm_board.py + lock.py join full integration suite" '[ "$rc" -eq 0 ]'

[ "$fail" -eq 0 ]
