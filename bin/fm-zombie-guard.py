#!/usr/bin/env python3
"""Read-only host process diagnostic used by fm-watch.sh, at most once a minute.

One ps snapshot supplies zombie counts and parent commands. Only an alarm reads
the top three parents' cgroups and attempts one bounded Docker inspect. No host
or container lifecycle operations are performed. Missing input withholds alarms.
State is atomic JSON in state/.zombie-health.json; pending warnings survive
restarts until --ack-warning (called only after the ordinary wake was queued).
Config schema and episode/growth defaults: docs/configuration.md, Zombie warning.
"""

import argparse
from collections import Counter
import json
import os
from pathlib import Path
import re
import subprocess
import time


DEFAULTS = dict(threshold=2000, reset=1000, growth_samples=6,
                growth_seconds=300, growth_increase=20)


def save(path, data):
    temporary = path.with_suffix('.tmp')
    temporary.write_text(json.dumps(data))
    temporary.replace(path)


def read_table(fixture):
    try:
        text = (fixture.read_text() if fixture else subprocess.run(
            ['ps', '-A', '-o', 'pid=,ppid=,stat=,comm='],
            capture_output=True, text=True, check=True, timeout=3).stdout)
        rows = {}
        for line in text.splitlines():
            if not line.strip():
                continue
            pid, ppid, state, command = line.split(None, 3)
            pid, ppid = int(pid), int(ppid)
            if pid <= 0 or ppid < 0 or pid in rows or state[0] not in 'RSDZTtWXIKUP':
                return None
            rows[pid] = (ppid, state, command)
        return rows or None
    except (OSError, ValueError, subprocess.SubprocessError):
        return None


def clean(text):
    return ''.join(c if c.isprintable() else ' ' for c in text)[:160]


def parent_details(rows, counts, proc_root):
    parents = []
    for pid, count in counts.most_common(3):
        container = None
        try:
            cgroup = (proc_root / str(pid) / 'cgroup').read_text(errors='replace')
            match = re.search(r'(?:/|docker-|cri-containerd-|libpod-)([a-f0-9]{64})(?:[/.\n]|$)', cgroup)
            if match:
                container = match[1]
        except OSError:
            pass
        parents.append((pid, count, container))
    names = {}
    ids = sorted({cid for _, _, cid in parents if cid})
    if ids:
        try:
            result = subprocess.run(
                ['docker', 'inspect', '--format', '{{.Id}} {{.Name}}', *ids],
                capture_output=True, text=True, check=True, timeout=2)
            for line in result.stdout.splitlines():
                cid, name = line.split(None, 1)
                if cid in ids:
                    names[cid] = clean(name.lstrip('/'))
        except (OSError, ValueError, subprocess.SubprocessError):
            pass
    return '; '.join(
        f'parent PID {pid} ({clean(rows[pid][2]) if pid in rows else "unavailable"}): {count}'
        + (f', container {names[cid]}' if cid in names else '')
        for pid, count, cid in parents)


def sample(args):
    path = args.state / '.zombie-health.json'
    try:
        data = json.loads(path.read_text())
        # Corrupt bookkeeping must not manufacture a count or a warning.
        if not isinstance(data, dict):
            return
    except FileNotFoundError:
        data = {}
    if args.ack_warning:
        if data.get('pending'):
            data['active'] = True
            data.pop('pending')
            save(path, data)
        return
    if data.get('pending'):
        print(data['pending'])
        return
    config = DEFAULTS.copy()
    try:
        custom = json.loads((args.config / 'zombie-warning').read_text())
        if not isinstance(custom, dict) or custom.keys() - config.keys():
            return
        config.update(custom)
    except FileNotFoundError:
        pass
    if any(type(n) is not int or n <= 0 for n in config.values()):
        return
    if config['reset'] >= config['threshold'] or not 2 <= config['growth_samples'] <= 120:
        return
    now = args.now if args.now is not None else int(time.time())
    history = data.get('history', [])
    if history and now - history[-1][0] < 60 and now >= history[-1][0]:
        return
    rows = read_table(args.process_table)
    if rows is None:
        data['history'] = []
        save(path, data)
        return
    counts = Counter(ppid for ppid, state, _ in rows.values() if state.startswith('Z'))
    count = sum(counts.values())
    # A restart, backward clock, or missed cadence cannot establish steady growth.
    if history and not 60 <= now - history[-1][0] <= 180:
        history = []
    history = (history + [[now, count]])[-config['growth_samples']:]
    data['history'] = history
    if data.get('active'):
        if count < data['rearm_below']:
            data['active'] = False
            data['history'] = [[now, count]]
        save(path, data)
        return
    growing = (len(history) == config['growth_samples']
               and history[-1][0] - history[0][0] >= config['growth_seconds']
               and count - history[0][1] >= config['growth_increase']
               and all(b[1] > a[1] for a, b in zip(history, history[1:])))
    if count >= config['threshold'] or growing:
        cause = 'threshold reached' if count >= config['threshold'] else 'sustained growth'
        data['pending'] = (
            f'check: host-zombies: {count} zombie (defunct) processes, {cause}; '
            + parent_details(rows, counts, args.proc_root)
            + '. Inspect the named parents; remove a leftover container only with its owner\'s approval. '
            'No automatic cleanup was performed.')
        data['rearm_below'] = min(config['reset'], max(1, count // 2))
    save(path, data)
    if data.get('pending'):
        print(data['pending'])


def main():
    home = Path(os.environ.get('FM_HOME', Path(__file__).resolve().parent.parent))
    parser = argparse.ArgumentParser(description=__doc__, epilog=(
        'config/zombie-warning: JSON positive integers threshold=2000, reset=1000, '
        'growth_samples=6, growth_seconds=300, growth_increase=20. Growth requires '
        'strict increases across all six samples over at least five minutes. '
        'Re-arm below min(reset, half the warning count), minimum one.'))
    parser.add_argument('--state', type=Path, default=Path(os.environ.get('FM_STATE_OVERRIDE', home / 'state')))
    parser.add_argument('--config', type=Path, default=Path(os.environ.get('FM_CONFIG_OVERRIDE', home / 'config')))
    parser.add_argument('--ack-warning', action='store_true', help='Mark a pending warning delivered after queue append succeeds')
    parser.add_argument('--process-table', type=Path, help='Replay a ps-format snapshot instead of reading the host')
    parser.add_argument('--proc-root', type=Path, default=Path('/proc'), help='Parent cgroup directory (default: /proc)')
    parser.add_argument('--now', type=int, help='Replay sample timestamp in epoch seconds')
    args = parser.parse_args()
    try:
        sample(args)
    except (OSError, ValueError, TypeError, KeyError, IndexError):
        # Diagnostics are optional; unavailable input/config/state never alarms.
        pass


if __name__ == '__main__':
    main()
