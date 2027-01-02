#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""swarm_proto.py: shared wire format, OpenSSH ssh-keygen -Y crypto, validators,
and output sanitizer for `swarm_board.py` and `lock_join.py`.

All 7 message types share a single canonical armored envelope:
  -----BEGIN XSPE SWARM <TYPE>-----
  v=2
  ts=<unix-utc>
  nonce=<32-hex>
  <type-specific key=value lines>
  -----END XSPE SWARM <TYPE>-----
  -----BEGIN SSH SIGNATURE-----
  ...
  -----END SSH SIGNATURE-----

Replay protection uses msg_id = sha256(signed_payload_bytes) stored until expiry
(no monotonic per-key seq), so shared keys and out-of-order delivery work cleanly.

v=2 (2027-01): who sends v=1 may be a worker that runs its tasks without a wall, so nobody takes it. A RESULT names
the task by the msg_id of the JOB that was signed (job_msg), and says nothing about the processor: that is what the
machine said when its key was approved. The tests are names or simple patterns (* and ?), never an expression.
"""
import base64
import fnmatch
import getpass
import hashlib
import os
import platform
import re
import secrets
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import time

PROTO_VERSION = '2'
HOW_TO_UPDATE = ('update agent-tools (git pull), and on a machine that takes tasks run as root, again: '
                 'bash tools/swarm-join.sh --name NAME --owner OWNER')
SAME_OWNER = 'only machines of one owner say this, and no other owner has confirmed it'        # what verified_same_owner means
MSG_TYPES = ('JOIN', 'ADMIN', 'REVOKED', 'JOB', 'CLAIM', 'PING', 'RESULT')
NAMESPACES = {
    'JOIN': 'xspe-swarm-join',
    'ADMIN': 'xspe-swarm-admin',
    'REVOKED': 'xspe-swarm-revoked',
    'JOB': 'xspe-swarm-job',
    'CLAIM': 'xspe-swarm-claim',
    'PING': 'xspe-swarm-ping',
    'RESULT': 'xspe-swarm-result',
}
MARKERS = {
    t: ('-----BEGIN XSPE SWARM %s-----' % t, '-----END XSPE SWARM %s-----' % t)
    for t in MSG_TYPES
}
SIG_BEGIN = '-----BEGIN SSH SIGNATURE-----'
SIG_END = '-----END SSH SIGNATURE-----'

MAX_BODY_BYTES = 32768
MAX_CLOCK_SKEW_SEC = 300
MAX_EXP_HORIZON_SEC = 3 * 86400
OWNER_PRIORITY_SEC = 60
CROSS_OWNER_FALLBACK_SEC = 600
PING_MIN_SEC = 30
PING_MAX_SEC = 90
LEASE_TTL_SEC = 3 * PING_MAX_SEC
MAX_JOB_RETURNS = 2
REVOKED_MOST = 400                   # keys in a list of revoked ones: it must fit in a message
MAX_FAIL_LINES = 8
MAX_RESULT_TESTS = 250
MAX_TEST_GLOBS = 16
SSH_VERIFY_TIMEOUT_SEC = 5
SIGN_TIMEOUT_SEC = 300                # somebody may have to type a passphrase

SHA_RE = re.compile(r'^[0-9a-f]{40}$')
SHA256_RE = re.compile(r'^[0-9a-f]{64}$')
NONCE_RE = re.compile(r'^[0-9a-f]{32}$')
FP_RE = re.compile(r'^SHA256:[A-Za-z0-9+/]{43}$')
ID_RE = re.compile(r'^[a-z0-9][a-z0-9_-]{0,31}$')
MACHINE_RE = re.compile(r'^[a-z0-9][a-z0-9_-]{0,31}(?:/[a-z0-9][a-z0-9_-]{0,31})?$')
TEST_NAME_RE = re.compile(r'^[A-Za-z0-9_.:-]{1,128}$')
TEST_GLOB_RE = re.compile(r'^[A-Za-z0-9_.:*?][A-Za-z0-9_.:*?-]{0,127}$')
QUIET_UTC_RE = re.compile(r'^(?:none|(?:[01]\d|2[0-3]):[0-5]\d-(?:[01]\d|2[0-3]):[0-5]\d)$')
PCI_ID_RE = re.compile(r'^[0-9a-f]{4}:[0-9a-f]{4}$')
LEASE_ID_RE = re.compile(r'^[A-Za-z0-9_-]{8,64}$')
UINT_RE = re.compile(r'^[0-9]{1,12}$')
POSINT_RE = re.compile(r'^[1-9][0-9]{0,11}$')
FLOAT_RE = re.compile(r'^[0-9]{1,9}(?:\.[0-9]{1,4})?$')

# what a processor may say that it has: what lock_join.py looks for, and nothing else
ISA_X86 = (
    'sse4_2', 'avx', 'avx2', 'fma', 'bmi2', 'aes',
    'avx512f', 'avx512dq', 'avx512bw', 'avx512vl', 'avx512vbmi',
)
ISA_ARM = ('neon', 'asimd', 'crc32', 'sha2', 'aes', 'dotprod', 'sve', 'sve2')

ALLOWED_MODES = frozenset(('hle', 'mle', 'lle'))
ALLOWED_ROLES = frozenset(('ask', 'run'))
ALLOWED_OS = frozenset(('freebsd', 'linux', 'macos'))
ALLOWED_ARCH = frozenset(('x86_64', 'amd64', 'aarch64', 'arm64', 'ppc64', 'ppc64le', 'riscv64'))
ALLOWED_REQUIRES = frozenset((
    'avx2', 'avx512', 'no-avx512', 'neon',
    'vulkan', 'no-vulkan', 'gpu', 'cpu-only',
    'linux', 'freebsd', 'macos',
))
ALLOWED_RESULT_STATUSES = frozenset((
    'pass', 'partial', 'fail', 'timeout', 'aborted_low_ram',
    'configure_failed', 'build_failed', 'runner_failed', 'refused',
))
ALLOWED_TEST_STATUSES = frozenset(('pass', 'fail', 'timeout', 'skipped', 'notrun'))
WORKER_STATUSES = frozenset(('pending', 'approved', 'warned', 'suspended', 'revoked'))
REASON_TOKEN_RE = re.compile(r'^[A-Za-z0-9_.:-]{1,64}$')

STRIPPED_GPU_ENV_PREFIXES = (
    'VK_', 'CUDA_', 'HIP_', 'ROCR_', 'MESA_', 'LIBGL_', 'SDL_', 'EGL_', 'XDG_SEAT',
)
STRIPPED_GPU_ENV_KEYS = frozenset((
    'DISPLAY', 'WAYLAND_DISPLAY', 'XAUTHORITY', 'DRI_PRIME', 'GPU_DEVICE_ORDINAL',
    '__NV_PRIME_RENDER_OFFLOAD', '__GLX_VENDOR_LIBRARY_NAME', 'GALLIUM_DRIVER',
))


class ProtoError(Exception):
    """Protocol validation, signature, or security error."""

    def __init__(self, code, detail=''):
        self.code = code
        self.detail = detail or code
        super().__init__(self.detail)


class ClockSkewError(ProtoError):
    """Message timestamp outside +/- MAX_CLOCK_SKEW_SEC, reporting both clocks."""

    def __init__(self, board_ts, msg_ts, max_skew=MAX_CLOCK_SKEW_SEC):
        self.board_ts = int(board_ts)
        self.msg_ts = int(msg_ts)
        self.delta_s = self.msg_ts - self.board_ts
        detail = 'clock_skew: board_ts=%d msg_ts=%d delta_s=%+d (max +/-%ds)' % (
            self.board_ts, self.msg_ts, self.delta_s, int(max_skew),
        )
        super().__init__('clock_skew', detail)


class LeakDetected(ProtoError):
    """Fail-closed abort when a forbidden host/secret token survives sanitization."""

    def __init__(self, detail):
        super().__init__('leak_detected', detail)


def clean_env(extra=None):
    """Minimal allowlisted child environment with GPU/display vars stripped."""
    keep = ('PATH', 'LANG', 'LC_ALL', 'LC_CTYPE', 'TZ', 'TMPDIR', 'CC', 'CXX', 'CCACHE_DIR')
    env = {}
    for k in keep:
        if k in os.environ:
            env[k] = os.environ[k]
    if 'PATH' not in env:
        env['PATH'] = '/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin'
    elif sys.platform.startswith('freebsd'):
        parts = env['PATH'].split(os.pathsep)
        for sdir in ('/usr/sbin', '/sbin'):
            if sdir not in parts:
                parts.append(sdir)
        env['PATH'] = os.pathsep.join(parts)
    env['GIT_TERMINAL_PROMPT'] = '0'
    env['GIT_ASKPASS'] = '/usr/bin/false'
    env['GIT_CONFIG_NOSYSTEM'] = '1'
    env['GIT_CONFIG_GLOBAL'] = '/dev/null'
    for k in list(env):
        if k in STRIPPED_GPU_ENV_KEYS or k.startswith(STRIPPED_GPU_ENV_PREFIXES):
            env.pop(k, None)
    if extra:
        for k, v in extra.items():
            if v is None:
                env.pop(k, None)
            else:
                env[k] = str(v)
    return env


def new_nonce():
    return secrets.token_hex(16)


def compute_msg_id(payload_bytes):
    return hashlib.sha256(payload_bytes).hexdigest()


# ---------------------------------------------------------------- OpenSSH pubkeys & ssh-keygen -Y

def normalize_pubkey(pubkey_str):
    """Validate and normalize a single-line OpenSSH Ed25519 public key (`ssh-ed25519 <base64>`).
    Returns normalized 'ssh-ed25519 <b64>' without comments or options."""
    if not isinstance(pubkey_str, str) or '\n' in pubkey_str or '\r' in pubkey_str or '\x00' in pubkey_str:
        raise ProtoError('invalid_pubkey', 'public key must be a single line')
    parts = pubkey_str.strip().split()
    if len(parts) < 2 or parts[0] != 'ssh-ed25519':
        raise ProtoError('invalid_pubkey', 'only ssh-ed25519 public keys are accepted')
    b64 = parts[1]
    try:
        blob = base64.b64decode(b64.encode('ascii'), validate=True)
    except Exception:
        raise ProtoError('invalid_pubkey', 'invalid base64 in ssh-ed25519 key')
    # Verify OpenSSH wire format: uint32(11) + b"ssh-ed25519" + uint32(32) + 32-byte key
    if len(blob) != 4 + 11 + 4 + 32:
        raise ProtoError('invalid_pubkey', 'unexpected ssh-ed25519 wire blob length')
    ktype_len = struct.unpack('>I', blob[:4])[0]
    if ktype_len != 11 or blob[4:15] != b'ssh-ed25519':
        raise ProtoError('invalid_pubkey', 'wire blob key type is not ssh-ed25519')
    pub_len = struct.unpack('>I', blob[15:19])[0]
    if pub_len != 32:
        raise ProtoError('invalid_pubkey', 'wire blob key length is not 32 bytes')
    return 'ssh-ed25519 ' + base64.b64encode(blob).decode('ascii')


def pubkey_fingerprint(pubkey_str):
    """Return canonical OpenSSH SHA256 fingerprint ('SHA256:...') for an Ed25519 pubkey."""
    norm = normalize_pubkey(pubkey_str)
    blob = base64.b64decode(norm.split()[1].encode('ascii'))
    digest = hashlib.sha256(blob).digest()
    return 'SHA256:' + base64.b64encode(digest).decode('ascii').rstrip('=')


def check_readonly_path(path, label, check_parent=False, *, allow_owner_for_test=False,
                        euid=None, stat_fn=None, lstat_fn=None, access_fn=None):
    """Refuse if PATH or ANY ancestor directory up to / is writable by or owned by the current user
    (a file owner can chmod 0444 back to 0644 or rename inside an owned ancestor directory).
    Rejects symlinks when check_parent=True to block symlink-in-writable-dir bypass."""
    if stat_fn is None:
        stat_fn = os.stat
    if lstat_fn is None:
        lstat_fn = os.lstat
    if access_fn is None:
        access_fn = os.access
    if euid is None:
        euid = os.geteuid() if hasattr(os, 'geteuid') else -1

    try:
        lst = lstat_fn(path)
    except OSError:
        raise ProtoError('missing_trust_path', '%s does not exist: %s' % (label, path))

    if check_parent and stat.S_ISLNK(lst.st_mode):
        raise ProtoError('insecure_trust_path', '%s must not be a symlink: %s' % (label, path))

    real = os.path.realpath(path) if stat_fn is os.stat else path
    try:
        st = stat_fn(real)
    except OSError:
        raise ProtoError('missing_trust_path', '%s does not exist: %s' % (label, path))

    if (st.st_mode & 0o022) != 0:
        raise ProtoError('insecure_trust_path', '%s must not be group/world-writable (mode %04o): %s' % (
            label, stat.S_IMODE(st.st_mode), path))
    if not allow_owner_for_test and euid >= 0 and st.st_uid == euid:
        raise ProtoError('insecure_trust_path', '%s must not be owned by the worker user (uid %d): %s' % (
            label, euid, path))
    if stat_fn is os.stat and access_fn(real, os.W_OK):
        raise ProtoError('insecure_trust_path', '%s must be read-only to the worker user (current process can write): %s' % (
            label, path))

    # Walk EVERY ancestor directory up to / for both abspath and realpath
    roots_to_walk = [os.path.dirname(os.path.abspath(path))]
    real_parent = os.path.dirname(real)
    if real_parent not in roots_to_walk:
        roots_to_walk.append(real_parent)

    visited = set()
    for start_dir in roots_to_walk:
        cur = start_dir
        while cur and cur not in visited:
            visited.add(cur)
            try:
                pst = stat_fn(cur)
            except OSError:
                raise ProtoError('missing_trust_path', 'ancestor directory missing for %s: %s' % (label, cur))
            sticky = bool(pst.st_mode & stat.S_ISVTX)
            if not allow_owner_for_test and euid >= 0 and pst.st_uid == euid:
                raise ProtoError(
                    'insecure_trust_path',
                    'ancestor directory of %s must not be owned by the worker user (uid %d): %s'
                    % (label, euid, cur),
                )
            if (pst.st_mode & 0o022) != 0 and not sticky:
                raise ProtoError(
                    'insecure_trust_path',
                    'ancestor directory of %s must not be group/world-writable (mode %04o): %s'
                    % (label, stat.S_IMODE(pst.st_mode), cur),
                )
            if stat_fn is os.stat and cur == start_dir and check_parent and access_fn(cur, os.W_OK):
                raise ProtoError(
                    'insecure_trust_path',
                    'directory containing %s must be read-only to the worker user: %s' % (label, cur),
                )
            if stat_fn is os.stat and not sticky and not allow_owner_for_test and access_fn(cur, os.W_OK):
                raise ProtoError(
                    'insecure_trust_path',
                    'ancestor directory of %s must not be writable by the worker user: %s' % (label, cur),
                )
            nxt = os.path.dirname(cur)
            if nxt == cur:
                break
            cur = nxt


def check_secret_file_0600(path, label='secret file'):
    """Refuse if PATH is missing, a symlink, non-regular, or accessible by group/other."""
    if not os.path.exists(path):
        raise ProtoError('missing_secret', '%s not found: %s' % (label, path))
    if os.path.islink(path):
        raise ProtoError('insecure_secret', '%s must be a regular file, not a symlink: %s' % (label, path))
    st = os.stat(path)
    if not stat.S_ISREG(st.st_mode):
        raise ProtoError('insecure_secret', '%s must be a regular file: %s' % (label, path))
    mode = stat.S_IMODE(st.st_mode)
    if (mode & 0o077) != 0:
        raise ProtoError('insecure_secret', '%s has insecure mode %04o (must be 0600 or 0400)' % (label, mode))


def load_allowed_signers_fps(allowed_signers_path):
    """Parse an OpenSSH allowed_signers file into {principal: fp} and {fp: (principal, norm_pubkey)}."""
    by_principal = {}
    by_fp = {}
    with open(allowed_signers_path, 'r', encoding='utf-8') as f:
        for raw in f:
            line = raw.strip()
            if not line or line.startswith('#'):
                continue
            parts = line.split()
            if len(parts) < 3:
                continue
            principal = parts[0]
            # Handle optional options column (e.g. namespaces="...")
            idx = 1
            while idx < len(parts) - 1 and parts[idx] != 'ssh-ed25519':
                idx += 1
            if idx >= len(parts) - 1 or parts[idx] != 'ssh-ed25519':
                continue
            try:
                norm = normalize_pubkey(' '.join(parts[idx:idx + 2]))
                fp = pubkey_fingerprint(norm)
            except ProtoError:
                continue
            by_principal[principal] = fp
            by_fp[fp] = (principal, norm)
    return by_principal, by_fp


def sign_bytes(payload_bytes, namespace, key_path):
    """Sign PAYLOAD_BYTES with OpenSSH `ssh-keygen -Y sign` under NAMESPACE."""
    check_secret_file_0600(key_path, 'signing key')
    try:
        # a key with a passphrase: an agent that has it signs, or ssh-keygen asks at the terminal. Without both it fails at once
        r = subprocess.run(
            ['ssh-keygen', '-Y', 'sign', '-n', namespace, '-f', key_path],
            input=payload_bytes, capture_output=True, timeout=SIGN_TIMEOUT_SEC,
            env=clean_env({k: os.environ[k] for k in ('SSH_AUTH_SOCK',) if k in os.environ}),
        )
    except subprocess.TimeoutExpired:
        raise ProtoError('sign_failed', 'ssh-keygen -Y sign had no passphrase after %d s' % SIGN_TIMEOUT_SEC)
    if r.returncode != 0:
        why = r.stderr.decode('utf-8', errors='replace').strip().splitlines()
        raise ProtoError('sign_failed', 'ssh-keygen -Y sign failed (rc=%d): %s' % (r.returncode, why[-1] if why else ''))
    sig = r.stdout.decode('utf-8', errors='replace')
    if SIG_BEGIN not in sig or SIG_END not in sig:
        raise ProtoError('sign_failed', 'ssh-keygen -Y sign produced invalid output')
    return sig.strip() + '\n'


def signature_fingerprint(sig_text):
    """The fingerprint of the key that an SSH signature names, read from the signature itself without ssh-keygen, so that
    who verifies can turn away a key it does not know before it costs a process. '' when it is no ed25519 signature.
    It proves nothing: anybody can write another's key there."""
    try:
        blob = base64.b64decode(''.join(sig_text.replace(SIG_BEGIN, '').replace(SIG_END, '').split()), validate=True)
        size = int.from_bytes(blob[10:14], 'big')
        if blob[:10] != b'SSHSIG\x00\x00\x00\x01' or len(blob) < 14 + size:
            return ''
        return pubkey_fingerprint('ssh-ed25519 ' + base64.b64encode(blob[14:14 + size]).decode('ascii'))
    except (ValueError, ProtoError):
        return ''


def _run_verify_with_file(payload_bytes, sig_text, namespace, allowed_signers_path,
                          timeout=SSH_VERIFY_TIMEOUT_SEC, sem=None):
    """Run ssh-keygen -Y find-principals + verify against ALLOWED_SIGNERS_PATH.
    Returns (principal, '') or (None, reason)."""
    if not os.path.isfile(allowed_signers_path):
        return None, 'allowed_signers_missing'
    sig_path = None
    acquired = False
    try:
        if sem is not None:
            if not sem.acquire(timeout=timeout):
                return None, 'verify_busy'
            acquired = True
        fd, sig_path = tempfile.mkstemp(prefix='xspe-sig-', suffix='.sig')
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, 'w', encoding='utf-8') as f:
            f.write(sig_text.strip() + '\n')
        fp_proc = subprocess.run(
            ['ssh-keygen', '-Y', 'find-principals', '-f', allowed_signers_path, '-s', sig_path],
            capture_output=True, text=True, env=clean_env(), timeout=timeout,
        )
        if fp_proc.returncode != 0:
            return None, 'untrusted_signer'
        principals = [l.strip() for l in fp_proc.stdout.splitlines() if l.strip()]
        if not principals:
            return None, 'untrusted_signer'
        for principal in principals:
            v = subprocess.run(
                ['ssh-keygen', '-Y', 'verify', '-f', allowed_signers_path,
                 '-I', principal, '-n', namespace, '-s', sig_path],
                input=payload_bytes, capture_output=True, env=clean_env(), timeout=timeout,
            )
            if v.returncode == 0:
                return principal, ''
        return None, 'bad_signature_or_namespace'
    except subprocess.TimeoutExpired:
        return None, 'verify_timeout'
    except (OSError, subprocess.SubprocessError) as e:
        return None, 'verify_error:%s' % type(e).__name__
    finally:
        if sig_path:
            try:
                os.unlink(sig_path)
            except OSError:
                pass
        if acquired:
            sem.release()


def verify_against_file(payload_bytes, sig_text, namespace, allowed_signers_path,
                        timeout=SSH_VERIFY_TIMEOUT_SEC, sem=None):
    """Verify signature against an allowed_signers file.
    Returns (principal, fp, '') or (None, None, reason)."""
    principal, err = _run_verify_with_file(
        payload_bytes, sig_text, namespace, allowed_signers_path, timeout=timeout, sem=sem,
    )
    if not principal:
        return None, None, err
    # the key that signed, not the one that the file has under this name: two lines may have the same one
    return principal, signature_fingerprint(sig_text), ''


def verify_against_pubkeys(payload_bytes, sig_text, namespace, entries,
                           timeout=SSH_VERIFY_TIMEOUT_SEC, sem=None):
    """Verify signature against an iterable of (principal, pubkey_str) pairs.
    Returns (principal, fp, '') or (None, None, reason)."""
    lines = []
    for principal, pub in entries:
        try:
            lines.append('%s %s' % (principal, normalize_pubkey(pub)))
        except ProtoError:
            continue
    if not lines:
        return None, None, 'no_allowed_keys'
    signers_path = None
    try:
        fd, signers_path = tempfile.mkstemp(prefix='xspe-signers-', suffix='.txt')
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, 'w', encoding='utf-8') as f:
            f.write('\n'.join(lines) + '\n')
        principal, err = _run_verify_with_file(
            payload_bytes, sig_text, namespace, signers_path, timeout=timeout, sem=sem,
        )
        if not principal:
            return None, None, err
        return principal, signature_fingerprint(sig_text), ''
    finally:
        if signers_path:
            try:
                os.unlink(signers_path)
            except OSError:
                pass


# ---------------------------------------------------------------- Envelope extraction & formatting

def _extract_single_block(text, begin_marker, end_marker):
    b_pat = begin_marker + '\n'
    e_pat = '\n' + end_marker
    first_b = text.find(b_pat)
    if first_b < 0 or text.find(b_pat, first_b + len(b_pat)) >= 0:
        return None
    start = first_b + len(b_pat)
    first_e = text.find(e_pat, start)
    if first_e < 0 or text.find(e_pat, first_e + len(e_pat)) >= 0:
        return None
    return text[start:first_e]


def extract_envelope(raw_text, msg_type):
    """Extract canonical payload bytes, kv dict, signature block, msg_id, and normalized raw text."""
    if msg_type not in MARKERS:
        raise ProtoError('unknown_type', 'unknown message type: %s' % msg_type)
    if not isinstance(raw_text, str):
        raise ProtoError('invalid_body', 'message body must be text')
    raw_bytes = raw_text.encode('utf-8', errors='replace')
    if len(raw_bytes) == 0 or len(raw_bytes) > MAX_BODY_BYTES:
        raise ProtoError('oversized_body', 'body size %d out of range (1..%d)' % (len(raw_bytes), MAX_BODY_BYTES))

    norm = raw_text.replace('\r\n', '\n').replace('\r', '\n').strip()
    if norm.startswith('```'):
        lines = norm.splitlines()
        if len(lines) >= 3 and lines[-1].strip() == '```':
            norm = '\n'.join(lines[1:-1]).strip()

    begin_m, end_m = MARKERS[msg_type]
    inner = _extract_single_block(norm, begin_m, end_m)
    if inner is None:
        raise ProtoError('missing_envelope', 'missing or duplicated %s block' % begin_m)
    sig_inner = _extract_single_block(norm, SIG_BEGIN, SIG_END)
    if sig_inner is None:
        raise ProtoError('missing_signature', 'missing or duplicated SSH signature block')

    payload_text = inner + '\n'
    payload_bytes = payload_text.encode('utf-8')
    sig_text = '%s\n%s\n%s\n' % (SIG_BEGIN, sig_inner, SIG_END)
    canonical_raw = '%s\n%s%s\n%s' % (begin_m, payload_text, end_m, sig_text)

    fields = {}
    for line in inner.split('\n'):
        if '=' not in line:
            raise ProtoError('malformed_line', 'expected key=value line')
        k, v = line.split('=', 1)
        if not k or k in fields:
            raise ProtoError('duplicate_or_empty_key', 'invalid key: %s' % k)
        fields[k] = v

    return payload_bytes, fields, sig_text, compute_msg_id(payload_bytes), canonical_raw


def format_envelope(msg_type, ordered_pairs, key_path):
    """Format canonical envelope from (key, value) pairs, sign with SSH key, return (armored, msg_id)."""
    if msg_type not in MARKERS:
        raise ProtoError('unknown_type', 'unknown message type: %s' % msg_type)
    lines = []
    seen = set()
    for k, v in ordered_pairs:
        if k in seen:
            raise ProtoError('duplicate_key', 'duplicate key: %s' % k)
        seen.add(k)
        s = str(v)
        if '\n' in s or '\r' in s or '\x00' in s:
            raise ProtoError('invalid_value', 'control character in field %s' % k)
        lines.append('%s=%s' % (k, s))
    payload_text = '\n'.join(lines) + '\n'
    payload_bytes = payload_text.encode('utf-8')
    sig_text = sign_bytes(payload_bytes, NAMESPACES[msg_type], key_path)
    begin_m, end_m = MARKERS[msg_type]
    armored = '%s\n%s%s\n%s' % (begin_m, payload_text, end_m, sig_text)
    return armored, compute_msg_id(payload_bytes)


# ---------------------------------------------------------------- Field validators

def validate_test_globs(csv_str):
    """1 to 16 patterns with a comma between them: * is any number of letters, ? is one"""
    globs = csv_str.split(',')
    if len(globs) > MAX_TEST_GLOBS:
        raise ProtoError('invalid_tests', 'at most %d patterns, and these are %d' % (MAX_TEST_GLOBS, len(globs)))
    for g in globs:
        if not TEST_GLOB_RE.match(g):
            raise ProtoError('invalid_tests', 'invalid pattern: %.140s (a test name in which * is any number of letters and ? is one)' % g)
    return globs


def pick_tests(tests_kind, tests, registered):
    """(those of the REGISTERED tests that a job asks for, the names that it asks for and that are not there)"""
    if tests_kind == 'names':
        return [n for n in tests if n in registered], [n for n in tests if n not in registered]
    return [n for n in sorted(registered) if any(fnmatch.fnmatchcase(n, g) for g in tests)], []


def validate_test_names(csv_str):
    if not csv_str:
        raise ProtoError('invalid_tests', 'test names list is empty')
    names = [x for x in csv_str.split(',') if x]
    if not names or len(names) != len(csv_str.split(',')) or len(names) > 200:
        raise ProtoError('invalid_tests', 'test names must be 1..200 comma-separated identifiers')
    for n in names:
        if n.startswith('-') or not TEST_NAME_RE.match(n):
            raise ProtoError('invalid_tests', 'invalid test name: %s' % n)
    return names


def validate_requires(csv_str):
    if csv_str in ('', 'none'):
        return []
    tags = csv_str.split(',')
    bad = [t for t in tags if t not in ALLOWED_REQUIRES]
    if bad:
        raise ProtoError('invalid_requires', 'disallowed requires tag(s): %s' % ','.join(bad[:5]))
    return sorted(set(tags))


def parse_isa_csv(csv_str):
    if csv_str in ('', 'none'):
        return []
    tags = csv_str.split(',')
    for t in tags:
        if t not in ISA_X86 and t not in ISA_ARM:
            raise ProtoError('invalid_isa', 'not an ISA extension that counts here: %.24s' % t)
    return sorted(set(tags))


def check_version(fields):
    v = fields.get('v', '')
    if v != PROTO_VERSION:
        raise ProtoError('unsupported_version', 'this message is v=%s and v=%s is needed: %s' % (
            v if UINT_RE.match(v) else '?', PROTO_VERSION, HOW_TO_UPDATE))


def _check_common_header(fields, now=None, check_ts=True, max_skew=MAX_CLOCK_SKEW_SEC):
    check_version(fields)
    if 'seq' in fields:
        raise ProtoError('unexpected_field', 'seq is not used; replay protection uses msg_id + nonce')
    nonce = fields.get('nonce', '')
    if not NONCE_RE.match(nonce):
        raise ProtoError('invalid_nonce', 'nonce must be 32 lowercase hex characters')
    ts_s = fields.get('ts', '')
    if not POSINT_RE.match(ts_s):
        raise ProtoError('invalid_ts', 'ts must be a positive unix timestamp')
    msg_ts = int(ts_s)
    board_ts = int(time.time()) if now is None else int(now)
    if check_ts and abs(msg_ts - board_ts) > max_skew:
        raise ClockSkewError(board_ts, msg_ts, max_skew=max_skew)
    return msg_ts, nonce, board_ts


def _req_keys(fields, required, optional=()):
    allowed = set(required) | set(optional)
    missing = sorted(set(required) - set(fields))
    extra = sorted(set(fields) - allowed)
    if missing:
        raise ProtoError('missing_fields', 'missing field(s): %s' % ','.join(missing))
    if extra:
        raise ProtoError('unexpected_fields', 'unexpected field(s): %s' % ','.join(extra))


def check_clean_text(text, field_name):
    """Server-side fail-closed guard rejecting backticks, mentions, URLs, local paths, and IPv4."""
    if not text:
        return
    if '`' in text:
        raise LeakDetected('%s contains backtick' % field_name)
    if re.search(r'@everyone|@here|<@[!&]?\d+>', text, re.IGNORECASE):
        raise LeakDetected('%s contains mention token' % field_name)
    if re.search(r'(?:https?|ssh|ftp)://|\bgit@', text, re.IGNORECASE):
        raise LeakDetected('%s contains URL' % field_name)
    if re.search(r'(?<![A-Za-z0-9_])~[/\\]|(?<![A-Za-z0-9_])/(?:home|usr|var|tmp|etc|opt|root|mnt|media|Users|private|Volumes|proc|sys|dev|run|srv)/|[A-Za-z]:\\', text):
        raise LeakDetected('%s contains local path' % field_name)
    if re.search(r'\b(?:\d{1,3}\.){3}\d{1,3}\b', text):
        raise LeakDetected('%s contains IPv4 address' % field_name)


def validate_join_fields(fields, now=None, check_ts=True):
    msg_ts, nonce, _ = _check_common_header(fields, now=now, check_ts=check_ts)
    _req_keys(fields, (
        'v', 'ts', 'nonce', 'worker', 'pubkey', 'os', 'os_ver', 'arch',
        'cpu', 'isa', 'cores', 'ram_gb', 'swap_gb', 'disk_gb', 'vulkan', 'quiet_utc',
    ), optional=('threads', 'gpus', 'probe_tests'))
    worker = fields['worker']
    if not ID_RE.match(worker) or worker == 'any':
        raise ProtoError('invalid_worker', 'invalid worker id: %s' % worker)
    norm_pub = normalize_pubkey(fields['pubkey'])
    fp = pubkey_fingerprint(norm_pub)
    os_name = fields['os']
    if os_name not in ALLOWED_OS:
        raise ProtoError('invalid_os', 'unsupported os: %s' % os_name)
    os_ver = fields['os_ver']
    if not re.match(r'^[A-Za-z0-9._-]{1,32}$', os_ver):
        raise ProtoError('invalid_os_ver', 'invalid os_ver')
    arch = fields['arch']
    if arch not in ALLOWED_ARCH:
        raise ProtoError('invalid_arch', 'unsupported arch: %s' % arch)
    cpu = fields['cpu']
    if not (1 <= len(cpu) <= 96):
        raise ProtoError('invalid_cpu', 'invalid cpu string')
    check_clean_text(cpu, 'cpu')
    isa = parse_isa_csv(fields['isa'])
    if not POSINT_RE.match(fields['cores']):
        raise ProtoError('invalid_cores', 'cores must be a positive integer')
    threads_raw = fields.get('threads')
    if threads_raw is not None and not POSINT_RE.match(threads_raw):
        raise ProtoError('invalid_threads', 'threads must be a positive integer')
    for k in ('ram_gb', 'swap_gb', 'disk_gb'):
        if not FLOAT_RE.match(fields[k]):
            raise ProtoError('invalid_number', '%s must be a non-negative number' % k)
    if fields['vulkan'] not in ('0', '1'):
        raise ProtoError('invalid_vulkan', 'vulkan must be 0 or 1')
    gpus = []
    gpus_raw = fields.get('gpus', 'none')
    if gpus_raw not in ('', 'none'):
        for g in gpus_raw.split(','):
            if not PCI_ID_RE.match(g):
                raise ProtoError('invalid_gpus', 'invalid PCI vendor:device id: %s' % g)
            gpus.append(g)
        gpus = sorted(set(gpus))
    if not QUIET_UTC_RE.match(fields['quiet_utc']):
        raise ProtoError('invalid_quiet_utc', 'quiet_utc must be none or HH:MM-HH:MM')
    probe_tests = {}
    pt_raw = fields.get('probe_tests', 'none')
    if pt_raw not in ('', 'none'):
        items = pt_raw.split(',')
        if len(items) > 32:
            raise ProtoError('invalid_probe_tests', 'too many probe_tests')
        for item in items:
            if ':' not in item:
                raise ProtoError('invalid_probe_tests', 'malformed probe_tests entry')
            tname, tsec = item.rsplit(':', 1)
            if not TEST_NAME_RE.match(tname) or not FLOAT_RE.match(tsec):
                raise ProtoError('invalid_probe_tests', 'invalid probe_tests entry: %s' % item)
            probe_tests[tname] = float(tsec)
    return {
        'ts': msg_ts, 'nonce': nonce, 'worker': worker, 'pubkey': norm_pub, 'fp': fp,
        'os': os_name, 'os_ver': os_ver, 'arch': arch, 'cpu': cpu, 'isa': isa,
        'cores': int(fields['cores']), 'threads': int(threads_raw) if threads_raw else int(fields['cores']),
        'ram_gb': float(fields['ram_gb']),
        'swap_gb': float(fields['swap_gb']), 'disk_gb': float(fields['disk_gb']),
        'vulkan': fields['vulkan'] == '1', 'gpus': gpus, 'quiet_utc': fields['quiet_utc'],
        'probe_tests': probe_tests,
    }


def validate_admin_fields(fields, now=None, check_ts=True):
    msg_ts, nonce, _ = _check_common_header(fields, now=now, check_ts=check_ts)
    action = fields.get('action', '')
    if action == 'approve':
        _req_keys(fields, ('v', 'ts', 'nonce', 'action', 'target_pubkey', 'principal', 'owner', 'roles'),
                  optional=('target_fp', 'reason'))
        norm_pub = normalize_pubkey(fields['target_pubkey'])
        fp = pubkey_fingerprint(norm_pub)
        if fields.get('target_fp') and fields['target_fp'] != fp:
            raise ProtoError('fp_mismatch', 'target_fp does not match target_pubkey')
        principal = fields['principal']
        owner = fields['owner']
        if not ID_RE.match(principal) or principal == 'any':
            raise ProtoError('invalid_principal', 'invalid principal')
        if not ID_RE.match(owner) or owner == 'any':
            raise ProtoError('invalid_owner', 'invalid owner')
        roles = sorted(set(fields['roles'].split(',')))
        if not roles or any(r not in ALLOWED_ROLES for r in roles):
            raise ProtoError('invalid_roles', 'roles must be ask, run, or ask,run')
        reason = fields.get('reason', '')
        if len(reason) > 120:
            raise ProtoError('invalid_reason', 'invalid reason')
        check_clean_text(reason, 'reason')
        return {
            'ts': msg_ts, 'nonce': nonce, 'action': 'approve',
            'target_pubkey': norm_pub, 'target_fp': fp,
            'principal': principal, 'owner': owner, 'roles': roles, 'reason': reason,
        }
    if action == 'revoke':
        _req_keys(fields, ('v', 'ts', 'nonce', 'action', 'target_fp'), optional=('reason',))
        fp = fields['target_fp']
        if not FP_RE.match(fp):
            raise ProtoError('invalid_fp', 'invalid target_fp')
        reason = fields.get('reason', '')
        if len(reason) > 120:
            raise ProtoError('invalid_reason', 'invalid reason')
        check_clean_text(reason, 'reason')
        return {'ts': msg_ts, 'nonce': nonce, 'action': 'revoke', 'target_fp': fp, 'reason': reason}
    if action == 'canary':
        _req_keys(fields, ('v', 'ts', 'nonce', 'action', 'job_id', 'expected'), optional=('reason',))
        if not POSINT_RE.match(fields['job_id']):
            raise ProtoError('invalid_job_id', 'job_id must be a positive integer')
        expected = {}
        for item in fields['expected'].split(','):
            if ':' not in item:
                raise ProtoError('invalid_expected', 'malformed canary expected entry')
            tname, tstatus = item.rsplit(':', 1)
            if not TEST_NAME_RE.match(tname) or tstatus not in ('pass', 'fail'):
                raise ProtoError('invalid_expected', 'invalid canary expected entry: %s' % item)
            expected[tname] = tstatus
        if not expected:
            raise ProtoError('invalid_expected', 'empty canary expected map')
        reason = fields.get('reason', '')
        if len(reason) > 120:
            raise ProtoError('invalid_reason', 'invalid reason')
        check_clean_text(reason, 'reason')
        return {
            'ts': msg_ts, 'nonce': nonce, 'action': 'canary',
            'job_id': int(fields['job_id']), 'expected': expected, 'reason': reason,
        }
    raise ProtoError('invalid_action', 'admin action must be approve, revoke, or canary')


def validate_revoked_fields(fields, now=None, check_ts=True):
    """The whole list of the keys that count no more. A later one takes its place."""
    msg_ts, nonce, _ = _check_common_header(fields, now=now, check_ts=check_ts)
    _req_keys(fields, ('v', 'ts', 'nonce', 'revoked'))
    fps = [] if fields['revoked'] == 'none' else fields['revoked'].split(',')
    if len(fps) > REVOKED_MOST or fps != sorted(set(fps)) or not all(FP_RE.match(f) for f in fps):
        raise ProtoError('invalid_revoked', 'revoked must be none or up to %d fingerprints, each once and in order' % REVOKED_MOST)
    return {'ts': msg_ts, 'nonce': nonce, 'revoked': fps}


def validate_job_fields(fields, now=None, mode='submit'):
    """Validate JOB fields.
    mode='submit': enforces |ts - now| <= MAX_CLOCK_SKEW_SEC and ts < exp <= ts + 3 days.
    mode='execute': enforces now <= exp <= ts + 3 days and ts <= now + MAX_CLOCK_SKEW_SEC."""
    msg_ts, nonce, board_ts = _check_common_header(fields, now=now, check_ts=(mode == 'submit'))
    _req_keys(fields, (
        'v', 'ts', 'nonce', 'exp', 'sha', 'machine', 'mode', 'tests_kind', 'tests', 'requires', 'worker',
    ))
    if not POSINT_RE.match(fields['exp']):
        raise ProtoError('invalid_exp', 'exp must be a positive unix timestamp')
    exp = int(fields['exp'])
    if exp <= msg_ts:
        raise ProtoError('invalid_exp', 'exp must be greater than ts')
    if exp > msg_ts + MAX_EXP_HORIZON_SEC:
        raise ProtoError('exp_exceeds_3_days', 'exp exceeds max 3-day horizon')
    if mode == 'execute' and msg_ts > board_ts + MAX_CLOCK_SKEW_SEC:
        raise ClockSkewError(board_ts, msg_ts)
    if exp < board_ts:
        raise ProtoError('expired', 'job expired at %d (now %d)' % (exp, board_ts))

    sha = fields['sha']
    if not SHA_RE.match(sha):
        raise ProtoError('invalid_sha', 'sha must be 40 lowercase hex characters')
    machine = fields['machine']
    if not MACHINE_RE.match(machine):
        raise ProtoError('invalid_machine', 'invalid machine syntax: %s' % machine)
    jmode = fields['mode']
    if jmode not in ALLOWED_MODES:
        raise ProtoError('invalid_mode', 'mode must be hle, mle, or lle')
    tk = fields['tests_kind']
    if tk == 'glob':
        tests = validate_test_globs(fields['tests'])
    elif tk == 'names':
        tests = validate_test_names(fields['tests'])
    else:
        raise ProtoError('invalid_tests_kind', 'tests_kind must be glob or names')
    requires = validate_requires(fields['requires'])
    worker = fields['worker']
    if worker != 'any' and not ID_RE.match(worker):
        raise ProtoError('invalid_worker', 'invalid target worker: %s' % worker)
    return {
        'ts': msg_ts, 'nonce': nonce, 'exp': exp, 'sha': sha, 'machine': machine,
        'mode': jmode, 'tests_kind': tk, 'tests': tests, 'tests_raw': fields['tests'],
        'requires': requires, 'worker': worker,
    }


def validate_claim_fields(fields, now=None, check_ts=True):
    msg_ts, nonce, _ = _check_common_header(fields, now=now, check_ts=check_ts)
    _req_keys(fields, ('v', 'ts', 'nonce', 'job_id', 'est_s', 'avail_ram_gb', 'free_disk_gb', 'lanes'))
    if not POSINT_RE.match(fields['job_id']):
        raise ProtoError('invalid_job_id', 'job_id must be a positive integer')
    for k in ('est_s', 'avail_ram_gb', 'free_disk_gb'):
        if not FLOAT_RE.match(fields[k]):
            raise ProtoError('invalid_number', '%s must be a non-negative number' % k)
    if not POSINT_RE.match(fields['lanes']):
        raise ProtoError('invalid_lanes', 'lanes must be a positive integer')
    return {
        'ts': msg_ts, 'nonce': nonce, 'job_id': int(fields['job_id']),
        'est_s': float(fields['est_s']), 'avail_ram_gb': float(fields['avail_ram_gb']),
        'free_disk_gb': float(fields['free_disk_gb']), 'lanes': int(fields['lanes']),
    }


def validate_ping_fields(fields, now=None, check_ts=True):
    msg_ts, nonce, _ = _check_common_header(fields, now=now, check_ts=check_ts)
    _req_keys(fields, (
        'v', 'ts', 'nonce', 'lease_id', 'job_id', 'running_s',
        'load1', 'avail_ram_gb', 'free_disk_gb', 'interval_s',
    ))
    lease_id = fields['lease_id']
    if lease_id != 'none' and not LEASE_ID_RE.match(lease_id):
        raise ProtoError('invalid_lease_id', 'invalid lease_id')
    if not UINT_RE.match(fields['job_id']):
        raise ProtoError('invalid_job_id', 'job_id must be an integer >= 0')
    for k in ('running_s', 'load1', 'avail_ram_gb', 'free_disk_gb'):
        if not FLOAT_RE.match(fields[k]):
            raise ProtoError('invalid_number', '%s must be a non-negative number' % k)
    if not POSINT_RE.match(fields['interval_s']):
        raise ProtoError('invalid_interval', 'interval_s must be a positive integer')
    return {
        'ts': msg_ts, 'nonce': nonce, 'lease_id': lease_id, 'job_id': int(fields['job_id']),
        'running_s': float(fields['running_s']), 'load1': float(fields['load1']),
        'avail_ram_gb': float(fields['avail_ram_gb']), 'free_disk_gb': float(fields['free_disk_gb']),
        'interval_s': int(fields['interval_s']),
    }


def validate_result_fields(fields, now=None, check_ts=True):
    msg_ts, nonce, _ = _check_common_header(fields, now=now, check_ts=check_ts)
    fixed = (
        'v', 'ts', 'nonce', 'lease_id', 'job_id', 'job_msg', 'sha', 'status',
        'total', 'passed', 'failed', 'skipped', 'notrun',
        'elapsed_s', 'peak_rss_mb', 'log_sha256',
    )
    optional_fixed = ('truncated_count',)
    missing = [k for k in fixed if k not in fields]
    if missing:
        raise ProtoError('missing_fields', 'missing result field(s): %s' % ','.join(missing))

    tests = {}
    notrun_reasons = {}
    fails = []
    for k, v in fields.items():
        if k in fixed or k in optional_fixed:
            continue
        if re.match(r'^t_[1-9][0-9]*$', k):
            idx = int(k[2:])
            if idx > MAX_RESULT_TESTS:
                raise ProtoError('too_many_tests', 'exceeded max per-test entries')
            parts = v.split(' ')
            if len(parts) not in (3, 4):
                raise ProtoError('invalid_test_entry', 'malformed %s' % k)
            if not TEST_NAME_RE.match(parts[0]) or parts[1] not in ALLOWED_TEST_STATUSES or not FLOAT_RE.match(parts[2]):
                raise ProtoError('invalid_test_entry', 'malformed %s' % k)
            if len(parts) == 4:
                if parts[1] != 'notrun' or not REASON_TOKEN_RE.match(parts[3]):
                    raise ProtoError('invalid_test_entry', 'invalid reason in %s' % k)
                check_clean_text(parts[3], k)
                notrun_reasons[parts[0]] = parts[3]
            tests[parts[0]] = (parts[1], float(parts[2]))
        elif re.match(r'^fail_[1-9][0-9]*$', k):
            idx = int(k[5:])
            if idx > MAX_FAIL_LINES or len(v) > 160:
                raise ProtoError('invalid_fail_line', 'invalid %s' % k)
            check_clean_text(v, k)
            fails.append((idx, v))
        else:
            raise ProtoError('unexpected_fields', 'unexpected result field: %s' % k)

    if not LEASE_ID_RE.match(fields['lease_id']):
        raise ProtoError('invalid_lease_id', 'invalid lease_id')
    if not POSINT_RE.match(fields['job_id']):
        raise ProtoError('invalid_job_id', 'job_id must be a positive integer')
    if not SHA_RE.match(fields['sha']):
        raise ProtoError('invalid_sha', 'invalid sha')
    if fields['status'] not in ALLOWED_RESULT_STATUSES:
        raise ProtoError('invalid_status', 'invalid status: %s' % fields['status'])
    for k in ('total', 'passed', 'failed', 'skipped', 'notrun', 'peak_rss_mb'):
        if not UINT_RE.match(fields[k]):
            raise ProtoError('invalid_number', '%s must be an integer >= 0' % k)
    trunc_raw = fields.get('truncated_count', '0')
    if not UINT_RE.match(trunc_raw):
        raise ProtoError('invalid_number', 'truncated_count must be an integer >= 0')
    truncated_count = int(trunc_raw)
    if not FLOAT_RE.match(fields['elapsed_s']):
        raise ProtoError('invalid_number', 'elapsed_s must be a non-negative number')
    if not SHA256_RE.match(fields['log_sha256']):
        raise ProtoError('invalid_log_sha256', 'log_sha256 must be 64 lowercase hex characters')
    if not SHA256_RE.match(fields['job_msg']):
        raise ProtoError('invalid_job_msg', 'job_msg must be the msg_id of the signed job, 64 lowercase hex characters')

    total = int(fields['total'])
    passed = int(fields['passed'])
    failed = int(fields['failed'])
    skipped = int(fields['skipped'])
    notrun = int(fields['notrun'])
    if fields['status'] == 'pass':
        if total == 0 or failed > 0 or notrun > 0 or truncated_count > 0:
            raise ProtoError('false_green', 'status=pass forbidden when total=0, failed>0, notrun>0, or truncated_count>0')
        if any(st in ('fail', 'timeout', 'notrun') for st, _s in tests.values()):
            raise ProtoError('false_green', 'status=pass forbidden when per-test entries contain fail/timeout/notrun')

    # the sums say what the entries say: a failure that is counted and not listed, or a test that is neither, is no result
    listed = [st for st, _s in tests.values()]
    for said, kinds in ((passed, ('pass',)), (failed, ('fail', 'timeout')), (skipped, ('skipped',)), (notrun, ('notrun',))):
        seen = sum(1 for st in listed if st in kinds)
        if seen > said or (seen < said and not truncated_count):
            raise ProtoError('bad_sums', '%d %s, and the entries have %d' % (said, '/'.join(kinds), seen))
    if total != passed + failed + skipped + notrun or total != len(listed) + truncated_count:
        raise ProtoError('bad_sums', 'total=%d is not the sum of its parts, or of the %d entries and the %d left out' % (
            total, len(listed), truncated_count))

    fails.sort(key=lambda x: x[0])
    return {
        'ts': msg_ts, 'nonce': nonce, 'lease_id': fields['lease_id'],
        'job_id': int(fields['job_id']), 'job_msg': fields['job_msg'], 'sha': fields['sha'], 'status': fields['status'],
        'total': total, 'passed': passed, 'failed': failed, 'skipped': skipped, 'notrun': notrun,
        'truncated_count': truncated_count,
        'elapsed_s': float(fields['elapsed_s']), 'peak_rss_mb': int(fields['peak_rss_mb']),
        'log_sha256': fields['log_sha256'],
        'tests': tests, 'notrun_reasons': notrun_reasons,
        'fails': [txt for _, txt in fails],
    }


def parse_and_verify(raw_text, msg_type, *, allowed_signers=None, pubkeys=None,
                     self_signed=False, now=None, job_mode='submit', check_ts=True, sem=None):
    """Verify SSH signature FIRST, then validate fields for MSG_TYPE.
    Returns dict with: msg_id, principal, fp, fields, parsed, raw_signed, expires_at."""
    payload_bytes, fields, sig_text, msg_id, canonical_raw = extract_envelope(raw_text, msg_type)
    ns = NAMESPACES[msg_type]

    if self_signed:
        if msg_type != 'JOIN':
            raise ProtoError('invalid_verify_mode', 'self_signed is only valid for JOIN')
        raw_pub = fields.get('pubkey', '')
        norm_pub = normalize_pubkey(raw_pub)
        worker_label = fields.get('worker', 'joiner')
        if not ID_RE.match(worker_label):
            worker_label = 'joiner'
        principal, fp, err = verify_against_pubkeys(
            payload_bytes, sig_text, ns, [(worker_label, norm_pub)], sem=sem,
        )
    elif allowed_signers is not None:
        principal, fp, err = verify_against_file(
            payload_bytes, sig_text, ns, allowed_signers, sem=sem,
        )
    elif pubkeys is not None:
        principal, fp, err = verify_against_pubkeys(
            payload_bytes, sig_text, ns, pubkeys, sem=sem,
        )
    else:
        raise ProtoError('no_verifier', 'must pass allowed_signers, pubkeys, or self_signed=True')

    if not principal:
        raise ProtoError(err or 'untrusted_signer', 'signature verification failed: %s' % (err or 'untrusted'))

    if msg_type == 'JOIN':
        parsed = validate_join_fields(fields, now=now, check_ts=check_ts)
        expires_at = parsed['ts'] + 2 * MAX_CLOCK_SKEW_SEC
    elif msg_type == 'ADMIN':
        parsed = validate_admin_fields(fields, now=now, check_ts=check_ts)
        expires_at = parsed['ts'] + 2 * MAX_CLOCK_SKEW_SEC
    elif msg_type == 'REVOKED':
        parsed = validate_revoked_fields(fields, now=now, check_ts=check_ts)
        expires_at = parsed['ts'] + 2 * MAX_CLOCK_SKEW_SEC
    elif msg_type == 'JOB':
        parsed = validate_job_fields(fields, now=now, mode=job_mode)
        expires_at = parsed['exp']
    elif msg_type == 'CLAIM':
        parsed = validate_claim_fields(fields, now=now, check_ts=check_ts)
        expires_at = parsed['ts'] + 2 * MAX_CLOCK_SKEW_SEC
    elif msg_type == 'PING':
        parsed = validate_ping_fields(fields, now=now, check_ts=check_ts)
        expires_at = parsed['ts'] + 2 * MAX_CLOCK_SKEW_SEC
    elif msg_type == 'RESULT':
        parsed = validate_result_fields(fields, now=now, check_ts=check_ts)
        expires_at = parsed['ts'] + 2 * MAX_CLOCK_SKEW_SEC
    else:
        raise ProtoError('unknown_type', msg_type)

    return {
        'msg_id': msg_id,
        'principal': principal,
        'fp': fp,
        'fields': fields,
        'parsed': parsed,
        'raw_signed': canonical_raw,
        'expires_at': expires_at,
    }


# ---------------------------------------------------------------- Sanitizer & fail-closed leak guard

def build_forbidden_literals(paths=()):
    lits = set()
    for p in paths:
        if p:
            lits.add(str(p))
            try:
                lits.add(os.path.realpath(str(p)))
            except OSError:
                pass
    try:
        lits.add(os.path.expanduser('~'))
    except Exception:
        pass
    for u in (getpass.getuser(), os.environ.get('USER'), os.environ.get('LOGNAME')):
        if u and len(u) >= 3:
            lits.add(u)
    for h in (socket.gethostname(), socket.getfqdn(), platform.node()):
        if h and len(h) >= 3:
            lits.add(h)
            short = h.split('.', 1)[0]
            if len(short) >= 3:
                lits.add(short)
    return sorted((s for s in lits if s and len(s) >= 3), key=len, reverse=True)


def sanitize_line(text, forbidden=(), max_len=160):
    """Sanitize a single line: strip backticks, mentions, URLs, IPs, paths, and forbidden host literals."""
    if not text:
        return ''
    line = ''
    for raw in str(text).replace('\r\n', '\n').replace('\r', '\n').split('\n'):
        s = raw.strip()
        if s:
            line = s
            break
    if not line:
        return ''
    line = re.sub(r'[\x00-\x1f\x7f]+', ' ', line)
    line = line.replace('`', "'")
    line = re.sub(r'@everyone\b', 'at-everyone', line, flags=re.IGNORECASE)
    line = re.sub(r'@here\b', 'at-here', line, flags=re.IGNORECASE)
    line = re.sub(r'<@[!&]?\d+>', '<mention>', line)
    line = re.sub(r'(?:https?|ssh|ftp)://\S+', '<url>', line, flags=re.IGNORECASE)
    line = re.sub(r'\bgit@\S+', '<url>', line)
    for lit in forbidden:
        if lit in line:
            line = line.replace(lit, '<redacted>')
        elif len(lit) >= 4 and not lit.startswith('/'):
            line = re.sub(re.escape(lit), '<redacted>', line, flags=re.IGNORECASE)
    line = re.sub(r'\b(?:\d{1,3}\.){3}\d{1,3}\b', '<ip>', line)
    line = re.sub(r'\b(?:[0-9a-fA-F]{1,4}:){2,}[0-9a-fA-F:]{2,}\b', '<ip>', line)
    line = re.sub(r'(?<![A-Za-z0-9_])~[/\\][^\s:,;\'"<>)]+', '<path>', line)
    line = re.sub(
        r'(?<![A-Za-z0-9_])/(?:home|usr|var|tmp|etc|opt|root|mnt|media|Users|private|Volumes|proc|sys|dev|run|srv)/[^\s:,;\'"<>)]*',
        '<path>', line,
    )
    line = re.sub(r'(?<![A-Za-z0-9_])/[A-Za-z0-9._-]+/[A-Za-z0-9._/-]+', '<path>', line)
    line = re.sub(r'[A-Za-z]:\\[^\s:,;\'"<>)]+', '<path>', line)
    line = line.replace('`', "'")
    line = re.sub(r'@everyone', 'at-everyone', line, flags=re.IGNORECASE)
    line = re.sub(r'@here', 'at-here', line, flags=re.IGNORECASE)
    line = re.sub(r'\s+', ' ', line).strip()
    if len(line) > max_len:
        line = line[:max_len - 3] + '...'
    return line


def sanitize_cpu_model(cpu_model, forbidden=()):
    return sanitize_line(cpu_model, forbidden=forbidden, max_len=96) or 'unknown'


_CLOSED_PROTOCOL_KEYS = frozenset((
    'v', 'type', 'version', 'ts', 'exp', 'nonce',
    'worker', 'pubkey', 'target_pubkey', 'target_fp', 'principal', 'owner',
    'sha', 'log_sha256', 'lease_id', 'job_id',
    'status', 'os', 'arch', 'isa', 'gpus', 'cores', 'threads',
    'ram_gb', 'swap_gb', 'disk_gb', 'vulkan', 'quiet_utc', 'probe_tests',
    'total', 'passed', 'failed', 'skipped', 'notrun', 'truncated',
    'elapsed_s', 'peak_rss_mb', 'action', 'roles', 'expected',
    'machine', 'mode', 'tests_kind', 'tests', 'requires',
    'est_s', 'avail_ram_gb', 'free_disk_gb', 'lanes',
    'running_s', 'load1', 'interval_s',
))


def assert_no_leaks(signed_message, forbidden=()):
    """Fail-closed check on payload part (before SSH signature armor)."""
    payload_part = signed_message.split(SIG_BEGIN, 1)[0]
    if '`' in payload_part:
        raise LeakDetected('backtick survived in outbound payload')
    if re.search(r'@everyone|@here|<@[!&]?\d+>', payload_part, re.IGNORECASE):
        raise LeakDetected('mention token survived in outbound payload')
    if re.search(r'https?://', payload_part, re.IGNORECASE):
        raise LeakDetected('URL survived in outbound payload')
    if re.search(r'/(?:home|usr|var|tmp|etc|Users|root)/', payload_part):
        raise LeakDetected('local path survived in outbound payload')
    if re.search(r'\b(?:\d{1,3}\.){3}\d{1,3}\b', payload_part):
        raise LeakDetected('IPv4 address survived in outbound payload')
    # Check forbidden host/user/path literals against values of free-form fields (cpu, os_ver,
    # fail_*, reason, t_* notrun reasons, and any unknown key), skipping protocol-fixed keys,
    # closed enum/numeric/hash fields (e.g. status=runner_failed when OS user is "runner"),
    # explicit worker/owner IDs, and repository test names.
    text_lines = []
    for ln in payload_part.splitlines():
        if '=' not in ln:
            if ln.startswith('XSPE-SWARM-'):
                continue
            text_lines.append(ln)
            continue
        key, val = ln.split('=', 1)
        if key in _CLOSED_PROTOCOL_KEYS:
            continue
        if re.match(r'^t_[1-9][0-9]*$', key):
            parts = val.split(' ')
            if len(parts) == 4:
                text_lines.append(parts[3])
            continue
        text_lines.append(val)
    text_part = '\n'.join(text_lines)
    for lit in forbidden:
        if lit in text_part:
            raise LeakDetected('forbidden literal survived in outbound payload')


# ---------------------------------------------------------------- High-level builders

def build_signed_join(profile, key_path, now=None, forbidden=()):
    ts = int(time.time()) if now is None else int(now)
    isa_s = ','.join(sorted(set(profile.get('isa') or ()))) or 'none'
    pt = profile.get('probe_tests') or {}
    pt_s = ','.join('%s:%.3f' % (k, float(pt[k])) for k in sorted(pt)) if pt else 'none'
    gpus_s = ','.join(sorted(set(profile.get('gpus') or ()))) or 'none'
    pairs = [
        ('v', PROTO_VERSION),
        ('ts', ts),
        ('nonce', new_nonce()),
        ('worker', profile['worker']),
        ('pubkey', normalize_pubkey(profile['pubkey'])),
        ('os', profile['os']),
        ('os_ver', profile['os_ver']),
        ('arch', profile['arch']),
        ('cpu', sanitize_cpu_model(profile['cpu'], forbidden=forbidden)),
        ('isa', isa_s),
        ('cores', int(profile['cores'])),
        ('threads', int(profile.get('threads') or profile['cores'])),
        ('ram_gb', '%.2f' % float(profile['ram_gb'])),
        ('swap_gb', '%.2f' % float(profile['swap_gb'])),
        ('disk_gb', '%.2f' % float(profile['disk_gb'])),
        ('vulkan', '1' if profile.get('vulkan') else '0'),
        ('gpus', gpus_s),
        ('quiet_utc', profile.get('quiet_utc') or 'none'),
        ('probe_tests', pt_s),
    ]
    armored, msg_id = format_envelope('JOIN', pairs, key_path)
    assert_no_leaks(armored, forbidden=forbidden)
    return armored, msg_id


def build_signed_admin(action, key_path, *, target_fp='', target_pubkey='', principal='',
                       owner='', roles='', job_id=0, expected='', reason='', now=None):
    ts = int(time.time()) if now is None else int(now)
    pairs = [('v', PROTO_VERSION), ('ts', ts), ('nonce', new_nonce()), ('action', action)]
    if action == 'approve':
        norm = normalize_pubkey(target_pubkey)
        pairs += [
            ('target_fp', target_fp or pubkey_fingerprint(norm)),
            ('target_pubkey', norm),
            ('principal', principal),
            ('owner', owner),
            ('roles', roles if isinstance(roles, str) else ','.join(roles)),
        ]
    elif action == 'revoke':
        pairs.append(('target_fp', target_fp))
    elif action == 'canary':
        pairs += [('job_id', int(job_id)), ('expected', expected)]
    else:
        raise ProtoError('invalid_action', action)
    if reason:
        pairs.append(('reason', sanitize_line(reason, max_len=120)))
    return format_envelope('ADMIN', pairs, key_path)


def build_signed_revoked(fps, key_path, now=None):
    ts = int(time.time()) if now is None else int(now)
    return format_envelope('REVOKED', [
        ('v', PROTO_VERSION), ('ts', ts), ('nonce', new_nonce()), ('revoked', ','.join(sorted(set(fps))) or 'none')], key_path)


def build_signed_job(sha, machine, mode, tests_kind, tests, key_path, *,
                     requires='none', worker='any', ttl_sec=86400, now=None):
    ts = int(time.time()) if now is None else int(now)
    ttl = int(ttl_sec)
    if not (60 <= ttl <= MAX_EXP_HORIZON_SEC):
        raise ProtoError('invalid_exp', 'ttl_sec must be between 60 and %d' % MAX_EXP_HORIZON_SEC)
    tests_s = tests if isinstance(tests, str) else ','.join(tests)
    req_s = requires if isinstance(requires, str) else (','.join(sorted(set(requires))) or 'none')
    fields = {
        'v': PROTO_VERSION, 'ts': str(ts), 'nonce': new_nonce(), 'exp': str(ts + ttl),
        'sha': sha, 'machine': machine, 'mode': mode, 'tests_kind': tests_kind,
        'tests': tests_s, 'requires': req_s, 'worker': worker,
    }
    validate_job_fields(fields, now=ts, mode='submit')
    pairs = [(k, fields[k]) for k in (
        'v', 'ts', 'nonce', 'exp', 'sha', 'machine', 'mode', 'tests_kind', 'tests', 'requires', 'worker',
    )]
    return format_envelope('JOB', pairs, key_path)


def build_signed_claim(job_id, est_s, avail_ram_gb, free_disk_gb, lanes, key_path, now=None):
    ts = int(time.time()) if now is None else int(now)
    pairs = [
        ('v', PROTO_VERSION), ('ts', ts), ('nonce', new_nonce()),
        ('job_id', int(job_id)),
        ('est_s', '%.2f' % float(est_s)),
        ('avail_ram_gb', '%.2f' % float(avail_ram_gb)),
        ('free_disk_gb', '%.2f' % float(free_disk_gb)),
        ('lanes', int(lanes)),
    ]
    return format_envelope('CLAIM', pairs, key_path)


def build_signed_ping(lease_id, job_id, running_s, load1, avail_ram_gb, free_disk_gb,
                      interval_s, key_path, now=None):
    ts = int(time.time()) if now is None else int(now)
    pairs = [
        ('v', PROTO_VERSION), ('ts', ts), ('nonce', new_nonce()),
        ('lease_id', lease_id or 'none'),
        ('job_id', int(job_id or 0)),
        ('running_s', '%.1f' % float(running_s)),
        ('load1', '%.2f' % float(load1)),
        ('avail_ram_gb', '%.2f' % float(avail_ram_gb)),
        ('free_disk_gb', '%.2f' % float(free_disk_gb)),
        ('interval_s', int(interval_s)),
    ]
    return format_envelope('PING', pairs, key_path)


def build_signed_result(result_fields, tests_map, fail_lines, key_path, *,
                        notrun_reasons=None, forbidden=(), now=None):
    ts = int(time.time()) if now is None else int(now)
    notrun_reasons = notrun_reasons or {}
    trunc_count = int(result_fields.get('truncated_count', 0))
    if len(tests_map) > MAX_RESULT_TESTS and trunc_count == 0:
        trunc_count = len(tests_map) - MAX_RESULT_TESTS
    pairs = [
        ('v', PROTO_VERSION), ('ts', ts), ('nonce', new_nonce()),
        ('lease_id', result_fields['lease_id']),
        ('job_id', int(result_fields['job_id'])),
        ('job_msg', result_fields['job_msg']),
        ('sha', result_fields['sha']),
        ('status', result_fields['status']),
        ('total', int(result_fields['total'])),
        ('passed', int(result_fields['passed'])),
        ('failed', int(result_fields['failed'])),
        ('skipped', int(result_fields['skipped'])),
        ('notrun', int(result_fields['notrun'])),
        ('truncated_count', trunc_count),
        ('elapsed_s', '%.2f' % float(result_fields['elapsed_s'])),
        ('peak_rss_mb', int(result_fields['peak_rss_mb'])),
        ('log_sha256', result_fields['log_sha256']),
    ]
    # Prioritize fail/timeout/notrun entries first before clipping at MAX_RESULT_TESTS
    prio = {'fail': 0, 'timeout': 1, 'notrun': 2, 'skipped': 3, 'pass': 4}
    ordered_names = sorted(tests_map, key=lambda n: (prio.get(tests_map[n][0], 5), n))[:MAX_RESULT_TESTS]
    for i, name in enumerate(ordered_names, 1):
        stt, secs = tests_map[name]
        if stt == 'notrun' and name in notrun_reasons:
            reason = re.sub(r'[^A-Za-z0-9_.:-]+', '_', str(notrun_reasons[name]))[:64] or 'excluded'
            pairs.append(('t_%d' % i, '%s %s %.3f %s' % (name, stt, float(secs), reason)))
        else:
            pairs.append(('t_%d' % i, '%s %s %.3f' % (name, stt, float(secs))))
    for i, fl in enumerate(fail_lines[:MAX_FAIL_LINES], 1):
        clean_fl = sanitize_line(fl, forbidden=forbidden, max_len=150)
        if clean_fl:
            pairs.append(('fail_%d' % i, clean_fl))
    armored, msg_id = format_envelope('RESULT', pairs, key_path)
    assert_no_leaks(armored, forbidden=forbidden)
    return armored, msg_id
