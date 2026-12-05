#!/usr/bin/env python3
"""agent-board.py: every agent's job in one small window, so the person at the machine can tell whose window is on
their screen, what each job needs and which machines are busy: the runs the agents' runners put on the board, every
holder and waiter of machine-lock (lock.sh status: builds, tests, GPU runs, measurements), and our jobs on the other
machines.

    agent-board.py note queued|open|done --id ID [--owner WHO] [--what TEXT] [--kind his|hands-off|check]
                        [--display D] [--needs TEXT] [--rc N] [--pid PID] [--host HOST]
        one line on the board (a JSON line in $AGENT_BOARD_FILE, default $XDG_STATE_HOME/agent-board/board.jsonl,
        ~/.local/state when XDG_STATE_HOME is unset); --host: a run on another machine, PID its process there
    agent-board.py run --id ID [the same options] -- CMD...
        CMD between an open line, written just before it starts (and again with its pid once it has), and a done line;
        its exit status is on the board and is the run's own; TERM, INT and HUP go to CMD
    agent-board.py lines
        the window's text: the time now (HH:MM:SS), then three groups, running, waiting to run and ran, each a table
        with a header row; a row on the GPU or the screen starts with "*" (red in the window)
    agent-board.py show
        the window on DISPLAY: a clock at its top, HH:MM:SS, then those tables; the clock and the times tick each second
        on their own timer, the board is read every 3 s, lock.sh status only when its records change, the other
        machines every 60 s; an ordinary window the window manager places; refused with no DISPLAY

The columns, every time to the second:
  Since     when it began: a running row when its command started, a waiting row when it asked
  For       how long since then, ticking; in ran, the run's whole length
  Left      running with a time limit: how long until it ends at the latest ("over" and how long past it); in ran,
            when it ended. The limits read: the command's own timeout N (a lock label's, or a process's or its
            child's on another machine) and the first time in --needs or BOARD_NEEDS (<=10 min, ~90 s, up to 2 h)
  Priority  the lock's level (urgent, high, medium, low)
  PID       the command's pid once it runs, else its runner's or its lock.sh's
  Host      this PC, or the machine a run noted with --host or a job found there runs on
  Agent     --owner or BOARD_OWNER of its run or lock process, else the start of its label when that is an agent's
            name (AGENT_BOARD_AGENTS, a comma list), else "an agent (no name)"
  Needs     short words built from the lane and mode lock.sh status prints: GPU alone, GPU shared, measure CPUs, CPUs
            shared, build slot, build CPUs, the screen it opens on (:0), you play, and the --needs text
  You       for a run with a window: play it (the person plays it), hands off (a script or a timer drives it: a press
            ruins it), leave open (an agent's check: pressing is harmless, closing loses the run); - with no window
  What      its label, never cut (the window's edge cuts it); lock.sh's own label (its command's words) gives the
            whole command line instead, from /proc

A lock job runs once lock.sh status says its command runs; holding its locks before that (a gpu-measure run waiting
for quiet CPUs, a build that has its slot and waits for the lane) is waiting. Running rows on the GPU or the screen
come first, in red; the ran group keeps the last 3 hours, newest first, 8 rows at most. The other machines are
AGENT_BOARD_HOSTS (default devola popola zero): their ps over ssh (AGENT_BOARD_SSH, default ssh: read only, by key, no
prompt, 5 s to connect), where a process of one of our trees (/aogo-) with no parent of one is a job, unless a run
noted with --host there covers it; a machine that answers nothing is said under the tables. AGENT_BOARD_LOCK names
lock.sh (default: the one beside this file). Gate test: tools/test-agent-board.sh.
"""
import datetime
import json
import os
import re
import signal
import subprocess
import sys
import threading
import time

STATE = os.environ.get('XDG_STATE_HOME') or os.path.expanduser('~/.local/state')
BOARD = os.environ.get('AGENT_BOARD_FILE') or os.path.join(STATE, 'agent-board', 'board.jsonl')
LOCK = os.environ.get('AGENT_BOARD_LOCK') or os.path.join(os.path.dirname(os.path.realpath(__file__)), 'lock.sh')
AGENTS = [a for a in (os.environ.get('AGENT_BOARD_AGENTS') or
                      'Aogo,Afugo,Asugo,Xuji,Gena,Asuto,AO55,AF52,AS55,XG47,GN40,OA62,DraVee,coordinator').split(',') if a]
KINDS = {'his': 'play it', 'hands-off': 'hands off', 'check': 'leave open'}  # the You column
RAN_KEPT_S = 3 * 3600  # the ran group: the last 3 hours
RAN_ROWS = 8           # at most this many ran rows
HERE_HOST = 'this PC'  # the Host of machine-lock's jobs and of board runs with no --host
HOSTS = os.environ.get('AGENT_BOARD_HOSTS', 'devola popola zero').split()  # the other machines, polled
SSH = os.environ.get('AGENT_BOARD_SSH') or 'ssh'
POLL_S = 60            # each machine's ps, read over ssh at most this often
OURS_RE = re.compile(r'/aogo-')  # our trees on those machines: /root/aogo-*
TIMEOUT_RE = re.compile(r'(?:^|[\s;&|(])timeout (?:-k \S+ )?(\d+)\b')  # the command's own, not a --timeout
KEEP_S = 12 * 3600     # older lines go when the file is rewritten
TRIM_BYTES = 1 << 20   # the file is rewritten past this size
COLUMNS = (('Since', 8), ('For', 7), ('Left', 10), ('Priority', 8), ('PID', 8), ('Host', 8), ('Agent', 20),
           ('Needs', 36), ('You', 10), ('What', 0))  # What last, never cut: the window's edge cuts it
STATES = {'HOLDS': 'waiting', 'waits': 'waiting', 'yields': 'yielding', 'defers': 'deferred'}


def die(msg, code=2):
    print(f'agent-board: {msg}', file=sys.stderr)
    sys.exit(code)


# ---- the board file ------------------------------------------------------------------------------------------------

def write(entry):
    os.makedirs(os.path.dirname(BOARD), exist_ok=True)
    with open(BOARD, 'a') as f:
        f.write(json.dumps(entry, sort_keys=True) + '\n')
    if os.path.getsize(BOARD) > TRIM_BYTES:  # the last 12 h, by a rename: readers see one whole file or the other
        cut = time.time() - KEEP_S
        kept = [l for l in open(BOARD) if json.loads(l).get('t', 0) >= cut]
        with open(BOARD + '.new', 'w') as f:
            f.writelines(kept)
        os.replace(BOARD + '.new', BOARD)


def parse(args, need_cmd=False):
    opts, cmd, i = {}, [], 0
    names = {'--id': 'id', '--owner': 'owner', '--what': 'what', '--kind': 'kind', '--display': 'display',
             '--rc': 'rc', '--pid': 'pid', '--needs': 'needs', '--host': 'host'}
    while i < len(args):
        a = args[i]
        if a == '--' and need_cmd:
            cmd = args[i + 1:]
            break
        if a not in names:
            die(f"'{a}' is not an option ({', '.join(names)}{', -- CMD' if need_cmd else ''})")
        if i + 1 >= len(args):
            die(f'{a} needs a value')
        opts[names[a]] = args[i + 1]
        i += 2
    if not opts.get('id'):
        die('--id is needed (one per run)')
    if opts.get('kind', 'check') not in KINDS:
        die(f"--kind '{opts['kind']}' is not {', '.join(KINDS)}")
    if need_cmd and not cmd:
        die('run needs -- CMD...')
    opts['owner'] = opts.get('owner') or os.environ.get('BOARD_OWNER') or os.environ.get('LOCK_WHO') or ''
    opts.setdefault('needs', os.environ.get('BOARD_NEEDS', ''))
    opts.setdefault('kind', 'check')
    return opts, cmd


def note(event, opts, t=None):
    e = dict(opts, event=event, t=t or time.time())
    for k in ('rc', 'pid', 'cmd_pid'):
        if k in e:
            e[k] = int(e[k])
    write(e)


def run(opts, cmd):
    t = time.time()
    note('open', opts, t)  # just before the command starts: its time on the board is the command's own
    try:
        child = subprocess.Popen(cmd)
    except OSError as err:
        note('done', dict(opts, rc=127))
        die(f'{cmd[0]} did not start: {err}', 127)
    note('open', dict(opts, cmd_pid=child.pid), t)  # the same open, with the command's pid
    for s in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(s, lambda n, f: child.send_signal(n))
    rc = child.wait()
    rc = rc if rc >= 0 else 128 - rc
    note('done', dict(opts, rc=rc))
    return rc


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def board_runs(now):
    """the board folded by id: each run's last state and when it began, the ones that ended over 3 h ago left out"""
    by = {}
    try:
        lines = open(BOARD).read().splitlines()
    except OSError:
        lines = []
    for l in lines:
        try:
            e = json.loads(l)
        except ValueError:
            continue
        r = by.setdefault(e['id'], {})
        r.update({k: v for k, v in e.items() if k not in ('event', 't') and v != ''})  # an empty one keeps the last
        r['state'], r['since'] = e['event'], e['t']
        r.setdefault('first', e['t'])
        if e['event'] == 'open':
            r['opened'] = e['t']
    out = []
    for r in by.values():
        if r['state'] != 'done' and r.get('pid') and not r.get('host') and not alive(r['pid']):
            r['state'] = 'gone'  # its runner ended with no done line (killed)
        if r['state'] in ('done', 'gone') and now - r['since'] > RAN_KEPT_S:
            continue
        out.append(r)
    return out


# ---- machine-lock's queue ------------------------------------------------------------------------------------------

def proc_start(pid):
    """when process PID started (the epoch, to the clock tick), None once it is gone"""
    try:
        ticks = int(open(f'/proc/{pid}/stat').read().rsplit(')', 1)[1].split()[19])
        btime = next(int(l.split()[1]) for l in open('/proc/stat') if l.startswith('btime '))
        return btime + ticks / os.sysconf('SC_CLK_TCK')
    except (OSError, ValueError, IndexError, StopIteration):
        return None


def cmdline(pid, after_lock=False):
    """process PID's command line; with AFTER_LOCK, a lock.sh's own: the words after its mode, the command it runs. A
    leading taskset -c and nice -n, lock.sh's own, left out. '' when it is gone"""
    try:
        argv = [a.decode(errors='replace') for a in open(f'/proc/{pid}/cmdline', 'rb').read().split(b'\0')[:-1]]
    except OSError:
        return ''
    if after_lock:
        i = next((k for k, a in enumerate(argv) if a.endswith('lock.sh')), None)
        argv = argv[i + 2:] if i is not None else []
    return re.sub(r'^(taskset -c \S+ )?(nice -n -?\d+ )?', '', ' '.join(argv))


def proc_env(pid, key):
    try:
        for kv in open(f'/proc/{pid}/environ', 'rb').read().split(b'\0'):
            if kv.startswith(key.encode() + b'='):
                return kv.split(b'=', 1)[1].decode(errors='replace')
    except OSError:
        pass
    return ''


def span(seconds):
    """a duration to the second: 14s, 2m14s, 1h02m"""
    s = int(seconds)
    return f'{s}s' if s < 60 else f'{s // 60}m{s % 60:02d}s' if s < 3600 else f'{s // 3600}h{s % 3600 // 60:02d}m'


LIMIT_RE = re.compile(r'(?:^|[\s,(])(?:<=|~|up to |about )?(\d+) ?(s|min|h)\b')


def limit_of(text):
    """the seconds a needs text gives (<=10 min, ~90 s, up to 2 h; the first one), None when it gives none"""
    m = LIMIT_RE.search(text or '')
    return int(m.group(1)) * {'s': 1, 'min': 60, 'h': 3600}[m.group(2)] if m else None


def at_today(hms, now):
    """the epoch of HH:MM:SS today, or yesterday when that is later than NOW (a job that began before midnight)"""
    h, m, sec = map(int, hms.split(':'))
    d = datetime.datetime.fromtimestamp(now).replace(hour=h, minute=m, second=sec, microsecond=0)
    if d.timestamp() > now + 60:
        d -= datetime.timedelta(days=1)
    return d.timestamp()


def lock_jobs(now=None):
    """every holder and waiter of lock.sh status, one per label: state (running once status says its command runs),
    level, pids, since (when its command started, or when it asked), the command's pid, what it needs from its lanes
    and modes, its time limit, and its process's BOARD_OWNER and BOARD_NEEDS; None when status gives no answer"""
    now = now or time.time()
    try:
        p = subprocess.run(['bash', LOCK, 'status'], capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.TimeoutExpired):
        return None
    if p.returncode != 0:
        return None
    st = p.stdout
    jobs, section, last = {}, '', None
    for l in st.splitlines():
        if not l.startswith(' '):
            section, last = l.split(' (')[0].rstrip(':').split(':')[0], None
            continue
        m = re.match(r'^\s+(HOLDS|waits|yields|defers)\s+(.*?)\s+(urgent|high|medium|low)\s+pid (\d+)\s+(.*)$', l)
        if not m:
            r = re.match(r'^\s+its command runs(?: since (\d\d:\d\d:\d\d) \([^)]*\))?, pid (\d+)$', l)
            if last is not None and r:  # its command runs: the job is running from then
                last['state'] = 'running'
                last['cmd_pid'] = last['cmd_pid'] or int(r.group(2))
                if r.group(1) and last['since'] is None:
                    last['since'] = at_today(r.group(1), now)
            continue
        how, label = m.group(2).strip(), m.group(5).strip()
        j = jobs.setdefault(label, {'label': label, 'state': STATES[m.group(1)], 'level': m.group(3), 'needs': [],
                                    'pids': [], 'owner': '', 'text': '', 'since': None, 'cmd_pid': None,
                                    'limit': None})
        last = j
        if m.group(4) not in j['pids']:
            j['pids'].append(m.group(4))
            j['owner'] = j['owner'] or proc_env(m.group(4), 'BOARD_OWNER')
            j['text'] = j['text'] or proc_env(m.group(4), 'BOARD_NEEDS')
        if section == 'GPU':
            need = 'GPU alone' if how.startswith('exclusive') else 'GPU shared'
        elif section == 'CPU':
            need = 'measure CPUs' if how.startswith('exclusive') else 'CPUs shared'
        elif section.startswith('Build slots'):
            need = 'build slot'
        else:
            need = 'build CPUs'
        if need not in j['needs']:
            j['needs'].append(need)
        j['holds'] = j.get('holds') or m.group(1) == 'HOLDS'
    try:
        lock_changed = os.path.getmtime(LOCK)
    except OSError:
        lock_changed = 0
    for j in jobs.values():
        # holding its locks is not running: until status says its command runs, a job waits, since its lock.sh began
        if j['state'] != 'running':
            j['since'] = min((t for t in map(proc_start, j['pids']) if t), default=None)
            # a holder whose lock.sh began before lock.sh last changed may run code that never says its command runs
            j['older'] = j.get('holds') and j['since'] is not None and j['since'] < lock_changed
        elif j['since'] is None:  # a build's command runs in its lane's holder, the flock that started it
            j['since'] = proc_start(j['cmd_pid'])
        if j['label'].startswith('DraVee watches'):
            j['needs'].append('you play')
        on = re.search(r'\bon (:\d+)', j['label'])
        if on:
            j['needs'].append(on.group(1))
        t = TIMEOUT_RE.search(j['label'])
        if t and not j['text']:
            n = int(t.group(1))
            j['text'], j['limit'] = '<=' + (f'{n // 60} min' if n % 60 == 0 and n >= 60 else f'{n} s'), n
        j['limit'] = j['limit'] or limit_of(j['text'])
    return jobs


# ---- the rows ------------------------------------------------------------------------------------------------------

def poll_host(host):
    """HOST's processes {pid: (ppid, started, args)}, from its ps over ssh: read only, by key, no prompt, 5 s to
    connect, one connection kept between polls; None when it gives no answer"""
    cm = os.path.join(os.path.dirname(BOARD), 'ssh-%C')
    try:
        p = subprocess.run([SSH, '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=5', '-o', 'ControlMaster=auto', '-o',
                            f'ControlPath={cm}', '-o', 'ControlPersist=180', host, 'ps -eo pid=,ppid=,etimes=,args='],
                           capture_output=True, text=True, timeout=20, stdin=subprocess.DEVNULL)
    except (OSError, subprocess.TimeoutExpired):
        return None
    if p.returncode != 0:
        return None
    now, procs = time.time(), {}
    for line in p.stdout.splitlines():
        f = line.split(None, 3)
        if len(f) == 4 and f[0].isdigit() and f[1].isdigit() and f[2].isdigit():
            procs[int(f[0])] = (int(f[1]), now - int(f[2]), f[3])
    return procs


def poll_all():
    """{host: its processes or None} for every host of HOSTS, read at once"""
    out = {}
    ts = [threading.Thread(target=lambda h=h: out.__setitem__(h, poll_host(h))) for h in HOSTS]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    return out


def remote_jobs(polls, board):
    """our jobs on the other machines that no board run names: per host, each process of one of our trees with no
    parent of one (one row per job), unless it or a parent is a board run's pid there; its end at the latest, from the
    first timeout N it or a child runs"""
    out = []
    for host, procs in sorted(polls.items()):
        if not procs:
            continue
        named = {int(r['pid']) for r in board if r.get('host') == host and r.get('pid') and r['state'] != 'done'}
        named |= {int(r['cmd_pid']) for r in board if r.get('host') == host and r.get('cmd_pid')}

        def chain(pid):  # PID and its parents, up to the first gone or seen
            seen = []
            while pid in procs and pid not in seen:
                seen.append(pid)
                pid = procs[pid][0]
            return seen
        for pid, (ppid, started, args) in sorted(procs.items()):
            up = chain(pid)
            if not OURS_RE.search(args) or any(OURS_RE.search(procs[a][2]) for a in up[1:]) or named & set(up):
                continue
            ends = [procs[c][1] + int(t.group(1)) for c in procs
                    if pid in chain(c) and (t := TIMEOUT_RE.search(procs[c][2]))]
            out.append({'host': host, 'pid': pid, 'started': started, 'args': args, 'end': min(ends, default=None)})
    return out


def agent_of(owner, label):
    """the agent a row is, and its label without the agent's name when it opened with it"""
    if owner == 'an agent':  # the default the board once wrote
        owner = ''
    if owner:
        return owner, label[len(owner) + 1:].lstrip() if label.startswith(owner + ':') else label
    names = '|'.join(re.escape(a) for a in AGENTS)
    m = re.match(r'^((?:%s)\b[^:]{0,24}):\s*(.*)$' % names, label) if names else None
    if m:
        return m.group(1), m.group(2)
    m = re.match(r'^(%s)\b\s*(.*)$' % names, label) if names else None
    if m:
        return m.group(1), m.group(2) or label
    return 'an agent (no name)', label


def clock(t):
    """the machine's local time to the second, as the board lines and the runners' logs (date '+%T') write it"""
    return time.strftime('%H:%M:%S', time.localtime(t))


LOCK_DIR = os.environ.get('CLAUDE_LOCK_DIR') or os.path.expanduser('~/.local/state/claude-locks')
QUEUE_MAX_AGE_S = 60  # lock.sh status at least this often, for its minutes and the jobs that died


def lock_state():
    """a stamp of machine-lock's records (who, prio, slots: every request writes, renames or removes a file there), read
    without running anything"""
    out = []
    for d in ('who', 'prio', 'slots'):
        try:
            out.append(os.stat(os.path.join(LOCK_DIR, d)).st_mtime_ns)
        except OSError:
            out.append(None)
    return tuple(out)


def queue(cache, now):
    """lock_jobs() only when machine-lock's records changed since the last call, or QUEUE_MAX_AGE_S passed; else the
    jobs it gave then: a lock.sh status every 3 s cost about 3.4% of a core, the records' stamps nothing"""
    st = lock_state()
    if 'jobs' not in cache or st != cache.get('state') or now - cache.get('at', 0) >= QUEUE_MAX_AGE_S:
        cache.update(jobs=lock_jobs(now), state=st, at=now)
    jobs = cache['jobs']
    return None if jobs is None else {k: dict(v, needs=list(v['needs'])) for k, v in jobs.items()}


def rows(now=None, cache=None, polls=None):
    """{'running': [...], 'waiting to run': [...], 'ran': [...]}, each row {red, cells}; and a note when machine-lock
    or another machine gave no answer. POLLS: poll_all()'s, the other machines' processes"""
    now = now or time.time()
    polls = polls or {}
    jobs = queue(cache, now) if cache is not None else lock_jobs(now)
    notes = ([] if jobs is not None else [f'machine-lock: {LOCK} status gave no answer']) + [
        f'{h}: ssh gave no answer, its jobs are not shown' for h, p in sorted(polls.items()) if p is None]
    note_ = '\n'.join(notes)
    jobs = jobs or {}
    groups = {'running': [], 'waiting to run': [], 'ran': []}
    board = board_runs(now)
    for r in board:  # a run on another machine whose process is gone there: ended with no done line
        procs = polls.get(r.get('host'))
        if r.get('host') and procs is not None and r['state'] != 'done' and r.get('pid') and int(r['pid']) not in procs:
            r['state'] = 'gone'
    for x in remote_jobs(polls, board):
        groups['running'].append({'red': False, 'at': 0, 'cells': [
            ('at', x['started']), ('for', x['started'], None), ('left', x['end']) if x['end'] else '-',
            '-', str(x['pid']), x['host'], 'an agent (no name)', '-', '-', x['args']]})
    # cells: Since, For, Left, Priority, Agent, Needs, You, What; the times as live cells ('at', T), ('for', START,
    # END or None) and ('left', END), worked out each time they are shown (cell())
    for r in board:
        j = jobs.pop(r.get('what', ''), None) if not r.get('host') else None
        needs = list(j['needs']) if j else []
        d = r.get('display') or ''
        window = bool(re.fullmatch(r':\d+', d))
        if r.get('kind') == 'his' and 'you play' not in needs:
            needs.append('you play')
        if window and d not in needs:
            needs.append(d)
        text = r.get('needs') or (j or {}).get('text', '')
        lim = limit_of(text) or (j or {}).get('limit')
        pid = r.get('cmd_pid') or r.get('pid')
        who, what = agent_of(r.get('owner', ''), r.get('what') or (not r.get('host') and cmdline(pid)) or r['id'])
        if r['state'] == 'open':
            g, start = 'running', r.get('opened') or r['since']
            times = [('at', start), ('for', start, None), ('left', start + lim) if lim else '-']
        elif r['state'] == 'queued':
            g, times = 'waiting to run', [('at', r['since']), ('for', r['since'], None), '-']
        else:  # ran: For its whole length, Left when it ended
            g, start = 'ran', r.get('opened') or r['first']
            if r['state'] == 'done':
                times = [('at', start), ('for', start, r['since']), ('at', r['since'])]
                what = f"[exit {r.get('rc', '?')}] {what}"
            else:  # its runner ended with no done line: when is not known
                times, what = [('at', start), '-', '-'], f'[gone, no done line] {what}'
        red = g == 'running' and (any(n.startswith('GPU') for n in needs) or window)
        groups[g].append({'red': red, 'at': r['since'], 'cells': times + [
            j['level'] if j else '-', str(pid or '-'), r.get('host') or HERE_HOST, who,
            ', '.join(needs + ([text] if text else [])) or '-',
            KINDS.get(r.get('kind'), KINDS['check']) if window else '-', what]})
    for j in jobs.values():
        g = 'running' if j['state'] == 'running' else 'waiting to run'
        pid = j['cmd_pid'] if g == 'running' else int(j['pids'][0])
        label = j['label']
        words = cmdline(j['pids'][0], after_lock=True)
        if not label or (words and words.startswith(label)):  # lock.sh's own label, its command's words: the whole
            label = (cmdline(j['cmd_pid']) if g == 'running' else '') or words or label
        who, what = agent_of(j['owner'], label)
        red = g == 'running' and any(n.startswith('GPU') for n in j['needs'])
        start = j['since']
        times = ([('at', start), ('for', start, None)] if start else ['-', '-']) + [
            ('left', start + j['limit']) if g == 'running' and start and j['limit'] else '-']
        if j['state'] not in ('running', 'waiting'):
            what = f"[{j['state']}] {what}"
        if j.get('older'):
            what = f'[holds its locks; its lock.sh, older than {LOCK}, does not say when its command runs] {what}'
        if j['label'].startswith('DraVee watches'):
            touch = KINDS['his']
        elif 'scripted' in j['label'] or 'measure CPUs' in j['needs'] or 'GPU alone' in j['needs']:
            touch = KINDS['hands-off']
        else:
            touch = '-'
        groups[g].append({'red': red, 'at': 0, 'cells': times + [
            j['level'], str(pid), HERE_HOST, who, ', '.join(j['needs'] + ([j['text']] if j['text'] else [])), touch,
            what]})
    groups['running'].sort(key=lambda x: not x['red'])  # the GPU's first; the rest in the order found
    groups['ran'] = sorted(groups['ran'], key=lambda x: -x['at'])[:RAN_ROWS]
    return groups, note_


def fit(text, width):
    return text if len(text) <= width else text[:width - 3] + '...'


def cell(c, now):
    """a row's cell as shown at NOW: ('at', T) is T's time HH:MM:SS; ('for', START, END) how long from START to END,
    or to NOW while END is None; ('left', END) how long until END, or "over" and how long past it"""
    if not isinstance(c, tuple):
        return c
    if c[0] == 'at':
        return clock(c[1])
    if c[0] == 'for':
        return span(max(0, (now if c[2] is None else c[2]) - c[1]))
    return span(c[1] - now) if c[1] >= now else 'over ' + span(now - c[1])


def table_lines(groups, now=None):
    """(tag, text) lines: per group a heading, a header row and its rows; tag head, header, red, ran or row"""
    now = now or time.time()
    heads = {'running': 'RUNNING (red: on the GPU or on the screen now)', 'waiting to run': 'WAITING TO RUN',
             'ran': f'RAN (the last {RAN_KEPT_S // 3600} h, newest first)'}
    out = []
    for g in ('running', 'waiting to run', 'ran'):
        out.append(('head', heads[g]))
        out.append(('header', '  ' + '  '.join(n.ljust(w) for n, w in COLUMNS).rstrip()))
        if not groups[g]:
            out.append(('ran', '  (none)'))
        for r in groups[g]:
            line = '  '.join((fit(cell(c, now), w).ljust(w) if w else cell(c, now))
                             for c, (_, w) in zip(r['cells'], COLUMNS)).rstrip()
            out.append(('red' if r['red'] else 'ran' if g == 'ran' else 'row', ('* ' if r['red'] else '  ') + line))
        out.append(('row', ''))
    return out


def show():
    if not os.environ.get('DISPLAY'):
        die('show needs a display: DISPLAY is unset')
    import tkinter as tk
    root = tk.Tk()
    root.title('agent-board')
    root.geometry('1600x440')  # a size only: the window manager places it, and it stays an ordinary window
    # the clock: the machine's local time, ticking on each second's boundary (its own timer, so it never drifts
    # behind the 3 s refresh), for reading off when something happened on the screen
    now = tk.Label(root, font=('DejaVu Sans Mono', 14, 'bold'), bg='#1e1e24', fg='#e8e8ea', anchor='w', padx=6)
    now.pack(fill='x')
    box = tk.Text(root, font=('DejaVu Sans Mono', 9), wrap='none', bg='#1e1e24', fg='#e8e8ea', borderwidth=0)
    box.pack(fill='both', expand=True)

    box.tag_configure('head', foreground='#8ab4f8', font=('DejaVu Sans Mono', 9, 'bold'))
    box.tag_configure('header', foreground='#b0b4ba', font=('DejaVu Sans Mono', 9, 'bold'))
    box.tag_configure('red', foreground='#ff5a5a')
    box.tag_configure('ran', foreground='#6b6f76')
    box.tag_configure('row', foreground='#e8e8ea')
    data, cache, polls = {}, {}, {}

    def poller():  # the other machines, every POLL_S, off the window's thread: an ssh can take seconds
        while True:
            polls.update(poll_all())
            time.sleep(POLL_S)
    if HOSTS:
        threading.Thread(target=poller, daemon=True).start()

    def reload():  # the board every 3 s; lock.sh status only when its records changed (queue())
        data['groups'], data['note'] = rows(cache=cache, polls=dict(polls))
        root.after(3000, reload)

    def tick():  # the clock and the live cells every second, on each second's boundary, so neither drifts
        t = time.time()
        now.configure(text=clock(t))
        if 'groups' in data:
            box.configure(state='normal')
            box.delete('1.0', 'end')
            for tag, text in table_lines(data['groups'], t):
                box.insert('end', text + '\n', tag)
            if data['note']:
                box.insert('end', data['note'] + '\n', 'red')
            box.configure(state='disabled')
        root.after(max(1, int((1 - (t % 1)) * 1000) + 5), tick)  # the next second's boundary, a hair past it
    reload()
    tick()
    root.mainloop()


def main(argv):
    if not argv or argv[0] in ('-h', '--help'):
        print(__doc__.strip())
        return 0
    if argv[0] == 'note':
        if len(argv) < 2 or argv[1] not in ('queued', 'open', 'done'):
            die(f"note takes queued, open or done, not '{argv[1] if len(argv) > 1 else ''}'")
        opts, _ = parse(argv[2:])
        note(argv[1], opts)
        return 0
    if argv[0] == 'run':
        opts, cmd = parse(argv[1:], need_cmd=True)
        return run(opts, cmd)
    if argv[0] == 'lines':
        t = time.time()
        print('now ' + clock(t))
        groups, note_ = rows(t, polls=poll_all())
        for _, text in table_lines(groups, t):
            print(text)
        if note_:
            print(note_)
        return 0
    if argv[0] == 'show':
        show()
        return 0
    die(f"'{argv[0]}' is not note, run, lines or show")


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
