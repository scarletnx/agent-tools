# The tools

Each tool's entry: its arguments, what it refuses, and its gate test. `--help` on each says the rest.

## Code and repo checks

- `tools/doc-index.py [--check] [--min N] FILE...` puts an `## Index` of a Markdown document's sections under its title
  (GitHub's anchors; a second run changes nothing). Gate test `tools/test-doc-index.sh`.
- `tools/dup-scan.py TREE [--min-share R] [--min-grams N] [--only PATH...]` scans `.lisp` files under `TREE/src`
  (excluding `gen/`) for near-duplicate 8-gram token runs across areas (leads to read, not verdicts). Gate test
  `tools/test-dup-scan.sh`.
- `tools/test-bots.sh` runs the unit test suites of every package in `bots/` (`aogo`, `asuto`, `gena`, `xuji`, `local`).

## Git and GitHub

- `tools/gh.sh [--env] [GH ARGS...]` runs `gh` with the active desktop session's D-Bus keyring when `plasmashell` runs,
  or falls back to a plain-token config (`GH_CONFIG_DIR=~/.config/gh-plain`) when headless; `--env` prints shell exports.
- `tools/ready-after-tests.sh PR TREE NAMES [--wait FILE PATTERN]... [--body FILE] [--repo OWNER/REPO]` waits for a
  build/test run to finish green and then marks a draft pull request Ready for review (for repos without GitHub CI).
  When it is not green it comments what failed, unless the comment names a game (a title ID may go out). Gate test
  `tools/test-ready-after-tests.sh`.

## The machine

- `tools/agent-board show [groups] [--geometry WxH+X+Y] | groups [--all] | who [TEXT] | prs | lines | note queued|open|done --id ID ... [--host H] |
  run --id ID ... -- CMD` (C11 over Xlib;
  `make -C tools` builds it, `NO_X11=1` without the window, as the CI does; the window's icon is
  `tools/icons/wimsy-aogo.svg`, CC-BY-NC-SA-4.0, drawn in when rsvg-convert, magick and xxd are on PATH) every
  agent's job in one small window, so the person at the machine can tell whose window is on their screen, what each
  job needs and which machines are busy. `show` is a plain Xlib window, in three groups (running,
  waiting to run, ran), each a table with a header row: Since (when it began), For (how long, ticking; in ran its whole
  length), Left (a countdown to its end at the latest, from the command's own `timeout N` or the first time in
  `--needs`/`BOARD_NEEDS`: `<=10 min`, `~90 s`, `up to 2 h`; in ran, when it ended), Priority (the lock's level), PID
  (the command's once it runs, else its runner's or lock.sh's), Host (`this PC`, or the other machine), Agent
  (`--owner` or `BOARD_OWNER`, else the start of the label when it is an agent's name, else the role of the team's agent
  it is tied to, below, else "an agent (no name)"),
  Needs in short words built from the lane and mode lock.sh status prints (GPU alone, GPU shared, measure CPUs, CPUs
  shared, build slot, build CPUs, :0, you play, and the `--needs` text), You (play it, hands off, leave open, or `-`
  with no window) and What last, never cut (lock.sh's own label, its command's words, shows as the whole command line
  from /proc). Not read as limits: a `--timeout` option (ctest's is per test) and `--frames` (no fixed rate: a PS3
  game's `--frames 3000` ran 68 s deterministic).
  A clock at the top and every time tick each second on their own timer, to the second, so a moment on the screen can
  be named ("at 1m32s it entered the game") and found in the run's log: the machine's local time (the system clock
  through localtime), the one the board lines, lock.sh status and the runners' logs (`date '+%T'`) use. A board run's
  For counts from its open line, written just before the command starts: on one PS3 run, open to done was 155.58 s
  against the kit's own 154.53 s of real time (its clock starts after its image loads). A lock job runs once
  `lock.sh status` says its command runs; holding its locks before that is waiting.
  The board file is read every 3 s; `lock.sh status` only when machine-lock's records change (its `who`, `prio` and
  `slots` folders) and at least every 60 s: its run every 3 s cost the window 3.6% of a core (108 ticks in 30 s,
  children included). The other machines, `AGENT_BOARD_HOSTS` (default devola popola zero), every 60 s by their `ps`
  over ssh (read only, BatchMode, 5 s to connect, one connection kept between polls): a process of one of our trees
  (`/aogo-`) with no parent of one is a job, unless a run noted there with `--host` and its `--pid` covers it; a
  machine that answers nothing is said under the tables. Its rows are the runs runners note on the board
  (`$XDG_STATE_HOME/agent-board/board.jsonl`, `AGENT_BOARD_FILE`) and every holder and waiter of `lock.sh status`,
  joined by label. `lines` prints the same tables. Gate test `tools/test-agent-board.sh`.
  - **Who is who:** the team is a table in a Markdown file that its agents keep by hand, one row each, with the columns
    `Group`, `Role` (`LEADER, ...` leads the group), `Id`, `Works on`, one whose name ends in `files`, and `Label` (may
    be missing). A row with no group is of the one above it; one that does not parse is named with its line. The file is
    `--team FILE`, `AGENT_BOARD_TEAM`, else `team.md` beside the board file (a link to it does).
  - `who [TEXT]` prints one line an agent: id, group, state, role, work, files. TEXT is any text of the row; one with a
    `/` or a `.` is a file too, and a folder above it, a glob, `a{b,c}` or its bare name in the files column has it
    (`agent-board who src/rec/gen.lisp`). Exit 1 when nobody has it, 2 with no team file. The state is not what the agent
    says: its session log (`agent-ID.jsonl` under `AGENT_BOARD_SESSIONS`, else `sessions` beside the board file, else
    `$CLAUDE_CONFIG_DIR/projects`) grew in the last 5 min (`works`), or how long ago (`quiet 41m`, `gone 14h00m` past
    12 h, `-` with no log). The id `main` is the session that started the others, and has its own log beside theirs. A log does not grow while its agent waits in one long command, so `waits 6m` over a job in
    the line is an agent that waits for that job, not an idle one; idle is `quiet`.
  - `groups`, and in the window `show groups` or the key `a`: each group with its counts, its leader first, each agent with
    its state and work, and under it its running and waiting jobs with their place in the lock's line (`waits` in place of
    `quiet` for one with a job). A job is the agent's whose id is its `AGENT_ID` (in the environment of `lock.sh`, `note`
    or `run`), else the one whose `Label` name (several, parted by commas) begins its label or owner, the longest name
    first; two agents with the same name, or none: it stands under `NOBODY'S`. A group with nobody at work and no job
    is idle and one line; `--all`, or the key `r`, opens it. In the window a click on an agent or on its job shows that
    agent's lines whole, with its files and id (a second click ends it); `n` and `p` go to the next and the one before.
    A device with a line of its own in `lock.sh status` (`Device NAME: STATE`, then the lines of any other lock) has one
    line above the groups: who holds it, who waits for it, or its state (`free`, `not reachable`).
  - **Pull requests:** `groups` and the window put the state after each `#N` of `Works on`, and of the files in the lines
    of the agent that is selected: `#12[draft]`, `[ready]`, `[ready, red]` (its checks failed), `[merged]`, `[closed]`,
    `[issue]`, `[?]` (GitHub knows none, or it was not asked for this one yet). The repositories are `AGENT_BOARD_REPOS`,
    else the file `repos` beside the board file, `OWNER/NAME` each; with neither nothing is asked. A bare number is the
    first one's; a repository's name in the text (`tools #12`) holds for the numbers after it. `agent-board prs` asks for
    all of them in one question through `gh.sh` (`AGENT_BOARD_GH`); the window and `groups` start it in the background
    when the last one is 5 min old, whoever asked, and wait for nothing. The answer's age stands above the groups; with
    no answer, or one older than 11 min, it says `state unknown` and shows none.
- `tools/lock.py` (unified cross-platform Python entrypoint; `tools/lock.sh` remains backward-compatible and transparently delegates offload-safe `lock.sh build` commands to `lock.py`'s smart LAN auto-spill router — opt out with `LOCK_LOCAL=1`, `LOCK_NO_AUTO_SPILL=1`, `LOCK_REMOTE=local`, `--local`, or `XSPE_ACCEPT=ON` — in addition to delegating non-Linux OSes, `LOCK_ENGINE=python`, `play`, `route`, `--host`, `--remote`, `--spillover`, and `shared-test.py` subcommands):
  - **Default smart auto-placement, remote busy awareness & automatic pull-back (`LOCK_REMOTE_PULLBACK_AFTER`, default `120` s, `0` off)**: probes `local` + LAN hosts (`devola`, `popola`, `zero`, plus `poco` for pure-Lisp `ctil --eval`) in parallel over multiplexed SSH `ControlMaster` (~30–150 ms live real-time load), checks both remote `offload.lock` and local `$CLAUDE_LOCK_DIR/remote-active/<host>` leases (penalizing any already-busy remote host to `score = 0.0` so fast jobs spread across free hosts instead of piling behind a long remote sweep), scores free compute (`max(0, cap - load1) * speed`; `local` drops to `0` when blocked by a measure, watched game, full/queued slots, or saturated CPU gate), gracefully falls back to local on remote infrastructure failure (`rc` 3/127/255), and automatically pulls an auto-spilled remote run back to `local` (cleanly terminating the remote process group) if it runs past `LOCK_REMOTE_PULLBACK_AFTER` and the main PC becomes free/faster. Local-only commands (`XSPE_ACCEPT=ON`, `/tmp/` or `.gemini/` scratch paths, `adb`, `perf`, `DISPLAY=`, standalone local artifact builds) stay local automatically. Pin explicitly with `--local` (`LOCK_LOCAL=1`), `--host HOST`, or `--remote[=HOST]`; inspect live decisions with `lock.py route [CMD...]`; `requeue` accepts either a label substring or a numeric lock/command PID directly.
  - **Automatic measure-starvation / underutilized-holder requeue (`LOCK_MEASURE_REQUEUE_AFTER`, default `90` s, `0` off; `LOCK_MEASURE_REQUEUE_QUEUE`, default `2`; `LOCK_MEASURE_REQUEUE_UTIL`, default `60`%; `LOCK_PATIENCE`, default `5` min)**: in both `lock.sh` and `lock.py`, when an exclusive `measure` / `gpu-measure` waits past `LOCK_MEASURE_REQUEUE_AFTER` behind shared build holders AND either `>= LOCK_MEASURE_REQUEUE_QUEUE` builds yield behind it OR total CPUs busy stay under `LOCK_MEASURE_REQUEUE_UTIL%` of `NCPU`, eligible shared holders (never `urgent`, watched game, or one already requeued twice) are automatically requeued so the measurement finishes fast and unblocks the queue while caches keep completed work; if still kept out by un-preemptible holders past `LOCK_PATIENCE` (default 5 min), the waiting measurement defers so queued builds proceed.
  - **Smart measurement planner & runner (`lock.py measure [OPTS] CMD...` / `lock.py measure-plan [OPTS] [CMD...]`):** automatically chooses where to run (`--host auto|local|devola|popola|zero|poco`, keeping GPU/X11/`perf`/`adb`/scratch/local-binary benchmarks strictly local while routing portable workloads when local is blocked/busy), fans out across distinct available architectures/OSes (`--multi` / `--hosts auto|all|h1,h2,...`), computes run count (`--runs auto|N`, default `3`; exports `LOCK_MEASURE_RUNS` to child scripts and substitutes `{runs}`), and supports `--repeat` (back-to-back runs inside one exclusive lock with median/min/max/CV% summary), `--adaptive` (up to `--max-runs 5` only for fast `<10s` noisy `CV>5%` runs, strictly capped at `3` for `>=30s` or stable runs), `--budget-sec`, `--plan-only`/`--dry-run`, and `--json`. `lock.sh measure` exports `LOCK_MEASURE_RUNS=3` by default and delegates the new measure flags transparently to `lock.py`.
  - Local machine lock modes on Linux, FreeBSD (`devola`), macOS, and Windows (`fcntl.flock` + `FD_CLOEXEC` on POSIX, `LockFileEx` on Windows; `--portable` / `LOCK_ENGINE=python` forces the pure-Python engine on Linux, where `status` runs ~16x faster without `cpu_busy` sleep/awk forks; default Linux mode preserves 100% of `lock.sh`'s `/proc/locks` + PSI stall watch + `taskset` CPU-split + `rerun`/`requeue` engine): `build`, `measure`, `gpu`, `play` (watched-game alias for `gpu`), `gpu-shared`, `gpu-measure`, `status`, `line`, `watch`, `busy`, `wait-free`, `notice`, `slots`, `hold --pid`.
  - Unified LAN offload & cache dispatch via `shared-test.py`: `lock.py test ...`, `lock.py remote ...`, `lock.py cache-server ...`, `lock.py cache-sync ...`, `lock.py poco-ctil ...`. Gate tests `tools/test-lock.sh` (all 87 Linux cases) and `tools/test-lock-py.sh` (cross-platform + smart auto-route/spillover cases).
  - **Zero-trust pull-only swarm worker (`lock.py join`) & task board (`tools/swarm_board.py`, shared wire protocol `tools/swarm_proto.py`):**
    - `lock.py join --probe [--json | --sign --key K | --register --board URL --key K] [--work-dir D] [--build B | --no-bench] [--allow-gpu VENDOR:DEVICE,...]` auto-discovers OS, CPU, ISA extensions (`avx2`, `avx512*`, `neon`, ...), physical cores & logical threads, RAM (FreeBSD `kstat.zfs.misc.arcstats` AND Linux OpenZFS `/proc/spl/kstat/zfs/arcstats` reclaimable ARC-aware), swap, free disk under `--work-dir`, PCI display devices (`vendor:device` via Linux sysfs or FreeBSD `pciconf -l` without opening `/dev/dri` or Vulkan), and optional speed benchmark timings via `ctest` + `shared-test.py`. GPU/Vulkan is disabled by default (`allow_gpu: []`: never opens DRM/Vulkan and forces `-DXSPE_CTIL_GPU_BACKENDS=none` + `XSPE_CTIL_GPU_BACKENDS=none`).
    - `lock.py join --setup` creates a local `0600` Ed25519 worker keypair (never leaves the machine; refuses to overwrite). `lock.py join --once`, `--dry-run`, `--stop` (graceful after current task), `--stop --now` (`SIGTERM` to worker + active child process group), `--status --board URL` (prints machines, jobs, and disputes), `--sign-job`, and `--sign-admin`. Optional `config.json` key `"run_as": ["/path/to/lock.sh", "build"]` prepends a same-filesystem resource wrapper argv prefix (e.g. `lock.sh build`, `cpuset`, `nice`, `rctl`; list of strings, no shell) to build/test commands so shared hosts cooperate cleanly with local measurements; it stays outside the wall, and the wall is what it starts. `"wall_ro": ["/opt/llvm"]` shows a task one more folder, read-only (a compiler of your own), and `"owner_signers"` names the file with the board owner's key (default: beside `allowed_signers`). Plain `http://` board URLs are refused except on loopback (`127.0.0.1`, `localhost`, `::1`); default timeouts are `1800 s` per test and `7200 s` per task; failed result POSTs persist under `<state_dir>/pending-results/` and retry automatically on subsequent polls.
    - `tools/swarm_board.py --db PATH --owners-signers FILE (--trust-proxy-header NAME | --no-proxy) [--bind 127.0.0.1] [--port 8787]` runs the stdlib HTTP + SQLite (`WAL`) task board. It does not start without one of those two: behind a tunnel every request comes from one address, and its limits by address then count everybody as one, so it must know which header has the real one. Its log says at the first request whether the header was there. It listens on `127.0.0.1` only and looks at what it got: in a FreeBSD jail without a loopback address of its own the system gives another, and the board does not start (`ip4.addr="lo0|127.0.0.2/32,..."` or `vnet` gives it one). Verifies all 7 OpenSSH `ssh-keygen -Y` namespaces (`xspe-swarm-{join,admin,revoked,job,claim,ping,result}`; lines of the `--owners-signers` file that carry `namespaces=` need `"xspe-swarm-admin,xspe-swarm-revoked"`) with `msg_id = sha256(payload)` + 128-bit `nonce` replay rejection, `+/-300 s` clock-skew diagnostics (`board_ts`, `msg_ts`, `delta_s`), per-key/per-IP rate limits, 60 s requester-owner claim priority, randomized lease pings (`3` missed intervals -> requeue; `2` returns -> `flagged`), self-measured median `speed`, blind dual-run cross-checking across owners (while a second answer is awaited the board shows nobody the first, nor that there is one; `--audit-rate` is the part of the tasks that this is done for, a task for one named worker never; when no other owner's machine took the second answer for 10 minutes another one of the same owner may, and the task and its results then say `verified_same_owner` and that no other owner has confirmed it; ISA-aware `isa_divergence`, else a third machine breaks the tie: two machines of two owners outvote the other, which is warned and the second time suspended, and two of one owner outvote nobody, so the task stays `disputed` for a person; a test that failed or timed out on one side only is never `verified`), and known-answer canaries. Keys that wait for an approval are limited (50 at once, and by address, where an IPv6 /64 counts as one) and go after 72 h; what one of them signs, but for its own join, costs the board no `ssh-keygen`. An approved key and an owner's are never held by the limits of an address. Two answers are compared by the instruction sets that the machines had when their keys were approved; a result says nothing of them, and a machine that says others later waits for a new approval. The public status names approved machines with no time finer than an hour, no CPU model, no owner, and not which are busy (that would say who has an audited task); the whole of it is `swarm_board.py --db PATH --status`, on the board's machine. `GET/POST /api/v1/revoked` serves the list of revoked keys that the owner signed.
    - **What a result is worth:** a result is a NOTICE, and decides nothing of `main`, until two machines of two different owners say the same and their signatures were checked against a list of your own. The board's word (`verified`) is not enough, for who breaks into the board can write it. `lock.py join --check-results SHA --board URL --workers FILE` does that check: it takes the signed texts of the commit's tasks and results from the board, checks each against FILE (a line `NAME OWNER ssh-ed25519 KEY` for each machine that you approved; `--sign-admin --action approve --workers FILE` adds it) and against the owner's signed list of revoked keys, prints `CHECKED pass` or `NOTICE` and why, and ends with 0 only when every task of the commit is checked and passed. It says how many tasks the board has of the commit and how many it judged, and decides nothing when one is missing (the board sends the 50 newest). That number is the board's own word: one that hides a failed task can also count one less, so read the list that is printed against the tasks that you asked for. Without a signed list of revoked keys on the board it counts nothing. For what shall decide, run the board with `--audit-rate 1.0`: only tasks that are audited are given to a second owner. The signed texts are public for who knows the commit's SHA, and so is the second at which they were signed.
    - **Turning it on**, in this order:
      1. The board starts with `--trust-proxy-header` and the header that the tunnel really writes, never with `--no-proxy` behind one. The name is seen, not assumed: before the board is on, a listener in its place that prints the headers of one request of yours shows it, also when that request brings a false one of the same name.
      2. What decides anything of `main` is a task that machines of two owners agree on, read by `--check-results`: never `verified_same_owner`, never `unverified`, and not the board's own word.
      3. The first worker is one Linux machine, with somebody who watches it. FreeBSD comes after that.
      4. What `swarm-join.sh --start` tells who lends a machine (what a commit can learn of it, and who sees its address) stays as it is.
    - **Whose tasks:** pull-only (no inbound port, no SSH, no GitHub PAT). A worker checks each raw signed `JOB` blob itself against its own read-only `allowed_signers` (each line with `namespaces="xspe-swarm-job"`), so a board that was broken into cannot forge a task, and against the list of revoked keys: one list, whole, signed by the board's owner (`owner_signers`, `namespaces="xspe-swarm-revoked"`), asked for before each claim. The worker keeps the newest it has seen, takes no older one, and takes no task while the board does not answer that question. It cannot know of a newer list that the board holds back, and a worker that has never seen one believes a board that says there is none. `lock.py join --sign-admin --action revoke --board URL` renews that list by itself. A revocation stops the next task, not the one that runs. Only commits of the official `refs/heads/*` are taken (`git merge-base --is-ancestor`, never forks or `refs/pull/*`). A task names its tests, or patterns with `*`, `?` and `[...]` (`'*gte*,ps1_*'`), never a regular expression: a slow one would hold the board and every worker. The protocol is version 2: the board refuses a worker of before the wall and tells it what to run.
    - **The wall (`tools/swarm_wall.py`):** the configure, the build, the tests and everything else that runs a commit's code runs inside it, or the task is refused: at its start the worker proves the wall from inside, and without one it does not start. On Linux it is bubblewrap, without root; on FreeBSD one jail, made by `swarm-join.sh --start` (root) and entered through an inherited pipe (the worker stays a plain user; the process that waits in the jail is the jail's own root, so that no task can end it or outlive its step). Inside there is no network at all, no process but the task's, a new `/tmp` and home for each step, the system's programs and headers (`/usr/local/etc`, `/var`, `/home`, `/root`, `/etc` but for a few files: not there), the checkout read-only, one folder to write in, and no device but null, zero, random, tty and the card that `--allow-gpu` names. The worker's key, state and logs are not there. What is left running at a step's end is killed. The language is `C.UTF-8` and the time UTC; the machine's time zone, its disks, its boot id and, on Linux, `/usr/local` are not shown (`/usr/local` is when a tool that tasks need is there).
      Ubuntu 24.04 and later forbid bubblewrap to ordinary users (AppArmor): the worker then refuses to start and says how to allow it.
    - **What a task may take, by the kernel:** memory, all but `ram_reserve_gb` and never less than half (Linux: the cgroup `xspe-swarm`, with no swap; FreeBSD: `rctl`, which needs `kern.racct.enable=1` in `/boot/loader.conf`), and disk, the filesystem of `--disk-gb` that the worker's home is. `swarm-join.sh` makes both as root. Without them the worker does not start and says what is missing. A task that the kernel stopped for its memory is `aborted_low_ram`, which says nothing of the commit.
    - **Commits stay apart:** each commit of a branch starts from a copy of `main`'s caches, `ccache` too, and of its build of that kit (machine and mode). What its tasks leave is there for more tasks of that same commit and kit, and goes before any other's, also a later commit's of the same branch: an earlier one could otherwise put its own library or object in the later one's result. What `main`'s tasks left is parked where no task sees it, and comes back as it was. Where the copy does not fit, the task is refused with what it takes and what is free; it never starts without it. Links in a checkout are written as plain files (`core.symlinks=false`).
      This costs time, and that is no defect. One small task (15 tests of `ps1`/`hle`, a commit that changes comments; one run of each, processor time of all steps): 126 s with what the commit before it left, 146 s from the copy (+16 %), 185 s from a copy of the caches without the build, 770 s from nothing. So a branch that changes `ctil` or the core pays for what it changed again with each commit, up to nearly the 770 s. The copy itself, 5.3 GB in 160000 files: 12 s and 0.1 GB on XFS, where it is a clone, and 3 to 4.5 minutes and as much disk again on ext4. So `swarm-join.sh` makes XFS where `mkfs.xfs` is (xfsprogs) and ext4 where not, and `--start` says which one it is and what the copy costs there.
    - **What a configure downloads (`tools/swarm_deps.py`)** comes from outside the wall, before it: the files that the commit's `cpmfile.json` names with their SHA-512, and the plan sets by the SHA-256 in their index, only over https, only from public addresses (also behind NAT64), each up to a size, all together up to `download_cap_gb` (4), and until the task's time is over or the worker stops. Only the servers in the `cpmfile.json` of `main` are asked: a branch that needs another one waits until `main` has it. Such a server may send a file on to any place when `main` names the same file, and otherwise only to a server of that list or a neighbour of one: a branch that adds a file whose server sends it on to a mirror fails at its configure until `main` names it. (GitHub's release files pass, for `main` names `raw.githubusercontent.com` too.) The configure then reads them as files; one that wants something without a sum fails, and says what.
    - **Limits:** `>= 8 GB` RAM reserve (scaled on <16 GB machines with swap), measured peak-RSS learning, a look each second that ends the task below 4 GB of free memory or 1 GB of disk, per-cache caps (`CCACHE_MAXSIZE`, `xspe-search`, `xspe-ctil`) with disk LRU, `nice 20`, `1800 s` per test, `7200 s` per task, pings every 15 to 120 s whatever the board asks, a task's signature valid for 4 h (`--ttl-sec`). Every excluded or unregistered test is reported as `notrun` with its reason (never `status=pass` with one of them, truncated, or with 0 tests). Results are scrubbed of paths, host and user names, addresses, URLs, backticks and mentions, and one that still has any is not sent: the board hears `runner_failed`, and the same task is not asked for again.
    - **It refuses to start** as root, if `agent-tools`, `allowed_signers`, `owner_signers` or `config.json` is a symlink, writable, or owned by the worker's user (every folder above them too, up to `/`), or if the private key is not `0600`/`0400`.
    - **What a commit learns of the machine:** its processor, its memory's size, the kernel's version and the names and places of its mounts (`/proc/self/mountinfo` cannot be hidden), and it can write those into its output. The address of the machine is seen by the servers that `main` downloads from, as with any build; whoever pushes a commit and controls a file there can learn it. `--start` says so.
    - **What is left:** a signed commit's code runs on the machine's CPU and kernel (and card, where one is allowed), so a hole in those is a way out; and the results of a commit are what its own tests say. Gate tests `tools/test-lock-join.sh`, `tools/test-swarm-board-guard.sh`, `tools/test-swarm-deps.sh`, `tools/test-swarm-wall.sh` (Linux; on FreeBSD with `--jail`, as root, where no worker is), `tools/test-swarm-limits.sh` (the filesystem and the cgroup, as root: CI runs it with sudo) and `tools/test-swarm-worker.sh` (a real board, a worker and commits that try what they should not); those that run tasks need bubblewrap on Linux.
- `tools/swarm-join.sh --name NAME --owner OWNER [OPTIONS] | --start | --stop [--now] | --remove | --ask --name OWNER` makes
  a FreeBSD or Linux machine a worker of the swarm (`lock.py join`, above) with one command:

  ```sh
  git clone https://github.com/scarletnx/agent-tools && cd agent-tools
  sh tools/swarm-join.sh --name NAME --owner OWNER --dry-run    # says what it would do; then as root without --dry-run
  sh /var/lib/xspe-swarm/tools/swarm-join.sh --start            # as root, once its key is approved (FreeBSD: /var/db)
  ```

  It installs nothing (what is missing is listed with the system's own command), starts nothing by itself, also not at
  boot, and prints the fingerprint of the key to send to whoever approves it. `--disk-gb N` (60) is the size of the
  filesystem that it makes for the worker, in the file `home.img`; mount one of your own on `DIR/home` before (a
  partition, or a dataset with a quota) and it takes that. On FreeBSD a ZFS dataset with a quota is worth it: the copy that each commit of a branch starts from is a clone there (FreeBSD 15; 1.3 GB in 40000 files: 2 s, against 23 s on the image, which is UFS), though the quota counts it whole. `--allow-gpu VENDOR:DEVICE` (or `VENDOR`,
  when one card has it) gives the worker that card's render node alone; without it, no card. `--asker FILE.pub` lets
  your own key give this machine tasks, beside those of `tools/swarm-askers`; `--asker NAME=FILE.pub` the same for
  somebody else's, and `--asker NAME=none` takes it out again; `--ask --name OWNER`, without root, makes
  such a key (the same name as `--owner`). At a terminal it asks for a passphrase, which may be empty; with
  `--no-passphrase`, or without a terminal, the key has none, and it says so. A key with one signs at a terminal or by an
  ssh-agent. `tools/swarm-owner` has the key of the board's owner, for the list of
  revoked keys alone; another `--board` needs `--board-owner FILE.pub`. Linux needs bubblewrap, e2fsprogs and cgroups of
  version 2; on FreeBSD `--start` makes the jail where the tasks run and `--stop` takes it away. Run again, it renews the scripts and keeps the key
  (a machine set up before the wall came needs that once). `--remove` takes back all that it made, and nothing else. The worker's user gets a number that no account and no running jail or container has, for to the system the same
  number is the same user. Gate test `tools/test-swarm-join.sh` (Linux, in a room of its own; FreeBSD's side is tried by hand).
- `tools/lock.sh build|measure|gpu|gpu-shared|gpu-measure CMD...` runs CMD under the machine's locks, so builds, timed
  runs and GPU runs share one machine without landing in each other's numbers: builds share a lane (at most
  `LOCK_BUILD_SLOTS` at once, at nice 19 whatever the caller's), a measurement takes the CPUs exclusive (no CPU split
  by default: only `LOCK_MEASURE_CPUS` and `LOCK_BUILD_CPUS`, or `LOCK_SPLIT=topology`, pin builds and measurements to
  CPUs of their own), drains the builds' lane and
  then waits for the load to fall `LOCK_LOAD_WAIT` minutes at most (2 by default) before it gives the locks back and asks
  again, a game takes the GPU exclusive, and tests that
  time nothing share the GPU (`gpu-shared`). A build, a `gpu-shared` test and a measurement get their job count in
  `LOCK_JOBS`, `CMAKE_BUILD_PARALLEL_LEVEL`, `CTEST_PARALLEL_LEVEL` and `MAKEFLAGS=-jN` as the command starts, so the
  caller passes no `-j`: the CPUs less what is in use (the running requests' jobs or `LOCK_CPUS`, or `procs_running`,
  the larger), never under an even share with the running requests; a measurement gets its CPUs. One of them the
  caller set wins, said in one line with the computed count. With `LOCK_JOBSERVER=1` (`/dev/steve`, from Gentoo's
  `dev-build/steve`; or a path; 0 none) or the same value in the lock folder's file `jobserver`, for every request at
  once (a 0 there is off for everybody), a build's and a `gpu-shared` test's jobs are tokens of that GNU make jobserver, taken as each job starts, in place
  of a count: `MAKEFLAGS=--jobserver-auth=fifo:PATH` for make, ninja (1.13), ctest (3.29) and cargo,
  `CTEST_PARALLEL_LEVEL` = the CPUs, and no `CMAKE_BUILD_PARALLEL_LEVEL`. It says in one line why a request gets the count
  after all: no jobserver there, one that does not open, the caller's own `-j`, a rerun after a stall, an xspe
  `run-tests.py` from before #4353, and, with the file alone, a command that does not show what it runs (all but cmake,
  ninja, ctest, make, cargo and a `run-tests.py`): `LOCK_JOBSERVER=1` on the request vouches for a script. Each stop for a stall is a line in the lock folder's `stalls`. While the machine stalls for `LOCK_STALL_FOR` seconds (15;
  `procs_running` past 2 x the CPUs, cpu pressure some avg10 >= 90%, or memory pressure full avg10 >= 10%), the newest
  build or test still in its first `LOCK_STALL_WINDOW` minutes (3; 0 off) whose jobs lock.sh gave stops, says so in its
  output, and goes back to the queue to run again with half its jobs; one stop per `LOCK_STALL_FOR`, never a run past
  its window, a measurement or a timed GPU run. A build takes a free slot while the threads running and its `LOCK_CPUS`
  stay within `LOCK_RUNNABLE_MAX` (1.5 x the CPUs; 0 off). A thread niced above the build counts for what it takes from
  it (1.25 to the minus levels between: 0.33 at 5 more). They are counted by `ps`, one look for all in 2 s, since
  `procs_running` holds sleepers too since Linux 6.12. An urgent one that has been first in line for
  `LOCK_URGENT_AFTER` minutes (2; 0 off) starts within `LOCK_URGENT_RUNNABLE_MAX` (twice that), so work beside the line cannot
  hold it for hours with a slot free; `status` says both limits. Who goes first in the slots' line, of builds and tests:
  `LOCK_KIND=infra` (what makes builds or tests faster for everybody; only for the `AGENT_ID`s that the file `infra` in the
  lock folder lists, one a line), then the urgent ones, the oldest first, and one that has waited `LOCK_URGENT_AGE`
  minutes (45; 0 off) is urgent whatever it asked. With every slot held, an infra request or one that has waited
  `LOCK_REQUEUE_AGE` minutes (90; 0 off) sends the youngest low or medium holder back to the line, one a minute at most:
  never one that has run `LOCK_REQUEUE_RUN` minutes (5), one sent back twice, or one that had waited until it aged. Both
  say it in their output. A request that asked for urgent and has no slot for `LOCK_PREEMPT_AFTER` minutes (5; 0 off)
  sends one back whatever its level and however long it ran; one that is urgent by `speedup` alone keeps to the limits
  above. A game and a measurement take no part in
  this. A TERM or HUP to the `lock.sh` of a build ends the build's command and all it started, and only then is the slot
  free (a KILL leaves no time for that). "All it started" goes by a mark that the command's processes inherit,
  `LOCK_RUN_MARK`, and not by their parent alone: one that was detached (`setsid`, `nohup`, a shell that ended) is
  stopped too, here and by a requeue, a rerun or a preemption. What a run leaves running when it ends by itself is named
  in its output and may stay; the next `measure` or `gpu-measure` stops it as it gets the machine, and says so, but for
  one with a terminal, which it only names. A process that a run did not start is never touched; a server meant to stay
  through measurements starts with `env -u LOCK_RUN_MARK`. A `device` or `device-shared` run gives no mark: the adb server
  that it may start is everybody's. `lock.py`'s Python engine (FreeBSD, macOS, Windows) has no
  mark yet. `LOCK_PRIORITY` (urgent, high, medium, low) orders who waits;
  `lock.sh status`, `line` and `watch` show who holds and waits, every time to the second, and under a holder whether
  its command runs yet ("its command runs since 17:40:41 (2 min), pid N"). The locks are flock on files under `CLAUDE_LOCK_DIR`
  (`~/.local/state/claude-locks` by default), keyed by the superblock's device as /proc/locks names it (findmnt, from
  util-linux): a run that dies lets go of them as its descriptors close, and TERM, INT and HUP to lock.sh go on to the
  command. No build starts
  while a GPU run labelled `$LOCK_WATCHED...` ("a person watches" by default) holds or waits.
  `lock.sh device NAME CMD...` runs CMD with a device alone (a phone, a console), `device-shared` with others that share
  it (tests on its CPUs): one that wants it alone waits until the shared ones end what they run, and nobody new gets in
  while it waits, so no work is cut. The names are lines `NAME shared|alone [words]` of the file `devices` in the lock
  folder (`alone`: never shared). `status` has a section for each, `lock.sh devices` one line each for scripts, and
  `lock.sh devices NAME TEXT` says a state of it for two minutes ("battery low"). lock.py's own engine has no devices.
  Gate test `tools/test-lock.sh` (about 13 s, private lock folders).
- `tools/presence.sh status | set present|away [HOURS] | clear` says whether someone is at this machine: `present`,
  `away` or `unknown`, then one line of evidence each with its value, then what follows (`display:` the person's display
  while they are here, else `xvfb`; `long suites:` yes or no). It reads, without root and each under a timeout, the
  desktop session's idle time (input in the last 5 min is present, none for 20 min is away; a Wayland session such as
  KWin's does not give it, and the line says "not available"), its lock and type (`loginctl`), the monitor and outputs
  (`xset` and `xrandr`, or in a Wayland session the DRM connectors in `/sys/class/drm`), and the games and emulators
  running on the person's display; an agent's own app on that display is set apart, since an SDL app resets the idle
  clock every 30 s. The person's word (`set present|away`, for HOURS, by default 2 for present and 12 for away) wins
  over the signals until it ends; it lives in `PRESENCE_STATE_DIR/state` (`~/.local/state/presence` by default). Gate
  test `tools/test-presence.sh` (a fake /proc, /sys and clock: `PRESENCE_PROC`, `PRESENCE_SYS`, `PRESENCE_NOW`).
- `tools/shared-test.py SHA [NAME... | --tests-from-file F | -R RE | --range A..B] [--hosts NAME,NAME...]
  [--machine M] [--dry-run] [--timeout S] [--no-wait] [--accept | --accept-into DIR]` one queue of xspe tests at one commit, run on every machine at once (this
  one included). The selection is resolved here, in this machine's tree configured at SHA (xspe's
  `tools/ci/affected-tests.py` for `--range`, `ctest --show-only=json-v1` for the rest). A unit is a test, or a
  fixture's setup with every selected test that requires it (never split across machines; xspe's `GATE_FIXTURES` group
  nothing); its weight is the median of its tests' past seconds (the local trees' `CTestCostData.txt` and earlier
  reports, scaled by each host's `speed`), else `--default-weight`. SHA goes from this machine's clone to each host's by ssh
  (`git push` to `refs/shared-test/slot-K`), so it need not be on GitHub; each host checks it out, configures its own tree with its own caches, and lists the tests it registers there: a
  unit runs only where all its tests are registered (AVX-512 tests are not, on a CPU without it), where its heaviest
  test stays under 0.8 x `--timeout` at that host's speed, and, with a `RUN_SERIAL` test (GPU, audio, a window), only
  on a host with `"gpu": true`. Then each host pulls: when it has room (its CPUs, at most `cap`, less the busy ones from
  the 1-minute load and the processes running; here `lock.sh line`: a free build slot and nobody waiting) it
  takes the heaviest unit it can run (a slower host leaves one that would outlast the queue and take it twice as long as
  elsewhere), then lighter ones of the same kind up to about one lane each, and runs them in one
  `tools/ci/run-tests.py --build B NAME...`: here under `lock.sh build` (`gpu-shared` for `RUN_SERIAL` units) with no
  `-j`, elsewhere at the host's `nice`, `-j` its room, pinned with `taskset` when the host has a `pin`. While others wait for a build slot here, this machine takes only what no
  other host of the run can (the GPU's tests, a run on it alone), all at once, and waits its turn in `lock.sh`'s line; the
  run keeps its slot meanwhile. A host that
  cannot be reached, cannot prepare, or fails two batches is reported and its units go back to the queue (three
  returns and a unit is reported not run). `--dry-run` prepares this machine's tree only, reads each other tree when it
  is already at SHA (else assumes it registers what this one does) and prints the units, weights and the expected
  assignment. Each run writes `ARCHIVE/<date>/<time>-<sha>/` (`plan.txt`, `report.txt`, `report.tsv`,
  `junit/<host>/b<N>/`, `logs/`); the report gives each test's status (pass, fail, timeout, skipped, notrun), host
  and seconds, and the head of each failure's output. Several runs go at once, one a slot (the hosts file's
  `slots`, default 3): slot K has its own checkout and build tree on every host (`src` and `build` with `{slot}`
  replaced by K; with no `{slot}`, as configured for slot 1 and with `-sK` appended for the others) and keeps the
  shared caches; it is held with a flock on `ARCHIVE/.lock` (slot 1, the lock of the one-run versions) or
  `ARCHIVE/.lock-K`, and a run takes a slot whose checkout here is already at SHA first. With every slot taken a run
  waits in line (`ARCHIVE/.queue/`, first come first served), saying who holds each slot (pid, `LOCK_LABEL`, folder,
  commit, selection) and since when; `--no-wait` refuses instead. A host's `cap` is shared by the slots: each run
  keeps the lanes its batches hold on each host in `ARCHIVE/.slot-K.json`, and a host's room is its CPUs less the
  busy ones or the lanes the other runs hold there, whichever is more. A slot's tree is the tool's own: what is not its commit's there (a stopped run's checkout, a golden, an edit)
  is thrown away as the next run prepares it, each file named in `HOST-prepare.log` with the blob that keeps its content; a
  tree on a branch is refused. A host that was lost is on the report's first line. A run whose hosts could all not prepare
  a slot takes another, once. `--accept` (or `--accept-into DIR`) runs on this machine only, passes `--accept` to `run-tests.py`, copies the
  goldens each batch changed in the slot's checkout into the caller's tree (DIR, else the git tree of the current
  folder; it must be at SHA) and puts the checkout back. SIGTERM (`timeout`, `kill`) stops a run as Ctrl-C does. The
  hosts file (`--hosts-file`, `SHARED_TEST_HOSTS`, else `$XDG_CONFIG_HOME/shared-test/hosts.json`) holds `archive`,
  `slots`, `cost_data` (globs) and each host's `ssh` (none for this machine), `repo`, `src`, `build` (`{machine}` is
  `--machine`; with `{src}`, as in `{src}/build-{machine}`, it lies in the slot's checkout, where ccache gives it what another
  slot's tree compiled; xspe's `.gitignore` has `build-*/`, and another name there would be cleared away), `build_kept` (where
  build trees lay before: one that a slot has there stays in use), `configure` (cmake `-D` arguments: compiler, `XSPE_CTIL_WORKERS`, the shared caches), `cap`,
  `speed`, `nice`, `pin`, `gpu`, `mem_gb`, `lock` and `asked` (`true`: only a run that names the host in `--hosts` goes there, and one without `--hosts` says in its first line that it left it out); `kit_mem_gb` says for a `--machine` what one compile of its kit takes,
  and neither a test whose command names the kit nor `build --target kit` goes to a machine with less than twice that; `tools/shared-test.hosts.example.json` shows them. Exit 0 all passed or
  skipped, 1 one did not, 2 refused, 3 all passed but a host failed, 4 not one of the selected tests ran anywhere. The report's
  second line and the last line printed say what the run proves: `GREEN`, `RED`, `NOT PROVED` (tests did not run: how many) or `NOTHING RAN`; the report's
  last lines name the tests that did not run, by reason. A batch that GitHub's side refuses counts no strike against that host. A host with `adb` (an Android phone's own number, its
  `ro.serialno`, which stays when its address changes, or a name `adb devices` shows) in the place of `ssh` runs through `phone-tests.py` (below): its tests are read from this machine's tree and only their
  `ctil` runs on the phone. Its keys: `dir` (its folder there, under `/data/local/tmp`; `-sK` for slot K; removed when
  the run ends), `ctil_dir` (the phones' `ctil`s and kept searches, here), `build` (the folder of its results, here),
  `lanes`, `screen_lanes` (while its screen is on), `mem_floor`, `mem_start`, `cpu` (a `-mcpu=` flag), `speed`, `device`
  (its name for `lock.sh device`: its batches, copies and clean-up have the phone shared, and none starts while somebody
  has it alone or waits for that) and `fast`
  (a command for short work, `FAST -t SECONDS -n NAME CMD...`, exit 75 when the time runs out: the `ctil` for the phone
  goes through it, and through the build line only then). A phone, or GitHub, says at the start how many of
  the run's tests cannot go there, by reason; one that can run none of them is left out. A
  phone that is not connected is said and left out, unless `--hosts` names it. A host with `github` (OWNER/NAME of a
  public repository of workflows) is GitHub's machines, through `github-tests.py` (below). Its keys: `build` (the folder of
  its results, here), `jobs` (machines at once, default 10), `speed`, and `min_work` (it gets no batch of less work than so
  many seconds while another host has room for it) and `most`
  (tests in one batch, default 1500: about 1,650 fit in a request). A test that does not pass there runs again on a host of ours; one that
  passes here is listed with what it said there, and the exit is 1. A run on phones or GitHub alone asks this machine
  for a configure and a `ctil` only, so it waits for no slot of the others when the hosts file has `phone_slots`, a list
  of slot numbers above `slots` with a line of their own. Subcommands:
  - `shared-test.py build [--host auto|popola|devola|zero|poco] [--src DIR | --sha SHA] [--machine M] [--target T...] [--ctest-regex RE] [--cmd 'SH'] [--prebuilt-ctil BIN] [--sync-search | --no-sync-search] [--sync-ctil] [--no-cache]`
    offloads builds/tests/ctil runs to a remote host under a per-host exclusive lock (`flock`/`fcntl.flock`) with safe RAM/disk caps (`popola`: `-j3`, `XSPE_CTIL_WORKERS=2`, `CCACHE_REMOTE_ONLY=1`; `devola`: `-j6`, `XSPE_CTIL_WORKERS=4`, `zero`: `-j2`, `nice 19`, `taskset -c 0-1`), uncompressed source sync (a `tar` stream of what differs in content, which takes the time it arrives; hashes kept in `<src>.hashes` on the other machine), and an automatic ephemeral uncompressed LAN cache tunnel (`ccache 4.x` CRSH v1 binary Unix socket + HTTP/1.1 keep-alive `/search` & `/ctil` sync with disk-free guard).
  - `shared-test.py cache-server [--bind 127.0.0.1] [--port 17842] [--crsh-sock PATH] [--ccache-dir DIR] [--ctil-dir DIR]... [--search-dir DIR]`
    runs the dual uncompressed HTTP/1.1 keep-alive + `ccache` CRSH v1 cache server standalone (refuses `0.0.0.0` without `--allow-any`).
  - `shared-test.py cache-sync <host|all> [--push | --pull | --both] [--namespaces search,ctil] [--max-mb 256] [--min-free-mb 2048]`
    syncs content-addressed `search`/`ctil` caches over parallel uncompressed HTTP/1.1 keep-alive with a remote disk-free guard.
  - `shared-test.py poco-ctil [--serial cf8a5797] [--bin ARM64_CTIL] [--src DIR] [--workers 8] -- [CTIL_ARGS...]`
    pushes and runs an ARM64 `ctil` binary natively on Poco F8 Pro's 8 Oryon cores via `adb`.
  The test-queue mode also accepts `--lan-cache` (or `SHARED_TEST_LAN_CACHE=1`) to tunnel the CRSH `ccache` cache into remote test batches.
  Gate test `tools/test-shared-test.sh` (the scheduler's pure parts, LAN HTTP/1.1 + CRSH v1 cache & live `ccache` hit check, offload helpers, then whole runs against a fake xspe and a fake `lock.sh`: two runs in two slots, a third in
  line, `--no-wait`, a host's cap held by another run, SIGTERM and `--accept`).
- `tools/phone-tests.py where|list|ctil|probe|prepare|run|clean` xspe's evaluator tests with their `ctil` on an Android phone,
  over adb, with no root and no app. The test runs here and its `ctil` there: `run` has the phone run the command that
  `tests/golden.cmake` would, brings back stdout, stderr and the exit status, and runs the test's own command here with a
  `CTIL` that says them again, so the comparison is the test's. `list` reads from each test's own command and properties
  whether a phone can run it (`golden.cmake` over the tree's `ctil`, `--eval` or `--read`, on files of the source tree
  alone; one that asks for several processors on a phone of 4 lanes or more, alone and with a worker a lane); there is no
  list of names. An output that is not the golden's is kept in `OUT/got/`, its difference first in the JUnit file. `ctil` compiles the C that a built tree already holds with the
  newest NDK's clang (`ANDROID_SDK_ROOT`), once for the same sources. `prepare` sends the commit (`git archive`; later
  only what changed). The plan searches' cache has the digest of `ctil` itself in its keys, so a phone's is its own: it is
  brought back after each batch and sent again to the next. A process on the phone ends the batch (exit 3, the reason
  said) at 45 C of the battery, under 40 % when it is not charging, or under `--mem-floor` MiB of memory, and removes the
  folder after two minutes without a word from this machine; a folder that the tool did not make is refused. `touch DIR/stop` there ends a batch
  after the tests that run. A batch that ends early keeps the results of the tests that had finished, and `shared-test.py`
  runs the rest again. A phone whose address changes is found again by its own number. Exit 0 all passed, 1 one did not, 2 refused, 3 the phone could not. Gate test
  `tools/test-phone-tests.sh` (a fake adb whose phone is this machine, then `shared-test.py` with it).
- `tools/github-tests.py list|prepare|run|watch|probe` xspe's tests on GitHub's machines. Every test goes there but those that
  the public repository's file `tests-not-there` names, each with its reason (a card of ours, two cards, a sound device). What a
  phone can run needs `ctil` alone; the others go to machines that configure a build tree of the commit for the asked machine
  (`XSPE_MACHINE`), begin with main's kept build (`tree.yml`, asked for anew when the last is over two hours old) and build what
  their tests read, about 600 CPU s of tests each, those of one fixture together. The seconds that a test took there deal the
  next run's parts (`~/.local/state/github-tests/times.json`). A test that such a tree skips, or does not have, is `notrun` with
  the reason, and `shared-test.py` gives it to a host of ours. `list` prints those that cannot go (`@@NOT NAME WHY`). `run`
  packs the list of tests (1,400 fit in one request), deals them out to at most `--jobs` machines of 4 CPUs, about 240 s of work
  each, starts the public repository's workflow `tests.yml` once, looks at it every 30 s through GraphQL, and reads each part's
  artifact once the last part is done, a few REST requests in all. ctil is built there once for the same sources. The repository
  and its logs are public, so a commit that github.com does not have is refused. A test that `tests-not-there` names by the time
  that a batch is sent, or whose options have this machine's name, its user or a folder of it, is left out of the batch by name
  (`notrun`, with the reason), and the others run. No timing goes there: the CPUs' models vary. `watch URL` waits for any run the same way (0 it
  succeeded, 1 not, 9 no answer). Measured 2026-12-22: 11 tests 92 s from the request to the result, 199 s when ctil had to be
  built; 1,423 tests 649 s on 10 machines. Gate test `tools/test-github-tests.sh` (a fake gh that runs a copy of the workflow's
  script; `RUN_LIST` gives the real one).

## Profiling charts

Where a game's time and resources go, frame by frame, from a profiled run. **Always produce charts for benchmarks, A/B
runs, and performance tests**, and do not look at hot-path timing or frametime in isolation: pair frametime
(p50/p95/p99) with a companion resource and bandwidth strip (**CPU %, GPU busy %, RAM/RSS, VRAM/GTT used,
upload/readback MB/s, and CPU cache / i-cache / LLC miss rates** when profiling) so compute-bound, sync/bubble-bound,
and bandwidth/cache-bound bottlenecks are immediately visible. Take these tools as a baseline to start from, not as a
rule: pick the threads, the slice of time and the sampling rate that fit the question you have, read each chart with
the table it writes beside it, and when a tool gets in the way, change it (a pull request with its test).

A profiled run is the folder ScarletNX's `game-profile.sh` makes (`route ... perf`, then `analyze`): perf's samples
with DWARF stacks and its switch events on CLOCK_MONOTONIC, the overlay layer's frame times, and what the tools below
derive from them. `game-profile.sh` comes here with the measurement tools; until then each tool's `--help` lists the
files it reads.

### A ScarletNX run folder

For runs with no overlay layer, the tools read the run folder's files below (falling back to `perf:` lines via
`tools/runlog.py` when `frames.txt` is absent) and name the frame source they used.

| File | What it holds |
| --- | --- |
| `perf.data` | `perf record -k CLOCK_MONOTONIC --switch-events --call-graph dwarf,16384 -e cycles:u -F HZ -- CMD`, from the game's start (not `-p`, which can lose the mappings of a large process) |
| `game.log` | the game's stdout and stderr: the runtime's log, with `--stats=1` its `perf:` line every 5 s, with `--draw_timing=1` the draw phases |
| `log-stamps.txt` | `frame-stamps.py` on `game.log`: when each write landed on CLOCK_MONOTONIC, which places each `perf:` line on perf's clock |
| `frames.txt`, `flushes.txt`, `window.txt` | optional: the overlay layer's frames, stamped. With them the frames come from the overlay; without them from the `perf:` lines (`runlog.py`), each 5 s window cut in equal frames, so a slow frame shows only as a slow window. `window.txt` is optional with the game log (every frame without it) |
| `prog.txt` | the runtime's path, then `code PATH` of its game module |
| `meta.txt` | the command, date, kernel, CPU, governor, load average, perf's rate, whether the runtime went into the build-id cache, the exit code |
| `perf-script.txt.zst`, `switches.txt.zst`, `map/`, `fgx/`, `blame/`, `analyze.txt` | what the analysis derives: `fgx.py report` with no /proc files (`- -`), then `frame-blame.py`; `analyze.txt` says how each step ended |

A way to use them, on two runs to compare (a change against main, one setting on and off):

```sh
# 1. what fills each thread, a panel a run: the thread that runs nearly the whole frame is the one the frame waits on
tools/thread-occupancy.py occ.png "main=RUN_A" "with the change=RUN_B"
# 2. who waits on whom over a few frames, in the same colours
tools/timeline.py RUN_A tl-a.png --at 10 --ms 90 --palette occ.palette.json
tools/timeline.py RUN_B tl-b.png --at 10 --ms 90 --palette occ.palette.json
# 3. the slow frames against the others, and the frame times side by side
tools/frame-blame.py RUN_A
tools/frame-chart.py --out frames.png "main=RUN_A" "with the change=RUN_B"
```

The occupancy is a mean over thousands of frames, and `game-profile.sh`'s default of 199 samples a second (perf's
own default is 4000) is enough for it. A timeline
looks at a few frames, where a short running stretch at 199 Hz often holds no sample and is drawn hatched; record those
runs at about 2000 a second (`PROFILE_PERF_FREQ=1999` in `game-profile.sh`) over a short window (10 s), since the data
grows with the rate.

- `tools/thread-occupancy.py OUT.png LABEL=RUN... [--threads A,B] [--names N] [--title T]` each thread's running ms a
  frame (frame-blame.py's normal frames), split by the function nearest each sample's leaf among the thread's 12
  heaviest (its loops, inside over 60% of its samples, left out), a panel a run and one colour a function across them;
  the game's code shows as `[game code]`. Writes OUT.tsv (every run, thread and function) and OUT.palette.json. Refuses
  a run that lacks blame/report.md or fgx/all.folded (naming the file and what makes it), a thread named in
  `--threads` that no run has, `--names` outside 1 to 18. Gate test `tools/test-thread-occupancy.sh`.
- `tools/timeline.py RUN OUT.png [--at S] [--ms MS] [--palette FILE] [--threads A,B] [--guests N] [--title T]` a row a
  thread over a slice: running (cut between its samples, each piece coloured by its function as thread-occupancy.py
  gives it; hatched where no sample fell), waiting for a CPU (switched out preempted) and blocked (switched out of its
  own accord), from perf's switch events to the microsecond, with the presented frames dashed. Writes OUT.tsv (every
  piece with its colour). Refuses a run that lacks a file (each named), a slice with no switch event, `--ms` outside
  0 to 2000 or `--guests` over 16. Gate test `tools/test-timeline.sh`.
- `tools/frame-blame.py RUN` what each thread did in each frame of the run's window and what the slow frames (1.5 times
  the median or more) hold that the others do not: running, waiting-for-a-CPU and blocked ms a frame per thread group,
  where each blocked, what ran. Writes RUN/blame/ (report.md, frames.csv, blocked.csv, blame.png). With
  `tools/frame-stamps.py` (when each block of the overlay's frames.txt landed, on CLOCK_MONOTONIC, which places the
  frames on perf's clock) and `tools/stall-sampler.py` (each thread's state and wait channel from /proc while no frame
  comes). Gate test `tools/test-frame-blame.sh`.
- `tools/fgx.py report|srcmap|compile ...` where the samples go: each one's category (game code, the runtime's parts,
  system libraries by their caller), the folded stacks (fgx/all.folded) and a report. Gate test `tools/test-fgx.sh`.
- `tools/frame-chart.py [--window S E | --frames F L] [--limit FPS] [--memory CSV] [--hist] --out FILE.png LABEL=RUN...`
  a game's frame times, a series a run: each frame on one scale, the percentile curve and the table (p50 to p99.9,
  frames over 50 and 100 ms; `--limit` adds the slowest second's fps). Colours from `tools/chart_style.py` (validated,
  colour-blind safe), which the charts here share. Gate test `tools/test-frame-chart.sh`.
- `tools/taskstat.py PID` each thread of PID with its user and system CPU seconds from /proc, after a line with the
  time; two of them taken around a perf window give each thread's CPU inside it, the kernel's share included (perf
  samples user mode). Refuses a PID that is no number or no process. Gate test `tools/test-taskstat.sh`.

## A/B tables and charts

The table and the chart of an A/B, for a pull request to carry, from the runs' own files: each run's `report.jsonl`
(Amberlith's) or ctest's log. As with the charts above, a baseline to start from, not a rule: the thresholds below are
where these tools start listing a case, and a question that needs another cut gets one (a pull request with its test).

An A/B folder holds a run per arm and round, `DIR/ARM-rR/run-1/report.jsonl` (with the sampler's `mem.txt` and
`mem.csv`, and the runtime's `run.log`, when there are), or `DIR/ARM-rR.log` for ctest. ScarletNX's workspace runners
(`amberlith-ab.sh`, `ctest-ab.sh`) leave this layout; runs made another way are read when they leave it too.

```sh
# three rounds of main and the change, then the table and the chart
tools/ab-report.py amberlith DIR LABEL 3 main pr      # DIR/LABEL.txt, LABEL.csv and LABEL.png
tools/ab-chart.py amberlith DIR LABEL 3 main pr --out other.png   # the chart again, from LABEL.csv
```

- `tools/ab-report.py amberlith|ctest DIR LABEL ROUNDS ARM...` every timed case's median per arm and every run;
  "apart" where an arm's runs and the first arm's do not overlap (listed from 1 ms, ctest 0.2 s), with the change;
  the results that differ; every run that left no file, said and never skipped; the peak RSS, VRAM and GTT per arm
  (amberlith); each run's fps_limit in effect from its settings line, a run with a limit said under it. Writes
  LABEL.txt and LABEL.csv, then draws LABEL.png through ab-chart.py and names it on the table's second line (or why
  it was not drawn, exit 1). Refuses a DIR that is not there and more than 8 arms. Gate test
  `tools/test-ab-report.sh`.
- `tools/ab-chart.py amberlith|ctest DIR LABEL ROUNDS ARM... [--suites S,S] [--out FILE.png]` the chart of that table:
  every case as a column of dots (each run against the first arm's median, the first arm's own runs as its noise),
  a panel per case for the cases apart and the longest (each run a dot, the median a line), and amberlith's memory
  against each run's clock; its text twin on stdout. Refuses a table whose header is not these arms', more than 8
  arms, an `--out` that is not PNG, `--suites` for ctest and an option it does not know. Gate test
  `tools/test-ab-report.sh`.
- `tools/amberlith-table.py NAME=REPORT[,REPORT...]... [--suite S] [--csv OUT]` reports side by side, a column per NAME
  (an emulator, a build): each case's result and its median time; `a/b` where a NAME's reports disagree. Gate test
  `tools/test-amberlith-table.sh`.
- `tools/amberlith-diff.py OURS.jsonl REF.jsonl... [--cases]` our failures split by the result of the first reference
  that has the case (eden, a console), the ones no reference passes (check the probe first) and the ones a reference
  fails and we pass. Gate test `tools/test-amberlith-table.sh`.
- `tools/ctest-ab.sh LABEL ROUNDS REGEX ARM:SLUG ARM:SLUG [ARM:SLUG...] [--out DIR]` runs interleaved `-j1` ctest A/B
  rounds across build trees under `lock.sh gpu-measure`, then generates the table and chart via `tools/ab-report.py ctest`.
  Gate test `tools/test-ctest-ab.sh`.

## Status line (Claude Code and agy)

- `tools/statusline.sh` is the unified status line for Claude Code and Antigravity CLI (`agy`) (`"statusLine": {"type": "command", "command": ".../statusline.sh"}`
  in settings.json): one line with the model, the context used and the quota/rate limits (Claude Code 5-hour/7-day or
  `agy` per-model quota), then, when present, the task line an agent keeps (`STATUSLINE_PROGRESS`), the builds running
  (`STATUSLINE_BUILD_OUT`), the machine lock's line (`STATUSLINE_LOCK`, `lock.sh` beside it by default) and the bots'
  mode lines (`STATUSLINE_BOT_LINE`, files separated by `:`). `STATUSLINE_DETAIL=1` gives two lines instead: the model,
  the folder, the git branch (`*` with tracked changes) and `STATUSLINE_ACCOUNT`, a label written to no file; then a
  context bar, the session's time, cost and lines added/removed (when present), quota (`STATUSLINE_WEEK=1` adds the
  7-day quota), and the rest. `STATUSLINE_COLOR=1` colors them (context green, yellow from 50% and red from 75%). It
  saves the incoming JSON (`STATUSLINE_DIR`: `$CLAUDE_CONFIG_DIR/usage` for Claude Code, or
  `~/.gemini/antigravity-cli/usage` for `agy`), the latest and one per session, plus a short `usage.json` for bots
  (`STATUSLINE_USAGE`: `~/.local/state/{claude,agy}/usage.json`); a broken input replaces nothing. Gate test
  `tools/test-statusline.sh`.
