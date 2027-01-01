"""How an event reaches a session of OpenAI's Codex CLI, which takes no push from an MCP server: as a message in the
session's own queue. Codex starts a turn on it at once when the session is idle, and after the turn that runs when it is
not (CLI 0.179.0, its app-server 0.180.0).

The event is the one a claude/channel gets, its text and its meta, written as Claude Code shows it to its model (event).
Who may reach the session, and what the event says, is settled before it comes here: in aogowimsy.py for AsutoWimsy, in
wimsylocal.py for another session on this machine. This file delivers, and finds the session.

The queue is the app-server's (thread/queue/add). `codex queue` would take the message as an argument, which every
program sees in the list of processes, and which cmd.exe reads as commands on Windows (npm's codex.cmd). So it goes by
standard input: through `codex app-server proxy` to the app-server that runs the sessions, or, where none runs, through
`codex app-server`, which writes the same queue, and the session's own Codex reads it there.
"""

import base64
import contextlib
import json
import os
import queue
import re
import subprocess
import tempfile
import threading
import time
import uuid
from pathlib import Path
from xml.sax.saxutils import escape

import system  # aogo/system.py: who imports this has that folder on its path

CLIENT = 'codex-mcp-client'  # the clientInfo name of Codex's MCP client
SESSION = re.compile(r'[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}')  # a session's id
TAG = re.compile(r'<(?=\s*/?\s*channel)', re.IGNORECASE)  # the start of an event's own tag, inside its text
BREAKS = re.compile('[\x00-\x1f\x7f-\x9f\u2028\u2029]')  # what ends a line or draws nothing, in an attribute
QUOTES = {'"': '&quot;', "'": '&apos;'}
MOST_WAIT = 60.0  # seconds an answer of the app-server may take
MOST_TEXT = 1 << 19  # letters one message of the queue takes: half of Codex's own limit
RETRY = (0.5, 60.0)  # seconds before another try, doubled each time, from the first to the second
QUIET = 4.0  # at the start no session is listed until its servers answer: not said before a pause this long


class Wrong(Exception):
    """why nothing was delivered"""


class Refused(Wrong):
    """the app-server answered a request with an error"""


def event(source, content, meta):
    """an event's text and meta as Claude Code shows a claude/channel's to its model; a tag in the text ends nothing"""
    fields = {'source': source, **meta}.items()
    said = ''.join(f' {key}="{escape(BREAKS.sub(" ", str(value)), QUOTES)}"' for key, value in fields)
    return f'<channel{said}>\n{TAG.sub("&lt;", content)}\n</channel>'


class AppServer:
    """requests to Codex's app-server, by the standard input and output of the program that reaches it. running: it is
    the one that runs the sessions, which speaks WebSocket; else one of our own, a JSON a line"""

    def __init__(self, home):
        codex = system.program('codex')
        if codex is None:
            raise Wrong(f'codex is not on the PATH of this server ({os.environ.get("PATH")})')
        said = []
        for self.running, args in ((True, ('app-server', 'proxy')), (False, ('app-server',))):
            try:
                return self._open(codex, args, home)
            except Wrong as error:
                said.append(str(error))
        raise Wrong('; '.join(said))

    def _open(self, codex, args, home):
        self.name, self.asked, self.got, self.writing = f'codex {" ".join(args)}', 0, queue.Queue(), threading.Lock()
        self.errors = tempfile.TemporaryFile()
        try:
            self.process = subprocess.Popen(
                [codex, *args],
                env=os.environ | {'CODEX_HOME': str(home)},
                cwd=home if home.is_dir() else None,  # not a project's folder, where a codex.cmd looks for node first
                creationflags=system.NO_WINDOW,
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=self.errors,
            )
        except OSError as error:
            self.errors.close()
            raise Wrong(f'{self.name} did not start: {error}') from None
        self.reader = threading.Thread(target=self._read, daemon=True)
        self.reader.start()
        try:
            if self.running:
                key = base64.b64encode(os.urandom(16)).decode()
                self._write(
                    'GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n'
                    f'Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n'.encode()
                )
                self._answer('the WebSocket handshake')  # a frame sent before it is lost
            about = {'name': 'agent-tools', 'title': 'agent-tools', 'version': '1'}
            self.call('initialize', {'clientInfo': about, 'capabilities': {'experimentalApi': True}})
            self._say({'method': 'initialized'})
        except BaseException:
            self.close()
            raise

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()

    def close(self):
        with contextlib.suppress(OSError):
            self.process.stdin.close()
        try:
            self.process.wait(5)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait()
        self.reader.join(1)
        if not self.reader.is_alive():
            self.process.stdout.close()
        self.errors.close()

    def call(self, method, params):
        """a request's result"""
        self.asked += 1
        self._say({'id': self.asked, 'method': method, 'params': params})
        return self._answer(method)

    def _answer(self, method):
        """the result of the request asked last"""
        end = time.monotonic() + MOST_WAIT
        while True:
            try:
                got = self.got.get(timeout=max(0, end - time.monotonic()))
            except queue.Empty:
                raise Wrong(f'{self.name} did not answer {method} within {MOST_WAIT:g} s') from None
            if not isinstance(got, dict):
                raise self._ended(got)
            if got.get('id') != self.asked or 'method' in got:
                continue  # a notification, or a request of its own, which goes to every client
            if 'error' in got:
                raise Refused(f'{method}: {got["error"].get("message")}')
            return got.get('result') or {}

    def _ended(self, error):
        """what to raise once the program reads or writes no more: its own last words when it left any"""
        with contextlib.suppress(subprocess.TimeoutExpired):
            self.process.wait(1)
        size = self.errors.seek(0, os.SEEK_END)
        self.errors.seek(max(0, size - 400))
        said = ' '.join(self.errors.read().decode(errors='replace').split())
        return Wrong(f'{self.name}: {said or error or "it ended"}')

    def _say(self, message):
        data = json.dumps(message).encode()
        if self.running:
            self._frame(1, data)
        else:
            self._write(data + b'\n')

    def _write(self, data):
        try:
            with self.writing:
                self.process.stdin.write(data)
                self.process.stdin.flush()
        except (OSError, ValueError) as error:
            raise self._ended(error) from None

    def _frame(self, kind, data):
        """a whole WebSocket frame, masked as a client's must be (RFC 6455)"""
        size, mask = len(data), os.urandom(4)
        if size < 126:
            length = bytes([128 | size])
        elif size < 1 << 16:
            length = bytes([254]) + size.to_bytes(2, 'big')
        else:
            length = bytes([255]) + size.to_bytes(8, 'big')
        masked = int.from_bytes(data, 'big') ^ int.from_bytes((mask * (size // 4 + 1))[:size], 'big')
        self._write(bytes([128 | kind]) + length + mask + masked.to_bytes(size, 'big'))

    def _read(self):
        """each message into got, and last of all what ended them"""
        end = None
        try:
            for text in self._frames() if self.running else self.process.stdout:
                self.got.put(json.loads(text))
        except (OSError, ValueError, EOFError, Wrong) as error:
            end = error
        self.got.put(end)

    def _frames(self):
        status = self.process.stdout.readline()
        while self.process.stdout.readline().strip():
            pass
        if b' 101 ' not in status:
            raise EOFError(f'it answered {status[:80]!r}, no WebSocket')
        yield b'{"id": 0}'  # _open waits for it
        whole = b''
        while True:
            first, size = self._exact(2)
            if size > 125:
                size = int.from_bytes(self._exact(2 if size == 126 else 8), 'big')
            data, kind = self._exact(size), first & 15
            if kind == 8:
                return
            if kind == 9:
                self._frame(10, data)
            elif kind < 2:
                whole += data
                if first & 128:
                    yield whole
                    whole = b''

    def _exact(self, count):
        data = self.process.stdout.read(count)
        if len(data) < count:
            raise EOFError('it closed the connection')
        return data


def thread_of(meta):
    """(the session, the thread) a tools/call came from, as Codex says in its _meta: two of them in a sub-agent's, whose
    session is its root's. None where it says none"""
    said = [meta.get(key) if isinstance(meta, dict) else None for key in ('sessionId', 'threadId')]
    session, thread = (each if isinstance(each, str) and SESSION.fullmatch(each) else None for each in said)
    return session or thread, thread or session


def parents(pid, proc):
    """pid and the processes above it, from /proc; what it can tell"""
    found = []
    while pid > 1 and pid not in found:
        found.append(pid)
        try:
            text = (Path(proc) / str(pid) / 'stat').read_text(encoding='utf-8', errors='replace')
            pid = int(text[text.rindex(')') + 1 :].split()[1])
        except (OSError, ValueError, IndexError):
            break
    return found


def codex_home(pid, proc):
    """the CODEX_HOME of the Codex above pid, or None: Codex does not hand it to its MCP servers"""
    for each in parents(pid, proc):
        try:
            data = (Path(proc) / str(each) / 'environ').read_bytes()
        except OSError:
            continue
        for item in data.split(b'\0'):
            if item.startswith(b'CODEX_HOME='):
                return os.fsdecode(item.split(b'=', 1)[1])
    return None


def opened(pid, proc, home):
    """the sessions whose file (a rollout, a lock) a process above pid has open: those of the Codex it runs in, from
    /proc. Windows: those open in any Codex, its own among them. macOS: none"""
    if system.WINDOWS:
        locks = (home / 'thread-writer-locks').glob('*.lock')
        return {path.stem for path in locks if SESSION.fullmatch(path.stem) and system.written_elsewhere(path)}
    found = set()
    for each in parents(pid, proc):
        folder = Path(proc) / str(each) / 'fd'
        try:
            names = os.listdir(folder)
        except OSError:
            continue
        for name in names:
            with contextlib.suppress(OSError):  # closed meanwhile
                path = os.path.basename(os.readlink(folder / name))
                if path.endswith(('.jsonl', '.lock')):
                    found.update(SESSION.findall(path))
    return found


def held(path):
    """an open descriptor of path with its lock, or None while another process has it"""
    file = os.open(path, os.O_RDWR | os.O_CREAT, 0o600)
    if system.lock(file, wait=False):
        return file
    os.close(file)
    return None


def awake(folder, name):
    """whether a server that runs delivers to a session for name from this folder"""
    for path in Path(folder).glob(f'{name}-*.codex'):
        file = held(path)
        if file is None:
            return True
        system.unlock(file)
    return False


class Waker:
    """delivers a server's events to its session, in order, each once. What comes while the session works joins what
    already waits in its queue, so one turn reads all of it.

    The session is the one whose connection to this server has its mark: a random word in the version this server
    answers initialize with (version), which the app-server tells of each session's servers. Where no app-server runs
    the sessions, it is the one open in this Codex, when that is one alone. And a tools/call says where it came from
    (met). Nothing is delivered on a guess. Codex starts a sub-agent a server of its own, which delivers nothing: its
    session's does. While the session is known, folder has <name>-<session>.codex, locked, which tells the other side
    of a wimsylocal pair (awake).

    trouble: why nothing is delivered, or None"""

    def __init__(self, source, folder, name, log, parent=None, proc=Path('/proc')):
        self.source, self.folder, self.name, self.log = source, Path(folder), name, log
        self.parent, self.proc = os.getppid() if parent is None else parent, proc
        self.mark = uuid.uuid4().hex[:12]
        self.guard, self.work = threading.Condition(), threading.Lock()
        self.waiting = []  # events given and not delivered
        self.last = None  # the message last put in the queue: its session, its id there, its text
        self.pause, self.again = RETRY[0], 0.0  # the seconds after the next failure, and when to try next
        self.session = self.file = self.thread = self.trouble = None
        self.closed = False

    def version(self, number):
        """this server's version, with its mark"""
        return f'{number}+{self.mark}'

    def start(self):
        """delivers what give() gets from now on; it looks for the session at once, so that the log names it early"""
        with self.guard:
            if self.thread is None and not self.closed:
                self.thread = threading.Thread(target=self._run, daemon=True)
                self.thread.start()

    def give(self, content, meta):
        """an event to deliver, in its turn. Whether it will be"""
        with self.guard:
            if not self.closed:
                self.waiting.append(event(self.source, content, meta))
                self.guard.notify_all()
            return not self.closed

    def ready(self):
        """whether deliver may go now: the session is known, or found by this look, and no failure's pause runs"""
        if self.closed or time.monotonic() < self.again:
            return False
        return self.session is not None or self.deliver([])

    def deliver(self, texts):
        """events, each as event() writes it, in the session's queue now. Whether they are: if not, trouble says why"""
        try:
            self._deliver(texts)
        except Exception as error:  # noqa: BLE001 - an answer of another shape too: the session has to hear why
            self.again, self.pause = time.monotonic() + self.pause, min(self.pause * 2, RETRY[1])
            why = error if isinstance(error, Wrong) else f'{type(error).__name__}: {error}'
            text = f'nothing reaches the session: {why}'
            if text != self.trouble and (texts or self.pause > QUIET) and not self.closed:
                self.trouble = text  # the same one again is not logged again
                self.log(f'deliver: {text}')
            return False
        self.pause, self.trouble = RETRY[0], None
        return True

    def met(self, meta):
        """a tools/call's _meta: its session is this server's"""
        session, thread = thread_of(meta)
        if session != thread and not self.closed:
            self.close()
            self.trouble = None
            self.log(f"deliver: nothing from here, a sub-agent's server: session {session} has its own")
        elif session is not None and session != self.session and not self.closed:
            self._take(session, 'one of its calls')

    def close(self):
        with self.guard:
            self.closed = True
            self.guard.notify_all()

    def _run(self):
        while True:
            with self.guard:
                while not self.closed:
                    wanted, left = self.waiting or self.session is None, self.again - time.monotonic()
                    if wanted and left <= 0:
                        break
                    self.guard.wait(left if wanted else None)
                if self.closed:
                    return
                count, size = 0, 0
                for text in self.waiting:
                    size += len(text)
                    if count and size > MOST_TEXT:
                        break
                    count += 1
                texts = self.waiting[:count]
            if self.deliver(texts):
                with self.guard:
                    del self.waiting[:count]

    def _deliver(self, texts):
        with self.work, AppServer(self._home()) as server:
            if self.session is None:
                self._take(*self._find(server))
            if not texts:
                return
            session, text = self.session, '\n'.join(texts)
            if self.last and self.last[0] == session and len(self.last[2]) + len(text) < MOST_TEXT:
                _, item, before = self.last
                with contextlib.suppress(Refused):  # the session has begun on it
                    both = f'{before}\n{text}'
                    server.call('thread/queue/update', self._input(session, both) | {'queuedSubmissionId': item})
                    self.last = session, item, both
                    self.log(f'deliver: {len(texts)} more in the message that waits in the queue of session {session}')
                    return
            # Accepted but its answer lost (MOST_WAIT, a proxy that ends), it goes again and comes twice. The same id
            # again would not help: codex 0.179 queues each, and thread/queue/list no longer has what a turn has taken.
            asked = self._input(session, text) | {'clientUserMessageId': str(uuid.uuid4())}
            item = server.call('thread/queue/add', asked)['queuedSubmission']['id']
            self.last = session, item, text
            self.log(f'deliver: {len(texts)} in the queue of session {session}')

    def _input(self, session, text):
        return {'threadId': session, 'input': [{'type': 'text', 'text': text, 'text_elements': []}]}

    def _find(self, server):
        """this server's session, and how it is known"""
        if server.running:
            found, how = self._marked(server), 'its connection'
            none = 'no session of Codex has this server among its connections'
        else:
            found, how = opened(self.parent, self.proc, self._home()), 'the one open'
            none = 'no session is seen open in this Codex'
        if len(found) != 1:
            many = f'{len(found)} sessions may be the one ({", ".join(sorted(found))})'
            raise Wrong(f'{many if found else none}; a call of any of its tools tells which one it is')
        (session,) = found
        try:
            server.call('thread/read', {'threadId': session})
        except Refused as error:  # with no app-server beside it, Codex reads a session's file, made by its first turn
            raise Wrong(f'{error}; a session takes messages from its first turn on') from None
        return session, how

    def _marked(self, server):
        """the sessions that have this server, by its mark. Sub-agents are left out, as asking one starts its servers;
        and each is asked by a server's name: without one Codex would start, for a moment, each server its config has
        and the session has not"""
        config = server.call('config/read', {'cwd': os.getcwd()}).get('config') or {}
        names = [name for name, entry in (config.get('mcp_servers') or {}).items() if entry.get('command')]
        found = set()
        for thread in server.call('thread/loaded/list', {}).get('data') or []:
            if server.call('thread/read', {'threadId': thread})['thread']['sessionId'] != thread:
                continue
            for name in names:
                asked = {'threadId': thread, 'serverName': name, 'detail': 'toolsAndAuthOnly'}
                for each in server.call('mcpServerStatus/list', asked).get('data') or []:
                    if str((each.get('serverInfo') or {}).get('version')).endswith(f'+{self.mark}'):
                        found.add(thread)
        return found

    def _take(self, session, how):
        """the session to deliver to from now on"""
        with self.guard:
            if self.file is not None:
                system.unlock(self.file)
            self.session, self.file, self.again, self.trouble = session, None, 0.0, None
            try:
                self.folder.mkdir(mode=0o700, parents=True, exist_ok=True)
                mine = self.folder / f'{self.name}-{session}.codex'
                self.file = held(mine)
                for path in self.folder.glob(f'{self.name}-*.codex'):
                    if path != mine and (file := held(path)) is not None:  # its server ended
                        system.unlock(file)
                        with contextlib.suppress(PermissionError):  # Windows: another looks at it
                            path.unlink(missing_ok=True)
            except OSError as error:  # it is delivered to all the same; the other side is told that nothing waits
                self.log(f'deliver: the mark of session {session} was not written: {error}')
            self.guard.notify_all()
        self.log(f'deliver: session {session} is this server\'s, by {how}')

    def _home(self):
        """the CODEX_HOME of the Codex this server runs in, its default when it has none"""
        found = os.environ.get('CODEX_HOME') or codex_home(self.parent, self.proc)
        return Path(found) if found else Path.home() / '.codex'
