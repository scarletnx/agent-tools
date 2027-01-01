"""A `codex` for the tests: a program first on the PATH that answers `codex app-server proxy` (the WebSocket of the
app-server that runs the sessions) and `codex app-server` (one of its own, a JSON a line) as CLI 0.179.0 does, for what
codex_queue.py asks. Its state is a JSON file in the test's folder, which the test reads and writes with FakeCodex."""

import base64
import contextlib
import hashlib
import json
import os
import sys
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / 'aogo'))
import system

START = {
    'daemon': True,  # an app-server runs the sessions
    'idle': False,  # a message starts a turn at once
    'wrong': None,  # what every thread/queue/add is answered with, an error
    'threads': {},  # a loaded thread's id: its root, and the version each of its servers answered, by name
    'config': {},  # the config's mcp_servers
    'queue': [],  # the messages that wait: [id, thread, text]
    'turns': [],  # those a turn began on
    'runs': [],  # each run's arguments and CODEX_HOME
    'asked': [],  # each request: its method and params
}


@contextlib.contextmanager
def state(folder):
    """the state, written back at the end, one process at a time"""
    lock = os.open(Path(folder) / 'state.lock', os.O_RDWR | os.O_CREAT, 0o600)
    try:
        system.lock(lock)
        path = Path(folder) / 'state.json'
        now = json.loads(path.read_text(encoding='utf-8')) if path.exists() else dict(START)
        yield now
        path.write_text(json.dumps(now), encoding='utf-8')
    finally:
        system.unlock(lock)


class FakeCodex:
    """the fake on the PATH of a test, first, with a CODEX_HOME of its own"""

    def __init__(self, case):
        folder = tempfile.TemporaryDirectory(prefix='as-')
        case.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)
        self.home = self.folder / 'home'
        self.home.mkdir()
        program = self.folder / ('codex.py' if system.WINDOWS else 'codex')
        program.write_text(
            f'#!{sys.executable}\nimport sys\nsys.path.insert(0, {str(HERE)!r})\n'
            f'import fake_codex\nfake_codex.main({str(self.folder)!r}, sys.argv[1:])\n'
        )
        program.chmod(0o755)
        if system.WINDOWS:  # as npm puts it there
            (self.folder / 'codex.cmd').write_text(f'@"{sys.executable}" "{program}" %*\n')
        for key, value in (('PATH', f'{self.folder}{os.pathsep}{os.environ["PATH"]}'), ('CODEX_HOME', str(self.home))):
            before = os.environ.get(key)
            case.addCleanup(os.environ.pop, key, None) if before is None else case.addCleanup(
                os.environ.__setitem__, key, before
            )
            os.environ[key] = value

    def set(self, **values):
        with state(self.folder) as now:
            now.update(values)

    def get(self, key):
        with state(self.folder) as now:
            return now[key]

    def opens(self, thread, root=None, **servers):
        """a thread loaded in the app-server, with these servers of the config: name=the version it answered"""
        with state(self.folder) as now:
            now['threads'][thread] = {'root': root or thread, 'servers': servers}
            now['config'].update({name: {'command': 'python3'} for name in servers})

    def begins(self):
        """the session's next turn: it takes the oldest message that waits"""
        with state(self.folder) as now:
            now['turns'].append(now['queue'].pop(0))

    def messages(self):
        """every message a session was given, a turn's each: [thread, text]"""
        with state(self.folder) as now:
            return [item[1:] for item in now['turns'] + now['queue']]


class Wrong(Exception):
    pass


def answer(now, method, params):
    """a request's result"""
    now['asked'].append([method, params])
    if method == 'initialize':
        return {'userAgent': 'fake'}
    if method == 'config/read':
        return {'config': {'mcp_servers': now['config']}}
    if method == 'thread/loaded/list':
        return {'data': list(now['threads'])}
    if method == 'thread/read':
        thread = now['threads'].get(params['threadId'])
        return {'thread': {'id': params['threadId'], 'sessionId': thread['root'] if thread else params['threadId']}}
    if method == 'mcpServerStatus/list':
        version = now['threads'][params['threadId']]['servers'].get(params['serverName'])
        return {'data': [{'name': params['serverName'], 'serverInfo': {'version': version}}] if version else []}
    if now['wrong']:
        raise Wrong(now['wrong'])
    text = params['input'][0]['text']
    if method == 'thread/queue/update':
        for item in now['queue']:
            if item[0] == params['queuedSubmissionId']:
                item[2] = text
                return {}
        raise Wrong('queued submission not found')
    if method == 'thread/queue/add':
        item = [f'item-{len(now["turns"]) + len(now["queue"])}', params['threadId'], text]
        now['turns' if now['idle'] else 'queue'].append(item)
        return {'queuedSubmission': {'id': item[0]}}
    raise Wrong(f'unknown method {method}')


def main(folder, argv):
    with state(folder) as now:
        now['runs'].append([argv, os.environ.get('CODEX_HOME')])
        daemon = now['daemon']
    if argv == ['app-server', 'proxy']:
        if not daemon:
            sys.exit('Error: failed to connect to socket at app-server-control.sock')
        receive, send = web_socket()
    elif argv == ['app-server']:
        receive, send = sys.stdin.buffer.readline, lambda data: sys.stdout.buffer.write(data + b'\n')
    else:
        sys.exit(f'error: unrecognized arguments {argv}')
    while data := receive():
        message = json.loads(data)
        if 'id' not in message:
            continue
        send(b'{"method": "configWarning", "params": {}}')  # notifications come between
        with state(folder) as now:
            try:
                said = {'id': message['id'], 'result': answer(now, message['method'], message['params'])}
            except Wrong as error:
                said = {'id': message['id'], 'error': {'code': -32600, 'message': str(error)}}
        send(json.dumps(said).encode())
        sys.stdout.buffer.flush()


def web_socket():
    """(receive, send) over standard input and output, after the upgrade: a client's whole masked frames in, a server's
    out, each long one in two, and a ping before it"""
    asked = b''
    while not asked.endswith(b'\r\n\r\n'):
        asked += os.read(0, 4096)
        if b'\r\n\r\n' in asked[:-4]:
            sys.exit('a frame before the answer, which the real one drops')
    fields = dict(line.split(': ', 1) for line in asked.decode().splitlines() if ': ' in line)
    key = fields['Sec-WebSocket-Key'] + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11'
    accept = base64.b64encode(hashlib.sha1(key.encode()).digest()).decode()
    sys.stdout.buffer.write(
        f'HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nSec-WebSocket-Accept: {accept}\r\n\r\n'.encode()
    )
    sys.stdout.buffer.flush()
    read = sys.stdin.buffer.read

    def receive():
        while True:
            head = read(2)
            if len(head) < 2:
                return b''
            if not head[1] & 128:
                sys.exit('a frame with no mask')
            size = head[1] & 127
            if size > 125:
                size = int.from_bytes(read(2 if size == 126 else 8), 'big')
            mask, data = read(4), read(size)
            data = bytes(byte ^ mask[place % 4] for place, byte in enumerate(data))
            if head[0] == 129:
                return data
            if head[0] != 138:  # the answer to the ping
                sys.exit(f'a frame of kind {head[0]}')

    def frame(kind, data):
        size = len(data)
        length = bytes([size]) if size < 126 else b'\x7e' + size.to_bytes(2, 'big')
        sys.stdout.buffer.write(bytes([kind]) + length + data)

    def send(data):
        frame(137, b'still there?')
        half = len(data) // 2
        frame(1, data[:half])
        frame(128, data[half:])

    return receive, send


def until(check, what, seconds=30.0):  # a program's start takes a second on a busy Windows
    end = time.monotonic() + seconds
    while not check():
        if time.monotonic() > end:
            raise AssertionError(f'{what} did not happen in {seconds} s')
        time.sleep(0.01)
