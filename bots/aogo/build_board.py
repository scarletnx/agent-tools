"""A single, opt-in build message. No free-form status text goes to Discord."""

import fcntl
import json
from pathlib import Path
import subprocess
import time


NAMES = {'as56': 'Asugo', 'aogo': 'Aogo', 'asuto': 'Asuto', 'geina': 'Geina', 'gena': 'Gena'}
TASKS = ('build', 'test', 'tests', 'measure', 'benchmark', 'check', 'lint', 'kit')
TITLE = '**Build queue**'


def public_job(job, leaks):
    label = job['label']
    words = label.lower().replace(':', ' ').split()
    name = NAMES.get(words[0], 'Team') if words else 'Team'
    task = next((t for t in TASKS if t in words), 'work')
    if leaks(label):
        name, task = 'Team', 'a private run'
    kind = job['kind']
    lane = kind if kind.startswith('slot') else job['place'] + ' ' + kind
    why = job['reason']
    if job['position']:
        why += f" #{job['position']}"
    since = job['since'] or '--:--:--'
    return f"{name} | {task} | {lane} | {job['priority']} | {since}" + (f' | {why}' if why else '')


def render(data, leaks):
    def percent(key):
        value = data[key]
        return 'n/a' if value is None else f'{int(value)}%'

    lines = [TITLE, f"CPU {percent('cpu')}   Memory {percent('memory')}   GPU {percent('gpu')}"]
    for running, title in ((True, 'Running'), (False, 'Waiting')):
        group = [public_job(job, leaks) for job in data['jobs'] if job['running'] == running]
        lines.append(f'**{title} ({len(group)})**')
        lines.extend(group[:9])
        if len(group) > 9:
            lines.append(f'and {len(group) - 9} more')
    return '\n'.join(lines)


def snapshot():
    lock = Path(__file__).resolve().parents[2] / 'tools' / 'lock.sh'
    result = subprocess.run(['bash', str(lock), 'status', '--json'], capture_output=True,
                            timeout=12, check=True)
    return json.loads(result.stdout)


class Board:
    def __init__(self, tools, folder, error):
        self.tools, self.error = tools, error
        channel = tools.settings.board_channel
        self.path = f'/channels/{channel}/messages'
        self.file = folder / f'board-{channel}'
        self.last = None
        self.sent = None

    def update(self, data, now):
        body = render(data, self.tools.leaks)
        # An idle machine still has fluctuating CPU readings.
        key = body if data['jobs'] else 'idle'
        if self.sent is not None and now - self.sent < (60 if self.last == key else 15):
            return
        content = body + f"\nLast reading <t:{int(data['sampled'])}:T>"
        if len(content) > 2000 or self.tools.leaks(content):
            raise ValueError('unsafe board')
        payload = {'content': content, 'allowed_mentions': {'parse': []}}
        message = self.file.read_text().strip() if self.file.exists() else ''
        if message and not message.isdecimal():
            message = ''
        if message:
            try:
                self.tools.discord('PATCH', self.path + '/' + message, payload)
            except self.error as exc:
                if exc.status != 404 or exc.code != 10008:
                    raise
                message = ''
        if not message:
            # Recover a successful POST whose reply or local state was lost.
            recent = self.tools.discord('GET', self.path, limit=1)
            if recent and recent[0].get('content', '').startswith(TITLE + '\n'):
                me = self.tools.discord('GET', '/users/@me')
                if recent[0]['author']['id'] == me['id']:
                    message = recent[0]['id']
                    self.tools.discord('PATCH', self.path + '/' + message, payload)
            if not message:
                message = self.tools.discord('POST', self.path, payload)['id']
            tmp = self.file.with_suffix('.tmp')
            tmp.write_text(message)
            tmp.replace(self.file)
        self.last, self.sent = key, now

    def run(self, stop, log):
        # Several sessions may listen on this machine. Only one owns the message.
        with self.file.with_suffix('.lock').open('a') as guard:
            while not stop.is_set():
                try:
                    fcntl.flock(guard, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except BlockingIOError:
                    stop.wait(15)
            while not stop.is_set():
                delay = 15
                try:
                    data = snapshot()
                    if stop.is_set():
                        break
                    previous = self.sent
                    self.update(data, time.monotonic())
                    if self.sent != previous:
                        self.sent = time.monotonic()
                except Exception as exc:
                    # The REST client handles normal 429s. Respect longer delays too.
                    log('board update failed: ' + type(exc).__name__)
                    delay = max(60, getattr(exc, 'retry_after', 0))
                stop.wait(delay)
