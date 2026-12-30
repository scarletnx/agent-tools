"""Local JSON snapshot of the lock.sh status rows used by agent-board."""

import json
import os
from pathlib import Path
import re
import sys
import time


def jobs(lines):
    rows = {}
    place = row = None
    for line in lines:
        if not line.startswith(' '):
            place = next((name for name in ('CPU', 'GPU', 'Build slots', 'Builds and tests', 'Device')
                          if line.startswith(name)), None)
            row = None
            continue
        if not place:
            continue
        match = re.match(r'^  (HOLDS|waits|yields|defers|asks) +(shared|exclusive|slot(?: \d+)?) +(\w+) +pid +\d+ +(.*)', line)
        if match:
            state, kind, priority, label = match.groups()
            row = dict(place=place, kind=kind, priority=priority, label=label,
                       running=state == 'HOLDS', since=None, position=None,
                       reason={'HOLDS': '', 'defers': 'shared holders', 'yields': 'priority',
                               'waits': 'busy', 'asks': 'busy'}[state])
            rows.setdefault(place, []).append(row)
        elif row:
            when = re.search(r' since (\d+)', line)
            if when and (not row['since'] or 'command runs' in line):
                row['since'] = int(when[1])
            order = re.search(r'(\d+)(?:st|nd|rd|th) in line', line)
            if order:
                row['position'] = int(order[1])
    # The slot and CPU views use different PIDs. Match one occurrence at a time.
    slots = rows.pop('Build slots', [])
    for slot in slots:
        for lane in ('CPU', 'Builds and tests'):
            same = next((r for r in rows.get(lane, []) if r['kind'] == 'shared'
                         and r['label'] == slot['label'] and r['running'] == slot['running']), None)
            if same:
                rows[lane].remove(same)
                slot['since'] = slot['since'] or same['since']
                break
    return slots + [r for lane in rows.values() for r in lane]


def counters():
    with open('/proc/stat') as stream:
        ticks = list(map(int, stream.readline().split()[1:9]))
    return sum(ticks), sum(ticks[3:5])


def temperatures():
    result = {}
    for folder in Path('/sys/class/hwmon').glob('hwmon*'):
        try:
            driver = (folder / 'name').read_text().strip()
            key = {'k10temp': 'cpu_temp', 'coretemp': 'cpu_temp', 'amdgpu': 'gpu_temp',
                   'nouveau': 'gpu_temp'}.get(driver)
            if key:
                result[key] = round(int((folder / 'temp1_input').read_text()) / 1000)
        except (OSError, ValueError):
            continue
    return result


def other_machines(lines):
    other = {}
    for line in lines:
        match = re.fullmatch(r'(ps3|f8|m3|phone) (free|shared|exclusive) \d+ waits \d+\s*', line)
        if match:
            group = 'PS3' if match[1] == 'ps3' else 'Phones'
            other[group] = other.get(group, False) or match[2] != 'free'
    config = Path(os.environ.get('XDG_CONFIG_HOME') or Path.home() / '.config') / 'shared-test/hosts.json'
    try:
        cfg = json.loads(Path(os.getenv('SHARED_TEST_HOSTS') or config).read_text())
        archive = Path(cfg['archive']).expanduser()
        if not archive.is_dir():
            return other
        held = set()
        for path in archive.glob('.slot-*.json'):
            slot = json.loads(path.read_text())
            if Path('/proc', str(int(slot['pid']))).is_dir():
                held.update(h for h, lanes in slot.get('hosts', {}).items() if lanes > 0)
        for host, spec in cfg['hosts'].items():
            if 'github' in spec:
                group = 'GitHub'
            elif str(spec.get('os')).lower() == 'freebsd':
                group = 'FreeBSD server'
            elif 'adb' in spec:
                group = 'Phones'
            else:
                continue
            other[group] = other.get(group, False) or host in held
    except (OSError, KeyError, ValueError, TypeError, AttributeError):
        pass
    return other


def resources():
    total, idle = counters()
    mem = dict(re.findall(r'^(MemAvailable|MemTotal): +(\d+)', Path('/proc/meminfo').read_text(), re.M))
    gpu = []
    for path in Path('/sys/class/drm').glob('card[0-9]*/device/gpu_busy_percent'):
        try:
            gpu.append(int(path.read_text()))
        except (OSError, ValueError):
            pass
    time.sleep(0.2)
    end, rest = counters()
    return dict(cpu=round(100 * (1 - (rest - idle) / (end - total))) if end > total else None,
                memory=round(100 * (1 - int(mem['MemAvailable']) / int(mem['MemTotal']))),
                gpu=max(gpu, default=None), free_gb=int(mem['MemAvailable']) / 1048576, **temperatures())


if __name__ == '__main__':
    lines = list(sys.stdin)
    records = jobs(lines)
    full = any(line.startswith('Build slots (') and ' held, 0 free,' in line for line in lines)
    print(json.dumps(dict(jobs=records, full=full, other=other_machines(lines),
                          **resources(), sampled=int(time.time()))))
