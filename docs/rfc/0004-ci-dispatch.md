# RFC 0004: unified CI job dispatch via Wimsy

Status: draft, for DraVee and the ScarletNX maintainers/agents to review and adopt.

## 1. Purpose

ScarletNX repositories (`xspe`, `amberlith`, `wimsy-core`, `agent-tools`) span GitHub, self-hosted Forgejo
(`git.scarletnx.dev` / `accord.dravee.dev`), and LAN build machines (`devola`, `zero`, `popola`, and local
workstations). [Eden-CI/Workflow](https://github.com/Eden-CI/Workflow) demonstrates a clean pattern for separating
source forges from CI execution via webhook-to-`repository_dispatch` fan-out, reusable matrix workflows, and commit
status write-back.

This RFC adopts that dispatch model and improves it so job dispatch lives directly inside our unified `*wimsy` stack
(Go `wimsy-core` + `agent-tools/tools/ci-dispatch.py`) rather than a separate single-point-of-failure bridge.

The words MUST, SHOULD and MAY are as in RFC 2119.

## 2. Improvements over Eden-CI/Workflow

| Area | Eden-CI/Workflow | Wimsy CI Dispatch |
|---|---|---|
| Dispatch bridge | External `fj2ghook` daemon (Forgejo -> GitHub only, no HA) | Embedded in Go `wimsy-core` (`POST /webhooks/ci`) with Active-Standby HA (`devola` primary + `zero` standby) and SQLite deduplication |
| Backends | GitHub Actions only | Multi-backend: **GitHub Actions** (`repository_dispatch` & `workflow_dispatch`), **Forgejo Actions** (`git.scarletnx.dev` `workflow_dispatch`), and **LAN self-hosted runners** (`devola`, `zero`, `popola`, local gated by `tools/lock.sh`) |
| Payload safety | `echo '${{ toJSON(...) }}' > payload.json` and raw `GITHUB_ENV` writes (vulnerable to quotes/newlines in PR titles) | Payload passed strictly via `env: PAYLOAD_JSON`, validated/normalized by `tools/ci-dispatch.py normalize` with strict ref/SHA regexes and heredoc `GITHUB_ENV` escaping |
| Source checkout | Clones full repo in a `clone` job, strips `.git`, uploads source tree as artifact, re-downloads in every job | Each runner receives an immutable manifest (`clone_url`, exact `ref`/SHA) and fetches shallow (`--depth 1`) directly, reusing local `CPM_SOURCE_CACHE` / `ccache` / `sccache` |
| Matrix planning | Separate `set-matrix` shell job per platform (`TODO(crueter)` in upstream) | One unified `plan` job via `tools/ci-dispatch.py matrix`, supporting selective `--targets` overrides per PR/manual dispatch |
| Release & status tooling | Clones unpinned third-party `fj.sh` at runtime; Discord webhook only for nightlies | Stdlib HTTP with bounded retries and `HTTPError` cleanup (`tools/ci-dispatch.py status`); bidirectional GitHub <-> Forgejo commit status sync (`cancelled` -> Forgejo `error`); live Discord build cards via `/wimsy channel bind ... kind:ci_builds` |

## 3. Canonical dispatch manifest

Every dispatched job carries a versioned JSON manifest (`schema: 1`):

```json
{
  "schema": 1,
  "build_id": "pull_request",
  "source_forge": "forgejo",
  "host": "git.scarletnx.dev",
  "repo": "scarletnx/xspe",
  "clone_url": "https://git.scarletnx.dev/scarletnx/xspe.git",
  "branch": "dravee/a64/host-tiles",
  "ref": "0123456789abcdef0123456789abcdef01234567",
  "short_sha": "0123456789",
  "before": "",
  "pr_number": 42,
  "pr_url": "https://git.scarletnx.dev/scarletnx/xspe/pulls/42",
  "pr_title": "a64: add host tiles",
  "tag": "",
  "targets": ["linux-x64", "android-a64"],
  "runner": "",
  "callback_url": "",
  "idempotency_key": "8f3c2a1b4d5e6f70",
  "dispatched_at": "2026-12-11T16:30:00Z"
}
```

Validation rules (enforced by `tools/ci-dispatch.py` and `wimsy-core`):
- `build_id` MUST be one of `pull_request`, `main`, `nightly`, `tag`, `manual`, `test`.
- `repo` MUST match `owner/name`; `ref` MUST be a safe git ref/SHA without `..` or shell metacharacters.
- `pr_title` MUST be collapsed to a single line; workflows MUST NEVER interpolate `client_payload` directly into shell
  strings.
- `idempotency_key` (SHA-256 prefix over `build_id|host|repo|ref|pr_number|targets`) deduplicates duplicate webhook
  deliveries and HA failover retries.

## 4. Multi-backend routing

1. **GitHub Actions (`backend=github`):**
   - `repository_dispatch`: `POST /repos/{owner}/{repo}/dispatches` with `event_type = build_id` and
     `client_payload = manifest` (wire-compatible with `Eden-CI/Workflow`).
   - `workflow_dispatch`: `POST /repos/{owner}/{repo}/actions/workflows/{workflow}/dispatches` passing `payload_json`
     and top-level selector inputs (`build_id`, `source_repo`, `source_ref`, `targets`).
2. **Forgejo Actions (`backend=forgejo`, e.g. `git.scarletnx.dev`):**
   - `POST /api/v1/repos/{owner}/{repo}/actions/workflows/{workflow}/dispatches` with `Authorization: token <token>`
     and the same `inputs` shape.
3. **Self-hosted LAN runners (`backend=lan`):**
   - Maps targets to LAN hosts (`lan:local`, `lan:devola`, `lan:zero`, `lan:popola`) with a `lock_mode` (`build`,
     `gpu-shared`, `gpu-measure`) so runners acquire `tools/lock.sh` before compiling or testing and never collide with
     measurements or watched GPU sessions.

## 5. Integration into unified Go `wimsy-core`

`scarletnx/wimsy-core` already provides Active-Standby HA (`devola`/`zero`), SQLite persistence, GitHub + Forgejo
clients, Discord `/wimsy` slash commands, and HTTP MCP (`/mcp`). Integrating CI dispatch adds:

1. **Webhook ingress (`POST /webhooks/ci`):**
   - Verifies HMAC-SHA256 signatures (`X-Hub-Signature-256` for GitHub, `X-Forgejo-Signature` for Forgejo) using
     `crypto/hmac` + `subtle.ConstantTimeCompare`.
   - Checks `ci_jobs` by `idempotency_key` before dispatching so failover/retries never double-run builds.
2. **SQLite tables (replicated in HA `Snapshot`):**
   - `ci_pipelines(id, source_forge, source_repo, event_kind, backend, target_repo, workflow, default_targets, enabled)`
   - `ci_jobs(id, idempotency_key, pipeline_id, build_id, source_repo, ref, pr_number, backend, state, run_url, discord_channel_id, discord_message_id, created_at, updated_at)`
3. **Discord `/wimsy` commands & bindings (live-configurable, no restart):**
   - `/wimsy ci status [repo]` — show active and recent CI jobs + runner availability.
   - `/wimsy ci run <repo> [ref] [build_id] [targets] [backend]` — manually dispatch a build from Discord.
   - `/wimsy ci pipeline add|remove|list` — manage source -> target dispatch pipelines.
   - `/wimsy ci cancel <job_id>` — cancel an in-flight workflow or LAN job.
   - `/wimsy channel bind <channel> kind:ci_builds [repo]` — post and update live CI build cards (status, per-target
     outcomes, run link, release link) in the bound channel.
   - `/wimsy command set ci true|false` — enable/disable automatic and manual CI dispatch live.
4. **HTTP MCP tools (`POST /mcp`):**
   - `ci_dispatch(repo, ref, build_id?, targets?, backend?)` — trigger a configured pipeline.
   - `ci_jobs(repo?, limit?)` — list recent dispatched jobs and their outcomes.
   - `ci_pipelines()` — inspect configured dispatch rules.
5. **Commit status write-back:**
   - Every job posts `pending` on start and final `success`/`failure`/`error` (mapping `cancelled` -> `error` on
     Forgejo, `failure` on GitHub) plus `release` -> `success` when artifacts publish.

## 6. Reference implementation in this repository

- `tools/ci-dispatch.py` — standalone CLI implementing `normalize`, `dispatch`, `status`, and `matrix` with strict
  validation, retry/backoff, and zero external dependencies.
- `tools/test-ci-dispatch.sh` — offline deterministic gate test against a local mock forge on `127.0.0.1`.
- `ci/workflows/dispatch-build.yml` — reusable workflow template using `tools/ci-dispatch.py` safely.
- `ci/workflows/dispatch-config.example.json` — sample target/runner matrix for GitHub, Forgejo, and LAN runners.

## 7. Open questions for sign-off

1. **Primary dispatch backend for `xspe`:** should PR builds default to Forgejo Actions on `git.scarletnx.dev`
   (self-hosted runners on `zero`/`devola`/`popola`), GitHub Actions, or dual-dispatch (fast Linux/Android on LAN,
   Windows/macOS on GitHub)?
2. **Who may run `/wimsy ci run` in Discord:** admins only (`WIMSY_ADMIN_ROLE_IDS`, matching `/wimsy repo` and
   `/wimsy sync`), or a separate configurable CI role so trusted contributors/agents can trigger PR builds?
3. **Artifact hosting:** Forgejo Releases on `git.scarletnx.dev` alone, GitHub Releases, or Backblaze B2 mirror for
   nightlies/tags?
