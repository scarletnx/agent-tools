"""A single, opt-in build message. No free-form status text goes to Discord."""

import fcntl
import json
import re
from pathlib import Path
import subprocess
import time


NAMES = {'as56': 'Asugo', 'aogo': 'Aogo', 'asuto': 'Asuto', 'geina': 'Geina', 'gena': 'Gena'}
TASKS = ('emulator', 'machines', 'tests', 'test', 'measure', 'benchmark', 'build', 'kit', 'plans',
         'search', 'rebase', 'edge', 'memwin', 'emitx86', 'check', 'lint')
SYSTEMS = frozenset(('a2600 amiga android apple2 atari800 bbcmicro c64 coco coleco cpc cps1 ctr dreamcast '
                     'gb gba gbc gc ios jaguar mac md msx1 n64 nds neogeo nes ngage nx ounce pce pcfx '
                     'ps1 ps2 ps3 ps4 ps5 psp saturn sg1000 sms st threedo vita vb vectrex wii wiiu '
                     'x360 xbox xone xsx zeebo zxspec').split())
TITLE = 'Build queue'
OTHERS = ('GitHub', 'FreeBSD server', 'PS3', 'Phones')


def description(label, leaks):
    if leaks(label):
        return 'Team  a private run'
    if '/' in label or '\\' in label:
        return 'Team  work'
    words = re.findall('[a-z0-9]+', label.lower())
    name = NAMES.get(words[0], 'Team') if words else 'Team'
    system = next((w for w in words if w in SYSTEMS), '')
    task = next((t for t in TASKS if t in words), '')
    # Accept explicit references, or leading team conventions. Never extract
    # numbers from paths, arbitrary command arguments, timestamps or PIDs.
    refs = re.findall(r'(?i)(?:^|\s)(?:#|(?:pr|issue)[ #]*)([1-9][0-9]{3,4})(?=\s|$)', label)
    if words and words[0] in NAMES:
        leading = re.match(r'(?i)^\w+:?\s+(?:emitx86-)?((?:[1-9][0-9]{3,4}(?:\s+|$))+)', label)
        if leading and task:
            refs = leading[1].split() + refs
    links = ' '.join(f'[#{n}](https://github.com/scarletnx/xspe/issues/{n})' for n in list(dict.fromkeys(refs))[:2])
    task = 'check machines' if task == 'machines' else task
    return '  '.join(filter(None, (name, links, ' '.join(filter(None, (system, task))) or 'work')))


def public_job(job, leaks):
    kind = job['kind']
    lane = kind if kind.startswith('slot') else job['place'] + ' ' + kind
    why = job['reason']
    if job['position']:
        why += f" #{int(job['position'])}"
    when = f"<t:{int(job['since'])}:R>" if job['since'] else ''
    return '  '.join(filter(None, (description(job['label'], leaks), lane, why, when)))


def render(data, leaks):
    fields = []
    for key, title in (('cpu', 'Processor'), ('memory', 'Memory'), ('gpu', 'Graphics card')):
        value = data[key]
        meter = 'n/a'
        if value is not None:
            count = min(10, max(0, round(value / 10)))
            meter = f'**{int(value)}%**\n' + '\u25b0' * count + '\u25b1' * (10 - count)
        if key == 'memory' and data.get('free_gb') is not None:
            meter += f"\n{data['free_gb']:.1f} GB free"
        elif data.get(key + '_temp') is not None:
            meter += f"\n{int(data[key + '_temp'])} \u00b0C"
        fields.append(dict(name=title, value=meter, inline=True))
    for running, title in ((True, 'Running now'), (False, 'In line')):
        group = [public_job(job, leaks) for job in data['jobs'] if job['running'] == running]
        rows = []
        for item in group:
            if len('\n'.join(rows + [item])) > 990:
                rows.append(f'and {len(group) - len(rows)} more')
                break
            rows.append(item)
        fields.append(dict(name=f'{title} ({len(group)})', value='\n'.join(rows) or 'None', inline=False))
    other = data.get('other', {})
    line = '   '.join(name + (' busy' if other[name] else ' free') for name in OTHERS if name in other)
    if line:
        fields.append(dict(name='Other machines', value=line, inline=False))
    full = data.get('full') or any(not j['running'] for j in data['jobs'])
    color = 0x87909D if not data['jobs'] else 0xE8B44C if full else 0x55BA88
    return dict(title=TITLE, color=color, fields=fields, footer={'text': 'Last reading'},
                timestamp=time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(data['sampled'])))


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
        key = (body['color'], body['fields']) if data['jobs'] else body['fields'][3:]
        if self.sent is not None and now - self.sent < (60 if self.last == key else 15):
            return
        if any(self.tools.leaks(field['value']) for field in body['fields']):
            raise ValueError('unsafe board')
        payload = {'content': '', 'embeds': [body], 'allowed_mentions': {'parse': []}}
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
            if recent and (recent[0].get('content', '').startswith('**Build queue**\n') or
                           any(e.get('title') == TITLE for e in recent[0].get('embeds', []))):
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
