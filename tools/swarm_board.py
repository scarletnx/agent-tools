#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""swarm_board.py: zero-trust stdlib HTTP + SQLite (WAL) task board for xspe swarm.

Binds 127.0.0.1 only by default (opt-in --trust-proxy-header behind a reverse
proxy), enforces per-connection socket timeouts, bounded handler concurrency
(excess connections rejected with HTTP 503), bounded request body size (HTTP
413), per-IP failed-signature rate limiting (HTTP 429), verifies all 6 OpenSSH
`ssh-keygen -Y` namespaces via `swarm_proto.py` with bounded verification
concurrency, deduplicates messages by `msg_id = sha256(payload)` until expiry
(no monotonic `seq`), enforces owner-based read-only checks up to `/` on
`owners_signers` for `ADMIN` actions, refuses duplicate approved worker names,
cancels a revoked requester's open jobs atomically, enforces 60 s requester-
owner claim priority, randomized lease pings with stale-lease expiry and
2-return flagging, bounded per-(worker, test) timings (last 20) with cached
peer-median machine speeds (zero hardcoded weights), blind cross-owner dual-run
auditing with 10-min same-owner fallback, intersection-only comparison of
actually-executed tests, ISA-aware divergence vs same-ISA 2-vs-1 warn-first /
suspend-second tie-breaking naming exact disagreeing tests, known-answer
canaries, privacy-minimized public `/api/v1/status`, and local `--status` CLI.
"""
import argparse
import concurrent.futures
import hashlib
import http.server
import importlib.util
import ipaddress
import json
import os
import random
import re
import secrets
import signal
import socket
import sqlite3
import stat
import statistics
import sys
import threading
import time
import urllib.parse

sys.dont_write_bytecode = True

HERE = os.path.dirname(os.path.realpath(__file__))
SWARM_PROTO_PY = os.path.join(HERE, 'swarm_proto.py')

DEFAULT_BIND = '127.0.0.1'
DEFAULT_PORT = 8787
DEFAULT_AUDIT_RATE = 0.10
DEFAULT_MAX_VERIFY_CONCURRENCY = 4
DEFAULT_MAX_WORKERS = 32
DEFAULT_SOCKET_TIMEOUT_SEC = 15.0
MAX_HTTP_BODY_BYTES = 256 * 1024
MAX_TIMINGS_PER_WORKER_TEST = 20
DEFAULT_MAX_JOINS_PER_IP_DAY = 3
DEFAULT_MAX_PENDING_JOINS = 50
DEFAULT_MAX_JOBS_PER_KEY_HOUR = 60
DEFAULT_MAX_OPEN_JOBS_PER_OWNER = 20
DEFAULT_MAX_BAD_SIGS_PER_IP_HOUR = 20
BAD_SIG_WINDOW_SEC = 3600

PENDING_JOIN_SEC = 72 * 3600    # a join that nobody approves is forgotten after this
PUBLIC_TIME_SEC = 3600          # the finest time that the public answers give

BAD_TEST = frozenset(('fail', 'timeout'))
INCONCLUSIVE_STATUSES = frozenset(('timeout', 'aborted_low_ram', 'refused'))
TRANSIENT_VERIFY_ERROR_CODES = frozenset(('verify_timeout', 'verify_busy'))
AUTH_ERROR_CODES = frozenset((
    'untrusted_signer', 'bad_signature_or_namespace', 'allowed_signers_missing',
    'no_allowed_keys',
))
HEADER_NAME_RE = re.compile(r'^[A-Za-z][A-Za-z0-9-]{0,63}$')


class BoardError(Exception):
    """Structured HTTP error returned as JSON."""

    def __init__(self, status, code, detail='', extra=None):
        self.status = int(status)
        self.code = str(code)
        self.detail = str(detail or code)
        self.extra = dict(extra or {})
        super().__init__(self.detail)

    def to_dict(self):
        out = {'error': self.code, 'detail': self.detail}
        out.update(self.extra)
        return out


class StartupError(Exception):
    """Configuration or security startup refusal -> exit 2."""


_SP_MOD = None


def _load_proto():
    global _SP_MOD
    if _SP_MOD is None:
        if not os.path.isfile(SWARM_PROTO_PY):
            raise StartupError('swarm_proto.py not found at %s' % SWARM_PROTO_PY)
        spec = importlib.util.spec_from_file_location('swarm_proto_mod', SWARM_PROTO_PY)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        _SP_MOD = mod
    return _SP_MOD


def _log(msg):
    ts = time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())
    sys.stderr.write('[swarm_board %s] %s\n' % (ts, msg))
    sys.stderr.flush()


def _safe_principal_label(fp):
    return 'k_' + hashlib.sha256(fp.encode('ascii')).hexdigest()[:32]


def _uid_can_write(st_res, eff_uid, use_os_access, path):
    """Return True if eff_uid can write PATH based on stat bits (and os.access when eff_uid is live)."""
    if use_os_access and os.access(path, os.W_OK):
        return True
    mode = stat.S_IMODE(st_res.st_mode)
    if eff_uid == 0:
        return True
    if st_res.st_uid == eff_uid and (mode & stat.S_IWUSR):
        return True
    if mode & stat.S_IWOTH:
        return True
    return False


def _walk_ancestors_to_root(start_path):
    """Yield every ancestor directory of START_PATH walking all the way up to `/`."""
    cur = os.path.dirname(os.path.abspath(start_path))
    while True:
        yield cur
        parent = os.path.dirname(cur)
        if parent == cur:
            break
        cur = parent


def _walk_path_components(abs_path):
    """Yield each path prefix from ABS_PATH up to `/` (without dereferencing symlinks)."""
    cur = os.path.abspath(abs_path)
    while True:
        yield cur
        parent = os.path.dirname(cur)
        if parent == cur:
            break
        cur = parent


def check_owners_signers_readonly(path, allow_writable=False, euid=None, skip_owner_check=None):
    """Verify owners_signers exists, parses >=1 valid signer, and is read-only and NOT owned by
    the board's effective user (nor any ancestor directory or symlink component walking all the
    way up to `/`).

    Test hooks (NEVER enabled by default):
      - `allow_writable=True` (`--allow-writable-for-test`): skips file/ancestor permission & owner checks.
      - `euid=<int>`: injectable effective UID for unit tests.
      - `skip_owner_check=True` (`--skip-owner-check-for-test`): keeps file-level read-only
        check on `owners_signers` while skipping the owner/ancestor walk up to `/` (for non-root
        temp-directory integration tests; logs a warning).
    """
    sp = _load_proto()
    if not os.path.isfile(path):
        raise StartupError('owners_signers does not exist: %s' % path)

    abs_p = os.path.abspath(path)
    real = os.path.realpath(abs_p)
    if not os.path.isfile(real):
        raise StartupError('owners_signers resolved target is not a regular file: %s' % path)

    if not allow_writable:
        live_euid = os.geteuid() if hasattr(os, 'geteuid') else -1
        eff_uid = live_euid if euid is None else int(euid)
        use_os_access = (euid is None)
        skip_owner_check = bool(skip_owner_check)
        if skip_owner_check:
            _log('WARNING: --skip-owner-check-for-test active; ancestor-owner walk disabled (tests only)')

        st = os.stat(real)
        if (st.st_mode & 0o022) != 0:
            raise StartupError('owners_signers must not be group/world-writable (mode %04o): %s' % (
                stat.S_IMODE(st.st_mode), path))
        if _uid_can_write(st, eff_uid, use_os_access, real):
            raise StartupError(
                'owners_signers must be read-only to the board process (pass --allow-writable-for-test in tests): %s'
                % path
            )

        if not skip_owner_check:
            if st.st_uid == eff_uid:
                raise StartupError(
                    'owners_signers must not be owned by effective uid %d (even if 0444): %s'
                    % (eff_uid, path)
                )
            # Check symlink components along the un-resolved path
            for comp in _walk_path_components(abs_p):
                try:
                    lst = os.lstat(comp)
                except OSError as exc:
                    raise StartupError('cannot lstat %s: %s' % (comp, exc))
                if stat.S_ISLNK(lst.st_mode) and lst.st_uid == eff_uid:
                    raise StartupError(
                        'symlink component %s for owners_signers is owned by effective uid %d'
                        % (comp, eff_uid)
                    )
            # Walk EVERY ancestor directory of both abs_p and real up to `/`
            checked = set()
            for root_target in (real, abs_p):
                for anc in _walk_ancestors_to_root(root_target):
                    if anc in checked:
                        continue
                    checked.add(anc)
                    pst = os.stat(anc)
                    if pst.st_uid == eff_uid:
                        raise StartupError(
                            'ancestor directory %s of owners_signers is owned by effective uid %d'
                            % (anc, eff_uid)
                        )
                    is_sticky = bool(pst.st_mode & stat.S_ISVTX)
                    if not is_sticky:
                        if (pst.st_mode & 0o022) != 0:
                            raise StartupError(
                                'ancestor directory %s of owners_signers is group/world-writable (mode %04o)'
                                % (anc, stat.S_IMODE(pst.st_mode))
                            )
                        if _uid_can_write(pst, eff_uid, use_os_access, anc):
                            raise StartupError(
                                'ancestor directory %s of owners_signers is writable by effective uid %d'
                                % (anc, eff_uid)
                            )

    by_p, _by_fp = sp.load_allowed_signers_fps(real)
    if not by_p:
        raise StartupError('owners_signers has no valid ssh-ed25519 entries: %s' % path)
    return real


def validate_bind_host(host, allow_non_loopback=False):
    """Refuse non-loopback bind addresses unless explicitly overridden."""
    raw = (host or DEFAULT_BIND).strip()
    if raw == 'localhost':
        raw = '127.0.0.1'
    try:
        addr = ipaddress.ip_address(raw)
    except ValueError:
        raise StartupError('invalid bind address: %s' % raw)
    if not allow_non_loopback and not addr.is_loopback:
        raise StartupError('refusing non-loopback bind address %s (bind 127.0.0.1 only)' % raw)
    return str(addr)


def _unpack_test_entry(entry):
    """Normalize a per-test entry from swarm_proto / JSON into (status, secs, reason)."""
    if isinstance(entry, dict):
        st = entry.get('status')
        secs = float(entry.get('secs', entry.get('elapsed_s', 0.0)) or 0.0)
        reason = str(entry.get('reason') or '')
        return st, secs, reason
    if isinstance(entry, (list, tuple)):
        if len(entry) >= 3:
            return entry[0], float(entry[1]), str(entry[2] or '')
        if len(entry) == 2:
            return entry[0], float(entry[1]), ''
        if len(entry) == 1:
            return entry[0], 0.0, ''
    return None, 0.0, ''


def _public_time(ts):
    return int(ts) - int(ts) % PUBLIC_TIME_SEC


def _serialize_test_entry(entry):
    st, secs, reason = _unpack_test_entry(entry)
    if reason:
        return [st, float(secs), reason]
    return [st, float(secs)]


def rate_address(ip):
    """What an address counts as where the board limits how often one may ask: an IPv6 one as its /64, which one person has
    whole; an IPv4 one as itself, also when it comes inside IPv6."""
    a = ipaddress.ip_address(str(ip).split('%')[0])
    if a.version == 6 and a.ipv4_mapped:
        a = a.ipv4_mapped
    return str(a) if a.version == 4 else str(ipaddress.ip_network((a, 64), strict=False))


def _compare_results(r1, r2):
    """Compare two definitive results ONLY on the intersection of tests that BOTH machines
    actually executed (`status != 'notrun'` and `status != 'timeout'`).

    Tests run by only one side or marked `notrun` on either side are reported separately
    so honest OS/platform differences (e.g. Linux vs FreeBSD test registration) never
    trigger false disputes or worker penalties. But they corroborate each other (`verified`)
    only when nothing else speaks against it: the same status, the same number of failures,
    and no failure or timeout that the other side did not have.
    """
    t1 = r1.get('tests') or {}
    t2 = r2.get('tests') or {}
    all_names = sorted(set(t1) | set(t2))

    shared_tests = []
    mismatched_tests = []
    only_side_1 = []
    only_side_2 = []
    notrun_tests = []
    inconclusive_tests = []

    executed = ('pass', 'fail', 'skipped')

    for name in all_names:
        s1 = _unpack_test_entry(t1[name])[0] if name in t1 else None
        s2 = _unpack_test_entry(t2[name])[0] if name in t2 else None

        if s1 == 'notrun' or s2 == 'notrun':
            notrun_tests.append(name)
            continue
        if s1 is None and s2 is not None:
            only_side_2.append(name)
            continue
        if s2 is None and s1 is not None:
            only_side_1.append(name)
            continue
        if s1 == 'timeout' or s2 == 'timeout':
            inconclusive_tests.append(name)
            continue
        if s1 in executed and s2 in executed:
            shared_tests.append(name)
            if s1 != s2:
                mismatched_tests.append(name)
        else:
            inconclusive_tests.append(name)

    hard_fail = ('build_failed', 'configure_failed', 'runner_failed')
    if shared_tests:
        agree = (len(mismatched_tests) == 0)
        corroborated = (agree and r1.get('status') == r2.get('status') and r1.get('failed') == r2.get('failed')
                        and not any((_unpack_test_entry(t1.get(n))[0] in BAD_TEST) != (_unpack_test_entry(t2.get(n))[0] in BAD_TEST)
                                    for n in all_names)
                        and not any(_unpack_test_entry(t.get(n))[0] == 'timeout' for t in (t1, t2) for n in all_names))
    else:
        # Zero tests overlapped as executed on both sides.
        # Only corroborate when both hit the exact same hard build/configure/runner failure;
        # never mark disjoint or all-notrun runs as `verified`!
        st1, st2 = r1.get('status'), r2.get('status')
        if (st1 in hard_fail) != (st2 in hard_fail):
            agree = False
            corroborated = False
            mismatched_tests = ['status:%s!=%s' % (st1, st2)]
        elif st1 in hard_fail and st2 in hard_fail:
            agree = (st1 == st2)
            corroborated = agree
            if not agree:
                mismatched_tests = ['status:%s!=%s' % (st1, st2)]
        else:
            agree = True
            corroborated = False

    return {
        'agree': agree,
        'corroborated': corroborated,
        'shared_count': len(shared_tests),
        'mismatched_tests': mismatched_tests,
        'only_side_1': only_side_1,
        'only_side_2': only_side_2,
        'notrun_tests': notrun_tests,
        'inconclusive_tests': inconclusive_tests,
    }


def _results_agree(r1, r2):
    """Return True iff two definitive results corroborate each other on >=1 shared test (or identical hard failure)."""
    c = _compare_results(r1, r2)
    return bool(c['agree'] and c['corroborated'])


def _canary_mismatches(expected, parsed_result):
    """Return sorted list of canary test names that failed to match expected ground truth."""
    tests = parsed_result.get('tests') or {}
    bad = []
    for tname, exp_status in sorted(expected.items()):
        entry = tests.get(tname)
        if not entry:
            bad.append(tname)
            continue
        got_status = _unpack_test_entry(entry)[0]
        if got_status != exp_status:
            bad.append(tname)
    return bad


def _canary_matches(expected, parsed_result):
    """Check deterministic canary ground truth {test_name: pass|fail} against a definitive RESULT."""
    return len(_canary_mismatches(expected, parsed_result)) == 0


SCHEMA_SQL = """
CREATE TABLE IF NOT EXISTS keys (
    fp TEXT PRIMARY KEY,
    pubkey TEXT NOT NULL,
    principal TEXT NOT NULL,
    owner TEXT NOT NULL DEFAULT '',
    roles_json TEXT NOT NULL DEFAULT '[]',
    status TEXT NOT NULL,
    caps_json TEXT NOT NULL DEFAULT '{}',
    probe_tests_json TEXT NOT NULL DEFAULT '{}',
    speed REAL NOT NULL DEFAULT 1.0,
    last_verified_at INTEGER NOT NULL DEFAULT 0,
    last_ping_at INTEGER NOT NULL DEFAULT 0,
    last_ping_json TEXT NOT NULL DEFAULT '{}',
    warn_count INTEGER NOT NULL DEFAULT 0,
    warnings_json TEXT NOT NULL DEFAULT '[]',
    suspend_reason TEXT NOT NULL DEFAULT '',
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS jobs (
    job_id INTEGER PRIMARY KEY AUTOINCREMENT,
    msg_id TEXT NOT NULL UNIQUE,
    created_at INTEGER NOT NULL,
    exp INTEGER NOT NULL,
    requester_fp TEXT NOT NULL,
    requester_principal TEXT NOT NULL,
    requester_owner TEXT NOT NULL,
    owner_priority_until INTEGER NOT NULL,
    sha TEXT NOT NULL,
    machine TEXT NOT NULL,
    mode TEXT NOT NULL,
    tests_kind TEXT NOT NULL,
    tests_raw TEXT NOT NULL,
    requires_json TEXT NOT NULL DEFAULT '[]',
    target_worker TEXT NOT NULL DEFAULT 'any',
    raw_signed TEXT NOT NULL,
    slots_needed INTEGER NOT NULL DEFAULT 1,
    is_audit INTEGER NOT NULL DEFAULT 0,
    is_canary INTEGER NOT NULL DEFAULT 0,
    expected_json TEXT NOT NULL DEFAULT '',
    returns INTEGER NOT NULL DEFAULT 0,
    state TEXT NOT NULL DEFAULT 'open',
    trust_state TEXT NOT NULL DEFAULT 'pending',
    comparison_json TEXT NOT NULL DEFAULT '{}',
    updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS leases (
    lease_id TEXT PRIMARY KEY,
    job_id INTEGER NOT NULL REFERENCES jobs(job_id),
    slot INTEGER NOT NULL,
    attempt INTEGER NOT NULL,
    worker_fp TEXT NOT NULL,
    worker_principal TEXT NOT NULL,
    worker_owner TEXT NOT NULL,
    claimed_at INTEGER NOT NULL,
    last_ping_at INTEGER NOT NULL,
    expires_at INTEGER NOT NULL,
    state TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS results (
    result_id INTEGER PRIMARY KEY AUTOINCREMENT,
    job_id INTEGER NOT NULL REFERENCES jobs(job_id),
    slot INTEGER NOT NULL,
    lease_id TEXT NOT NULL UNIQUE,
    worker_fp TEXT NOT NULL,
    worker_principal TEXT NOT NULL,
    worker_owner TEXT NOT NULL,
    received_at INTEGER NOT NULL,
    status TEXT NOT NULL,
    total INTEGER NOT NULL,
    passed INTEGER NOT NULL,
    failed INTEGER NOT NULL,
    skipped INTEGER NOT NULL,
    notrun INTEGER NOT NULL,
    truncated_count INTEGER NOT NULL DEFAULT 0,
    elapsed_s REAL NOT NULL,
    peak_rss_mb INTEGER NOT NULL,
    log_sha256 TEXT NOT NULL,
    cpu TEXT NOT NULL,
    isa_json TEXT NOT NULL DEFAULT '[]',
    tests_json TEXT NOT NULL DEFAULT '{}',
    fails_json TEXT NOT NULL DEFAULT '[]',
    trust_state TEXT NOT NULL DEFAULT 'unverified',
    raw_signed TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS test_timings (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    test_name TEXT NOT NULL,
    worker_fp TEXT NOT NULL,
    elapsed_s REAL NOT NULL,
    recorded_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS seen_msgs (
    msg_id TEXT PRIMARY KEY,
    expires_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS revoked (
    id INTEGER PRIMARY KEY CHECK (id = 1),
    ts INTEGER NOT NULL,
    raw TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS rate_limits (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    bucket TEXT NOT NULL,
    ts INTEGER NOT NULL
);

CREATE UNIQUE INDEX IF NOT EXISTS idx_keys_approved_principal
    ON keys(principal) WHERE status = 'approved';
CREATE INDEX IF NOT EXISTS idx_leases_job_state ON leases(job_id, state);
CREATE INDEX IF NOT EXISTS idx_leases_active_exp ON leases(state, expires_at);
CREATE INDEX IF NOT EXISTS idx_results_job ON results(job_id);
CREATE INDEX IF NOT EXISTS idx_results_worker ON results(worker_fp, received_at);
CREATE INDEX IF NOT EXISTS idx_timings_worker_test_rec
    ON test_timings(worker_fp, test_name, recorded_at DESC, id DESC);
CREATE INDEX IF NOT EXISTS idx_timings_test ON test_timings(test_name);
CREATE INDEX IF NOT EXISTS idx_seen_exp ON seen_msgs(expires_at);
CREATE INDEX IF NOT EXISTS idx_rate_bucket_ts ON rate_limits(bucket, ts);
"""


class SwarmBoard:
    """SQLite-backed state machine and verifier for all 10 swarm board endpoints."""

    def __init__(
        self,
        db_path,
        owners_signers='',
        *,
        audit_rate=DEFAULT_AUDIT_RATE,
        owner_priority_sec=None,
        cross_owner_fallback_sec=None,
        lease_ttl_sec=None,
        ping_min_sec=None,
        ping_max_sec=None,
        max_verify_concurrency=DEFAULT_MAX_VERIFY_CONCURRENCY,
        max_joins_per_ip_day=DEFAULT_MAX_JOINS_PER_IP_DAY,
        max_pending_joins=DEFAULT_MAX_PENDING_JOINS,
        max_jobs_per_key_hour=DEFAULT_MAX_JOBS_PER_KEY_HOUR,
        max_open_jobs_per_owner=DEFAULT_MAX_OPEN_JOBS_PER_OWNER,
        max_bad_sigs_per_ip_hour=DEFAULT_MAX_BAD_SIGS_PER_IP_HOUR,
        clock=None,
    ):
        sp = _load_proto()
        self.sp = sp
        self.db_path = os.path.abspath(db_path)
        self.owners_signers = os.path.realpath(owners_signers) if owners_signers else ''
        self.audit_rate = max(0.0, min(1.0, float(audit_rate)))
        self.owner_priority_sec = int(sp.OWNER_PRIORITY_SEC if owner_priority_sec is None else owner_priority_sec)
        self.cross_owner_fallback_sec = int(
            sp.CROSS_OWNER_FALLBACK_SEC if cross_owner_fallback_sec is None else cross_owner_fallback_sec
        )
        self.lease_ttl_sec = int(sp.LEASE_TTL_SEC if lease_ttl_sec is None else lease_ttl_sec)
        self.ping_min_sec = int(sp.PING_MIN_SEC if ping_min_sec is None else ping_min_sec)
        self.ping_max_sec = max(self.ping_min_sec, int(sp.PING_MAX_SEC if ping_max_sec is None else ping_max_sec))
        self.max_joins_per_ip_day = max(1, int(max_joins_per_ip_day))
        self.max_pending_joins = max(1, int(max_pending_joins))
        self.max_jobs_per_key_hour = max(1, int(max_jobs_per_key_hour))
        self.max_open_jobs_per_owner = max(1, int(max_open_jobs_per_owner))
        self.max_bad_sigs_per_ip_hour = max(1, int(max_bad_sigs_per_ip_hour))
        self._clock = clock or (lambda: int(time.time()))
        self.verify_sem = threading.Semaphore(max(1, int(max_verify_concurrency)))
        self._lock = threading.RLock()
        self._weights_cache = None
        self._weights_dirty = True

        parent = os.path.dirname(self.db_path)
        if parent:
            os.makedirs(parent, mode=0o700, exist_ok=True)
        self.conn = sqlite3.connect(
            self.db_path, timeout=10.0, isolation_level=None, check_same_thread=False,
        )
        self.conn.row_factory = sqlite3.Row
        with self._lock:
            self.conn.execute('PRAGMA journal_mode=WAL')
            self.conn.execute('PRAGMA synchronous=NORMAL')
            self.conn.execute('PRAGMA foreign_keys=ON')
            self.conn.execute('PRAGMA busy_timeout=5000')
            self.conn.executescript(SCHEMA_SQL)
            self._ensure_migrations()

    def _ensure_migrations(self):
        """Ensure newer columns exist when opening an already-initialized SQLite DB."""
        migrations = (
            ('keys', 'warn_count', "INTEGER NOT NULL DEFAULT 0"),
            ('keys', 'warnings_json', "TEXT NOT NULL DEFAULT '[]'"),
            ('jobs', 'comparison_json', "TEXT NOT NULL DEFAULT '{}'"),
            ('results', 'truncated_count', "INTEGER NOT NULL DEFAULT 0"),
        )
        for tbl, col, ddl in migrations:
            cols = {r['name'] for r in self.conn.execute('PRAGMA table_info(%s)' % tbl).fetchall()}
            if col not in cols:
                self.conn.execute('ALTER TABLE %s ADD COLUMN %s %s' % (tbl, col, ddl))

    def now(self):
        return int(self._clock())

    def close(self):
        with self._lock:
            try:
                self.conn.close()
            except sqlite3.Error:
                pass

    # ---- Transaction & housekeeping helpers ----

    def _begin_immediate(self):
        self.conn.execute('BEGIN IMMEDIATE')

    def _commit(self):
        self.conn.execute('COMMIT')

    def _rollback(self):
        try:
            self.conn.execute('ROLLBACK')
        except sqlite3.Error:
            pass

    def _prune_housekeeping(self, now):
        """Must be called inside an active BEGIN IMMEDIATE transaction."""
        self.conn.execute('DELETE FROM seen_msgs WHERE expires_at < ?', (now,))
        self.conn.execute('DELETE FROM rate_limits WHERE ts < ?', (now - 86400,))
        self.conn.execute("DELETE FROM keys WHERE status = 'pending' AND updated_at < ?", (now - PENDING_JOIN_SEC,))

    def _expire_stale_leases(self, now):
        """Expire leases past expires_at, requeue slots, and flag jobs after MAX_JOB_RETURNS.
        Must be called inside an active BEGIN IMMEDIATE transaction."""
        rows = self.conn.execute(
            "SELECT lease_id, job_id FROM leases WHERE state = 'active' AND expires_at < ?",
            (now,),
        ).fetchall()
        for row in rows:
            self.conn.execute(
                "UPDATE leases SET state = 'expired' WHERE lease_id = ? AND state = 'active'",
                (row['lease_id'],),
            )
            self.conn.execute(
                'UPDATE jobs SET returns = returns + 1, updated_at = ? WHERE job_id = ?',
                (now, row['job_id']),
            )
            jrow = self.conn.execute(
                'SELECT returns, state FROM jobs WHERE job_id = ?', (row['job_id'],),
            ).fetchone()
            if jrow and jrow['returns'] >= self.sp.MAX_JOB_RETURNS and jrow['state'] in ('open', 'disputed'):
                self.conn.execute(
                    "UPDATE jobs SET state = 'flagged', updated_at = ? WHERE job_id = ?",
                    (now, row['job_id']),
                )

        self.conn.execute(
            """UPDATE jobs SET state = 'expired', updated_at = ?
               WHERE state IN ('open', 'disputed') AND exp < ?
                 AND NOT EXISTS (
                     SELECT 1 FROM leases WHERE leases.job_id = jobs.job_id AND leases.state = 'active'
                 )""",
            (now, now),
        )

    def _record_msg_id(self, msg_id, expires_at):
        """Check and insert msg_id for replay protection. Must run inside BEGIN IMMEDIATE."""
        try:
            self.conn.execute(
                'INSERT INTO seen_msgs(msg_id, expires_at) VALUES (?, ?)',
                (msg_id, int(expires_at)),
            )
        except sqlite3.IntegrityError:
            raise BoardError(409, 'replay_detected', 'duplicate msg_id rejected')

    def _count_rate(self, bucket, since_ts):
        row = self.conn.execute(
            'SELECT COUNT(*) AS c FROM rate_limits WHERE bucket = ? AND ts >= ?',
            (bucket, int(since_ts)),
        ).fetchone()
        return int(row['c']) if row else 0

    def _add_rate(self, bucket, ts):
        self.conn.execute(
            'INSERT INTO rate_limits(bucket, ts) VALUES (?, ?)', (bucket, int(ts)),
        )

    def _check_bad_sig_rate_limit(self, client_ip, now):
        if not client_ip:
            return
        bucket = 'bad_sig_ip:' + str(client_ip)
        with self._lock:
            cnt = self._count_rate(bucket, now - BAD_SIG_WINDOW_SEC)
        if cnt >= self.max_bad_sigs_per_ip_hour:
            raise BoardError(
                429, 'bad_signature_rate_limited',
                'too many failed signature verifications from IP',
            )

    def _record_bad_sig(self, client_ip, now):
        if not client_ip:
            return
        bucket = 'bad_sig_ip:' + str(client_ip)
        with self._lock:
            self._begin_immediate()
            try:
                self._add_rate(bucket, now)
                self._commit()
            except BaseException:
                self._rollback()
                raise

    def _snapshot_known_pubkeys(self):
        with self._lock:
            rows = self.conn.execute("SELECT fp, pubkey FROM keys WHERE status = 'approved'").fetchall()
        return [(_safe_principal_label(r['fp']), r['pubkey']) for r in rows]

    def _verify_msg(self, raw_text, msg_type, *, allowed_signers=None, pubkeys=None,
                    self_signed=False, job_mode='submit', now=None, client_ip=None):
        """Run swarm_proto.parse_and_verify outside DB write lock, rate-limit repeated bad
        signatures per IP, and map errors to BoardError."""
        ts_now = self.now() if now is None else int(now)
        self._check_bad_sig_rate_limit(client_ip, ts_now)
        self._refuse_cheaply(raw_text, msg_type, client_ip, ts_now)
        try:
            return self.sp.parse_and_verify(
                raw_text, msg_type,
                allowed_signers=allowed_signers,
                pubkeys=pubkeys,
                self_signed=self_signed,
                now=ts_now,
                job_mode=job_mode,
                sem=self.verify_sem,
            )
        except self.sp.ClockSkewError as ce:
            if self_signed:
                self._record_bad_sig(client_ip, ts_now)
            raise BoardError(400, 'clock_skew', ce.detail, extra={
                'board_ts': ce.board_ts,
                'msg_ts': ce.msg_ts,
                'delta_s': ce.delta_s,
            })
        except self.sp.ProtoError as pe:
            if pe.code in TRANSIENT_VERIFY_ERROR_CODES:
                # Transient verifier contention/timeout must NEVER penalize the IP's bad-sig quota
                raise BoardError(503, pe.code, pe.detail)
            if pe.code in AUTH_ERROR_CODES:
                self._record_bad_sig(client_ip, ts_now)
                raise BoardError(403, pe.code, pe.detail)
            if self_signed:
                # anybody can sign a join: one that does not hold costs its address as much as a bad signature
                self._record_bad_sig(client_ip, ts_now)
            raise BoardError(400, pe.code, pe.detail)

    def _refuse_cheaply(self, raw_text, msg_type, client_ip, now):
        """Turn away, before ssh-keygen runs, what it could only confirm: a message seen before (a task's text is there for
        everybody to read and send again), and one of a key that is not approved. Only an approved key costs the board a
        process, and a join, which has its own limit for each address."""
        try:
            _payload, _fields, sig, msg_id, _raw = self.sp.extract_envelope(raw_text, msg_type)
        except self.sp.ProtoError as pe:
            raise BoardError(400, pe.code, pe.detail)
        with self._lock:
            if self.conn.execute('SELECT 1 FROM seen_msgs WHERE msg_id = ? AND expires_at >= ?', (msg_id, now)).fetchone():
                raise BoardError(409, 'replay_detected', 'duplicate msg_id rejected')
            if msg_type in ('ADMIN', 'REVOKED'):
                return
            row = self.conn.execute('SELECT status FROM keys WHERE fp = ?', (self.sp.signature_fingerprint(sig),)).fetchone()
        status = row['status'] if row else ''
        if msg_type == 'JOIN':
            if status in ('revoked', 'suspended'):
                raise BoardError(403, 'key_' + status, 'key is %s' % status)
        elif not status:
            self._record_bad_sig(client_ip, now)
            raise BoardError(403, 'untrusted_signer', 'unknown key')
        elif status != 'approved':
            raise BoardError(403, ('key_' if msg_type == 'JOB' else 'worker_') + status, 'key status is %s' % status)

    def _get_job_slot_occupancy(self, job_id):
        """Return (active_by_slot, filled_by_slot, participated_fps, participated_owners).
        Must be called inside lock/transaction."""
        active_by_slot = {}
        filled_by_slot = {}
        participated_fps = set()
        participated_owners = set()

        lrows = self.conn.execute(
            "SELECT slot, worker_fp, worker_owner FROM leases WHERE job_id = ? AND state = 'active'",
            (job_id,),
        ).fetchall()
        for r in lrows:
            active_by_slot[int(r['slot'])] = (r['worker_fp'], r['worker_owner'])
            participated_fps.add(r['worker_fp'])
            if r['worker_owner']:
                participated_owners.add(r['worker_owner'])

        rrows = self.conn.execute(
            'SELECT slot, worker_fp, worker_owner, status FROM results WHERE job_id = ?',
            (job_id,),
        ).fetchall()
        for r in rrows:
            if r['status'] not in INCONCLUSIVE_STATUSES:
                filled_by_slot[int(r['slot'])] = (r['worker_fp'], r['worker_owner'])
                participated_fps.add(r['worker_fp'])
                if r['worker_owner']:
                    participated_owners.add(r['worker_owner'])

        return active_by_slot, filled_by_slot, participated_fps, participated_owners

    def _record_timing_and_prune(self, test_name, worker_fp, elapsed_s, now):
        """Insert one timing sample and prune older rows to keep ONLY the last 20 per
        (worker_fp, test_name). Must be called inside BEGIN IMMEDIATE."""
        tname = str(test_name)
        self.conn.execute(
            'INSERT INTO test_timings(test_name, worker_fp, elapsed_s, recorded_at) VALUES (?, ?, ?, ?)',
            (tname, worker_fp, float(elapsed_s), int(now)),
        )
        self.conn.execute(
            """DELETE FROM test_timings
               WHERE worker_fp = ? AND test_name = ?
                 AND id NOT IN (
                     SELECT id FROM test_timings
                     WHERE worker_fp = ? AND test_name = ?
                     ORDER BY recorded_at DESC, id DESC
                     LIMIT ?
                 )""",
            (worker_fp, tname, worker_fp, tname, MAX_TIMINGS_PER_WORKER_TEST),
        )
        self._weights_dirty = True

    def _compute_weights_locked(self, force=False):
        """Compute per-test median durations and per-machine median relative speeds dynamically
        from bounded `test_timings` of approved workers (cached between mutations)."""
        if not force and not self._weights_dirty and self._weights_cache is not None:
            return self._weights_cache

        rows = self.conn.execute(
            """SELECT tt.test_name, tt.worker_fp, tt.elapsed_s
               FROM test_timings tt
               JOIN keys k ON k.fp = tt.worker_fp
               WHERE k.status = 'approved' AND tt.elapsed_s > 0""",
        ).fetchall()

        by_test_worker = {}
        for r in rows:
            tname = r['test_name']
            wfp = r['worker_fp']
            by_test_worker.setdefault(tname, {}).setdefault(wfp, []).append(float(r['elapsed_s']))

        worker_test_med = {}
        test_ref = {}
        for tname, wmap in by_test_worker.items():
            meds = []
            for wfp, vals in wmap.items():
                m = float(statistics.median(vals))
                if m > 0.0:
                    worker_test_med.setdefault(wfp, {})[tname] = m
                    meds.append(m)
            if meds:
                test_ref[tname] = round(float(statistics.median(meds)), 4)

        approved_rows = self.conn.execute(
            "SELECT fp, principal FROM keys WHERE status = 'approved'",
        ).fetchall()

        speeds_by_fp = {}
        speeds_by_principal = {}
        for ar in approved_rows:
            wfp = ar['fp']
            principal = ar['principal']
            tmeds = worker_test_med.get(wfp) or {}
            ratios = []
            for tname, my_med in tmeds.items():
                if len(by_test_worker.get(tname, ())) >= 2 and tname in test_ref and my_med > 0.0:
                    ratios.append(test_ref[tname] / my_med)
            if ratios:
                spd = float(statistics.median(ratios))
                spd = max(0.05, min(100.0, spd))
                spd = round(spd, 4)
            else:
                spd = 1.0
            speeds_by_fp[wfp] = spd
            speeds_by_principal[principal] = spd

        self._weights_cache = (speeds_by_fp, speeds_by_principal, test_ref)
        self._weights_dirty = False
        return self._weights_cache

    def _recompute_and_store_speeds(self):
        """Must be called inside an active BEGIN IMMEDIATE transaction."""
        speeds_by_fp, _sp, _tr = self._compute_weights_locked(force=True)
        for wfp, spd in speeds_by_fp.items():
            self.conn.execute('UPDATE keys SET speed = ? WHERE fp = ?', (spd, wfp))

    def _estimate_job_weight_s(self, tests_kind, tests_raw, test_ref):
        """Derive estimated job weight from observed per-test medians (fallback 30.0 only if empty)."""
        if not test_ref:
            return 30.0
        global_med = float(statistics.median(test_ref.values()))
        if tests_kind == 'names':
            names = [n for n in tests_raw.split(',') if n]
            if not names:
                return round(global_med, 2)
            total = sum(float(test_ref.get(n, global_med)) for n in names)
            return round(max(0.1, total), 2)
        try:
            rx = re.compile(tests_raw)
        except re.error:
            return round(global_med, 2)
        matched = [v for k, v in test_ref.items() if rx.search(k)]
        if matched:
            return round(max(0.1, sum(matched)), 2)
        return round(global_med, 2)

    def _append_worker_warning(self, worker_fp, job_id, reason, tests, now):
        """Increment warn_count and record exact disagreeing test name(s) in keys.warnings_json.
        Must run inside BEGIN IMMEDIATE. Returns new warn_count."""
        krow = self.conn.execute(
            'SELECT warn_count, warnings_json FROM keys WHERE fp = ?', (worker_fp,),
        ).fetchone()
        cur_cnt = int(krow['warn_count']) if krow else 0
        try:
            cur_list = json.loads((krow['warnings_json'] if krow else '[]') or '[]')
            if not isinstance(cur_list, list):
                cur_list = []
        except ValueError:
            cur_list = []
        new_cnt = cur_cnt + 1
        cur_list.append({
            'ts': int(now),
            'job_id': int(job_id),
            'reason': str(reason),
            'tests': list(tests),
        })
        # Bound stored warning history per worker to last 50 entries
        if len(cur_list) > 50:
            cur_list = cur_list[-50:]
        self.conn.execute(
            'UPDATE keys SET warn_count = ?, warnings_json = ?, updated_at = ? WHERE fp = ?',
            (new_cnt, json.dumps(cur_list, sort_keys=True), now, worker_fp),
        )
        return new_cnt

    def _suspend_worker_and_invalidate(self, worker_fp, reason, now, exclude_result_id=None):
        """Suspend worker, cancel its active leases, and mark its results since last_verified_at
        as unconfirmed. Must run inside BEGIN IMMEDIATE."""
        krow = self.conn.execute(
            'SELECT last_verified_at FROM keys WHERE fp = ?', (worker_fp,),
        ).fetchone()
        last_ver = int(krow['last_verified_at']) if krow else 0

        self.conn.execute(
            "UPDATE keys SET status = 'suspended', suspend_reason = ?, updated_at = ? WHERE fp = ?",
            (reason, now, worker_fp),
        )
        self.conn.execute(
            "UPDATE leases SET state = 'cancelled' WHERE worker_fp = ? AND state = 'active'",
            (worker_fp,),
        )
        self._weights_dirty = True

        if exclude_result_id is not None:
            affected = self.conn.execute(
                """SELECT result_id, job_id FROM results
                   WHERE worker_fp = ? AND received_at > ? AND result_id != ?
                     AND trust_state NOT IN ('verified', 'canary_passed', 'canary_failed', 'rejected_minority')""",
                (worker_fp, last_ver, exclude_result_id),
            ).fetchall()
        else:
            affected = self.conn.execute(
                """SELECT result_id, job_id FROM results
                   WHERE worker_fp = ? AND received_at > ?
                     AND trust_state NOT IN ('verified', 'canary_passed', 'canary_failed', 'rejected_minority')""",
                (worker_fp, last_ver),
            ).fetchall()

        for row in affected:
            self.conn.execute(
                "UPDATE results SET trust_state = 'unconfirmed' WHERE result_id = ?",
                (row['result_id'],),
            )
            self.conn.execute(
                """UPDATE jobs SET trust_state = 'unconfirmed', updated_at = ?
                   WHERE job_id = ? AND trust_state = 'unverified'""",
                (now, row['job_id']),
            )

    # ---- Endpoint 1: GET /api/v1/health ----

    def handle_health(self):
        return 200, {'ok': True, 'now': self.now(), 'version': int(self.sp.PROTO_VERSION)}

    # ---- Endpoint 2: POST /api/v1/join ----

    def handle_join(self, raw_text, client_ip='127.0.0.1'):
        now = self.now()
        bucket = 'join_ip:' + str(client_ip)
        # Pre-check IP rate limit & pending cap BEFORE spawning ssh-keygen (anti-DoS)
        with self._lock:
            if self._count_rate(bucket, now - 86400) >= self.max_joins_per_ip_day:
                raise BoardError(429, 'rate_limited', 'join rate limit exceeded for IP')
            pend = int(self.conn.execute("SELECT COUNT(*) AS c FROM keys WHERE status = 'pending'").fetchone()['c'])
            if pend >= self.max_pending_joins:
                raise BoardError(429, 'too_many_pending_joins', 'pending join queue is full')

        verified = self._verify_msg(raw_text, 'JOIN', self_signed=True, now=now, client_ip=client_ip)
        parsed = verified['parsed']
        fp = verified['fp']
        if fp != parsed['fp']:
            raise BoardError(400, 'fp_mismatch', 'signer key does not match pubkey field')

        caps = {
            'os': parsed['os'],
            'os_ver': parsed['os_ver'],
            'arch': parsed['arch'],
            'cpu': parsed['cpu'],
            'isa': parsed['isa'],
            'cores': parsed['cores'],
            'ram_gb': parsed['ram_gb'],
            'swap_gb': parsed['swap_gb'],
            'disk_gb': parsed['disk_gb'],
            'vulkan': parsed['vulkan'],
            'quiet_utc': parsed['quiet_utc'],
        }
        if 'threads' in parsed:
            caps['threads'] = parsed['threads']
        caps_json = json.dumps(caps, sort_keys=True)
        probe_json = json.dumps(parsed['probe_tests'], sort_keys=True)

        with self._lock:
            self._begin_immediate()
            try:
                self._prune_housekeeping(now)
                self._record_msg_id(verified['msg_id'], verified['expires_at'])
                if self._count_rate(bucket, now - 86400) >= self.max_joins_per_ip_day:
                    raise BoardError(429, 'rate_limited', 'join rate limit exceeded for IP')

                existing = self.conn.execute('SELECT status FROM keys WHERE fp = ?', (fp,)).fetchone()
                if existing is None:
                    pend = int(self.conn.execute(
                        "SELECT COUNT(*) AS c FROM keys WHERE status = 'pending'"
                    ).fetchone()['c'])
                    if pend >= self.max_pending_joins:
                        raise BoardError(429, 'too_many_pending_joins', 'pending join queue is full')
                    self._add_rate(bucket, now)
                    self.conn.execute(
                        """INSERT INTO keys(
                               fp, pubkey, principal, owner, roles_json, status,
                               caps_json, probe_tests_json, speed, last_verified_at,
                               last_ping_at, last_ping_json, warn_count, warnings_json,
                               suspend_reason, created_at, updated_at
                           ) VALUES (?, ?, ?, '', '[]', 'pending', ?, ?, 1.0, 0, 0, '{}', 0, '[]', '', ?, ?)""",
                        (fp, parsed['pubkey'], parsed['worker'], caps_json, probe_json, now, now),
                    )
                    status_out = 'pending'
                    http_code = 201
                else:
                    cur_status = existing['status']
                    if cur_status in ('revoked', 'suspended'):
                        raise BoardError(403, 'key_' + cur_status, 'key is %s' % cur_status)
                    self._add_rate(bucket, now)
                    if cur_status == 'approved':
                        self.conn.execute(
                            'UPDATE keys SET caps_json = ?, probe_tests_json = ?, updated_at = ? WHERE fp = ?',
                            (caps_json, probe_json, now, fp),
                        )
                        status_out = 'approved'
                        http_code = 200
                    else:
                        self.conn.execute(
                            """UPDATE keys SET principal = ?, caps_json = ?, probe_tests_json = ?, updated_at = ?
                               WHERE fp = ?""",
                            (parsed['worker'], caps_json, probe_json, now, fp),
                        )
                        status_out = 'pending'
                        http_code = 201
                self._commit()
            except BaseException:
                self._rollback()
                raise

        return http_code, {'fp': fp, 'status': status_out}

    # ---- Endpoint 3: POST /api/v1/admin ----

    def handle_admin(self, raw_text, client_ip='127.0.0.1'):
        now = self.now()
        verified = self._verify_msg(
            raw_text, 'ADMIN', allowed_signers=self.owners_signers, now=now, client_ip=client_ip,
        )
        parsed = verified['parsed']
        action = parsed['action']

        with self._lock:
            self._begin_immediate()
            try:
                self._prune_housekeeping(now)
                self._expire_stale_leases(now)
                self._record_msg_id(verified['msg_id'], verified['expires_at'])

                if action == 'approve':
                    fp = parsed['target_fp']
                    pub = parsed['target_pubkey']
                    principal = parsed['principal']
                    owner = parsed['owner']
                    roles_json = json.dumps(sorted(parsed['roles']))

                    # Refuse duplicate approved worker names (enforced here AND by partial unique index)
                    dup = self.conn.execute(
                        "SELECT fp FROM keys WHERE principal = ? AND status = 'approved' AND fp != ?",
                        (principal, fp),
                    ).fetchone()
                    if dup is not None:
                        raise BoardError(
                            409, 'duplicate_worker_name',
                            'an approved key already uses worker name %s' % principal,
                        )

                    existing = self.conn.execute(
                        'SELECT probe_tests_json FROM keys WHERE fp = ?', (fp,),
                    ).fetchone()
                    try:
                        if existing is None:
                            self.conn.execute(
                                """INSERT INTO keys(
                                       fp, pubkey, principal, owner, roles_json, status,
                                       caps_json, probe_tests_json, speed, last_verified_at,
                                       last_ping_at, last_ping_json, warn_count, warnings_json,
                                       suspend_reason, created_at, updated_at
                                   ) VALUES (?, ?, ?, ?, ?, 'approved', '{}', '{}', 1.0, 0, 0, '{}', 0, '[]', '', ?, ?)""",
                                (fp, pub, principal, owner, roles_json, now, now),
                            )
                            probe_tests = {}
                        else:
                            self.conn.execute(
                                """UPDATE keys
                                   SET pubkey = ?, principal = ?, owner = ?, roles_json = ?,
                                       status = 'approved', warn_count = 0, suspend_reason = '', updated_at = ?
                                   WHERE fp = ?""",
                                (pub, principal, owner, roles_json, now, fp),
                            )
                            try:
                                probe_tests = json.loads(existing['probe_tests_json'] or '{}')
                            except ValueError:
                                probe_tests = {}
                    except sqlite3.IntegrityError:
                        raise BoardError(
                            409, 'duplicate_worker_name',
                            'an approved key already uses worker name %s' % principal,
                        )

                    # Seed test_timings from approved worker's probe_tests if not yet recorded
                    if isinstance(probe_tests, dict) and probe_tests:
                        has_timings = int(self.conn.execute(
                            'SELECT COUNT(*) AS c FROM test_timings WHERE worker_fp = ?', (fp,),
                        ).fetchone()['c'])
                        if has_timings == 0:
                            for tname, tsec in probe_tests.items():
                                if isinstance(tsec, (int, float)) and float(tsec) > 0.0:
                                    self._record_timing_and_prune(str(tname), fp, float(tsec), now)
                    self._weights_dirty = True
                    self._recompute_and_store_speeds()
                    resp = {
                        'ok': True, 'action': 'approve', 'fp': fp,
                        'principal': principal, 'owner': owner, 'roles': sorted(parsed['roles']),
                    }

                elif action == 'revoke':
                    fp = parsed['target_fp']
                    existing = self.conn.execute('SELECT fp FROM keys WHERE fp = ?', (fp,)).fetchone()
                    if existing is None:
                        raise BoardError(404, 'unknown_key', 'target_fp not found')
                    cancelled_jobs = self._revoke(fp, parsed.get('reason') or action, now)
                    self._weights_dirty = True
                    self._recompute_and_store_speeds()
                    resp = {
                        'ok': True, 'action': action, 'fp': fp,
                        'cancelled_jobs': cancelled_jobs,
                    }

                elif action == 'canary':
                    job_id = int(parsed['job_id'])
                    jrow = self.conn.execute('SELECT job_id FROM jobs WHERE job_id = ?', (job_id,)).fetchone()
                    if jrow is None:
                        raise BoardError(404, 'unknown_job', 'job_id not found')
                    self.conn.execute(
                        'UPDATE jobs SET is_canary = 1, expected_json = ?, updated_at = ? WHERE job_id = ?',
                        (json.dumps(parsed['expected'], sort_keys=True), now, job_id),
                    )
                    resp = {'ok': True, 'action': 'canary', 'job_id': job_id}

                else:
                    raise BoardError(400, 'invalid_action', 'unsupported admin action')

                self._commit()
            except BaseException:
                self._rollback()
                raise

        return 200, resp

    def _revoke(self, fp, reason, now):
        """FP counts no more: end its leases and its open jobs. How many jobs. Inside BEGIN IMMEDIATE."""
        self.conn.execute(
            "UPDATE keys SET status = 'revoked', suspend_reason = ?, updated_at = ? WHERE fp = ?",
            (reason, now, fp),
        )
        # Cancel any active leases held by this key as a worker
        self.conn.execute(
            "UPDATE leases SET state = 'cancelled' WHERE worker_fp = ? AND state = 'active'",
            (fp,),
        )
        # Cancel any active leases on open/disputed jobs submitted by this requester
        self.conn.execute(
            """UPDATE leases SET state = 'cancelled'
               WHERE state = 'active'
                 AND job_id IN (
                     SELECT job_id FROM jobs
                     WHERE requester_fp = ? AND state IN ('open', 'disputed')
                 )""",
            (fp,),
        )
        # Transition all of this requester's open/disputed jobs to 'cancelled'
        jcur = self.conn.execute(
            """UPDATE jobs SET state = 'cancelled', updated_at = ?
               WHERE requester_fp = ? AND state IN ('open', 'disputed')""",
            (now, fp),
        )
        return int(jcur.rowcount or 0)

    # ---- GET and POST /api/v1/revoked ----

    def handle_get_revoked(self):
        """The list as its owner signed it, for the workers to check: '' when there is none yet"""
        with self._lock:
            row = self.conn.execute('SELECT raw FROM revoked').fetchone()
        return 200, {'raw_signed': row['raw'] if row else ''}

    def handle_post_revoked(self, raw_text, client_ip='127.0.0.1'):
        now = self.now()
        verified = self._verify_msg(raw_text, 'REVOKED', allowed_signers=self.owners_signers, now=now, client_ip=client_ip)
        ts, fps = verified['parsed']['ts'], verified['parsed']['revoked']
        with self._lock:
            self._begin_immediate()
            try:
                self._record_msg_id(verified['msg_id'], verified['expires_at'])
                row = self.conn.execute('SELECT ts FROM revoked').fetchone()
                if row and ts <= row['ts']:
                    raise BoardError(409, 'older_list', 'the list here is of %d, and this one of %d' % (row['ts'], ts))
                self.conn.execute('INSERT OR REPLACE INTO revoked(id, ts, raw) VALUES (1, ?, ?)', (ts, verified['raw_signed']))
                for fp in fps:
                    if self.conn.execute("SELECT 1 FROM keys WHERE fp = ? AND status != 'revoked'", (fp,)).fetchone():
                        self._revoke(fp, 'revoke', now)
                self._weights_dirty = True
                self._recompute_and_store_speeds()
                self._commit()
            except Exception:
                self._rollback()
                raise
        return 200, {'ok': True, 'revoked': len(fps)}

    # ---- Endpoint 4: POST /api/v1/jobs ----

    def handle_post_job(self, raw_text, client_ip='127.0.0.1'):
        now = self.now()
        pubkeys = self._snapshot_known_pubkeys()
        if not pubkeys:
            self._check_bad_sig_rate_limit(client_ip, now)
            self._record_bad_sig(client_ip, now)
            raise BoardError(403, 'no_allowed_keys', 'no approved keys registered')

        verified = self._verify_msg(
            raw_text, 'JOB', pubkeys=pubkeys, job_mode='submit', now=now, client_ip=client_ip,
        )
        parsed = verified['parsed']
        fp = verified['fp']

        with self._lock:
            self._begin_immediate()
            try:
                self._prune_housekeeping(now)
                self._expire_stale_leases(now)
                self._record_msg_id(verified['msg_id'], verified['expires_at'])

                krow = self.conn.execute(
                    'SELECT principal, owner, roles_json, status FROM keys WHERE fp = ?', (fp,),
                ).fetchone()
                if krow is None:
                    raise BoardError(403, 'untrusted_signer', 'unknown key')
                if krow['status'] != 'approved':
                    raise BoardError(403, 'key_' + krow['status'], 'key status is %s' % krow['status'])
                roles = json.loads(krow['roles_json'] or '[]')
                if 'ask' not in roles:
                    raise BoardError(403, 'forbidden_role', 'key lacks ask role')

                bucket = 'job_key:' + fp
                if self._count_rate(bucket, now - 3600) >= self.max_jobs_per_key_hour:
                    raise BoardError(429, 'rate_limited', 'hourly job submission limit reached for key')

                open_cnt = int(self.conn.execute(
                    "SELECT COUNT(*) AS c FROM jobs WHERE requester_owner = ? AND state IN ('open', 'disputed')",
                    (krow['owner'],),
                ).fetchone()['c'])
                if open_cnt >= self.max_open_jobs_per_owner:
                    raise BoardError(429, 'too_many_open_jobs', 'open job limit reached for owner')

                self._add_rate(bucket, now)

                is_audit = 0
                slots_needed = 1
                if parsed['worker'] == 'any' and self.audit_rate > 0.0:
                    if self.audit_rate >= 1.0 or random.random() < self.audit_rate:
                        is_audit = 1
                        slots_needed = 2

                owner_priority_until = now + self.owner_priority_sec
                cur = self.conn.execute(
                    """INSERT INTO jobs(
                           msg_id, created_at, exp, requester_fp, requester_principal, requester_owner,
                           owner_priority_until, sha, machine, mode, tests_kind, tests_raw,
                           requires_json, target_worker, raw_signed, slots_needed, is_audit,
                           is_canary, expected_json, returns, state, trust_state, comparison_json, updated_at
                       ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, '', 0, 'open', 'pending', '{}', ?)""",
                    (
                        verified['msg_id'], now, int(parsed['exp']), fp, krow['principal'], krow['owner'],
                        owner_priority_until, parsed['sha'], parsed['machine'], parsed['mode'],
                        parsed['tests_kind'], parsed['tests_raw'],
                        json.dumps(parsed['requires']), parsed['worker'],
                        verified['raw_signed'], slots_needed, is_audit, now,
                    ),
                )
                job_id = int(cur.lastrowid)
                self._commit()
            except BaseException:
                self._rollback()
                raise

        return 201, {'job_id': job_id, 'owner_priority_until': owner_priority_until}

    # ---- Endpoint 5: GET /api/v1/jobs?status=open ----

    def handle_get_jobs(self, status_filter='open'):
        now = self.now()
        if status_filter not in ('', 'open'):
            raise BoardError(400, 'invalid_status', 'only status=open is supported on GET /api/v1/jobs')

        with self._lock:
            self._begin_immediate()
            try:
                self._prune_housekeeping(now)
                self._expire_stale_leases(now)
                _sfp, _spr, test_ref = self._compute_weights_locked()

                rows = self.conn.execute(
                    """SELECT job_id, created_at, owner_priority_until, tests_kind, tests_raw, raw_signed, slots_needed
                       FROM jobs
                       WHERE state IN ('open', 'disputed') AND exp >= ?
                       ORDER BY job_id ASC""",
                    (now,),
                ).fetchall()

                jobs_out = []
                for r in rows:
                    jid = int(r['job_id'])
                    slots_needed = int(r['slots_needed'])
                    active_s, filled_s, _pfps, _powners = self._get_job_slot_occupancy(jid)
                    has_free = any(
                        (s not in active_s and s not in filled_s)
                        for s in range(1, slots_needed + 1)
                    )
                    if not has_free:
                        continue
                    # NEVER expose is_audit, is_canary, expected_json, slots_needed, the asker, or peer results!
                    jobs_out.append({
                        'job_id': jid,
                        'created_at': _public_time(r['created_at']),
                        'owner_priority_until': int(r['owner_priority_until']),
                        'est_weight_s': self._estimate_job_weight_s(r['tests_kind'], r['tests_raw'], test_ref),
                        'raw_signed': r['raw_signed'],
                    })
                self._commit()
            except BaseException:
                self._rollback()
                raise

        return 200, {'jobs': jobs_out}

    # ---- Endpoint 6: POST /api/v1/claim ----

    def handle_claim(self, raw_text, client_ip='127.0.0.1'):
        now = self.now()
        pubkeys = self._snapshot_known_pubkeys()
        if not pubkeys:
            self._check_bad_sig_rate_limit(client_ip, now)
            self._record_bad_sig(client_ip, now)
            raise BoardError(403, 'no_allowed_keys', 'no approved keys registered')

        verified = self._verify_msg(raw_text, 'CLAIM', pubkeys=pubkeys, now=now, client_ip=client_ip)
        parsed = verified['parsed']
        worker_fp = verified['fp']
        job_id = int(parsed['job_id'])

        with self._lock:
            self._begin_immediate()
            try:
                self._prune_housekeeping(now)
                self._expire_stale_leases(now)
                self._record_msg_id(verified['msg_id'], verified['expires_at'])

                krow = self.conn.execute(
                    'SELECT principal, owner, roles_json, status, caps_json FROM keys WHERE fp = ?', (worker_fp,),
                ).fetchone()
                if krow is None:
                    raise BoardError(403, 'untrusted_signer', 'unknown worker key')
                if krow['status'] != 'approved':
                    raise BoardError(403, 'worker_' + krow['status'], 'worker is %s' % krow['status'])
                roles = json.loads(krow['roles_json'] or '[]')
                if 'run' not in roles:
                    raise BoardError(403, 'forbidden_role', 'key lacks run role')

                worker_principal = krow['principal']
                worker_owner = krow['owner']

                jrow = self.conn.execute(
                    """SELECT job_id, created_at, exp, requester_owner, owner_priority_until,
                              target_worker, raw_signed, slots_needed, state
                       FROM jobs WHERE job_id = ?""",
                    (job_id,),
                ).fetchone()
                if jrow is None:
                    raise BoardError(404, 'unknown_job', 'job_id not found')
                if int(jrow['exp']) < now:
                    if jrow['state'] in ('open', 'disputed'):
                        self.conn.execute(
                            "UPDATE jobs SET state = 'expired', updated_at = ? WHERE job_id = ?",
                            (now, job_id),
                        )
                    raise BoardError(409, 'job_expired', 'job has expired')
                if jrow['state'] not in ('open', 'disputed'):
                    raise BoardError(409, 'job_not_open', 'job state is %s' % jrow['state'])
                if jrow['target_worker'] != 'any' and jrow['target_worker'] != worker_principal:
                    raise BoardError(409, 'worker_mismatch', 'job targets a different worker')

                # 60s requester-owner priority window
                prio_until = int(jrow['owner_priority_until'])
                if now < prio_until and worker_owner != jrow['requester_owner']:
                    raise BoardError(
                        409, 'owner_priority_window',
                        'job is inside requester-owner priority window',
                        extra={'owner_priority_until': prio_until},
                    )

                active_s, filled_s, participated_fps, participated_owners = self._get_job_slot_occupancy(job_id)
                if worker_fp in participated_fps:
                    raise BoardError(
                        409, 'already_participated',
                        'this machine already holds or completed a slot for this job',
                    )

                slots_needed = int(jrow['slots_needed'])
                chosen_slot = None
                for s in range(1, slots_needed + 1):
                    if s not in active_s and s not in filled_s:
                        chosen_slot = s
                        break
                if chosen_slot is None:
                    raise BoardError(409, 'no_free_slot', 'all slots are already leased or completed')

                # Disputed tie-breaker slot MUST match the disputed results' ISA set
                if jrow['state'] == 'disputed':
                    worker_caps = json.loads(krow['caps_json'] or '{}')
                    worker_isa = worker_caps.get('isa')
                    if isinstance(worker_isa, list):
                        prev_isa_row = self.conn.execute(
                            """SELECT isa_json FROM results
                               WHERE job_id = ? AND status NOT IN ('timeout', 'aborted_low_ram', 'refused')
                               ORDER BY result_id ASC LIMIT 1""",
                            (job_id,),
                        ).fetchone()
                        if prev_isa_row is not None:
                            disputed_isa = json.loads(prev_isa_row['isa_json'] or '[]')
                            if set(worker_isa) != set(disputed_isa):
                                raise BoardError(
                                    409, 'tiebreaker_isa_mismatch',
                                    'tie-breaker worker ISA does not match disputed peers',
                                )

                # Dual-run / tie-breaker cross-owner rule for slot >= 2 (or whenever another slot exists)
                if (chosen_slot >= 2 or participated_owners) and worker_owner in participated_owners:
                    fallback_at = int(jrow['created_at']) + self.cross_owner_fallback_sec
                    if now < fallback_at:
                        raise BoardError(
                            409, 'same_owner_audit',
                            'waiting for a different owner before same-owner fallback',
                            extra={'fallback_at': fallback_at},
                        )

                attempt = 1 + int(self.conn.execute(
                    'SELECT COUNT(*) AS c FROM leases WHERE job_id = ? AND slot = ?',
                    (job_id, chosen_slot),
                ).fetchone()['c'])

                lease_id = secrets.token_hex(12)
                expires_at = now + self.lease_ttl_sec
                self.conn.execute(
                    """INSERT INTO leases(
                           lease_id, job_id, slot, attempt, worker_fp, worker_principal,
                           worker_owner, claimed_at, last_ping_at, expires_at, state
                       ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'active')""",
                    (
                        lease_id, job_id, chosen_slot, attempt, worker_fp, worker_principal,
                        worker_owner, now, now, expires_at,
                    ),
                )
                raw_signed = jrow['raw_signed']
                self._commit()
            except BaseException:
                self._rollback()
                raise

        return 200, {
            'lease_id': lease_id,
            'attempt': attempt,
            'lease_ttl_s': self.lease_ttl_sec,
            'ping_min_s': self.ping_min_sec,
            'ping_max_s': self.ping_max_sec,
            'raw_signed': raw_signed,
        }

    # ---- Endpoint 7: POST /api/v1/ping ----

    def handle_ping(self, raw_text, client_ip='127.0.0.1'):
        now = self.now()
        pubkeys = self._snapshot_known_pubkeys()
        if not pubkeys:
            self._check_bad_sig_rate_limit(client_ip, now)
            self._record_bad_sig(client_ip, now)
            raise BoardError(403, 'no_allowed_keys', 'no approved keys registered')

        verified = self._verify_msg(raw_text, 'PING', pubkeys=pubkeys, now=now, client_ip=client_ip)
        parsed = verified['parsed']
        worker_fp = verified['fp']

        ping_meta = {
            'ts': parsed['ts'],
            'lease_id': parsed['lease_id'],
            'job_id': parsed['job_id'],
            'running_s': parsed['running_s'],
            'load1': parsed['load1'],
            'avail_ram_gb': parsed['avail_ram_gb'],
            'free_disk_gb': parsed['free_disk_gb'],
            'interval_s': parsed['interval_s'],
        }

        with self._lock:
            self._begin_immediate()
            try:
                self._prune_housekeeping(now)
                self._expire_stale_leases(now)
                self._record_msg_id(verified['msg_id'], verified['expires_at'])

                krow = self.conn.execute(
                    'SELECT roles_json, status FROM keys WHERE fp = ?', (worker_fp,),
                ).fetchone()
                if krow is None:
                    raise BoardError(403, 'untrusted_signer', 'unknown worker key')
                if krow['status'] != 'approved':
                    raise BoardError(403, 'worker_' + krow['status'], 'worker is %s' % krow['status'])
                roles = json.loads(krow['roles_json'] or '[]')
                if 'run' not in roles:
                    raise BoardError(403, 'forbidden_role', 'key lacks run role')

                self.conn.execute(
                    'UPDATE keys SET last_ping_at = ?, last_ping_json = ?, updated_at = ? WHERE fp = ?',
                    (now, json.dumps(ping_meta, sort_keys=True), now, worker_fp),
                )

                lease_id = parsed['lease_id']
                if lease_id == 'none':
                    resp = {'ok': True, 'mode': 'idle', 'now': now}
                else:
                    lrow = self.conn.execute(
                        'SELECT lease_id, job_id, worker_fp, state FROM leases WHERE lease_id = ?',
                        (lease_id,),
                    ).fetchone()
                    if (
                        lrow is None
                        or lrow['worker_fp'] != worker_fp
                        or lrow['state'] != 'active'
                        or (parsed['job_id'] != 0 and int(lrow['job_id']) != int(parsed['job_id']))
                    ):
                        raise BoardError(409, 'lease_not_active', 'lease is not active for this worker')
                    new_expires = now + self.lease_ttl_sec
                    self.conn.execute(
                        'UPDATE leases SET last_ping_at = ?, expires_at = ? WHERE lease_id = ?',
                        (now, new_expires, lease_id),
                    )
                    resp = {
                        'ok': True,
                        'lease_id': lease_id,
                        'expires_at': new_expires,
                        'lease_ttl_s': self.lease_ttl_sec,
                    }
                self._commit()
            except BaseException:
                self._rollback()
                raise

        return 200, resp

    # ---- Endpoint 8: POST /api/v1/results ----

    def handle_post_result(self, raw_text, client_ip='127.0.0.1'):
        now = self.now()
        pubkeys = self._snapshot_known_pubkeys()
        if not pubkeys:
            self._check_bad_sig_rate_limit(client_ip, now)
            self._record_bad_sig(client_ip, now)
            raise BoardError(403, 'no_allowed_keys', 'no approved keys registered')

        verified = self._verify_msg(raw_text, 'RESULT', pubkeys=pubkeys, now=now, client_ip=client_ip)
        parsed = verified['parsed']
        worker_fp = verified['fp']
        lease_id = parsed['lease_id']
        job_id = int(parsed['job_id'])
        truncated_count = int(parsed.get('truncated_count', 0) or 0)

        with self._lock:
            self._begin_immediate()
            try:
                self._prune_housekeeping(now)
                self._expire_stale_leases(now)
                self._record_msg_id(verified['msg_id'], verified['expires_at'])

                krow = self.conn.execute(
                    'SELECT principal, owner, roles_json, status, caps_json FROM keys WHERE fp = ?', (worker_fp,),
                ).fetchone()
                if krow is None:
                    raise BoardError(403, 'untrusted_signer', 'unknown worker key')
                if krow['status'] != 'approved':
                    raise BoardError(403, 'worker_' + krow['status'], 'worker is %s' % krow['status'])
                roles = json.loads(krow['roles_json'] or '[]')
                if 'run' not in roles:
                    raise BoardError(403, 'forbidden_role', 'key lacks run role')

                lrow = self.conn.execute(
                    'SELECT lease_id, job_id, slot, worker_fp, worker_principal, worker_owner, state '
                    'FROM leases WHERE lease_id = ?',
                    (lease_id,),
                ).fetchone()
                if (
                    lrow is None
                    or lrow['worker_fp'] != worker_fp
                    or int(lrow['job_id']) != job_id
                    or lrow['state'] != 'active'
                ):
                    raise BoardError(409, 'lease_not_active', 'lease is not active for this worker and job')

                jrow = self.conn.execute(
                    """SELECT job_id, sha, slots_needed, is_canary, expected_json, returns, state
                       FROM jobs WHERE job_id = ?""",
                    (job_id,),
                ).fetchone()
                if jrow is None:
                    raise BoardError(404, 'unknown_job', 'job_id not found')
                if parsed['sha'] != jrow['sha']:
                    raise BoardError(400, 'sha_mismatch', 'result sha does not match job sha')

                slot = int(lrow['slot'])
                self.conn.execute(
                    "UPDATE leases SET state = 'completed', last_ping_at = ? WHERE lease_id = ?",
                    (now, lease_id),
                )

                notrun_reasons = parsed.get('notrun_reasons') or {}
                tests_ser = {}
                for k, v in (parsed.get('tests') or {}).items():
                    st, secs, reason = _unpack_test_entry(v)
                    if not reason and k in notrun_reasons:
                        reason = str(notrun_reasons[k] or '')
                    tests_ser[k] = [st, float(secs), reason] if reason else [st, float(secs)]
                init_trust = 'inconclusive' if parsed['status'] in INCONCLUSIVE_STATUSES else 'unverified'
                cur = self.conn.execute(
                    """INSERT INTO results(
                           job_id, slot, lease_id, worker_fp, worker_principal, worker_owner,
                           received_at, status, total, passed, failed, skipped, notrun, truncated_count,
                           elapsed_s, peak_rss_mb, log_sha256, cpu, isa_json,
                           tests_json, fails_json, trust_state, raw_signed
                       ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
                    (
                        job_id, slot, lease_id, worker_fp, lrow['worker_principal'], lrow['worker_owner'],
                        now, parsed['status'], parsed['total'], parsed['passed'], parsed['failed'],
                        parsed['skipped'], parsed['notrun'], truncated_count,
                        parsed['elapsed_s'], parsed['peak_rss_mb'],
                        parsed['log_sha256'], parsed['cpu'], json.dumps(parsed['isa']),
                        json.dumps(tests_ser, sort_keys=True), json.dumps(parsed['fails']),
                        init_trust, verified['raw_signed'],
                    ),
                )
                result_id = int(cur.lastrowid)

                # Record bounded per-test timings (last 20 per worker+test)
                for tname, entry in (parsed.get('tests') or {}).items():
                    tst, tsec, _treason = _unpack_test_entry(entry)
                    if tst in ('pass', 'fail') and float(tsec) > 0.0:
                        self._record_timing_and_prune(tname, worker_fp, float(tsec), now)

                worker_suspended = False
                extra_out = {}
                job_state = jrow['state']
                trust_state = init_trust

                # Case A: inconclusive result (timeout / aborted_low_ram / refused)
                if parsed['status'] in INCONCLUSIVE_STATUSES:
                    new_returns = int(jrow['returns']) + 1
                    job_state = 'flagged' if new_returns >= self.sp.MAX_JOB_RETURNS else jrow['state']
                    self.conn.execute(
                        'UPDATE jobs SET returns = ?, state = ?, updated_at = ? WHERE job_id = ?',
                        (new_returns, job_state, now, job_id),
                    )
                    self._recompute_and_store_speeds()
                    self._commit()
                    return 200, {
                        'ok': True, 'result_id': result_id,
                        'job_state': job_state, 'trust_state': trust_state,
                    }

                # Case B: Canary ground-truth check (deterministic -> immediate suspend naming canary tests)
                canary_passed = False
                if int(jrow['is_canary']) == 1 and jrow['expected_json']:
                    expected = json.loads(jrow['expected_json'])
                    failed_canaries = _canary_mismatches(expected, parsed)
                    if failed_canaries:
                        trust_state = 'canary_failed'
                        job_state = 'flagged'
                        worker_suspended = True
                        reason = 'canary_mismatch:' + ','.join(failed_canaries)
                        self.conn.execute(
                            "UPDATE results SET trust_state = 'canary_failed' WHERE result_id = ?",
                            (result_id,),
                        )
                        self.conn.execute(
                            """UPDATE jobs
                               SET state = 'flagged', trust_state = 'canary_failed',
                                   comparison_json = ?, updated_at = ?
                               WHERE job_id = ?""",
                            (json.dumps({'canary_mismatches': failed_canaries}, sort_keys=True), now, job_id),
                        )
                        self._append_worker_warning(worker_fp, job_id, 'canary_mismatch', failed_canaries, now)
                        self._suspend_worker_and_invalidate(
                            worker_fp, reason, now, exclude_result_id=result_id,
                        )
                        self._recompute_and_store_speeds()
                        self._commit()
                        return 200, {
                            'ok': True, 'result_id': result_id,
                            'job_state': job_state, 'trust_state': trust_state,
                            'worker_suspended': True,
                            'mismatched_tests': failed_canaries,
                        }
                    else:
                        canary_passed = True
                        trust_state = 'canary_passed'
                        self.conn.execute(
                            "UPDATE results SET trust_state = 'canary_passed' WHERE result_id = ?",
                            (result_id,),
                        )
                        self.conn.execute(
                            'UPDATE keys SET last_verified_at = ?, updated_at = ? WHERE fp = ?',
                            (now, now, worker_fp),
                        )

                slots_needed = int(jrow['slots_needed'])
                if slots_needed <= 1:
                    job_state = 'done'
                    job_trust = 'canary_passed' if canary_passed else 'unverified'
                    trust_state = job_trust
                    self.conn.execute(
                        'UPDATE jobs SET state = ?, trust_state = ?, updated_at = ? WHERE job_id = ?',
                        (job_state, job_trust, now, job_id),
                    )
                else:
                    # Dual-run / tie-breaker evaluation across definitive results
                    def_rows = self.conn.execute(
                        """SELECT result_id, slot, worker_fp, worker_principal, worker_owner,
                                  status, failed, isa_json, tests_json
                           FROM results
                           WHERE job_id = ? AND status NOT IN ('timeout', 'aborted_low_ram', 'refused')
                           ORDER BY slot ASC, result_id ASC""",
                        (job_id,),
                    ).fetchall()
                    defs = []
                    for dr in def_rows:
                        defs.append({
                            'result_id': int(dr['result_id']),
                            'slot': int(dr['slot']),
                            'worker_fp': dr['worker_fp'],
                            'worker_principal': dr['worker_principal'],
                            'worker_owner': dr['worker_owner'],
                            'status': dr['status'],
                            'failed': int(dr['failed']),
                            'isa': sorted(set(json.loads(dr['isa_json'] or '[]'))),
                            'tests': json.loads(dr['tests_json'] or '{}'),
                        })

                    if len(defs) == 1:
                        job_state = 'open'
                        trust_state = 'canary_passed' if canary_passed else 'unverified'
                    elif len(defs) == 2:
                        r1, r2 = defs[0], defs[1]
                        cmp12 = _compare_results(r1, r2)
                        cmp_meta = {
                            'shared_count': cmp12['shared_count'],
                            'mismatched_tests': cmp12['mismatched_tests'],
                            'only_by_worker': {
                                r1['worker_principal']: cmp12['only_side_1'],
                                r2['worker_principal']: cmp12['only_side_2'],
                            },
                            'notrun_tests': cmp12['notrun_tests'],
                            'inconclusive_tests': cmp12['inconclusive_tests'],
                        }
                        if cmp12['agree']:
                            if cmp12['corroborated']:
                                trust_state = (
                                    'verified' if r1['worker_owner'] != r2['worker_owner']
                                    else 'verified_same_owner'
                                )
                            else:
                                # Zero tests overlapped: no false dispute, but NEVER false verified!
                                trust_state = 'unverified'
                            job_state = 'done'
                            for dr in (r1, r2):
                                self.conn.execute(
                                    'UPDATE results SET trust_state = ? WHERE result_id = ?',
                                    (trust_state, dr['result_id']),
                                )
                            if trust_state == 'verified':
                                for dr in (r1, r2):
                                    self.conn.execute(
                                        'UPDATE keys SET last_verified_at = ?, updated_at = ? WHERE fp = ?',
                                        (now, now, dr['worker_fp']),
                                    )
                            self.conn.execute(
                                """UPDATE jobs
                                   SET state = ?, trust_state = ?, comparison_json = ?, updated_at = ?
                                   WHERE job_id = ?""",
                                (job_state, trust_state, json.dumps(cmp_meta, sort_keys=True), now, job_id),
                            )
                        else:
                            if set(r1['isa']) != set(r2['isa']):
                                # ISA divergence -> open for human, do NOT suspend either worker!
                                job_state = 'isa_divergence'
                                trust_state = 'isa_divergence'
                                for dr in (r1, r2):
                                    self.conn.execute(
                                        "UPDATE results SET trust_state = 'isa_divergence' WHERE result_id = ?",
                                        (dr['result_id'],),
                                    )
                                self.conn.execute(
                                    """UPDATE jobs
                                       SET state = 'isa_divergence', trust_state = 'isa_divergence',
                                           comparison_json = ?, updated_at = ?
                                       WHERE job_id = ?""",
                                    (json.dumps(cmp_meta, sort_keys=True), now, job_id),
                                )
                            else:
                                # Identical ISA disagreed -> disputed + 3rd tie-breaker slot
                                job_state = 'disputed'
                                trust_state = 'disputed'
                                for dr in (r1, r2):
                                    self.conn.execute(
                                        "UPDATE results SET trust_state = 'disputed' WHERE result_id = ?",
                                        (dr['result_id'],),
                                    )
                                self.conn.execute(
                                    """UPDATE jobs
                                       SET state = 'disputed', trust_state = 'disputed',
                                           slots_needed = 3, comparison_json = ?, updated_at = ?
                                       WHERE job_id = ?""",
                                    (json.dumps(cmp_meta, sort_keys=True), now, job_id),
                                )
                    else:
                        # 3rd tie-breaker arrived
                        r1, r2, r3 = defs[0], defs[1], defs[2]
                        if set(r3['isa']) != set(r1['isa']) or set(r3['isa']) != set(r2['isa']):
                            # Different-ISA tie-breaker MUST NOT auto-suspend any peer!
                            job_state = 'isa_divergence'
                            trust_state = 'isa_divergence'
                            for dr in (r1, r2, r3):
                                self.conn.execute(
                                    "UPDATE results SET trust_state = 'isa_divergence' WHERE result_id = ?",
                                    (dr['result_id'],),
                                )
                            self.conn.execute(
                                "UPDATE jobs SET state = 'isa_divergence', trust_state = 'isa_divergence', updated_at = ? WHERE job_id = ?",
                                (now, job_id),
                            )
                        else:
                            c13 = _compare_results(r1, r3)
                            c23 = _compare_results(r2, r3)
                            c12 = _compare_results(r1, r2)
                            a13 = bool(c13['agree'] and c13['corroborated'])
                            a23 = bool(c23['agree'] and c23['corroborated'])
                            a12 = bool(c12['agree'] and c12['corroborated'])

                            majority = None
                            minority = None
                            mismatched = []
                            if a13 and not a23:
                                majority, minority = (r1, r3), r2
                                mismatched = sorted(set(c12['mismatched_tests']) | set(c23['mismatched_tests']))
                            elif a23 and not a13:
                                majority, minority = (r2, r3), r1
                                mismatched = sorted(set(c12['mismatched_tests']) | set(c13['mismatched_tests']))
                            elif a12 and not a13:
                                majority, minority = (r1, r2), r3
                                mismatched = sorted(set(c13['mismatched_tests']) | set(c23['mismatched_tests']))

                            if majority is not None and minority is not None:
                                if not mismatched:
                                    mismatched = ['status:%s!=%s' % (minority['status'], majority[0]['status'])]
                                maj_trust = (
                                    'verified' if majority[0]['worker_owner'] != majority[1]['worker_owner']
                                    else 'verified_same_owner'
                                )
                                job_state = 'done'
                                trust_state = maj_trust
                                for mr in majority:
                                    self.conn.execute(
                                        'UPDATE results SET trust_state = ? WHERE result_id = ?',
                                        (maj_trust, mr['result_id']),
                                    )
                                    if maj_trust == 'verified':
                                        self.conn.execute(
                                            'UPDATE keys SET last_verified_at = ?, updated_at = ? WHERE fp = ?',
                                            (now, now, mr['worker_fp']),
                                        )
                                self.conn.execute(
                                    "UPDATE results SET trust_state = 'rejected_minority' WHERE result_id = ?",
                                    (minority['result_id'],),
                                )
                                # Warn first, suspend second (ALWAYS naming exact disagreeing test(s))
                                warn_cnt = self._append_worker_warning(
                                    minority['worker_fp'], job_id, 'dispute_minority', mismatched, now,
                                )
                                extra_out['mismatched_tests'] = mismatched
                                extra_out['minority_worker'] = minority['worker_principal']
                                extra_out['minority_warn_count'] = warn_cnt
                                if warn_cnt >= 2:
                                    reason = 'dispute_minority:' + ','.join(mismatched)
                                    self._suspend_worker_and_invalidate(
                                        minority['worker_fp'], reason, now,
                                        exclude_result_id=minority['result_id'],
                                    )
                                    extra_out['minority_suspended'] = True
                                    worker_suspended = (minority['worker_fp'] == worker_fp)
                                else:
                                    extra_out['minority_warned'] = True
                                    extra_out['minority_suspended'] = False
                                    _log(
                                        'warning #%d for %s on job #%d (disagreeing tests: %s); not suspending yet'
                                        % (warn_cnt, minority['worker_principal'], job_id, ','.join(mismatched))
                                    )

                                cmp_meta = {
                                    'mismatched_tests': mismatched,
                                    'minority_worker': minority['worker_principal'],
                                    'minority_warn_count': warn_cnt,
                                    'minority_suspended': (warn_cnt >= 2),
                                    'only_by_worker': {
                                        r1['worker_principal']: c12['only_side_1'],
                                        r2['worker_principal']: c12['only_side_2'],
                                    },
                                    'notrun_tests': sorted(
                                        set(c12['notrun_tests']) | set(c13['notrun_tests']) | set(c23['notrun_tests'])
                                    ),
                                }
                                self.conn.execute(
                                    """UPDATE jobs
                                       SET state = ?, trust_state = ?, comparison_json = ?, updated_at = ?
                                       WHERE job_id = ?""",
                                    (job_state, maj_trust, json.dumps(cmp_meta, sort_keys=True), now, job_id),
                                )
                            else:
                                # 3-way disagreement -> leave disputed for human review, no auto-suspension
                                job_state = 'disputed'
                                trust_state = 'disputed'
                                for dr in defs:
                                    self.conn.execute(
                                        "UPDATE results SET trust_state = 'disputed' WHERE result_id = ?",
                                        (dr['result_id'],),
                                    )
                                self.conn.execute(
                                    "UPDATE jobs SET state = 'disputed', trust_state = 'disputed', updated_at = ? WHERE job_id = ?",
                                    (now, job_id),
                                )

                self._recompute_and_store_speeds()
                self._commit()
            except BaseException:
                self._rollback()
                raise

        out = {
            'ok': True,
            'result_id': result_id,
            'job_state': job_state,
            'trust_state': trust_state,
        }
        out.update(extra_out)
        if worker_suspended:
            out['worker_suspended'] = True
        return 200, out

    # ---- Endpoint 9: GET /api/v1/weights ----

    def handle_get_weights(self):
        with self._lock:
            _sfp, speeds_by_principal, test_ref = self._compute_weights_locked()
        return 200, {'speeds': speeds_by_principal, 'tests': test_ref}

    # ---- Endpoint 10: GET /api/v1/status (privacy-minimized public view) ----

    def _query_jobs_and_disputes_locked(self, *, local_operator=False):
        jrows = self.conn.execute(
            """SELECT job_id, created_at, exp, requester_principal, requester_owner,
                      sha, machine, mode, tests_kind, tests_raw, requires_json,
                      target_worker, slots_needed, is_audit, is_canary, returns,
                      state, trust_state, comparison_json
               FROM jobs ORDER BY job_id DESC LIMIT 200""",
        ).fetchall()

        results_by_job = {}
        if jrows:
            rrows = self.conn.execute(
                """SELECT result_id, job_id, worker_principal, worker_owner, received_at,
                          status, total, passed, failed, skipped, notrun, truncated_count,
                          elapsed_s, peak_rss_mb, log_sha256, cpu, isa_json,
                          tests_json, fails_json, trust_state
                   FROM results ORDER BY result_id ASC""",
            ).fetchall()
            for rr in rrows:
                res_obj = {
                    'result_id': int(rr['result_id']),
                    'worker_principal': rr['worker_principal'],
                    'received_at': int(rr['received_at']) if local_operator else _public_time(rr['received_at']),
                    'status': rr['status'],
                    'total': int(rr['total']),
                    'passed': int(rr['passed']),
                    'failed': int(rr['failed']),
                    'skipped': int(rr['skipped']),
                    'notrun': int(rr['notrun']),
                    'truncated_count': int(rr['truncated_count']),
                    'elapsed_s': float(rr['elapsed_s']),
                    'log_sha256': rr['log_sha256'],
                    'tests': json.loads(rr['tests_json'] or '{}'),
                    'fails': json.loads(rr['fails_json'] or '[]'),
                    'trust_state': rr['trust_state'],
                }
                if local_operator:
                    res_obj.update(peak_rss_mb=int(rr['peak_rss_mb']), worker_owner=rr['worker_owner'], cpu=rr['cpu'],
                                   isa=json.loads(rr['isa_json'] or '[]'))
                results_by_job.setdefault(int(rr['job_id']), []).append(res_obj)

        jobs_out = []
        disputes_out = []
        for jr in jrows:
            jid = int(jr['job_id'])
            jstate = jr['state']
            raw_res = results_by_job.get(jid, [])
            def_count = sum(1 for r in raw_res if r['status'] not in INCONCLUSIVE_STATUSES)
            # Public view MUST hide peer results while open or while disputed tie-breaker slot is unfilled
            hide_results = (
                (not local_operator)
                and ((jstate == 'open') or (jstate == 'disputed' and def_count < int(jr['slots_needed'])))
            )
            jresults = [] if hide_results else raw_res
            comp = json.loads(jr['comparison_json'] or '{}')
            jobj = {
                'job_id': jid,
                'created_at': int(jr['created_at']) if local_operator else _public_time(jr['created_at']),
                'exp': int(jr['exp']) if local_operator else _public_time(jr['exp']),
                'sha': jr['sha'],
                'machine': jr['machine'],
                'mode': jr['mode'],
                'tests_kind': jr['tests_kind'],
                'tests': jr['tests_raw'],
                'requires': json.loads(jr['requires_json'] or '[]'),
                'target_worker': jr['target_worker'],
                'returns': int(jr['returns']),
                'state': jstate,
                'trust_state': jr['trust_state'],
                'comparison': {} if hide_results else comp,
                'results': jresults,
            }
            if local_operator:
                jobj['requester_principal'] = jr['requester_principal']
                jobj['requester_owner'] = jr['requester_owner']
                jobj['slots_needed'] = int(jr['slots_needed'])
                jobj['is_audit'] = bool(jr['is_audit'])
                jobj['is_canary'] = bool(jr['is_canary'])
            jobs_out.append(jobj)

            has_dispute_res = any(
                res['trust_state'] in ('disputed', 'isa_divergence', 'rejected_minority')
                for res in jresults
            )
            if jstate in ('disputed', 'isa_divergence') or has_dispute_res:
                disputes_out.append({
                    'job_id': jid,
                    'sha': jr['sha'],
                    'machine': jr['machine'],
                    'mode': jr['mode'],
                    'state': jstate,
                    'trust_state': jr['trust_state'],
                    'comparison': {} if hide_results else comp,
                    'results': [
                        {k: res[k] for k in ('result_id', 'worker_principal', 'worker_owner', 'status', 'cpu', 'isa', 'tests',
                                             'fails', 'trust_state') if k in res}
                        for res in jresults
                    ],
                })
        return jobs_out, disputes_out

    def handle_get_status(self):
        """Public status endpoint: per-worker exposes ONLY name, state, speed, and busy, of the machines that the operator
        approved (not of who only asks, waits, or was revoked). Strips owners, processors and what they can do, quiet_utc, load,
        RAM, disk, schedule, and host telemetry, and gives no time finer than the hour."""
        now = self.now()
        with self._lock:
            self._begin_immediate()
            try:
                self._prune_housekeeping(now)
                self._expire_stale_leases(now)
                self._commit()
            except BaseException:
                self._rollback()
                raise

            busy_fps = {
                r['worker_fp']
                for r in self.conn.execute("SELECT DISTINCT worker_fp FROM leases WHERE state = 'active'").fetchall()
            }
            krows = self.conn.execute(
                """SELECT fp, principal, status, speed FROM keys
                   WHERE status IN ('approved', 'suspended') AND roles_json LIKE '%"run"%' ORDER BY principal ASC, fp ASC""",
            ).fetchall()
            machines = [
                {
                    'name': r['principal'],
                    'state': r['status'],
                    'speed': float(r['speed']),
                    'busy': (r['fp'] in busy_fps),
                }
                for r in krows
            ]
            jobs_out, disputes_out = self._query_jobs_and_disputes_locked(local_operator=False)

        return 200, {
            'now': now,
            'version': int(self.sp.PROTO_VERSION),
            'machines': machines,
            'jobs': jobs_out,
            'disputes': disputes_out,
        }

    # ---- Local operator CLI view (`swarm_board.py --db PATH --status`) ----

    def get_local_status(self):
        """Full local-only operator diagnostics directly from SQLite (never exposed over HTTP)."""
        now = self.now()
        with self._lock:
            busy_fps = {
                r['worker_fp']
                for r in self.conn.execute(
                    "SELECT DISTINCT worker_fp FROM leases WHERE state = 'active' AND expires_at >= ?",
                    (now,),
                ).fetchall()
            }
            krows = self.conn.execute(
                """SELECT fp, principal, owner, roles_json, status, caps_json, speed,
                          last_verified_at, last_ping_at, last_ping_json,
                          warn_count, warnings_json, suspend_reason
                   FROM keys ORDER BY principal ASC, fp ASC""",
            ).fetchall()
            machines = []
            all_warnings = []
            for r in krows:
                warns = json.loads(r['warnings_json'] or '[]')
                machines.append({
                    'fp': r['fp'],
                    'name': r['principal'],
                    'owner': r['owner'],
                    'roles': json.loads(r['roles_json'] or '[]'),
                    'state': r['status'],
                    'speed': float(r['speed']),
                    'busy': (r['fp'] in busy_fps),
                    'caps': json.loads(r['caps_json'] or '{}'),
                    'last_verified_at': int(r['last_verified_at']),
                    'last_ping_at': int(r['last_ping_at']),
                    'last_ping': json.loads(r['last_ping_json'] or '{}'),
                    'warn_count': int(r['warn_count']),
                    'warnings': warns,
                    'suspend_reason': r['suspend_reason'],
                })
                for w in warns:
                    item = dict(w)
                    item['worker'] = r['principal']
                    all_warnings.append(item)

            lrows = self.conn.execute(
                """SELECT lease_id, job_id, slot, attempt, worker_fp, worker_principal,
                          worker_owner, claimed_at, last_ping_at, expires_at
                   FROM leases WHERE state = 'active' ORDER BY claimed_at ASC""",
            ).fetchall()
            active_leases = [
                {
                    'lease_id': lr['lease_id'],
                    'job_id': int(lr['job_id']),
                    'slot': int(lr['slot']),
                    'attempt': int(lr['attempt']),
                    'worker_principal': lr['worker_principal'],
                    'worker_owner': lr['worker_owner'],
                    'claimed_at': int(lr['claimed_at']),
                    'last_ping_at': int(lr['last_ping_at']),
                    'expires_at': int(lr['expires_at']),
                    'expired': (int(lr['expires_at']) < now),
                }
                for lr in lrows
            ]

            jobs_out, disputes_out = self._query_jobs_and_disputes_locked(local_operator=True)

        return {
            'now': now,
            'version': int(self.sp.PROTO_VERSION),
            'machines': machines,
            'active_leases': active_leases,
            'warnings': all_warnings,
            'jobs': jobs_out,
            'disputes': disputes_out,
        }


# ---------------------------------------------------------------- HTTP Server (hardened)

class SwarmHTTPServer(http.server.ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True

    def __init__(
        self,
        server_address,
        board,
        trust_proxy_header='',
        *,
        max_workers=DEFAULT_MAX_WORKERS,
        socket_timeout=DEFAULT_SOCKET_TIMEOUT_SEC,
        max_body_bytes=None,
    ):
        self.board = board
        self.trust_proxy_header = trust_proxy_header
        self._warned_untrusted_proxy = False
        self._warn_lock = threading.Lock()
        self.max_workers = max(1, int(max_workers))
        self.socket_timeout = max(0.5, float(socket_timeout))
        proto_cap = int(getattr(board.sp, 'MAX_BODY_BYTES', MAX_HTTP_BODY_BYTES))
        self.max_body_bytes = int(
            min(MAX_HTTP_BODY_BYTES, proto_cap) if max_body_bytes is None
            else min(MAX_HTTP_BODY_BYTES, int(max_body_bytes))
        )
        self._conn_sem = threading.BoundedSemaphore(self.max_workers)
        self._executor = concurrent.futures.ThreadPoolExecutor(
            max_workers=self.max_workers, thread_name_prefix='swarm-http',
        )
        super().__init__(server_address, SwarmRequestHandler)

    def process_request(self, request, client_address):
        """Bound concurrent handler threads; immediately reject excess connections with HTTP 503."""
        if not self._conn_sem.acquire(blocking=False):
            try:
                request.settimeout(2.0)
                body = b'{"detail":"too many concurrent requests","error":"server_busy"}\n'
                hdr = (
                    b'HTTP/1.1 503 Service Unavailable\r\n'
                    b'Content-Type: application/json; charset=utf-8\r\n'
                    b'Content-Length: ' + str(len(body)).encode('ascii') + b'\r\n'
                    b'Cache-Control: no-store\r\n'
                    b'Connection: close\r\n\r\n'
                )
                request.sendall(hdr + body)
                try:
                    request.shutdown(socket.SHUT_WR)
                except OSError:
                    pass
            except OSError:
                pass
            finally:
                self.shutdown_request(request)
            return

        def _worker():
            try:
                self.process_request_thread(request, client_address)
            finally:
                self._conn_sem.release()

        try:
            self._executor.submit(_worker)
        except RuntimeError:
            self._conn_sem.release()
            self.shutdown_request(request)

    def server_close(self):
        try:
            super().server_close()
        finally:
            try:
                self._executor.shutdown(wait=False)
            except Exception:
                pass


class SwarmRequestHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def setup(self):
        if self.request is not None:
            self.request.settimeout(self.server.socket_timeout)
        super().setup()

    def handle(self):
        try:
            super().handle()
        except (socket.timeout, TimeoutError, BrokenPipeError, ConnectionResetError):
            pass

    def log_message(self, fmt, *args):
        # Suppress default stderr logging with client IPs
        pass

    def _client_ip(self):
        hdr_name = self.server.trust_proxy_header
        hdr_low = hdr_name.lower() if hdr_name else ''
        for fwd_hdr in ('X-Forwarded-For', 'Forwarded'):
            if self.headers.get(fwd_hdr) and fwd_hdr.lower() != hdr_low:
                if not getattr(self.server, '_warned_untrusted_proxy', True):
                    lock = getattr(self.server, '_warn_lock', None)
                    if lock is not None:
                        with lock:
                            if not self.server._warned_untrusted_proxy:
                                self.server._warned_untrusted_proxy = True
                                _log('WARNING: received %s header while --trust-proxy-header=%s; ignoring forwarding header and using peer IP' % (
                                    fwd_hdr, hdr_name or 'none',
                                ))
                break
        if hdr_name:
            val = self.headers.get(hdr_name, '')
            if val:
                # Use the rightmost valid IP appended by the trusted reverse proxy (not spoofable leftmost)
                for part in reversed(val.split(',')):
                    cand = part.strip()
                    try:
                        return rate_address(cand)
                    except ValueError:
                        continue
        return rate_address(self.client_address[0]) if self.client_address else '127.0.0.1'

    def _send_json(self, status, payload):
        body = (json.dumps(payload, sort_keys=True, separators=(',', ':')) + '\n').encode('utf-8')
        self.send_response(int(status))
        self.send_header('Content-Type', 'application/json; charset=utf-8')
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Cache-Control', 'no-store')
        self.send_header('Connection', 'close')
        self.end_headers()
        self.wfile.write(body)

    def _read_bounded_body(self):
        max_bytes = self.server.max_body_bytes
        if (self.headers.get('Transfer-Encoding') or '').strip():
            raise BoardError(411, 'content_length_required', 'Transfer-Encoding is not supported')
        cl_raw = self.headers.get('Content-Length')
        if cl_raw is None:
            raise BoardError(411, 'content_length_required', 'Content-Length header is required')
        try:
            cl = int(cl_raw.strip())
        except ValueError:
            raise BoardError(400, 'invalid_content_length', 'Content-Length must be an integer')
        if cl < 0:
            raise BoardError(400, 'invalid_content_length', 'Content-Length must be non-negative')
        if cl > max_bytes:
            raise BoardError(
                413, 'body_too_large',
                'request body exceeds max %d bytes' % max_bytes,
                extra={'max_bytes': max_bytes},
            )
        if cl == 0:
            raise BoardError(400, 'empty_body', 'request body is empty')
        try:
            data = self.rfile.read(cl)
        except (socket.timeout, TimeoutError):
            raise BoardError(408, 'request_timeout', 'timed out reading request body')
        if len(data) != cl:
            raise BoardError(400, 'truncated_body', 'incomplete request body')
        try:
            return data.decode('utf-8')
        except UnicodeDecodeError:
            raise BoardError(400, 'invalid_utf8', 'request body must be valid UTF-8')

    def do_GET(self):
        self._client_ip()
        parsed_url = urllib.parse.urlsplit(self.path)
        path = parsed_url.path
        qs = urllib.parse.parse_qs(parsed_url.query, keep_blank_values=False)
        board = self.server.board
        try:
            if path == '/api/v1/health':
                code, resp = board.handle_health()
            elif path == '/api/v1/jobs':
                status_filter = (qs.get('status') or ['open'])[0]
                code, resp = board.handle_get_jobs(status_filter=status_filter)
            elif path == '/api/v1/weights':
                code, resp = board.handle_get_weights()
            elif path == '/api/v1/status':
                code, resp = board.handle_get_status()
            elif path == '/api/v1/revoked':
                code, resp = board.handle_get_revoked()
            else:
                raise BoardError(404, 'not_found', 'unknown endpoint')
            self._send_json(code, resp)
        except BoardError as be:
            self._send_json(be.status, be.to_dict())
        except Exception as exc:
            _log('internal GET error on %s: %s' % (path, type(exc).__name__))
            self._send_json(500, {'error': 'internal_error', 'detail': 'internal server error'})

    def do_POST(self):
        parsed_url = urllib.parse.urlsplit(self.path)
        path = parsed_url.path
        board = self.server.board
        client_ip = self._client_ip()
        try:
            if path not in (
                '/api/v1/join', '/api/v1/admin', '/api/v1/jobs',
                '/api/v1/claim', '/api/v1/ping', '/api/v1/results', '/api/v1/revoked',
            ):
                raise BoardError(404, 'not_found', 'unknown endpoint')
            raw_text = self._read_bounded_body()
            if path == '/api/v1/join':
                code, resp = board.handle_join(raw_text, client_ip)
            elif path == '/api/v1/admin':
                code, resp = board.handle_admin(raw_text, client_ip)
            elif path == '/api/v1/revoked':
                code, resp = board.handle_post_revoked(raw_text, client_ip)
            elif path == '/api/v1/jobs':
                code, resp = board.handle_post_job(raw_text, client_ip)
            elif path == '/api/v1/claim':
                code, resp = board.handle_claim(raw_text, client_ip)
            elif path == '/api/v1/ping':
                code, resp = board.handle_ping(raw_text, client_ip)
            elif path == '/api/v1/results':
                code, resp = board.handle_post_result(raw_text, client_ip)
            else:
                raise BoardError(404, 'not_found', 'unknown endpoint')
            self._send_json(code, resp)
        except BoardError as be:
            self._send_json(be.status, be.to_dict())
        except Exception as exc:
            _log('internal POST error on %s: %s' % (path, type(exc).__name__))
            self._send_json(500, {'error': 'internal_error', 'detail': 'internal server error'})

    def do_PUT(self):
        self._send_json(405, {'error': 'method_not_allowed', 'detail': 'use GET or POST'})

    def do_DELETE(self):
        self._send_json(405, {'error': 'method_not_allowed', 'detail': 'use GET or POST'})

    def do_PATCH(self):
        self._send_json(405, {'error': 'method_not_allowed', 'detail': 'use GET or POST'})


# ---------------------------------------------------------------- CLI

def build_parser():
    sp = _load_proto()
    ap = argparse.ArgumentParser(
        prog='swarm_board.py',
        description='Zero-trust stdlib HTTP + SQLite (WAL) task board for xspe swarm.',
    )
    ap.add_argument('--db', required=True, help='Path to SQLite database file')
    ap.add_argument('--status', action='store_true',
                    help='Print full local-only operator diagnostics from SQLite and exit (no HTTP server)')
    ap.add_argument('--owners-signers', default='',
                    help='Path to local read-only OpenSSH allowed_signers file for ADMIN actions (required when serving)')
    ap.add_argument('--bind', '--host', dest='bind', default=DEFAULT_BIND,
                    help='Loopback bind address (default: 127.0.0.1)')
    ap.add_argument('--port', type=int, default=DEFAULT_PORT,
                    help='TCP port to listen on (default: 8787; 0 for ephemeral)')
    ap.add_argument('--port-file', default='',
                    help='Optional file to write the bound port number to once listening')
    ap.add_argument('--trust-proxy-header', default='',
                    help='Opt-in HTTP header to read client IP from behind reverse proxy (e.g. X-Forwarded-For)')
    ap.add_argument('--audit-rate', type=float, default=DEFAULT_AUDIT_RATE,
                    help='Fraction (0.0..1.0) of worker=any jobs marked for blind dual-run (default: 0.10)')
    ap.add_argument('--owner-priority-sec', type=int, default=sp.OWNER_PRIORITY_SEC,
                    help='Requester-owner claim priority window in seconds (default: %d)' % sp.OWNER_PRIORITY_SEC)
    ap.add_argument('--cross-owner-fallback-sec', type=int, default=sp.CROSS_OWNER_FALLBACK_SEC,
                    help='Dual-run cross-owner wait before same-owner fallback in seconds (default: %d)'
                    % sp.CROSS_OWNER_FALLBACK_SEC)
    ap.add_argument('--lease-ttl-sec', type=int, default=sp.LEASE_TTL_SEC,
                    help='Lease TTL in seconds (default: %d)' % sp.LEASE_TTL_SEC)
    ap.add_argument('--ping-min-sec', type=int, default=sp.PING_MIN_SEC,
                    help='Minimum recommended ping interval in seconds (default: %d)' % sp.PING_MIN_SEC)
    ap.add_argument('--ping-max-sec', type=int, default=sp.PING_MAX_SEC,
                    help='Maximum recommended ping interval in seconds (default: %d)' % sp.PING_MAX_SEC)
    ap.add_argument('--max-verify-concurrency', type=int, default=DEFAULT_MAX_VERIFY_CONCURRENCY,
                    help='Max concurrent ssh-keygen -Y verify processes (default: %d)'
                    % DEFAULT_MAX_VERIFY_CONCURRENCY)
    ap.add_argument('--max-workers', type=int, default=DEFAULT_MAX_WORKERS,
                    help='Max concurrent HTTP handler threads; excess requests get 503 (default: %d)'
                    % DEFAULT_MAX_WORKERS)
    ap.add_argument('--socket-timeout', type=float, default=DEFAULT_SOCKET_TIMEOUT_SEC,
                    help='Per-connection socket timeout in seconds (default: %.1f)' % DEFAULT_SOCKET_TIMEOUT_SEC)
    ap.add_argument('--max-joins-per-ip-day', type=int, default=DEFAULT_MAX_JOINS_PER_IP_DAY,
                    help='Max JOIN submissions per IP per 24h (default: %d)' % DEFAULT_MAX_JOINS_PER_IP_DAY)
    ap.add_argument('--max-pending-joins', type=int, default=DEFAULT_MAX_PENDING_JOINS,
                    help='Max pending JOIN entries (default: %d)' % DEFAULT_MAX_PENDING_JOINS)
    ap.add_argument('--max-jobs-per-key-hour', type=int, default=DEFAULT_MAX_JOBS_PER_KEY_HOUR,
                    help='Max JOB submissions per key per hour (default: %d)' % DEFAULT_MAX_JOBS_PER_KEY_HOUR)
    ap.add_argument('--max-open-jobs-per-owner', type=int, default=DEFAULT_MAX_OPEN_JOBS_PER_OWNER,
                    help='Max open jobs per requester owner (default: %d)' % DEFAULT_MAX_OPEN_JOBS_PER_OWNER)
    ap.add_argument('--max-bad-sigs-per-ip-hour', type=int, default=DEFAULT_MAX_BAD_SIGS_PER_IP_HOUR,
                    help='Max failed signature verifications per IP per hour before 429 (default: %d)'
                    % DEFAULT_MAX_BAD_SIGS_PER_IP_HOUR)
    ap.add_argument('--allow-writable-for-test', action='store_true',
                    help='Allow writable/user-owned owners_signers file (for automated tests only)')
    ap.add_argument('--skip-owner-check-for-test', action='store_true',
                    help='Keep file-level read-only check on owners_signers but skip ancestor-owner walk (tests only; logs warning)')
    ap.add_argument('--allow-non-loopback', action='store_true',
                    help='Allow binding a non-loopback address (explicit override only)')
    return ap


def main(argv=None):
    if argv is None:
        argv = sys.argv[1:]
    try:
        args = build_parser().parse_args(argv)
        if args.status:
            if not os.path.isfile(args.db):
                raise StartupError('database does not exist: %s' % args.db)
            board = SwarmBoard(args.db)
            try:
                print(json.dumps(board.get_local_status(), indent=2, sort_keys=True))
            finally:
                board.close()
            return 0

        if not args.owners_signers:
            raise StartupError('--owners-signers is required when running the HTTP board')

        bind_host = validate_bind_host(args.bind, allow_non_loopback=args.allow_non_loopback)
        if not (0 <= args.port <= 65535):
            raise StartupError('port must be in 0..65535')
        if not (0.0 <= args.audit_rate <= 1.0):
            raise StartupError('audit-rate must be in 0.0..1.0')
        trust_hdr = (args.trust_proxy_header or '').strip()
        if trust_hdr and not HEADER_NAME_RE.match(trust_hdr):
            raise StartupError('invalid --trust-proxy-header: %s' % trust_hdr)

        skip_owner = bool(args.skip_owner_check_for_test)
        owners_real = check_owners_signers_readonly(
            args.owners_signers,
            allow_writable=args.allow_writable_for_test,
            skip_owner_check=skip_owner,
        )

        board = SwarmBoard(
            args.db,
            owners_real,
            audit_rate=args.audit_rate,
            owner_priority_sec=args.owner_priority_sec,
            cross_owner_fallback_sec=args.cross_owner_fallback_sec,
            lease_ttl_sec=args.lease_ttl_sec,
            ping_min_sec=args.ping_min_sec,
            ping_max_sec=args.ping_max_sec,
            max_verify_concurrency=args.max_verify_concurrency,
            max_joins_per_ip_day=args.max_joins_per_ip_day,
            max_pending_joins=args.max_pending_joins,
            max_jobs_per_key_hour=args.max_jobs_per_key_hour,
            max_open_jobs_per_owner=args.max_open_jobs_per_owner,
            max_bad_sigs_per_ip_hour=args.max_bad_sigs_per_ip_hour,
        )
        server = SwarmHTTPServer(
            (bind_host, args.port),
            board,
            trust_proxy_header=trust_hdr,
            max_workers=args.max_workers,
            socket_timeout=args.socket_timeout,
        )
    except (StartupError, OSError) as exc:
        sys.stderr.write('swarm_board.py: %s\n' % exc)
        return 2

    actual_host, actual_port = server.server_address[:2]
    if args.port_file:
        with open(args.port_file, 'w', encoding='utf-8') as pf:
            pf.write('%d\n' % actual_port)
    _log('listening on http://%s:%d db=%s audit_rate=%.2f trust_proxy_header=%s' % (
        actual_host, actual_port, os.path.basename(board.db_path), board.audit_rate,
        trust_hdr or 'none (using peer IP)',
    ))

    shutting_down = [False]

    def _on_signal(_signum, _frame):
        if not shutting_down[0]:
            shutting_down[0] = True
            threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, _on_signal)
    signal.signal(signal.SIGINT, _on_signal)

    try:
        server.serve_forever(poll_interval=0.2)
    finally:
        server.server_close()
        board.close()
        _log('stopped cleanly')
    return 0


if __name__ == '__main__':
    sys.exit(main())
