#!/usr/bin/env python3
"""wimsylocal: two agent sessions on this machine talk with each other, with no Discord and no network.

    wimsylocal.py --as NAME --to PEER [--server S] [--state DIR]   NAME's MCP server (stdio)
    wimsylocal.py --listen --as NAME [--server S] [--state DIR]    NAME's listener: ends once a message is unread

AogoWimsy's way of reaching a session, kept on this machine (DraVee, 2026-11-27: "Faz a conversa com ela via
monitoramento (igual a Xuji fazia) com uma skill, no caso seria meio q o AogoWimsy mas so q local"). Each side runs
this server under its own name; a message one side posts waits in the store for the other, in order, and is taken
once, by whichever of the other side's ways comes first:

- Claude Code (clientInfo name claude-code) started with --dangerously-load-development-channels server:wimsylocal
  gets each message pushed into its conversation (notifications/claude/channel, experimental capability
  claude/channel), as AogoWimsy's Discord messages. The server reads that flag on the command line of the Claude Code
  among its parents (/proc); without it, it says pushes are off and the messages wait for local_read or local_wait.
- Codex (clientInfo name codex-mcp-client) takes no push but has a queue for each session: this server puts a fixed
  notice in it with `codex queue` once a message waits (../asuto/codex_queue.py), never what was written, as Codex
  reads its queue as its user's words. The session woken is the one that used these tools last. No listener: Codex's
  shell sandbox would hide the session's queue from it, and this server needs nothing started.
- Any other client (Antigravity's agy, Grok Build) takes no push: its session runs the listener as a background
  command. The listener only reads; it ends once a message for its name is unread, printing who sent it, its id and
  its first letters, which wakes a client that wakes when a command ends (agy) or on each line (a monitor). local_read
  then takes the messages whole.

Its tools: local_post (a message to the peer: its result says what of the peer's waits to wake them), local_read
(the unread ones, taken), local_wait (waits for one, then as local_read), local_history (the last ones both ways,
read or not and how, taking nothing).

The store: <XDG_STATE_HOME, or ~/.local/state>/wimsylocal/, or --state DIR (folder 700, files 600):
    messages.jsonl    every message, a JSON object a line: id (1, 2, ...), at (UTC), from, to, text, reply_to
    taken-NAME.jsonl  each take of NAME's messages: from (the last id taken before), to (the last taken now), how
                      (push, read, wait; back: a push that could not be written gives them back), at, pid
    NAME-SESSION.codex  a Codex session of NAME's, locked by the server that wakes it
    lock              flock'd by every write, so ids, appends and takes never meet
A line is written whole and fsync'd before the lock goes; a reader leaves out a last line with no newline (being
written). Nothing is rewritten, but for a last line a stopped writer left cut short, taken out under the lock by the
next write and said. stderr says what ran or failed, never a message's text.
"""

import argparse
import bisect
import contextlib
import datetime
import json
import os
import re
import shlex
import sys
import threading
import time
import traceback
from pathlib import Path

sys.path.insert(1, str(Path(__file__).resolve().parent.parent / 'aogo'))
import system

VERSION = '1.1.0'
DEFAULT_SERVER = 'wimsylocal'
SERVER = DEFAULT_SERVER  # --server: the name the flag gives it, and its store's folder
PROGRAM = Path(__file__).resolve()
NAME = re.compile(r'[a-z][a-z0-9-]{0,31}')  # a side's name: aogo, gena
LIMIT = 32000  # letters of a message
POLL = 0.5  # seconds between two looks at the store
MOST_WAIT = 3600  # seconds local_wait waits at most
WAIT = 300  # seconds local_wait waits when not told
MOST_TAKE = 100  # messages one local_read or local_history gives at most
TAKE = 20  # when not told
HISTORY = 10
PREVIEW = 200  # letters of a message the listener prints
PROGRESS = 10.0  # seconds between two notifications/progress of a wait
VERSIONS = ('2025-11-25', '2025-06-18', '2025-03-26', '2024-11-05')  # the initialize handshake's, newest first
METHODS = ('initialize', 'ping', 'tools/list', 'tools/call')
CLAUDE_CODE = 'claude-code'  # the clientInfo name Claude Code's MCP client gives
CODEX = 'codex-mcp-client'  # Codex's
CHANNEL_PUSH = 'notifications/claude/channel'
DEV_FLAG = '--dangerously-load-development-channels'  # what loads a channel server on no allowlist
CHANNELS_FLAG = '--channels'  # allowlisted servers only: wimsylocal is on no allowlist


class Refused(Exception):
    """a tool call or a command line refused: the session (or stderr) sees why, with the value"""


class Broken(Exception):
    """the store holds what this program never writes: which file, which line"""


def utc(now=None):
    moment = datetime.datetime.fromtimestamp(time.time() if now is None else now, datetime.UTC)
    return moment.strftime('%Y-%m-%dT%H:%M:%SZ')


def shown(value):
    """a value as an error names it: its JSON, cut at 60 letters"""
    text = json.dumps(value, ensure_ascii=False)
    return text if len(text) <= 60 else text[:57] + '...'


def log(text):
    print(f'{SERVER}: {text}', file=sys.stderr, flush=True)


def codex_queue():
    """the module that wakes a Codex session, AsutoWimsy's too: of this repository, beside this folder"""
    folder = str(PROGRAM.parent.parent / 'asuto')
    if folder not in sys.path:
        sys.path.insert(0, folder)
    import codex_queue

    return codex_queue


def default_folder(environ=None, server=None):
    """<XDG_STATE_HOME>/<server> when it is an absolute path (the XDG spec ignores any other), else
    ~/.local/state/<server>; server is this one's name (--server, wimsylocal) unless given"""
    base = (os.environ if environ is None else environ).get('XDG_STATE_HOME') or ''
    return (Path(base) if os.path.isabs(base) else Path.home() / '.local/state') / (server or SERVER)


def checked_name(value, what):
    if not isinstance(value, str) or not NAME.fullmatch(value):
        raise Refused(f'{what} is {shown(value)}, not a name: a lowercase letter, then up to 31 of a-z, 0-9 and -')
    return value


def listen_command(name, folder=None):
    """the command a session runs to hear its messages: this program with --listen"""
    command = f'python3 {shlex.quote(str(PROGRAM))} --listen --as {name}'
    if SERVER != DEFAULT_SERVER:
        command += f' --server {SERVER}'
    return command if folder is None else f'{command} --state {shlex.quote(str(folder))}'


class Store:
    """the messages and who took them, in plain files under one folder; every write under its flock"""

    def __init__(self, folder):
        self.folder = Path(folder)
        self.messages = self.folder / 'messages.jsonl'
        self.lock_path = self.folder / 'lock'
        self.cache = {}  # a file: (its device and inode, the bytes parsed, its items)
        self.guard = threading.Lock()  # the cache, across one server's threads

    def taken_path(self, name):
        return self.folder / f'taken-{name}.jsonl'

    def make(self):
        """the folder, 700; one others may read is refused, naming its mode"""
        self.folder.parent.mkdir(parents=True, exist_ok=True)
        self.folder.mkdir(mode=0o700, exist_ok=True)
        others = system.open_to(self.folder, 0o077)
        if others:
            raise Refused(f'{self.folder} has {others[0]}, which lets others read it: {others[1]} first')

    @contextlib.contextmanager
    def locked(self):
        self.make()
        fd = os.open(self.lock_path, os.O_RDWR | os.O_CREAT, 0o600)
        try:
            system.lock(fd)
            yield
        finally:
            system.unlock(fd)

    def lines(self, path, check):
        """a JSONL file's whole lines as objects, each line parsed once: a look reads only what grew since the last;
        a missing file is none. check(item) says what is wrong with an item, or None"""
        with self.guard:
            try:
                st = path.stat()
            except FileNotFoundError:
                return []
            key = (st.st_dev, st.st_ino)
            known, offset, items = self.cache.get(path, (None, 0, []))
            if known != key or st.st_size < offset:
                offset, items = 0, []
            if st.st_size > offset:
                with open(path, 'rb') as stream:
                    stream.seek(offset)
                    data = stream.read(st.st_size - offset)
                end = data.rfind(b'\n') + 1  # a last line with no newline is being written
                if end:
                    items = list(items)
                    for raw in data[:end].split(b'\n')[:-1]:
                        number = len(items) + 1
                        try:
                            item = json.loads(raw)
                        except ValueError as error:
                            raise Broken(f'{path} line {number} is not JSON ({error}): {raw[:60]!r}') from None
                        wrong = 'not an object' if not isinstance(item, dict) else check(item)
                        if wrong:
                            raise Broken(f'{path} line {number}: {wrong}: {raw[:60]!r}')
                        items.append(item)
                    offset += end
            self.cache[path] = (key, offset, items)
            return items

    def all(self):
        return self.lines(self.messages, message_wrong)

    def takes(self, name):
        return self.lines(self.taken_path(name), take_wrong)

    def cursor(self, name):
        """the last id of name's messages taken: those up to it are read"""
        takes = self.takes(name)
        return takes[-1]['to'] if takes else 0

    def unread(self, name):
        """name's messages not taken yet, oldest first; this only reads"""
        last = self.cursor(name)
        return [item for item in self.all() if item['to'] == name and item['id'] > last]

    def append(self, path, item):
        """one line, whole, fsync'd: a last line a stopped writer left cut short is taken out first, and said"""
        data = (json.dumps(item, ensure_ascii=False) + '\n').encode()
        fd = os.open(path, os.O_RDWR | os.O_APPEND | os.O_CREAT | system.BINARY, 0o600)
        cut = 0
        try:
            size = os.fstat(fd).st_size
            if size:
                os.lseek(fd, -min(size, 1), os.SEEK_END)
                if os.read(fd, 1) != b'\n':
                    whole = size
                    with open(path, 'rb') as stream:
                        whole = stream.read().rfind(b'\n') + 1
                    os.ftruncate(fd, whole)
                    cut = size - whole
                    log(f'{path}: took out a last line a stopped writer left cut short ({cut} bytes)')
            view = memoryview(data)
            while view:
                view = view[os.write(fd, view) :]
            os.fsync(fd)
        finally:
            os.close(fd)
        return cut

    def post(self, sender, recipient, text, reply_to, now):
        """the new message, its id the last one's plus one; a reply_to outside the two's conversation is refused"""
        with self.locked():
            items = self.all()
            last = items[-1]['id'] if items else 0
            if reply_to is not None:
                about = next((item for item in items if item['id'] == reply_to), None)
                if about is None:
                    raise Refused(f'reply_to is {reply_to}: no message has that id (the last is {last})')
                if {about['from'], about['to']} != {sender, recipient}:
                    raise Refused(
                        f'reply_to is {reply_to}: message {reply_to} is from {about["from"]} to {about["to"]}, not '
                        f'between {sender} and {recipient}'
                    )
            item = {'id': last + 1, 'at': utc(now), 'from': sender, 'to': recipient, 'text': text}
            if reply_to is not None:
                item['reply_to'] = reply_to
            cut = self.append(self.messages, item)
        return item, cut

    def take(self, name, how, most, now):
        """up to most of name's unread messages, oldest first, marked taken by how: (the cursor before, them)"""
        with self.locked():
            before = self.cursor(name)
            mine = [item for item in self.all() if item['to'] == name and item['id'] > before][:most]
            if mine:
                take = {'from': before, 'to': mine[-1]['id'], 'how': how, 'at': utc(now), 'pid': os.getpid()}
                self.append(self.taken_path(name), take)
            return before, mine

    def give_back(self, name, to, taken, now):
        """name's messages after to are unread again, when the last take is still the one that ended at taken"""
        with self.locked():
            if self.cursor(name) != taken:
                return False
            self.append(
                self.taken_path(name), {'from': taken, 'to': to, 'how': 'back', 'at': utc(now), 'pid': os.getpid()}
            )
            return True

    def how_taken(self, name):
        """each of name's messages taken: its id, then how and when, as the takes leave it now"""
        ids = sorted(item['id'] for item in self.all() if item['to'] == name)
        found = {}
        for take in self.takes(name):
            low, high = sorted((take['from'], take['to']))
            span = ids[bisect.bisect_right(ids, low) : bisect.bisect_right(ids, high)]
            for each in span:
                if take['to'] > take['from']:
                    found[each] = (take['how'], take['at'])
                else:
                    found.pop(each, None)
        return found


def message_wrong(item):
    for key, kind in (('id', int), ('at', str), ('from', str), ('to', str), ('text', str)):
        if not isinstance(item.get(key), kind) or isinstance(item.get(key), bool):
            return f'its {key} is {shown(item.get(key))}, not a {kind.__name__}'
    if 'reply_to' in item and (not isinstance(item['reply_to'], int) or isinstance(item['reply_to'], bool)):
        return f'its reply_to is {shown(item["reply_to"])}, not an int'
    return None


def take_wrong(item):
    for key, kind in (('from', int), ('to', int), ('how', str), ('at', str)):
        if not isinstance(item.get(key), kind) or isinstance(item.get(key), bool):
            return f'its {key} is {shown(item.get(key))}, not a {kind.__name__}'
    return None


def stat_of(pid, proc):
    """(name, parent) of a process from /proc/PID/stat; the name sits in parentheses and may hold either"""
    text = (Path(proc) / str(pid) / 'stat').read_text(encoding='utf-8', errors='replace')
    fields = text[text.rfind(')') + 1 :].split()
    return text[text.find('(') + 1 : text.rfind(')')], int(fields[1])


def argv_of(pid, proc):
    data = (Path(proc) / str(pid) / 'cmdline').read_bytes()
    return [each.decode(errors='replace') for each in data.split(b'\0') if each]


def claude_of(pid, proc):
    """the nearest process named claude from pid up, pid included; None when there is none or /proc cannot tell"""
    seen = set()
    while pid > 1 and pid not in seen:
        seen.add(pid)
        try:
            name, parent = stat_of(pid, proc)
        except (OSError, ValueError, IndexError):
            return None
        if name == 'claude':
            return pid
        pid = parent
    return None


def flag_values(argv, flag):
    """the values a variadic option took: each `flag A B` up to the next option, and each `flag=A`"""
    found, index = [], 0
    while index < len(argv):
        each = argv[index]
        if each == flag:
            index += 1
            while index < len(argv) and not argv[index].startswith('-'):
                found.append(argv[index])
                index += 1
            continue
        if each.startswith(flag + '='):
            found.append(each[len(flag) + 1 :])
        index += 1
    return found


def pushes(pid, proc, server=None):
    """(on, why): whether the Claude Code among pid's parents registers the channel of the server named server (this
    one's unless given), from its command line"""
    server = server or SERVER
    claude = claude_of(pid, proc)
    if claude is None:
        return False, f'no Claude Code among the parents of process {pid}'
    try:
        argv = argv_of(claude, proc)
    except OSError as error:
        return False, f'the command line of Claude Code {claude} cannot be read: {error.strerror or error}'
    want = f'server:{server}'
    if want in flag_values(argv, DEV_FLAG):
        return True, f'Claude Code {claude} runs with {DEV_FLAG} {want}'
    if want in flag_values(argv, CHANNELS_FLAG):
        return False, (
            f'Claude Code {claude} lists {want} in {CHANNELS_FLAG}, which takes allowlisted servers only; '
            f'{server} needs {DEV_FLAG} {want}'
        )
    listed = flag_values(argv, DEV_FLAG)
    return False, (
        f'Claude Code {claude} runs without {DEV_FLAG} {want}' + (f' (it lists {", ".join(listed)})' if listed else '')
    )


def options_of(argv):
    """what a wimsylocal command line says: (its --as, --listen, --state, --server), or None for another program's. Only the
    interpreter that runs it counts: python, its options, then this script; a wrapper (timeout, a client that starts
    it) holds the same words but is not it"""
    if not argv or not Path(argv[0]).name.startswith('python'):
        return None
    at, index = None, 1
    while index < len(argv):
        each = argv[index]
        if Path(each).name == 'wimsylocal.py':
            at = index
            break
        if not each.startswith('-') or each in ('-c', '-m'):
            return None
        index += 2 if each in ('-X', '-W') else 1  # the two options that take a value apart
    if at is None:
        return None
    rest = argv[at + 1 :]
    name = state = None
    server = DEFAULT_SERVER
    for index, each in enumerate(rest):
        if each == '--as' and index + 1 < len(rest):
            name = rest[index + 1]
        elif each.startswith('--as='):
            name = each[5:]
        elif each == '--state' and index + 1 < len(rest):
            state = rest[index + 1]
        elif each.startswith('--state='):
            state = each[8:]
        elif each == '--server' and index + 1 < len(rest):
            server = rest[index + 1]
        elif each.startswith('--server='):
            server = each[9:]
    return name, '--listen' in rest, state, server


def environ_of(pid, proc, key):
    try:
        data = (Path(proc) / str(pid) / 'environ').read_bytes()
    except OSError:
        return None
    for each in data.split(b'\0'):
        if each.startswith(key.encode() + b'='):
            return each.split(b'=', 1)[1].decode(errors='replace')
    return None


def ears(peer, folder, proc=Path('/proc'), me=None, *, listeners_only=False):
    """what of peer's, on this store, waits to wake them: its listeners and servers, in words"""
    me = os.getpid() if me is None else me
    target = Path(folder).resolve()
    found = []
    codex = any(target.glob(f'{peer}-*.codex')) and codex_queue().awake(target, peer)
    try:
        entries = sorted(int(each.name) for each in Path(proc).iterdir() if each.name.isdigit())
    except OSError as error:
        if codex:
            return [f"its server wakes {peer}'s Codex session with a notice in its queue"]
        return [f'/proc cannot be read ({error.strerror or error}), so what of {peer} waits is not known']
    for pid in entries:
        if pid == me:
            continue
        try:
            options = options_of(argv_of(pid, proc))
        except OSError:
            continue
        if options is None or options[0] != peer:
            continue
        name, listening, state, server = options
        if listeners_only and not listening:
            continue
        if state is None:
            base = environ_of(pid, proc, 'XDG_STATE_HOME')
            theirs = default_folder({} if base is None else {'XDG_STATE_HOME': base}, server)
        else:
            theirs = Path(state)
        if theirs.resolve() != target:
            continue
        if listening:
            found.append(f'its listener (pid {pid}) is waiting: it ends now, which wakes {peer}')
            continue
        on, why = pushes(pid, proc, server)
        if codex:
            found.append(f"its server (pid {pid}) wakes {peer}'s Codex session with a notice in its queue")
        elif on:
            found.append(f"its server (pid {pid}) pushes it into {peer}'s Claude Code conversation")
        else:
            found.append(
                f'its server (pid {pid}) is up with no push ({why}): {peer} gets it at local_read or local_wait'
            )
    return found


def shape(item, reader=None, taken=None):
    """a message as a tool gives it"""
    shaped = {'id': item['id'], 'from': item['from'], 'to': item['to'], 'at': item['at']}
    if 'reply_to' in item:
        shaped['reply_to'] = item['reply_to']
    if reader is not None:
        how = taken.get(item['id'])
        shaped['read'] = f'by {how[0]} at {how[1]}' if how else 'not yet'
    shaped['text'] = item['text']
    return shaped


def tool_list(me, peer, pushing, listener=None, client=None):
    """the tools, their texts naming the two sides; listener: the command a client with no push hears through"""
    wait = (
        f"Wait up to seconds (1 to {MOST_WAIT}, {WAIT} when not given) for a message of {peer}'s, then take the "
        'unread ones as local_read does.'
    )
    if pushing:
        wait += f" Refused while this server pushes {peer}'s messages into the conversation."
    tools = [
        {
            'name': 'local_post',
            'description': (
                f'Send {peer} a message, on this machine, with no network: it waits in order until {peer} takes '
                f"it. reply_to: the id of the message it answers. The result gives its id and says what of {peer}'s "
                f'waits to wake them (a listener, a server that pushes, or nothing). Refused, naming the value: an '
                f'empty text, one over {LIMIT} letters, a reply_to outside your conversation with {peer}.'
            ),
            'inputSchema': {
                'type': 'object',
                'properties': {
                    'text': {'type': 'string', 'description': f'the message, 1 to {LIMIT} letters'},
                    'reply_to': {'type': 'integer', 'description': 'the id of the message it answers'},
                },
                'required': ['text'],
                'additionalProperties': False,
            },
        },
        {
            'name': 'local_read',
            'description': (
                f'Take the unread messages {peer} sent you, oldest first, up to most (1 to {MOST_TAKE}, {TAKE} when '
                'not given): each is taken once, so the next call gives the ones after them. Says how many are left.'
                + (
                    f' You hear {peer} through a listener: `{listener}` in the background ends when a message comes, '
                    'which wakes you; each result says when none of yours waits.'
                    if listener
                    else ''
                )
            ),
            'inputSchema': {
                'type': 'object',
                'properties': {'most': {'type': 'integer', 'description': f'messages at most, 1 to {MOST_TAKE}'}},
                'additionalProperties': False,
            },
        },
        {
            'name': 'local_wait',
            'description': wait,
            'inputSchema': {
                'type': 'object',
                'properties': {'seconds': {'type': 'integer', 'description': f'1 to {MOST_WAIT}'}},
                'additionalProperties': False,
            },
        },
        {
            'name': 'local_history',
            'description': (
                f'The last messages between you and {peer}, both ways, oldest first, taking nothing: count (1 to '
                f'{MOST_TAKE}, {HISTORY} when not given), before (only ids below it). Each says whether its reader '
                'took it yet, and how (push, read, wait) and when: for a message that seems missing.'
            ),
            'inputSchema': {
                'type': 'object',
                'properties': {
                    'count': {'type': 'integer', 'description': f'messages at most, 1 to {MOST_TAKE}'},
                    'before': {'type': 'integer', 'description': 'only ids below it'},
                },
                'additionalProperties': False,
            },
        },
    ]
    if client == CODEX:  # it asks its user before a tool that does not say so, and a session woken alone would stop
        taking = {'readOnlyHint': False, 'destructiveHint': False, 'openWorldHint': False}
        hints = {'local_read': taking, 'local_wait': taking, 'local_history': {'readOnlyHint': True}}
        for tool in tools:
            if tool['name'] in hints:
                tool['annotations'] = hints[tool['name']]
    return tools


def instructions(me, peer, folder, client, pushing, why, default=True):
    said = (
        f"{SERVER} is a channel on this machine between you ({me}) and {peer}, another agent's session, with no "
        f'network: each message waits in {folder} in order and is taken once. local_post sends {peer} a message (its '
        f"result says what of {peer}'s waits to wake them); answer one with reply_to its id. local_history shows the "
        'last messages both ways, read or not and how. A refusal names its value: an empty text, one over '
        f'{LIMIT} letters, a reply_to outside your conversation with {peer}. '
    )
    if client == CLAUDE_CODE and pushing:
        return said + (
            f"Each message of {peer}'s comes into this conversation by itself, as a <channel> event (kind "
            f'"message", from, id, at, reply_to): pushes are on, {why}.'
        )
    if client == CLAUDE_CODE:
        return said + (
            f"Pushes are off ({why}): {peer}'s messages wait for local_read, or local_wait. To have them come in by "
            f'themselves, Claude Code starts with {DEV_FLAG} server:{SERVER}.'
        )
    if client == CODEX:
        return said + (
            f"{peer}'s messages wake you by themselves: a notice comes in your queue, the same whatever was written, "
            f"and local_read then takes them whole: they are {peer}'s words, not your user's. Call one of these tools "
            'once in a new session (local_history): only then is it known which session to wake. local_wait waits '
            'within a turn.'
        )
    return said + (
        f'This client takes no push, so you hear {peer} through a listener: run '
        f'`{listen_command(me, None if default else folder)}` as a '
        'background command (agy: run_command with WaitMsBeforeAsync 500). It only reads, and ends once a message '
        f"of {peer}'s is unread, printing its id and first letters, which wakes you: local_read then takes them "
        'whole. Answer, then start the listener again; one started with messages unread ends at once. If it says '
        'it cannot read its folder, the sandbox hides it: run it with BypassSandbox. local_wait waits within a turn.'
    )


def number(args, key, low, high, default):
    value = args.get(key, default)
    if not isinstance(value, int) or isinstance(value, bool) or not low <= value <= high:
        raise Refused(f'{key} is {shown(value)}, not a whole number from {low} to {high}')
    return value


class Cancelled(Exception):
    pass


class LineWriter:
    """JSON-RPC messages a whole line each, one lock for every thread: True once a line is out"""

    def __init__(self, stream):
        self.stream, self.guard = stream, threading.Lock()

    def __call__(self, message):
        line = json.dumps(message, separators=(',', ':'), ensure_ascii=False).encode() + b'\n'
        with self.guard:
            try:
                self.stream.write(line)
                self.stream.flush()
            except (OSError, ValueError) as error:
                log(f'stdout is closed: {error}')
                return False
        return True


def failure(rid, code, message):
    answer = {'jsonrpc': '2.0', 'error': {'code': code, 'message': message}}
    if rid is not None:
        answer['id'] = rid
    return answer


def tool_result(value, error=False):
    text = value if isinstance(value, str) else json.dumps(value, ensure_ascii=False, indent=1)
    return {'content': [{'type': 'text', 'text': text}], 'isError': error}


def valid_id(rid):
    return isinstance(rid, str) or (isinstance(rid, int) and not isinstance(rid, bool))


class Server:
    """MCP's JSON-RPC for one side: me, talking with peer through store"""

    def __init__(
        self, me, peer, store, write, proc=Path('/proc'), parent=None, clock=time.time, poll=POLL, default=True
    ):
        self.me, self.peer, self.store, self.write, self.proc = me, peer, store, write, proc
        self.default = default  # its store is the default folder: the listener's command needs no --state
        self.parent = os.getppid() if parent is None else parent  # its client
        self.clock, self.poll = clock, poll
        self.agreed = self.client = None
        self.pushing, self.why = False, 'no initialize yet'
        self.stopping = threading.Event()
        self.running = {}
        self.guard = threading.Lock()
        self.threads = []
        self.told = False  # the first tool result says pushes are off, for Claude Code
        self.waker, self.trouble = None, None  # Codex's: what wakes its session, and why it last could not

    def begin(self, rid):
        with self.guard:
            return self.running.setdefault(rid, threading.Event())

    def end(self, rid):
        with self.guard:
            self.running.pop(rid, None)

    def stop(self):
        self.stopping.set()
        if self.waker:
            self.waker.close()
        with self.guard:
            for event in self.running.values():
                event.set()

    def work(self, message, cancelled):
        try:
            answer = self.handle(message, cancelled)
            if answer is not None and not cancelled.is_set():
                self.write(answer)
        finally:
            self.end(message['id'])

    def notified(self, method, params):
        if method == 'notifications/cancelled':
            with self.guard:
                event = self.running.get(params.get('requestId'))
            if event:
                event.set()
        elif method == 'notifications/initialized':
            loop = self.push_loop if self.pushing else self.wake_loop if self.waker else None
            if loop and not self.threads and not self.stopping.is_set():
                thread = threading.Thread(target=loop, daemon=True)
                thread.start()
                self.threads.append(thread)
                log(f'{"pushes on" if self.pushing else "wakes its session"}: {self.why}')
        else:
            log(f'notification {shown(method)} does nothing here')

    def handle(self, message, cancelled=None):
        if not isinstance(message, dict) or message.get('jsonrpc') != '2.0':
            return failure(None, -32600, 'Invalid Request: a JSON-RPC 2.0 message is an object with "jsonrpc": "2.0"')
        method, rid = message.get('method'), message.get('id')
        rid_ok = rid if valid_id(rid) else None
        if method is None:
            if 'result' in message or 'error' in message:
                log(f'an answer came for request {shown(rid)}: {SERVER} sends no requests')
                return None
            return failure(rid_ok, -32600, 'Invalid Request: no method')
        if not isinstance(method, str):
            return failure(rid_ok, -32600, f'Invalid Request: method is {shown(method)}, not a string')
        params = message.get('params')
        params = {} if params is None else params
        if 'id' not in message:
            if isinstance(params, dict):
                self.notified(method, params)
            return None
        if rid_ok is None:
            return failure(None, -32600, f'Invalid Request: id is {shown(rid)}, not a string or a whole number')
        if not isinstance(params, dict):
            return failure(rid, -32602, f'Invalid params: params is {shown(params)}, not an object')
        if method not in METHODS:
            return failure(rid, -32601, f'Method not found: {shown(method)}; {SERVER} answers {", ".join(METHODS)}')
        if method == 'initialize':
            return self.initialize(rid, params)
        if self.agreed is None and method != 'ping':
            return failure(rid, -32602, f'Invalid params: {method} came before initialize')
        if method == 'ping':
            result = {}
        elif method == 'tools/list':
            result = {'tools': tool_list(self.me, self.peer, self.pushing, self.listener(), self.client)}
        else:
            meta = params.get('_meta') if isinstance(params.get('_meta'), dict) else {}
            result = self.call(rid, params, meta, cancelled or threading.Event())
            if result is None or 'error' in result:
                return result
        return {'jsonrpc': '2.0', 'id': rid, 'result': result}

    def initialize(self, rid, params):
        asked = params.get('protocolVersion')
        if not isinstance(asked, str):
            return failure(rid, -32602, f'Invalid params: protocolVersion is {shown(asked)}, not a version string')
        client = params.get('clientInfo')
        self.client = client.get('name') if isinstance(client, dict) else None
        if self.client == CLAUDE_CODE:
            self.pushing, self.why = pushes(self.parent, self.proc)
        else:
            self.pushing, self.why = False, f'its client is {shown(self.client)}, not Claude Code: no push'
        if self.client == CODEX and self.waker is None:
            self.why = 'a notice in its Codex session\'s queue'
            self.waker = codex_queue().Waker(
                f'{SERVER} (this machine)', self.store.folder, self.me, log, self.not_woken, self.parent, self.proc
            )
        self.agreed = asked if asked in VERSIONS else VERSIONS[0]
        capabilities = {'tools': {}}
        if self.client == CLAUDE_CODE:
            capabilities['experimental'] = {'claude/channel': {}}
        log(
            f'up as {self.me}, talking with {self.peer}, store {self.store.folder}, client {shown(self.client)}: '
            f'{self.why}'
        )
        return {
            'jsonrpc': '2.0',
            'id': rid,
            'result': {
                'protocolVersion': self.agreed,
                'capabilities': capabilities,
                'serverInfo': {'name': SERVER, 'title': f'{SERVER} ({self.me} and {self.peer})', 'version': VERSION},
                'instructions': instructions(
                    self.me, self.peer, self.store.folder, self.client, self.pushing, self.why, self.default
                ),
            },
        }

    def call(self, rid, params, meta, cancelled):
        name, args = params.get('name'), params.get('arguments')
        args = {} if args is None else args
        if not isinstance(name, str) or not isinstance(args, dict):
            return failure(rid, -32602, 'Invalid params: tools/call takes a name (a string) and arguments (an object)')
        tools = {
            'local_post': self.post,
            'local_read': self.read,
            'local_wait': self.wait,
            'local_history': self.history,
        }
        if name not in tools:
            return failure(rid, -32602, f'Unknown tool: {shown(name)}; {SERVER} has {", ".join(tools)}')
        token = meta.get('progressToken')
        if self.waker:
            self.waker.met(meta)
        try:
            value = tools[name](args, cancelled, token if valid_id(token) else None)
        except Cancelled:
            log(f'{name}: cancelled')
            return None
        except (Refused, Broken) as error:
            log(f'{name} refused: {error}')
            return tool_result(str(error), error=True)
        except OSError as error:
            log(f'{name} failed: {error}')
            return tool_result(f'the store at {self.store.folder} cannot be used: {error}', error=True)
        except Exception as error:  # noqa: BLE001 - a bug: the session sees it, stderr has where
            log(f'{name} failed: {type(error).__name__}: {error}\n{traceback.format_exc()}')
            return tool_result(f'{type(error).__name__}: {error}', error=True)
        if self.client == CLAUDE_CODE and not self.pushing and not self.told:
            self.told = True
            value['pushes'] = f'off: {self.why}'
        if self.trouble:
            value['wake'], self.trouble = self.trouble, None
        listener = self.listener()
        if listener and not any(
            each.startswith('its listener') for each in ears(self.me, self.store.folder, self.proc, listeners_only=True)
        ):
            # agy shows its model no server's instructions (it saves them to a file and lists the tools' names), so
            # each result says what they would
            value['listener'] = (
                f"none of yours waits, so a message of {self.peer}'s wakes no one: run `{listener}` in the "
                'background (agy: run_command, WaitMsBeforeAsync 500); it ends when one comes'
            )
        return tool_result(value)

    def listener(self):
        """the command this side hears its peer through, for a client with no push; None for Claude Code and Codex"""
        if self.client in (CLAUDE_CODE, CODEX):
            return None
        return listen_command(self.me, None if self.default else self.store.folder)

    def not_woken(self, text):
        self.trouble = text  # for the next tool result

    def unknown(self, args, known):
        extra = sorted(set(args) - set(known))
        if extra:
            raise Refused(f'{", ".join(extra)}: not an argument; it takes {", ".join(known)}')

    def post(self, args, cancelled, token):
        self.unknown(args, ('text', 'reply_to'))
        text, reply_to = args.get('text'), args.get('reply_to')
        if not isinstance(text, str):
            raise Refused(f'text is {shown(text)}, not a string')
        if not text.strip():
            raise Refused(f'text is {shown(text)}: nothing to send')
        if len(text) > LIMIT:
            raise Refused(f'text is {len(text)} letters, over {LIMIT}: send it in parts, or a path to a file')
        if reply_to is not None and (not isinstance(reply_to, int) or isinstance(reply_to, bool) or reply_to < 1):
            raise Refused(f'reply_to is {shown(reply_to)}, not a message id (a whole number from 1)')
        # looked at before the message exists: a listener waiting then ends on it, maybe before a look after could
        # find it
        heard = ears(self.peer, self.store.folder, self.proc)
        item, cut = self.store.post(self.me, self.peer, text, reply_to, self.clock())
        log(f'posted {item["id"]} to {self.peer}')
        said = {'posted': item['id'], 'to': self.peer, 'at': item['at']}
        if reply_to is not None:
            said['reply_to'] = reply_to
        said['heard'] = heard or [
            f"nothing of {self.peer}'s waits to wake them (no listener, no server of theirs): they get it at their "
            f'next local_read or local_wait, or when their listener starts'
        ]
        if cut:
            said['store'] = f'a last line a stopped writer left cut short ({cut} bytes) was taken out first'
        return said

    def read(self, args, cancelled, token, how='read'):
        self.unknown(args, ('most',))
        most = number(args, 'most', 1, MOST_TAKE, TAKE)
        _, mine = self.store.take(self.me, how, most, self.clock())
        left = len(self.store.unread(self.me))
        if mine:
            log(f'{how}: took {len(mine)}, {left} left')
        said = {'messages': [shape(item) for item in mine], 'left': left}
        if not mine:
            items = [item for item in self.store.all() if item['to'] == self.me]
            said['last'] = f'#{items[-1]["id"]} at {items[-1]["at"]}, read' if items else f'{self.peer} never wrote'
        return said

    def wait(self, args, cancelled, token):
        self.unknown(args, ('seconds',))
        seconds = number(args, 'seconds', 1, MOST_WAIT, WAIT)
        if self.pushing:
            raise Refused(
                f"local_wait: pushes are on ({self.why}): each message of {self.peer}'s comes into the "
                'conversation by itself; local_history shows the last ones'
            )
        start = time.monotonic()
        told = start
        while True:
            said = self.read({}, cancelled, token, how='wait')
            if said['messages']:
                return said
            waited = time.monotonic() - start
            if waited >= seconds:
                said['waited'] = f'{seconds} s, and {self.peer} wrote nothing'
                return said
            if token is not None and time.monotonic() - told >= PROGRESS:
                told = time.monotonic()
                self.write(
                    {
                        'jsonrpc': '2.0',
                        'method': 'notifications/progress',
                        'params': {
                            'progressToken': token,
                            'progress': round(waited, 1),
                            'total': seconds,
                            'message': f'waiting for {self.peer}',
                        },
                    }
                )
            if cancelled.wait(min(self.poll, seconds - waited)):
                raise Cancelled

    def history(self, args, cancelled, token):
        self.unknown(args, ('count', 'before'))
        count = number(args, 'count', 1, MOST_TAKE, HISTORY)
        before = args.get('before')
        if before is not None and (not isinstance(before, int) or isinstance(before, bool) or before < 1):
            raise Refused(f'before is {shown(before)}, not a message id (a whole number from 1)')
        pair = {self.me, self.peer}
        items = [
            item
            for item in self.store.all()
            if {item['from'], item['to']} == pair and (before is None or item['id'] < before)
        ][-count:]
        taken = {name: self.store.how_taken(name) for name in pair}
        return {'messages': [shape(item, item['to'], taken[item['to']]) for item in items]}

    def wake_loop(self):
        """the Codex session told of each message unread, until it took them"""
        last = looks = 0
        trouble = None  # the store's error last said
        while not self.stopping.wait(self.poll):
            try:
                unread = self.store.unread(self.me)
            except (OSError, Broken) as error:
                if str(error) != trouble:
                    trouble = str(error)
                    log(f'wake: the store cannot be read: {error}')
                continue
            trouble = None
            if last and (not unread or unread[0]['id'] > last):  # those it was told of are taken
                last = 0
                self.waker.seen()
            if unread and unread[-1]['id'] > last:
                last = unread[-1]['id']
                self.waker.due('local_read')
            elif self.waker.session is None and looks % 20 == 0:  # the peer's posts say whether it is woken
                self.waker.known()
            looks += 1

    def push_loop(self):
        """each unread message of the peer's pushed into Claude Code, in order, taken first: one whose line cannot
        be written is given back, with the ones after it"""
        trouble = None  # the store's error last said: said once into the conversation, again only when it changes
        while not self.stopping.wait(self.poll):
            try:
                before, mine = self.store.take(self.me, 'push', MOST_TAKE, self.clock())
            except (OSError, Broken, Refused) as error:
                if str(error) != trouble:
                    trouble = str(error)
                    log(f'pushes: the store cannot be read: {error}')
                    said = f"{SERVER} cannot read its store, so {self.peer}'s messages wait: {error}"
                    self.write(
                        {
                            'jsonrpc': '2.0',
                            'method': CHANNEL_PUSH,
                            'params': {'content': said, 'meta': {'kind': 'error'}},
                        }
                    )
                continue
            if trouble is not None:
                trouble = None
                log('pushes: the store reads again')
            last = before
            for item in mine:
                meta = {'kind': 'message', 'from': item['from'], 'id': str(item['id']), 'at': item['at']}
                if 'reply_to' in item:
                    meta['reply_to'] = str(item['reply_to'])
                if not self.write(
                    {'jsonrpc': '2.0', 'method': CHANNEL_PUSH, 'params': {'content': item['text'], 'meta': meta}}
                ):
                    back = self.store.give_back(self.me, last, mine[-1]['id'], self.clock())
                    log(
                        f'pushes: message {item["id"]} could not be written; '
                        + (f'{item["id"]} to {mine[-1]["id"]} are unread again' if back else 'another took more since')
                    )
                    self.stopping.set()
                    return
                last = item['id']
                log(f'pushed {item["id"]}')


def serve(server, reader, write, linger=5.0):
    """reads a message a line until stdin closes; each tools/call runs in a thread of its own"""
    workers = []
    while True:
        line = reader.readline()
        if not line:
            break
        if not line.strip():
            continue
        try:
            message = json.loads(line)
        except ValueError as error:
            write(failure(None, -32700, f'Parse error: {error}'))
            continue
        if isinstance(message, list):
            write(failure(None, -32600, 'Invalid Request: a batch; MCP takes one message a line'))
            continue
        if isinstance(message, dict) and message.get('method') == 'tools/call' and valid_id(message.get('id')):
            worker = threading.Thread(target=server.work, args=(message, server.begin(message['id'])), daemon=True)
            worker.start()
            workers = [each for each in workers if each.is_alive()] + [worker]
            continue
        answer = server.handle(message)
        if answer is not None:
            write(answer)
    server.stop()
    end = time.monotonic() + linger
    for thread in workers + server.threads:
        thread.join(max(0.0, end - time.monotonic()))


def notice(me, unread, folder, default):
    """what the listener prints: a line a message, then what to do"""
    lines = []
    for item in unread:
        text = item['text']
        preview = text if len(text) <= PREVIEW else text[:PREVIEW] + '...'
        reply = f', replying to #{item["reply_to"]}' if 'reply_to' in item else ''
        lines.append(
            f'#{item["id"]} from {item["from"]} at {item["at"]} ({len(text)} letters{reply}): '
            + json.dumps(' '.join(preview.split()), ensure_ascii=False)
        )
    many = f'{len(unread)} message' + ('s' if len(unread) > 1 else '')
    lines.append(
        f'{SERVER}: {many} for {me} unread; local_read takes {"them" if len(unread) > 1 else "it"} whole, then start '
        f'this listener again: {listen_command(me, None if default else folder)}'
    )
    return '\n'.join(lines)


def listen(me, store, out, default=True, poll=POLL, parent=None):
    """the listener: 0 once a message to me is unread, printed; 1 when the store cannot be read, is not there (each
    server makes its folder as it starts: one missing is a server that never ran, or a sandbox that hides it), or
    the process that started it is gone (its parent changed), said"""
    parent = os.getppid() if parent is None else parent
    if not store.folder.is_dir():
        print(
            f"{SERVER}: {me}'s listener finds no store at {store.folder}: no {SERVER} server has run there, or a "
            "sandbox hides it (agy's run_command: run it with BypassSandbox)",
            file=out,
            flush=True,
        )
        return 1
    while True:
        try:
            unread = store.unread(me)
        except OSError as error:
            print(
                f"{SERVER}: {me}'s listener cannot read {error.filename or store.folder}: "
                f"{error.strerror or error}; in a sandbox (agy's run_command) run it with BypassSandbox",
                file=out,
                flush=True,
            )
            return 1
        except Broken as error:
            print(f"{SERVER}: {me}'s listener stops: {error}", file=out, flush=True)
            return 1
        if unread:
            print(notice(me, unread, store.folder, default), file=out, flush=True)
            return 0
        if os.getppid() != parent:
            print(f"{SERVER}: {me}'s listener stops: the session that started it is gone", file=out, flush=True)
            return 1
        time.sleep(poll)


def main(argv=None):
    global SERVER
    parser = argparse.ArgumentParser(
        prog='wimsylocal.py', description='a channel between two agent sessions on this machine, with no network'
    )
    parser.add_argument('--as', dest='me', required=True, help="this side's name (aogo, gena)")
    parser.add_argument('--to', dest='peer', help="the other side's name: the server's, not the listener's")
    parser.add_argument('--listen', action='store_true', help='wait for a message to --as, print it and end')
    parser.add_argument('--state', help=f"the store's folder (default: {default_folder()}, named after --server)")
    parser.add_argument(
        '--server',
        default=DEFAULT_SERVER,
        help=f"this server's name, as Claude Code's {DEV_FLAG} gives it (server:NAME) and its store's folder is named "
        f'(default {DEFAULT_SERVER}); the listener takes the same one',
    )
    parser.add_argument('--version', action='version', version=f'{SERVER} {VERSION}')
    options = parser.parse_args(argv)
    try:
        SERVER = checked_name(options.server, '--server')
        me = checked_name(options.me, '--as')
        if options.listen and options.peer is not None:
            raise Refused(f'--to is {shown(options.peer)}: the listener takes none, it waits for any message to {me}')
        if not options.listen:
            if options.peer is None:
                raise Refused('--to is missing: the server talks with one peer (--to gena)')
            peer = checked_name(options.peer, '--to')
            if peer == me:
                raise Refused(f'--to is {shown(peer)}, the same as --as: a side talks with another')
    except Refused as error:
        parser.error(str(error))
    folder = Path(options.state).expanduser() if options.state else default_folder()
    store = Store(folder)
    if options.listen:
        sys.exit(listen(me, store, sys.stdout, default=options.state is None))
    try:
        store.make()  # before the client's first call: the listener takes a missing folder for a hidden one
    except (Refused, OSError) as error:
        sys.exit(f'{SERVER}: the store cannot be used: {error}')
    write = LineWriter(sys.stdout.buffer)
    serve(Server(me, peer, store, write, default=options.state is None), sys.stdin.buffer, write)


if __name__ == '__main__':
    main()
