"""Local JSON snapshot of the lock.sh status rows used by agent-board."""

import json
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
            when = re.search(r' since (\d\d:\d\d:\d\d)', line)
            if when and (not row['since'] or 'command runs' in line):
                row['since'] = when[1]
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
                gpu=max(gpu, default=None))


if __name__ == '__main__':
    records = jobs(sys.stdin)
    print(json.dumps(dict(jobs=records, **resources(), sampled=int(time.time()))))
