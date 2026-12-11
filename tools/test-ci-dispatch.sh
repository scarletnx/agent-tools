#!/bin/bash
# Gate test of tools/ci-dispatch.py (offline, deterministic, fake HTTP server on 127.0.0.1).
set -euo pipefail

ROOT=$(dirname "$(dirname "$(readlink -f "$0")")")
TOOL="$ROOT/tools/ci-dispatch.py"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

python3 - "$TOOL" "$ROOT/ci/workflows/dispatch-config.example.json" "$T" <<'PY'
import http.server
import json
import os
import subprocess
import sys
import threading
from pathlib import Path

TOOL, CONFIG, TMP = sys.argv[1], sys.argv[2], Path(sys.argv[3])


def run_cli(args, stdin_data=None, env_extra=None):
    env = os.environ.copy()
    env['no_proxy'] = env['NO_PROXY'] = '127.0.0.1'
    env.pop('GITHUB_TOKEN', None)
    env.pop('FORGEJO_TOKEN', None)
    if env_extra:
        env.update(env_extra)
    return subprocess.run(
        [sys.executable, '-I', TOOL, *args],
        input=stdin_data,
        text=True,
        capture_output=True,
        env=env,
        check=False,
    )


# 1. Normalize Forgejo PR webhook with hostile single quotes + newlines in title
fj_pr = {
    'number': 42,
    'repository': {
        'full_name': 'scarletnx/xspe',
        'html_url': 'https://git.scarletnx.dev/scarletnx/xspe',
        'clone_url': 'https://git.scarletnx.dev/scarletnx/xspe.git',
    },
    'pull_request': {
        'number': 42,
        'title': "fix: handle 'quotes'\n$(rm -rf /)",
        'html_url': 'https://git.scarletnx.dev/scarletnx/xspe/pulls/42',
        'head': {
            'sha': '0123456789abcdef0123456789abcdef01234567',
            'ref': 'dravee/a64/host-tiles',
        },
    },
}
gh_env = TMP / 'github.env'
res = run_cli(
    ['normalize', '--source', 'forgejo', '--build-id', 'pull_request', '--out-env', str(gh_env)],
    stdin_data=json.dumps(fj_pr),
)
assert res.returncode == 0, res.stderr
manifest = json.loads(res.stdout)
assert manifest['host'] == 'git.scarletnx.dev'
assert manifest['repo'] == 'scarletnx/xspe'
assert manifest['pr_number'] == 42
assert manifest['short_sha'] == '0123456789'
assert '\n' not in manifest['pr_title']
assert "WIMSY_PR_TITLE=fix: handle 'quotes' $(rm -rf /)" in gh_env.read_text(encoding='utf-8')
print('ok   normalize: Forgejo PR webhook + hostile title flattened safely')

# 2. Normalize GitHub tag webhook
gh_tag = {
    'ref': 'refs/tags/v0.5.0',
    'after': 'abcdef0123456789abcdef0123456789abcdef01',
    'repository': {
        'full_name': 'scarletnx/agent-tools',
        'html_url': 'https://github.com/scarletnx/agent-tools',
        'clone_url': 'https://github.com/scarletnx/agent-tools.git',
    },
}
res = run_cli(['normalize', '--source', 'github', '--build-id', 'tag'], stdin_data=json.dumps(gh_tag))
assert res.returncode == 0, res.stderr
m_tag = json.loads(res.stdout)
assert m_tag['tag'] == 'v0.5.0'
assert m_tag['source_forge'] == 'github'
print('ok   normalize: GitHub tag webhook')

# 3. Matrix planning across github, forgejo, and lan backends + custom config + target subset
gh_out = TMP / 'github.out'
res = run_cli(
    ['matrix', '--build-id', 'pull_request', '--backend', 'forgejo', '--config', CONFIG, '--github-output', str(gh_out)]
)
assert res.returncode == 0, res.stderr
mat = json.loads(res.stdout)
assert [item['target'] for item in mat['include']] == ['linux-x64', 'android-a64']
assert all(item['runs_on'] == 'linux-x64' for item in mat['include'])
assert gh_out.read_text(encoding='utf-8').startswith('matrix={"include":')

res = run_cli(['matrix', '--build-id', 'main', '--backend', 'lan', '--targets', 'freebsd-x64,android-a64', '--config', CONFIG])
assert res.returncode == 0, res.stderr
lan_mat = json.loads(res.stdout)['include']
assert [(i['target'], i['runs_on'], i['lock_mode']) for i in lan_mat] == [
    ('freebsd-x64', 'lan:devola', 'build'),
    ('android-a64', 'lan:zero', 'build'),
]
print('ok   matrix: unified planner across forgejo & lan backends with target selection')

# 4. Refusals name bad values
for bad_args, expected in [
    (['matrix', '--build-id', 'main', '--targets', 'bogus-os'], 'unknown target'),
    (
        ['dispatch', '--backend', 'github', '--target-repo', 'bad repo', '--source-repo', 'a/b', '--build-id', 'main', '--ref', 'main', '--dry-run'],
        'expected owner/repo',
    ),
    (
        ['dispatch', '--backend', 'github', '--target-repo', 'a/b', '--source-repo', 'a/b', '--build-id', 'main', '--ref', 'main;rm -rf /', '--dry-run'],
        'not a safe git ref',
    ),
    (
        ['status', '--forge', 'forgejo', '--repo', 'a/b', '--sha', 'notasha!', '--state', 'pending', '--url', 'https://example.invalid/1', '--dry-run'],
        'hex git SHA',
    ),
]:
    r = run_cli(bad_args)
    assert r.returncode != 0 and expected in r.stderr, (bad_args, r.returncode, r.stderr)
print('ok   refusals: invalid target, repo, ref injection, and SHA refused by name')

# 5. LAN dispatch plan output
res = run_cli([
    'dispatch',
    '--backend', 'lan',
    '--source-repo', 'scarletnx/xspe',
    '--source-host', 'git.scarletnx.dev',
    '--build-id', 'pull_request',
    '--ref', '0123456789abcdef',
    '--pr', '77',
    '--targets', 'linux-x64,android-a64',
    '--config', CONFIG,
])
assert res.returncode == 0, res.stderr
lan_plan = json.loads(res.stdout)
assert lan_plan['backend'] == 'lan'
assert len(lan_plan['jobs']) == 2
assert lan_plan['manifest']['pr_number'] == 77
print('ok   dispatch: LAN runner plan with lock_mode')

# 6. Mock HTTP server tests: GitHub repository_dispatch, Forgejo workflow_dispatch, 429 retry, status mapping
recorded = []
attempts = {'retry_once': 0}


class FakeForge(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        length = int(self.headers.get('Content-Length', '0'))
        body = json.loads(self.rfile.read(length).decode('utf-8')) if length else None
        recorded.append((self.path, self.headers.get('Authorization'), body))
        if self.path.endswith('/statuses/aaaaaaa') and attempts['retry_once'] == 0:
            attempts['retry_once'] += 1
            self.send_response(429)
            self.send_header('Retry-After', '0.1')
            self.end_headers()
            self.wfile.write(b'{"message":"slow down"}')
            return
        self.send_response(204 if self.path.endswith('/dispatches') else 201)
        self.end_headers()

    def log_message(self, *args):
        pass


srv = http.server.ThreadingHTTPServer(('127.0.0.1', 0), FakeForge)
port = srv.server_address[1]
t = threading.Thread(target=srv.serve_forever, daemon=True)
t.start()
try:
    base = f'http://127.0.0.1:{port}'
    # 6a. GitHub repository_dispatch
    res = run_cli(
        [
            'dispatch', '--backend', 'github',
            '--target-repo', 'scarletnx/ci-workflows',
            '--source-repo', 'scarletnx/xspe',
            '--source-host', 'git.scarletnx.dev',
            '--build-id', 'pull_request',
            '--ref', '0123456789abcdef',
            '--pr', '12',
            '--targets', 'linux-x64',
            '--api-url', base,
        ],
        env_extra={'GITHUB_TOKEN': 'gh-test-tok'},
    )
    assert res.returncode == 0, res.stderr
    assert json.loads(res.stdout)['dispatched'] is True
    path, auth, body = recorded[-1]
    assert path == '/repos/scarletnx/ci-workflows/dispatches'
    assert auth == 'Bearer gh-test-tok'
    assert body['event_type'] == 'pull_request'
    assert body['client_payload']['repo'] == 'scarletnx/xspe'
    assert body['client_payload']['targets'] == ['linux-x64']
    print('ok   dispatch: GitHub repository_dispatch')

    # 6b. Forgejo workflow_dispatch
    res = run_cli(
        [
            'dispatch', '--backend', 'forgejo',
            '--target-repo', 'scarletnx/ci',
            '--source-repo', 'scarletnx/xspe',
            '--build-id', 'main',
            '--ref', 'fedcba9876543210',
            '--workflow', 'dispatch-build.yml',
            '--api-url', base + '/api/v1',
        ],
        env_extra={'FORGEJO_TOKEN': 'fj-test-tok'},
    )
    assert res.returncode == 0, res.stderr
    path, auth, body = recorded[-1]
    assert path == '/api/v1/repos/scarletnx/ci/actions/workflows/dispatch-build.yml/dispatches'
    assert auth == 'token fj-test-tok'
    assert body['inputs']['build_id'] == 'main'
    assert json.loads(body['inputs']['payload_json'])['ref'] == 'fedcba9876543210'
    print('ok   dispatch: Forgejo workflow_dispatch')

    # 6c. Forgejo status: cancelled -> error + 429 retry
    res = run_cli(
        [
            'status', '--forge', 'forgejo',
            '--repo', 'scarletnx/xspe',
            '--sha', 'aaaaaaa',
            '--state', 'cancelled',
            '--url', 'https://git.scarletnx.dev/scarletnx/ci/actions/runs/9',
            '--api-url', base + '/api/v1',
        ],
        env_extra={'FORGEJO_TOKEN': 'fj-test-tok'},
    )
    assert res.returncode == 0, res.stderr
    out = json.loads(res.stdout)
    assert out['state'] == 'error'
    assert attempts['retry_once'] == 1
    path, auth, body = recorded[-1]
    assert path == '/api/v1/repos/scarletnx/xspe/statuses/aaaaaaa'
    assert body['state'] == 'error'
    assert body['description'] == '[CI] Build cancelled'
    print('ok   status: Forgejo cancelled->error mapping and 429 retry')

    # 6d. GitHub status: release -> success with Wimsy Releases context
    res = run_cli(
        [
            'status', '--forge', 'github',
            '--repo', 'scarletnx/xspe',
            '--sha', 'bbbbbbb',
            '--state', 'release',
            '--url', 'https://git.scarletnx.dev/scarletnx/xspe/releases/tag/v1.0.0',
            '--api-url', base,
        ],
        env_extra={'GITHUB_TOKEN': 'gh-test-tok'},
    )
    assert res.returncode == 0, res.stderr
    path, auth, body = recorded[-1]
    assert body['state'] == 'success'
    assert body['context'] == 'Wimsy Releases'
    print('ok   status: GitHub release->success mapping')

    # 6e. Missing token env refused
    res = run_cli([
        'status', '--forge', 'github',
        '--repo', 'scarletnx/xspe',
        '--sha', 'bbbbbbb',
        '--state', 'pending',
        '--url', 'https://example.invalid/run/1',
        '--api-url', base,
    ])
    assert res.returncode != 0 and 'GITHUB_TOKEN' in res.stderr
    print('ok   status: missing token env refused by name')
finally:
    srv.shutdown()
    srv.server_close()

print('test-ci-dispatch: all ok')
PY
