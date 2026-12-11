#!/usr/bin/env python3
"""ci-dispatch.py: multi-backend CI job dispatcher, webhook normalizer, matrix planner, and commit status reporter.

Modeled on Eden-CI/Workflow's repository_dispatch architecture and hardened for ScarletNX's unified *wimsy stack:
supports GitHub Actions (repository_dispatch & workflow_dispatch), Forgejo Actions (git.scarletnx.dev / accord),
and self-hosted LAN runners (devola, zero, popola, local via tools/lock.sh).

    tools/ci-dispatch.py normalize --source forgejo|github|manifest --build-id ID [OPTIONS]
    tools/ci-dispatch.py dispatch  --backend github|forgejo|lan --target-repo OWNER/REPO ...
    tools/ci-dispatch.py status    --forge github|forgejo --repo OWNER/REPO --sha SHA --state STATE --url URL
    tools/ci-dispatch.py matrix    --build-id ID [--targets T1,T2] [--backend github|forgejo|lan] [--config FILE]

No secrets on command lines: tokens are read from environment variables named by --token-env.
Gate test: tools/test-ci-dispatch.sh.
"""

import argparse
import datetime
import hashlib
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

VERSION = '1.0.0'
USER_AGENT = f'wimsy-ci-dispatch/{VERSION} (https://github.com/scarletnx/agent-tools)'

BUILD_IDS = ('pull_request', 'main', 'nightly', 'tag', 'manual', 'test')
BACKENDS = ('github', 'forgejo', 'lan')
FORGES = ('github', 'forgejo')
STATES = ('pending', 'success', 'failure', 'error', 'cancelled', 'release')
DISPATCH_MODES = ('repository_dispatch', 'workflow_dispatch')

REPO_RE = re.compile(r'^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$')
REF_RE = re.compile(r'^[A-Za-z0-9._/@^~+-]{1,200}$')
SHA_RE = re.compile(r'^[0-9a-fA-F]{7,64}$')
HOST_RE = re.compile(r'^[A-Za-z0-9.-]+(?::[0-9]{1,5})?$')
WORKFLOW_RE = re.compile(r'^[A-Za-z0-9._-]+\.ya?ml$')
TARGET_RE = re.compile(r'^[a-z0-9][a-z0-9._-]{0,47}$')
ENV_KEY_RE = re.compile(r'^[A-Z][A-Z0-9_]*$')

DEFAULT_API = {
    'github': 'https://api.github.com',
    'forgejo': 'https://git.scarletnx.dev/api/v1',
}

DEFAULT_TOKEN_ENV = {
    'github': 'GITHUB_TOKEN',
    'forgejo': 'FORGEJO_TOKEN',
}

STATE_DESCRIPTIONS = {
    'pending': '[CI] Build started',
    'success': '[CI] Build succeeded',
    'failure': '[CI] Build failed',
    'error': '[CI] Build error',
    'cancelled': '[CI] Build cancelled',
    'release': '[CD] Release published',
}

# Default cross-backend target matrix. Overridable via --config JSON.
DEFAULT_MATRIX = [
    {
        'target': 'linux-x64',
        'os': 'linux',
        'arch': 'x86_64',
        'compiler': 'clang',
        'build_ids': ['pull_request', 'main', 'nightly', 'tag', 'manual', 'test'],
        'runners': {
            'github': 'ubuntu-24.04',
            'forgejo': 'linux-x64',
            'lan': 'lan:local',
        },
    },
    {
        'target': 'linux-a64',
        'os': 'linux',
        'arch': 'aarch64',
        'compiler': 'clang',
        'build_ids': ['main', 'nightly', 'tag', 'manual'],
        'runners': {
            'github': 'ubuntu-24.04-arm',
            'forgejo': 'linux-a64',
            'lan': 'lan:popola',
        },
    },
    {
        'target': 'android-a64',
        'os': 'android',
        'arch': 'arm64-v8a',
        'compiler': 'clang',
        'build_ids': ['pull_request', 'main', 'nightly', 'tag', 'manual'],
        'runners': {
            'github': 'ubuntu-24.04',
            'forgejo': 'linux-x64',
            'lan': 'lan:zero',
        },
    },
    {
        'target': 'freebsd-x64',
        'os': 'freebsd',
        'arch': 'amd64',
        'compiler': 'clang',
        'build_ids': ['main', 'nightly', 'tag', 'manual'],
        'runners': {
            'github': 'self-hosted-freebsd',
            'forgejo': 'freebsd-x64',
            'lan': 'lan:devola',
        },
    },
    {
        'target': 'windows-x64',
        'os': 'windows',
        'arch': 'x86_64',
        'compiler': 'clang',
        'build_ids': ['main', 'nightly', 'tag', 'manual'],
        'runners': {
            'github': 'windows-2025',
            'forgejo': 'windows-x64',
            'lan': 'lan:local',
        },
    },
    {
        'target': 'macos-a64',
        'os': 'macos',
        'arch': 'arm64',
        'compiler': 'clang',
        'build_ids': ['nightly', 'tag', 'manual'],
        'runners': {
            'github': 'macos-15',
            'forgejo': 'macos-a64',
            'lan': 'lan:local',
        },
    },
]

MAX_RETRIES = 3
MAX_RETRY_WAIT = 10.0


class Refused(Exception):
    """Invalid input or configuration; message names the refused value and what is accepted."""


class RemoteError(Exception):
    """HTTP or network failure talking to GitHub/Forgejo."""

    def __init__(self, message, status=None):
        super().__init__(message)
        self.status = status


def utc_now():
    return datetime.datetime.now(datetime.UTC).strftime('%Y-%m-%dT%H:%M:%SZ')


def check_repo(value, label):
    if not isinstance(value, str) or not REPO_RE.fullmatch(value):
        raise Refused(f'{label} is {value!r}, expected owner/repo (letters, digits, ., _, -)')
    return value


def check_ref(value, label):
    if not isinstance(value, str) or not REF_RE.fullmatch(value) or '..' in value:
        raise Refused(f'{label} is {value!r}, not a safe git ref or SHA')
    return value


def check_sha(value, label):
    if not isinstance(value, str) or not SHA_RE.fullmatch(value):
        raise Refused(f'{label} is {value!r}, expected a 7-64 character hex git SHA')
    return value


def check_host(value, label):
    if not isinstance(value, str) or not HOST_RE.fullmatch(value):
        raise Refused(f'{label} is {value!r}, expected host[:port]')
    return value


def check_url(value, label):
    parts = urllib.parse.urlsplit(value or '')
    if parts.scheme not in ('http', 'https') or not parts.netloc:
        raise Refused(f'{label} is {value!r}, expected an http:// or https:// URL')
    return value


def check_targets(raw):
    if not raw:
        return []
    items = [item.strip().lower() for item in raw.split(',') if item.strip()]
    if not items:
        raise Refused(f'targets is {raw!r}, expected comma-separated target names')
    seen = []
    for item in items:
        if not TARGET_RE.fullmatch(item):
            raise Refused(f'target {item!r} is invalid (expected lowercase letters, digits, ., _, -)')
        if item not in seen:
            seen.append(item)
    return seen


def clean_single_line(text, limit=200):
    """Collapse control characters and newlines for safe summary/display fields."""
    if not isinstance(text, str):
        return ''
    collapsed = ' '.join(text.replace('\r', ' ').replace('\n', ' ').split())
    return collapsed[:limit]


def idempotency_key(build_id, host, repo, ref, pr_number, targets):
    raw = '|'.join([
        build_id,
        host.lower(),
        repo.lower(),
        ref,
        str(pr_number or 0),
        ','.join(sorted(targets)),
    ])
    return hashlib.sha256(raw.encode('utf-8')).hexdigest()[:16]


def load_matrix_config(config_path):
    if not config_path:
        return DEFAULT_MATRIX
    path = Path(config_path)
    try:
        data = json.loads(path.read_text(encoding='utf-8'))
    except (OSError, ValueError) as exc:
        raise Refused(f'config {path} cannot be read as JSON: {exc}') from None
    entries = data.get('matrix') if isinstance(data, dict) else data
    if not isinstance(entries, list) or not entries:
        raise Refused(f'config {path} must hold a non-empty list (or {{"matrix": [...]}})')
    for idx, entry in enumerate(entries, 1):
        if not isinstance(entry, dict) or not isinstance(entry.get('target'), str):
            raise Refused(f'config {path} entry {idx} is missing string "target"')
        if not TARGET_RE.fullmatch(entry['target']):
            raise Refused(f'config {path} entry {idx} has invalid target {entry["target"]!r}')
        if not isinstance(entry.get('runners'), dict) or not entry['runners']:
            raise Refused(f'config {path} entry {idx} ({entry["target"]}) is missing "runners" map')
    return entries


def plan_matrix(build_id, backend, requested_targets=None, config_path=None):
    if build_id not in BUILD_IDS:
        raise Refused(f'build_id is {build_id!r}, expected one of {", ".join(BUILD_IDS)}')
    if backend not in BACKENDS:
        raise Refused(f'backend is {backend!r}, expected one of {", ".join(BACKENDS)}')
    entries = load_matrix_config(config_path)
    known = {e['target']: e for e in entries}
    if requested_targets:
        unknown = [t for t in requested_targets if t not in known]
        if unknown:
            raise Refused(
                f'unknown target(s) {", ".join(unknown)}; available: {", ".join(sorted(known))}'
            )
        selected = [known[t] for t in requested_targets]
    else:
        selected = [e for e in entries if build_id in (e.get('build_ids') or BUILD_IDS)]
    include = []
    for entry in selected:
        runner = (entry.get('runners') or {}).get(backend)
        if not runner:
            raise Refused(f'target {entry["target"]!r} has no runner defined for backend {backend!r}')
        item = {
            'target': entry['target'],
            'os': entry.get('os', 'linux'),
            'arch': entry.get('arch', 'x86_64'),
            'compiler': entry.get('compiler', 'clang'),
            'runs_on': runner,
            'backend': backend,
            'build_id': build_id,
        }
        if backend == 'lan':
            item['lock_mode'] = entry.get('lock_mode', 'build')
        include.append(item)
    return {'include': include}


def normalize_payload(source, build_id, raw_data):
    """Normalize a Forgejo webhook, GitHub webhook, or Wimsy dispatch manifest into a safe canonical manifest."""
    if source not in ('forgejo', 'github', 'manifest'):
        raise Refused(f'source is {source!r}, expected forgejo, github, or manifest')
    if build_id not in BUILD_IDS:
        raise Refused(f'build_id is {build_id!r}, expected one of {", ".join(BUILD_IDS)}')
    if not isinstance(raw_data, dict):
        raise Refused(f'payload must be a JSON object, got {type(raw_data).__name__}')

    if source == 'manifest':
        host = check_host(raw_data.get('host') or 'github.com', 'host')
        repo = check_repo(raw_data.get('repo') or raw_data.get('repository') or '', 'repo')
        ref = check_ref(raw_data.get('ref') or raw_data.get('tag') or '', 'ref')
        branch = raw_data.get('branch') or ('main' if build_id == 'main' else '')
        if branch:
            check_ref(branch, 'branch')
        clone_url = raw_data.get('clone_url') or f'https://{host}/{repo}.git'
        check_url(clone_url, 'clone_url')
        pr_number = int(raw_data.get('pr_number') or raw_data.get('number') or 0)
        pr_url = raw_data.get('pr_url') or raw_data.get('url') or ''
        if pr_url:
            check_url(pr_url, 'pr_url')
        pr_title = clean_single_line(raw_data.get('pr_title') or raw_data.get('title') or '')
        before = raw_data.get('before') or ''
        if before and not SHA_RE.fullmatch(before):
            before = ''
        tag = raw_data.get('tag') or (ref if build_id == 'tag' else '')
        targets = raw_data.get('targets') or []
        if isinstance(targets, str):
            targets = check_targets(targets)
        elif isinstance(targets, list):
            targets = check_targets(','.join(str(t) for t in targets)) if targets else []
        else:
            raise Refused(f'targets must be a list or comma-separated string, got {type(targets).__name__}')
        runner = str(raw_data.get('runner') or '')
        source_forge = str(raw_data.get('source_forge') or ('github' if host == 'github.com' else 'forgejo'))
        callback_url = str(raw_data.get('callback_url') or '')
        if callback_url:
            check_url(callback_url, 'callback_url')
    else:
        repo_obj = raw_data.get('repository') if isinstance(raw_data.get('repository'), dict) else {}
        full_name = repo_obj.get('full_name') or ''
        clone_url = repo_obj.get('clone_url') or ''
        html_url = repo_obj.get('html_url') or clone_url
        host = urllib.parse.urlsplit(html_url).netloc or ('github.com' if source == 'github' else 'git.scarletnx.dev')
        host = check_host(host, 'host')
        repo = check_repo(full_name, 'repository.full_name')
        if not clone_url:
            clone_url = f'https://{host}/{repo}.git'
        check_url(clone_url, 'clone_url')

        pr_obj = raw_data.get('pull_request') if isinstance(raw_data.get('pull_request'), dict) else {}
        pr_number = int(raw_data.get('number') or pr_obj.get('number') or 0)
        pr_url = pr_obj.get('html_url') or ''
        pr_title = clean_single_line(pr_obj.get('title') or '')
        before = str(raw_data.get('before') or '')
        if before and not SHA_RE.fullmatch(before):
            before = ''
        tag = ''
        if build_id == 'pull_request' or pr_obj:
            head = pr_obj.get('head') if isinstance(pr_obj.get('head'), dict) else {}
            ref = check_ref(head.get('sha') or raw_data.get('after') or '', 'pull_request.head.sha')
            branch = check_ref(head.get('ref') or 'HEAD', 'pull_request.head.ref')
        elif build_id == 'tag' or str(raw_data.get('ref') or '').startswith('refs/tags/'):
            raw_ref = str(raw_data.get('ref') or '')
            tag = raw_ref.removeprefix('refs/tags/') or str(raw_data.get('tag') or '')
            tag = check_ref(tag, 'tag')
            ref = check_ref(raw_data.get('after') or tag, 'ref')
            branch = tag
        else:
            raw_ref = str(raw_data.get('ref') or '')
            branch = check_ref(
                raw_ref.removeprefix('refs/heads/') or repo_obj.get('default_branch') or 'main',
                'branch',
            )
            ref = check_ref(raw_data.get('after') or branch, 'ref')
        targets = []
        runner = ''
        source_forge = source
        callback_url = ''

    short_sha = ref[:10] if SHA_RE.fullmatch(ref) else ref
    manifest = {
        'schema': 1,
        'build_id': build_id,
        'source_forge': source_forge,
        'host': host,
        'repo': repo,
        'clone_url': clone_url,
        'branch': branch,
        'ref': ref,
        'short_sha': short_sha,
        'before': before,
        'pr_number': pr_number,
        'pr_url': pr_url,
        'pr_title': pr_title,
        'tag': tag,
        'targets': targets,
        'runner': runner,
        'callback_url': callback_url,
        'idempotency_key': idempotency_key(build_id, host, repo, ref, pr_number, targets),
        'dispatched_at': utc_now(),
    }
    return manifest


def format_github_env(manifest):
    """Render canonical manifest into injection-safe GITHUB_ENV multiline format (heredoc delimiters)."""
    pairs = [
        ('WIMSY_BUILD_ID', manifest['build_id']),
        ('WIMSY_SOURCE_FORGE', manifest['source_forge']),
        ('WIMSY_SOURCE_HOST', manifest['host']),
        ('WIMSY_SOURCE_REPO', manifest['repo']),
        ('WIMSY_CLONE_URL', manifest['clone_url']),
        ('WIMSY_BRANCH', manifest['branch']),
        ('WIMSY_REF', manifest['ref']),
        ('WIMSY_SHORT_SHA', manifest['short_sha']),
        ('WIMSY_BEFORE', manifest['before']),
        ('WIMSY_PR_NUMBER', str(manifest['pr_number']) if manifest['pr_number'] else ''),
        ('WIMSY_PR_URL', manifest['pr_url']),
        ('WIMSY_PR_TITLE', manifest['pr_title']),
        ('WIMSY_TAG', manifest['tag']),
        ('WIMSY_TARGETS', ','.join(manifest['targets'])),
        ('WIMSY_RUNNER', manifest['runner']),
        ('WIMSY_IDEMPOTENCY_KEY', manifest['idempotency_key']),
    ]
    delim = f'WIMSY_EOF_{manifest["idempotency_key"]}'
    lines = []
    for key, value in pairs:
        if not ENV_KEY_RE.fullmatch(key):
            raise Refused(f'invalid env key {key!r}')
        val = str(value)
        if '\n' in val or '\r' in val or delim in val:
            safe_delim = delim
            while safe_delim in val:
                safe_delim += '_X'
            lines.append(f'{key}<<{safe_delim}\n{val}\n{safe_delim}')
        else:
            lines.append(f'{key}={val}')
    return '\n'.join(lines) + '\n'


def http_json(method, url, headers, payload, timeout=20.0):
    """Send a JSON HTTP request with bounded retry on 429/5xx and guaranteed HTTPError cleanup."""
    data = json.dumps(payload, separators=(',', ':')).encode('utf-8') if payload is not None else None
    req_headers = {'User-Agent': USER_AGENT, 'Accept': 'application/json'}
    if data is not None:
        req_headers['Content-Type'] = 'application/json'
    req_headers.update(headers)

    for attempt in range(1, MAX_RETRIES + 1):
        req = urllib.request.Request(url, data=data, headers=req_headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                raw = resp.read(1 << 20).decode('utf-8', 'replace')
                return resp.status, raw
        except urllib.error.HTTPError as exc:
            with exc:
                raw = exc.read(4096).decode('utf-8', 'replace')
                retry_hdr = exc.headers.get('Retry-After') if exc.headers else None
                code = exc.code
            if code in (429, 502, 503, 504) and attempt < MAX_RETRIES:
                wait = 1.0 * attempt
                if retry_hdr:
                    try:
                        wait = min(max(0.1, float(retry_hdr)), MAX_RETRY_WAIT)
                    except ValueError:
                        pass
                time.sleep(wait)
                continue
            raise RemoteError(f'{method} {url} failed with HTTP {code}: {raw.strip()}', status=code) from None
        except (urllib.error.URLError, OSError) as exc:
            if attempt < MAX_RETRIES:
                time.sleep(0.5 * attempt)
                continue
            raise RemoteError(f'{method} {url} unreachable: {getattr(exc, "reason", exc)}') from None
    raise RemoteError(f'{method} {url} exhausted {MAX_RETRIES} attempts')


def build_dispatch_request(args):
    backend = args.backend
    if backend not in BACKENDS:
        raise Refused(f'backend is {backend!r}, expected one of {", ".join(BACKENDS)}')
    build_id = args.build_id
    if build_id not in BUILD_IDS:
        raise Refused(f'build_id is {build_id!r}, expected one of {", ".join(BUILD_IDS)}')
    source_repo = check_repo(args.source_repo, '--source-repo')
    ref = check_ref(args.ref, '--ref')
    branch = check_ref(args.branch, '--branch') if args.branch else ('main' if build_id == 'main' else ref)
    targets = check_targets(args.targets)
    source_host = check_host(args.source_host or ('github.com' if backend == 'github' else 'git.scarletnx.dev'), '--source-host')
    clone_url = args.clone_url or f'https://{source_host}/{source_repo}.git'
    check_url(clone_url, '--clone-url')

    manifest = normalize_payload(
        'manifest',
        build_id,
        {
            'source_forge': 'github' if source_host == 'github.com' else 'forgejo',
            'host': source_host,
            'repo': source_repo,
            'clone_url': clone_url,
            'branch': branch,
            'ref': ref,
            'pr_number': args.pr or 0,
            'pr_url': args.pr_url or '',
            'pr_title': args.pr_title or '',
            'tag': args.tag or (ref if build_id == 'tag' else ''),
            'targets': targets,
            'runner': args.runner or '',
        },
    )

    if backend == 'lan':
        matrix = plan_matrix(build_id, 'lan', targets or None, args.config)
        plan = {
            'backend': 'lan',
            'manifest': manifest,
            'jobs': [
                {
                    'target': item['target'],
                    'runner': args.runner or item['runs_on'],
                    'lock_mode': item.get('lock_mode', 'build'),
                    'arch': item['arch'],
                    'os': item['os'],
                    'compiler': item['compiler'],
                }
                for item in matrix['include']
            ],
        }
        return {'kind': 'lan', 'plan': plan}

    target_repo = check_repo(args.target_repo, '--target-repo')
    api_url = (args.api_url or DEFAULT_API[backend]).rstrip('/')
    check_url(api_url, '--api-url')
    mode = args.mode
    if not mode:
        mode = 'repository_dispatch' if backend == 'github' else 'workflow_dispatch'
    if mode not in DISPATCH_MODES:
        raise Refused(f'mode is {mode!r}, expected one of {", ".join(DISPATCH_MODES)}')

    owner, repo_name = target_repo.split('/', 1)
    if backend == 'github' and mode == 'repository_dispatch':
        url = f'{api_url}/repos/{urllib.parse.quote(owner)}/{urllib.parse.quote(repo_name)}/dispatches'
        body = {'event_type': build_id, 'client_payload': manifest}
    else:
        workflow = args.workflow or 'dispatch-build.yml'
        if not WORKFLOW_RE.fullmatch(workflow):
            raise Refused(f'--workflow is {workflow!r}, expected a workflow filename like dispatch-build.yml')
        workflow_ref = check_ref(args.workflow_ref or 'main', '--workflow-ref')
        url = (
            f'{api_url}/repos/{urllib.parse.quote(owner)}/{urllib.parse.quote(repo_name)}'
            f'/actions/workflows/{urllib.parse.quote(workflow)}/dispatches'
        )
        body = {
            'ref': workflow_ref,
            'inputs': {
                'build_id': build_id,
                'source_host': manifest['host'],
                'source_repo': manifest['repo'],
                'source_ref': manifest['ref'],
                'source_branch': manifest['branch'],
                'targets': ','.join(manifest['targets']),
                'payload_json': json.dumps(manifest, separators=(',', ':')),
            },
        }
    return {'kind': 'http', 'backend': backend, 'mode': mode, 'url': url, 'body': body, 'manifest': manifest}


def auth_headers(forge, token_env):
    env_name = token_env or DEFAULT_TOKEN_ENV[forge]
    token = os.environ.get(env_name, '').strip()
    if not token:
        raise Refused(f'environment variable {env_name} is not set (needed for {forge} API)')
    if forge == 'github':
        return {'Authorization': f'Bearer {token}', 'Accept': 'application/vnd.github+json'}
    return {'Authorization': f'token {token}'}


def cmd_normalize(args):
    if args.in_file:
        try:
            raw_text = Path(args.in_file).read_text(encoding='utf-8')
        except OSError as exc:
            raise Refused(f'cannot read {args.in_file}: {exc.strerror or exc}') from None
    else:
        raw_text = sys.stdin.read()
    try:
        raw_data = json.loads(raw_text)
    except ValueError as exc:
        raise Refused(f'input is not valid JSON: {exc}') from None
    manifest = normalize_payload(args.source, args.build_id, raw_data)
    rendered = json.dumps(manifest, indent=2, ensure_ascii=False) + '\n'
    if args.out_json:
        Path(args.out_json).write_text(rendered, encoding='utf-8')
    if args.out_env:
        Path(args.out_env).write_text(format_github_env(manifest), encoding='utf-8')
    if args.github_env:
        with open(args.github_env, 'a', encoding='utf-8') as fh:
            fh.write(format_github_env(manifest))
    sys.stdout.write(rendered)
    return 0


def cmd_dispatch(args):
    req = build_dispatch_request(args)
    if req['kind'] == 'lan':
        out = json.dumps(req['plan'], indent=2, ensure_ascii=False) + '\n'
        if args.out_json:
            Path(args.out_json).write_text(out, encoding='utf-8')
        sys.stdout.write(out)
        return 0

    if args.dry_run:
        preview = {
            'dry_run': True,
            'backend': req['backend'],
            'mode': req['mode'],
            'method': 'POST',
            'url': req['url'],
            'body': req['body'],
        }
        sys.stdout.write(json.dumps(preview, indent=2, ensure_ascii=False) + '\n')
        return 0

    headers = auth_headers(req['backend'], args.token_env)
    status_code, raw = http_json('POST', req['url'], headers, req['body'])
    result = {
        'dispatched': True,
        'backend': req['backend'],
        'mode': req['mode'],
        'http_status': status_code,
        'idempotency_key': req['manifest']['idempotency_key'],
        'url': req['url'],
    }
    if raw.strip():
        result['response'] = raw.strip()[:200]
    sys.stdout.write(json.dumps(result, indent=2, ensure_ascii=False) + '\n')
    return 0


def map_commit_status(forge, state, context, description):
    if forge not in FORGES:
        raise Refused(f'forge is {forge!r}, expected one of {", ".join(FORGES)}')
    if state not in STATES:
        raise Refused(f'state is {state!r}, expected one of {", ".join(STATES)}')
    desc = description or STATE_DESCRIPTIONS[state]
    if state == 'release':
        target_state = 'success'
        ctx = context or 'Wimsy Releases'
    else:
        ctx = context or 'Wimsy CI'
        if state == 'cancelled':
            target_state = 'error' if forge == 'forgejo' else 'failure'
        else:
            target_state = state
    return target_state, ctx, desc


def cmd_status(args):
    repo = check_repo(args.repo, '--repo')
    sha = check_sha(args.sha, '--sha')
    target_url = check_url(args.url, '--url')
    target_state, ctx, desc = map_commit_status(args.forge, args.state, args.context, args.description)
    api_url = (args.api_url or DEFAULT_API[args.forge]).rstrip('/')
    check_url(api_url, '--api-url')
    owner, repo_name = repo.split('/', 1)
    url = f'{api_url}/repos/{urllib.parse.quote(owner)}/{urllib.parse.quote(repo_name)}/statuses/{sha}'
    body = {
        'state': target_state,
        'target_url': target_url,
        'description': desc,
        'context': ctx,
    }
    if args.dry_run:
        sys.stdout.write(
            json.dumps(
                {'dry_run': True, 'forge': args.forge, 'method': 'POST', 'url': url, 'body': body},
                indent=2,
                ensure_ascii=False,
            )
            + '\n'
        )
        return 0
    headers = auth_headers(args.forge, args.token_env)
    code, _ = http_json('POST', url, headers, body)
    sys.stdout.write(
        json.dumps(
            {'ok': True, 'forge': args.forge, 'http_status': code, 'state': target_state, 'context': ctx, 'sha': sha},
            indent=2,
            ensure_ascii=False,
        )
        + '\n'
    )
    return 0


def cmd_matrix(args):
    targets = check_targets(args.targets) if args.targets else None
    planned = plan_matrix(args.build_id, args.backend, targets, args.config)
    compact = json.dumps(planned, separators=(',', ':'), ensure_ascii=False)
    if args.github_output:
        with open(args.github_output, 'a', encoding='utf-8') as fh:
            fh.write(f'matrix={compact}\n')
    sys.stdout.write(json.dumps(planned, indent=2, ensure_ascii=False) + '\n')
    return 0


def build_parser():
    parser = argparse.ArgumentParser(
        prog='ci-dispatch.py',
        description='Multi-backend CI dispatcher, payload normalizer, matrix planner, and commit status reporter.',
    )
    parser.add_argument('--version', action='version', version=f'ci-dispatch {VERSION}')
    sub = parser.add_subparsers(dest='command', required=True)

    p_norm = sub.add_parser('normalize', help='Normalize a Forgejo/GitHub webhook or manifest into canonical JSON/env')
    p_norm.add_argument('--source', required=True, choices=('forgejo', 'github', 'manifest'))
    p_norm.add_argument('--build-id', required=True, choices=BUILD_IDS)
    p_norm.add_argument('--in', dest='in_file', help='Read input JSON from file instead of stdin')
    p_norm.add_argument('--out-json', help='Write normalized manifest JSON to file')
    p_norm.add_argument('--out-env', help='Write GITHUB_ENV-safe key/value lines to file')
    p_norm.add_argument('--github-env', help='Append GITHUB_ENV-safe lines to $GITHUB_ENV file')
    p_norm.set_defaults(func=cmd_normalize)

    p_disp = sub.add_parser('dispatch', help='Dispatch a CI build to GitHub Actions, Forgejo Actions, or LAN runners')
    p_disp.add_argument('--backend', required=True, choices=BACKENDS)
    p_disp.add_argument('--target-repo', help='Workflow repository owner/name (required for github/forgejo)')
    p_disp.add_argument('--source-repo', required=True, help='Source repository owner/name')
    p_disp.add_argument('--source-host', help='Source forge host[:port] (default: github.com or git.scarletnx.dev)')
    p_disp.add_argument('--clone-url', help='Explicit git clone URL')
    p_disp.add_argument('--build-id', required=True, choices=BUILD_IDS)
    p_disp.add_argument('--ref', required=True, help='Commit SHA, tag, or branch ref')
    p_disp.add_argument('--branch', help='Branch name')
    p_disp.add_argument('--pr', type=int, default=0, help='Pull request number')
    p_disp.add_argument('--pr-url', default='', help='Pull request URL')
    p_disp.add_argument('--pr-title', default='', help='Pull request title')
    p_disp.add_argument('--tag', default='', help='Tag name (for build-id=tag)')
    p_disp.add_argument('--targets', default='', help='Comma-separated build targets (default: build-id defaults)')
    p_disp.add_argument('--runner', default='', help='Override runner label (e.g. lan:devola, lan:zero)')
    p_disp.add_argument('--workflow', default='', help='Workflow file for workflow_dispatch (default: dispatch-build.yml)')
    p_disp.add_argument('--workflow-ref', default='main', help='Ref in target-repo for workflow_dispatch')
    p_disp.add_argument('--mode', choices=DISPATCH_MODES, help='Dispatch API mode')
    p_disp.add_argument('--api-url', help='Override forge API base URL')
    p_disp.add_argument('--token-env', help='Environment variable holding the API token')
    p_disp.add_argument('--config', help='Matrix JSON config (used by lan backend)')
    p_disp.add_argument('--out-json', help='Write LAN dispatch plan JSON to file')
    p_disp.add_argument('--dry-run', action='store_true', help='Print request without sending it')
    p_disp.set_defaults(func=cmd_dispatch)

    p_stat = sub.add_parser('status', help='Report commit status back to GitHub or Forgejo')
    p_stat.add_argument('--forge', required=True, choices=FORGES)
    p_stat.add_argument('--repo', required=True, help='Repository owner/name')
    p_stat.add_argument('--sha', required=True, help='Commit SHA (7-64 hex chars)')
    p_stat.add_argument('--state', required=True, choices=STATES)
    p_stat.add_argument('--url', required=True, help='Workflow run or release URL')
    p_stat.add_argument('--context', default='', help='Commit status context name')
    p_stat.add_argument('--description', default='', help='Commit status description')
    p_stat.add_argument('--api-url', help='Override forge API base URL')
    p_stat.add_argument('--token-env', help='Environment variable holding the API token')
    p_stat.add_argument('--dry-run', action='store_true', help='Print request without sending it')
    p_stat.set_defaults(func=cmd_status)

    p_mat = sub.add_parser('matrix', help='Generate a unified build matrix for a build_id and backend')
    p_mat.add_argument('--build-id', required=True, choices=BUILD_IDS)
    p_mat.add_argument('--backend', default='github', choices=BACKENDS)
    p_mat.add_argument('--targets', default='', help='Comma-separated target subset')
    p_mat.add_argument('--config', help='Optional custom matrix JSON config file')
    p_mat.add_argument('--github-output', help='Append matrix=... line to $GITHUB_OUTPUT file')
    p_mat.set_defaults(func=cmd_matrix)

    return parser


def main(argv=None):
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        return args.func(args)
    except (Refused, RemoteError) as exc:
        print(f'ci-dispatch: {exc}', file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
