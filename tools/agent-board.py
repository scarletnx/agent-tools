#!/usr/bin/env python3
"""agent-board.py: every agent's job on this machine in one small window, so the person at it can tell whose window
is on their screen and what each job needs: the runs the agents' runners put on the board, and every holder and
waiter of machine-lock (lock.sh status: builds, tests, GPU runs, measurements).

    agent-board.py note queued|open|done --id ID [--owner WHO] [--what TEXT] [--kind his|hands-off|check]
                        [--display D] [--needs TEXT] [--rc N] [--pid PID]
        one line on the board (a JSON line in $AGENT_BOARD_FILE, default $XDG_STATE_HOME/agent-board/board.jsonl,
        ~/.local/state when XDG_STATE_HOME is unset)
    agent-board.py run --id ID [the same options] -- CMD...
        CMD between an open and a done line; its exit status is on the board and is the run's own; TERM, INT and HUP
        go to CMD
    agent-board.py lines
        the window's text: three groups, running, waiting to run and ran, each a table with a header row
        (Agent, What, Needs, Since/for, Touch?); a row on the GPU starts with "*" (red in the window)
    agent-board.py show
        the window on DISPLAY: those tables, refreshed every 3 s, an ordinary window the window manager places (it
        can be moved, raised or minimised); refused with no DISPLAY

A row says which agent it is (--owner or BOARD_OWNER of its run or of its lock process, else the start of its lock
label when that is an agent's name, else "an agent (no name)"), what it is, what it needs in plain words (the GPU
alone or shared, the measurement CPUs, a build slot, the builds' CPUs, the person's screen, the person to play, and how
long when known: --needs or BOARD_NEEDS, or the command's own timeout), since when, and for a board run whether the
person's presses ruin it: his (a run the person plays), hands-off (a script or a timer drives it), check (an agent's
look: closing the window loses it). Running rows on the GPU come first, in red; the ran group keeps the last 3 hours,
newest first, 8 rows at most. The agents' names a label may start with are AGENT_BOARD_AGENTS (a comma list).
AGENT_BOARD_LOCK names lock.sh (default: the one beside this file). Gate test: tools/test-agent-board.sh.
"""
import json
import os
import re
import signal
import subprocess
import sys
import time

STATE = os.environ.get('XDG_STATE_HOME') or os.path.expanduser('~/.local/state')
BOARD = os.environ.get('AGENT_BOARD_FILE') or os.path.join(STATE, 'agent-board', 'board.jsonl')
LOCK = os.environ.get('AGENT_BOARD_LOCK') or os.path.join(os.path.dirname(os.path.realpath(__file__)), 'lock.sh')
AGENTS = [a for a in (os.environ.get('AGENT_BOARD_AGENTS') or
                      'Aogo,Afugo,Asugo,Xuji,Gena,Asuto,AO55,AF52,AS55,XG47,GN40,OA62,DraVee,coordinator').split(',') if a]
KINDS = {'his': 'yours to play', 'hands-off': 'no: script or timer', 'check': "look, don't close"}
RAN_KEPT_S = 3 * 3600  # the ran group: the last 3 hours
RAN_ROWS = 8           # at most this many ran rows
KEEP_S = 12 * 3600     # older lines go when the file is rewritten
TRIM_BYTES = 1 << 20   # the file is rewritten past this size
COLUMNS = (('Agent', 20), ('What', 46), ('Needs', 44), ('Since/for', 24), ('Touch?', 30))
STATES = {'HOLDS': 'running', 'waits': 'waiting', 'yields': 'yielding', 'defers': 'deferred'}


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
             '--rc': 'rc', '--pid': 'pid', '--needs': 'needs'}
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


def note(event, opts):
    e = dict(opts, event=event, t=time.time())
    for k in ('rc', 'pid'):
        if k in e:
            e[k] = int(e[k])
    write(e)


def run(opts, cmd):
    note('open', opts)
    try:
        child = subprocess.Popen(cmd)
    except OSError as err:
        note('done', dict(opts, rc=127))
        die(f'{cmd[0]} did not start: {err}', 127)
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
        r.update({k: v for k, v in e.items() if k not in ('event', 't')})
        r['state'], r['since'] = e['event'], e['t']
        r.setdefault('first', e['t'])
    out = []
    for r in by.values():
        if r['state'] != 'done' and r.get('pid') and not alive(r['pid']):
            r['state'] = 'gone'  # its runner ended with no done line (killed)
        if r['state'] in ('done', 'gone') and now - r['since'] > RAN_KEPT_S:
            continue
        out.append(r)
    return out


# ---- machine-lock's queue ------------------------------------------------------------------------------------------

def proc_env(pid, key):
    try:
        for kv in open(f'/proc/{pid}/environ', 'rb').read().split(b'\0'):
            if kv.startswith(key.encode() + b'='):
                return kv.split(b'=', 1)[1].decode(errors='replace')
    except OSError:
        pass
    return ''


def span(seconds):
    s = int(seconds)
    return f'{s} s' if s < 120 else f'{s // 60} min' if s < 7200 else f'{s // 3600} h'


def lock_jobs():
    """every holder and waiter of lock.sh status, one per label: state, level, pids, since (its 'since HH:MM (N)'
    line), what it needs from its lanes and modes, and its process's BOARD_OWNER and BOARD_NEEDS; None when status
    gives no answer"""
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
            since = re.search(r'since (\d\d:\d\d) \(([^)]*)\)', l)
            if last is not None and since and not last['since']:
                last['since'] = f'{since.group(1)} ({since.group(2)})'
            continue
        how, label = m.group(2).strip(), m.group(5).strip()
        j = jobs.setdefault(label, {'label': label, 'state': STATES[m.group(1)], 'level': m.group(3), 'needs': [],
                                    'pids': [], 'owner': '', 'text': '', 'since': ''})
        last = j
        if m.group(4) not in j['pids']:
            j['pids'].append(m.group(4))
            j['owner'] = j['owner'] or proc_env(m.group(4), 'BOARD_OWNER')
            j['text'] = j['text'] or proc_env(m.group(4), 'BOARD_NEEDS')
        if section == 'GPU':
            need = 'the GPU alone' if how.startswith('exclusive') else 'the GPU shared'
        elif section == 'CPU':
            need = 'the measurement CPUs' if how.startswith('exclusive') else 'the CPUs shared'
        elif section.startswith('Build slots'):
            need = 'a build slot'
        else:
            need = "the builds' CPUs"
        if need not in j['needs']:
            j['needs'].append(need)
        if m.group(1) == 'HOLDS':
            j['state'] = 'running'
    for j in jobs.values():
        if j['label'].startswith('DraVee watches'):
            j['needs'].append('the person to play')
        on = re.search(r'\bon (:\d+)', j['label'])
        if on:
            j['needs'].append(f'the screen {on.group(1)}')
        t = re.search(r'(?:^|[\s;&|(])timeout (?:-k \S+ )?(\d+)\b', j['label'])  # the command's own, not a --timeout
        if t and not j['text']:
            j['text'] = 'up to ' + span(int(t.group(1)))
    return jobs


# ---- the rows ------------------------------------------------------------------------------------------------------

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
    return time.strftime('%H:%M', time.localtime(t))


def rows(now=None):
    """{'running': [...], 'waiting to run': [...], 'ran': [...]}, each row {red, cells}; and a note when machine-lock
    gave no answer"""
    now = now or time.time()
    jobs = lock_jobs()
    note_ = '' if jobs is not None else f'machine-lock: {LOCK} status gave no answer'
    jobs = jobs or {}
    groups = {'running': [], 'waiting to run': [], 'ran': []}
    for r in board_runs(now):
        j = jobs.pop(r.get('what', ''), None)
        needs = list(j['needs']) if j else []
        d = r.get('display') or ''
        if r.get('kind') == 'his' and 'the person to play' not in needs:
            needs.append('the person to play')
        if re.fullmatch(r':\d+', d) and f'the screen {d}' not in needs:
            needs.append(f'the screen {d}')
        text = r.get('needs') or (j or {}).get('text', '')
        who, what = agent_of(r.get('owner', ''), r.get('what') or r['id'])
        mins = span(now - r['since'])
        if r['state'] == 'open':
            g, since = 'running', f"{clock(r['since'])} ({mins})" + (f' on {d}' if re.fullmatch(r':\d+', d) else '')
        elif r['state'] == 'queued':
            g, since = 'waiting to run', f"{clock(r['since'])} ({mins})"
        elif r['state'] == 'gone':
            g, since = 'ran', f"gone {clock(r['since'])}, no done line"
        else:
            g, since = 'ran', f"done {clock(r['since'])}, exit {r.get('rc', '?')}"
        red = g == 'running' and (any(n.startswith('the GPU') for n in needs) or bool(re.fullmatch(r':\d+', d)))
        groups[g].append({'red': red, 'at': r['since'],
                          'cells': [who, what, ', '.join(needs + ([text] if text else [])) or '-', since,
                                    KINDS.get(r.get('kind'), KINDS['check'])]})
    for j in jobs.values():
        who, what = agent_of(j['owner'], j['label'])
        g = 'running' if j['state'] == 'running' else 'waiting to run'
        red = g == 'running' and any(n.startswith('the GPU') for n in j['needs'])
        since = j['since'] or j['state']
        if g == 'waiting to run' and j['state'] != 'waiting':
            since = f"{j['state']}, {since}"
        if j['label'].startswith('DraVee watches'):
            touch = KINDS['his']
        elif 'scripted' in j['label'] or 'the measurement CPUs' in j['needs'] or 'the GPU alone' in j['needs']:
            touch = 'no: scripted or timed'
        else:
            touch = '-'
        groups[g].append({'red': red, 'at': 0,
                          'cells': [who, what, ', '.join(j['needs'] + ([j['text']] if j['text'] else [])), since, touch]})
    groups['running'].sort(key=lambda x: not x['red'])  # the GPU's first; the rest in the order found
    groups['ran'] = sorted(groups['ran'], key=lambda x: -x['at'])[:RAN_ROWS]
    return groups, note_


def fit(text, width):
    return text if len(text) <= width else text[:width - 3] + '...'


def table_lines(groups):
    """(tag, text) lines: per group a heading, a header row and its rows; tag head, header, red, ran or row"""
    heads = {'running': 'RUNNING (red: on the GPU or on the screen now)', 'waiting to run': 'WAITING TO RUN',
             'ran': f'RAN (the last {RAN_KEPT_S // 3600} h, newest first)'}
    out = []
    for g in ('running', 'waiting to run', 'ran'):
        out.append(('head', heads[g]))
        out.append(('header', '  ' + '  '.join(fit(n, w).ljust(w) for n, w in COLUMNS).rstrip()))
        if not groups[g]:
            out.append(('ran', '  (none)'))
        for r in groups[g]:
            line = '  '.join(fit(c, w).ljust(w) for c, (_, w) in zip(r['cells'], COLUMNS)).rstrip()
            out.append(('red' if r['red'] else 'ran' if g == 'ran' else 'row', ('* ' if r['red'] else '  ') + line))
        out.append(('row', ''))
    return out


def show():
    if not os.environ.get('DISPLAY'):
        die('show needs a display: DISPLAY is unset')
    import tkinter as tk
    root = tk.Tk()
    root.title('agent-board')
    root.geometry('1240x420')  # a size only: the window manager places it, and it stays an ordinary window
    box = tk.Text(root, font=('DejaVu Sans Mono', 9), wrap='none', bg='#1e1e24', fg='#e8e8ea', borderwidth=0)
    box.pack(fill='both', expand=True)
    box.tag_configure('head', foreground='#8ab4f8', font=('DejaVu Sans Mono', 9, 'bold'))
    box.tag_configure('header', foreground='#b0b4ba', font=('DejaVu Sans Mono', 9, 'bold'))
    box.tag_configure('red', foreground='#ff5a5a')
    box.tag_configure('ran', foreground='#6b6f76')
    box.tag_configure('row', foreground='#e8e8ea')

    def refresh():
        groups, note_ = rows()
        box.configure(state='normal')
        box.delete('1.0', 'end')
        for tag, text in table_lines(groups):
            box.insert('end', text + '\n', tag)
        if note_:
            box.insert('end', note_ + '\n', 'red')
        box.configure(state='disabled')
        root.after(3000, refresh)
    refresh()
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
        groups, note_ = rows()
        for _, text in table_lines(groups):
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
