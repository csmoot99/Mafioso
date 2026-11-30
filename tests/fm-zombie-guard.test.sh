#!/usr/bin/env bash
# Fixture process tables exercise zombie thresholds, growth, episode delivery,
# re-arming, optional container names and unavailable input through the CLI.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/wake-helpers.sh
. "$ROOT/tests/wake-helpers.sh"
TMP_ROOT=$(fm_test_tmproot fm-zombie-guard)
python3 - "$ROOT" "$TMP_ROOT" <<'PY'
import json
import os
from pathlib import Path
import subprocess
import sys

root, tmp = map(Path, sys.argv[1:])
guard = root / 'bin/fm-zombie-guard.py'
state, config, proc, fakebin = [tmp / name for name in ('state', 'config', 'proc', 'bin')]
for directory in (state, config, proc, fakebin):
    directory.mkdir()
table = tmp / 'table'
env = os.environ.copy()
env['PATH'] = str(fakebin) + os.pathsep + env['PATH']

def snapshot(count, extra=''):
    table.write_text('10 1 S parent command with spaces\n' + ''.join(
        f'{i+100} 10 Z ssl_client\n' for i in range(count)) + extra)

def run(now, *flags, invalid_config=False):
    result = subprocess.run([sys.executable, str(guard), '--state', str(state),
        '--config', str(config), '--process-table', str(table), '--proc-root', str(proc),
        '--now', str(now), *flags], text=True, capture_output=True, env=env)
    if invalid_config:
        assert result.returncode == 2 and not result.stdout, result
        assert 'invalid config/zombie-warning:' in result.stderr, result
        return result.stderr
    assert result.returncode == 0, result.stderr
    assert not result.stderr, result.stderr
    return result.stdout.strip()

def reset(settings=None):
    for p in state.iterdir():
        p.unlink()
    (config / 'zombie-warning').write_text(json.dumps(settings or {}))

snapshot(1999)
assert run(1000) == ''
snapshot(2000)
warning = run(1060)
assert '2000 zombie' in warning and 'threshold reached' in warning
assert 'parent PID 10 (parent command with spaces): 2000' in warning
assert run(1061) == warning, 'pending delivery must survive restart'
assert run(1061, '--ack-warning') == ''
snapshot(2500)
assert run(1120) == ''
snapshot(1000)
assert run(1180) == ''
snapshot(2000)
assert run(1240) == '', 'equal to lower bound must not re-arm'
snapshot(999)
assert run(1300) == ''
snapshot(2000)
assert 'threshold reached' in run(1360)
print('ok - threshold, pending delivery, once per episode and strict re-arm')

for rate, expected_minute in ((150, 40), (250, 24)):
    reset()
    for minute in range(expected_minute + 1):
        snapshot(30 + rate * minute // 60)
        out = run(1000 + 60*minute)
        assert ('sustained growth' in out) == (minute == expected_minute), (rate, minute, out)
run(2440, '--ack-warning')
snapshot(140)
assert run(2500) == '', 'early growth must stay latched below reset'
snapshot(64)
assert run(2560) == ''
snapshot(2000)
assert 'threshold reached' in run(2620)
print('ok - 150/h warns in 40 minutes, 250/h in 24; early-growth re-arm')

reset()
for minute in range(21):
    snapshot(150 + 5*minute)
    out = run(1000 + 60*minute)
    assert ('sustained growth' in out) == (minute == 20)
run(2200, '--ack-warning')
snapshot(150)
assert run(2260) == '', 'partial cleanup remains above the initial re-arm bound'
snapshot(1999)
assert run(2320) == ''
snapshot(2000)
out = run(2380)
assert 'threshold reached' in out, 'growth latch must not hide threshold escalation'
assert run(2381) == out, 'pending escalation survives restart'
run(2381, '--ack-warning')
snapshot(2100)
assert run(2440) == ''
snapshot(150)
assert run(2500) == ''
snapshot(2000)
assert run(2560) == '', 'threshold escalation must happen only once before re-arm'
snapshot(124)
assert run(2620) == ''
snapshot(2000)
assert 'threshold reached' in run(2680)
print('ok - growth warning permits one threshold escalation after partial cleanup')

reset()
snapshot(1999)
assert run(1000) == ''
snapshot(2000)
assert 'threshold reached' in run(1059), 'the watcher alone owns cadence; no 59-second skip'

for sequence in ([100]*70, [100,120,90,110,105,95,100]*10):
    reset()
    for i, count in enumerate(sequence):
        snapshot(count)
        assert run(1000 + 60*i) == ''
reset()
for i in range(10):
    snapshot(30 + 20*i)
    assert run(1000 + 30*i) == '', 'rapid calls cannot manufacture sustained growth'
reset()
for i in range(10):
    snapshot(30 + 12*i)
    out = run(1000 + 240*i)
    assert ('sustained growth' in out) == (i == 9), (i, out)
reset()
snapshot(30)
assert run(1000) == ''
snapshot(120)
assert run(2200) == ''
snapshot(140)
assert run(900) == '', 'backward clock must reset growth evidence'
snapshot(240)
assert 'sustained growth' in run(2100)
print('ok - flat/noisy counts stay quiet; bursty growth retains gaps; backward clock resets')

cid = 'a'*64
(proc / '10').mkdir()
(proc / '10' / 'cgroup').write_text(f'0::/system.slice/docker-{cid}.scope\n')
docker = fakebin / 'docker'
docker.write_text('#!/bin/sh\nprintf "%s /leftover-test\\n" "' + cid + '"\n')
docker.chmod(0o755)
reset()
snapshot(2000)
assert 'container leftover-test' in run(1000)
docker.write_text('#!/bin/sh\nexit 127\n')
reset()
assert '2000 zombie' in run(1000) and 'container leftover-test' not in run(1001)
# A missing executable is independent of an installed but unavailable runtime.
docker.unlink()
env['PATH'] = str(fakebin)
reset()
assert '2000 zombie' in run(1000)
print('ok - cgroup container name, unavailable runtime and missing runtime')
reset()
(proc / '10' / 'cgroup').write_bytes(b'\xffinvalid cgroup detail')
assert '2000 zombie' in run(1000)
print('ok - unreadable parent detail retains the measured warning')
reset({'threshold': 10, 'reset': 5})
table.write_text('10 1 S first\n20 1 S second\n30 1 S third\n40 1 S fourth\n' +
    ''.join(f'{i+100} {parent} Z dead\n' for i, parent in enumerate(
        [10]*3 + [20]*4 + [30]*2 + [40])))
out = run(1000)
assert out.index('PID 20 (second): 4') < out.index('PID 10 (first): 3') < out.index('PID 30 (third): 2')
assert 'PID 40' not in out
reset()
table.write_text(''.join(f'{i+100} 10 Z dead\n' for i in range(2000)))
assert 'parent PID 10 (unavailable): 2000' in run(1000)
print('ok - top three parent counts and vanished parent command')

for text in ('', 'malformed input\n', '10 1 S parent\ninvalid\n'):
    reset()
    table.write_text(text)
    assert run(1000) == ''
reset()
table.unlink()
assert run(1000) == ''
snapshot(2000)
assert 'threshold reached' in run(1060), 'unreadable input must recover'
run(1060, '--ack-warning')
table.unlink()
assert run(1120) == ''
snapshot(2100)
assert run(1180) == '', 'unreadable input must not re-arm an episode'
for settings in ({'threshold': 'bad'}, {'reset': 3000}, {'unknown': 1}):
    reset(settings)
    run(1000, invalid_config=True)
print('ok - missing, empty and malformed input/config never alarms or re-arms')

for damaged in ('{"history":', '[]', 'null'):
    reset()
    snapshot(2000)
    (state / '.zombie-health.json').write_text(damaged)
    assert '2000 zombie' in run(1000)
    assert isinstance(json.loads((state / '.zombie-health.json').read_text()), dict)
    run(1000, '--ack-warning')
    assert run(1060) == '', 'recovered state must latch the new episode'
print('ok - truncated and non-object bookkeeping recovers and resumes episode tracking')

for settings in ({'growth_min_seconds': 3601}, {'growth_window': 59},
                 {'growth_window': 86401}, {'growth_samples': 6}, {'growth_seconds': 300}):
    reset(settings)
    run(1000, invalid_config=True)
reset({'growth_min_seconds': 60, 'growth_increase': 4})
snapshot(30)
assert run(1000) == ''
snapshot(34)
assert 'sustained growth' in run(1060)
reset({'growth_min_seconds': 1800})
for minute in range(31):
    snapshot(30 + 250 * minute // 60)
    out = run(1000 + 60*minute)
    assert ('sustained growth' in out) == (minute == 30)
reset({'growth_window': 1200})
for minute in range(61):
    snapshot(30 + 150 * minute // 60)
    assert run(1000 + 60*minute) == '', 'expired samples cannot establish net rise'
assert len(json.loads((state / '.zombie-health.json').read_text())['history']) == 21
print('ok - config validation and each growth setting changes warning behavior')
PY

# Drive the real cycle: ps is replaced only for the guard's one snapshot;
# lock/process-identity probes still use the platform ps.
dir=$(make_case watcher)
mkdir -p "$dir/config" "$dir/home"
real_ps=$(command -v ps)
cat > "$dir/fakebin/ps" <<'SH'
#!/usr/bin/env bash
if [ "$*" = '-A -o pid=,ppid=,stat=,comm=' ]; then
  printf 'sample\n' >> "$FM_ZOMBIE_SAMPLE_LOG"
  printf '10 1 S fixture-parent\n11 10 Z dead-child\n12 10 Z dead-child\n'
else
  exec "$FM_ZOMBIE_REAL_PS" "$@"
fi
SH
chmod +x "$dir/fakebin/ps"
printf '{"threshold":2,"reset":1}\n' > "$dir/config/zombie-warning"
PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/state" \
  FM_CONFIG_OVERRIDE="$dir/config" FM_ZOMBIE_REAL_PS="$real_ps" \
  FM_ZOMBIE_SAMPLE_LOG="$dir/samples" FM_POLL=1 FM_HEARTBEAT=999999 \
  bash "$ROOT/bin/fm-watch.sh" > "$dir/output" 2> "$dir/error" &
watch_pid=$!
for ((i=0; i<300; i++)); do
  kill -0 "$watch_pid" 2>/dev/null || break
  sleep 0.1
done
if kill -0 "$watch_pid" 2>/dev/null; then
  kill "$watch_pid"
  wait "$watch_pid" || true
  cat "$dir/error" >&2
  fail 'watcher did not deliver host warning'
fi
wait "$watch_pid"
assert_contains "$(cat "$dir/output")" 'check: host-zombies: 2 zombie'
assert_contains "$(cat "$dir/state/.wake-queue")" $'check\thost-zombies\tcheck: host-zombies: 2 zombie'
assert_equals "$(wc -l < "$dir/samples" | tr -d ' ')" 1 'one process snapshot'
python3 - "$dir/state/.zombie-health.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
assert data['active'] is True and 'pending' not in data
PY
pass 'real watcher queues an ordinary host warning and acknowledges its episode'

dir=$(make_case config-error)
mkdir -p "$dir/config" "$dir/home"
printf '{"threshold":800}\n' > "$dir/config/zombie-warning"
# An unauthenticated check ends the cycle through the normal rejection callback.
touch "$dir/state/fixture.check.sh"
PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/state" \
  FM_CONFIG_OVERRIDE="$dir/config" python3 - "$ROOT/bin/fm-watch.sh" "$dir" <<'PY'
from pathlib import Path
import subprocess, sys
watcher, directory = sys.argv[1], Path(sys.argv[2])
result = subprocess.run(['bash', watcher], capture_output=True, text=True, timeout=30)
assert result.returncode == 0, result
assert 'check: rejected unauthenticated state checks:' in result.stdout, result
assert 'host-zombies' not in result.stdout, result
assert 'invalid config/zombie-warning: reset must be below threshold' in (
    directory / 'state/.watch-triage.log').read_text()
PY
pass 'watcher records rejected configuration without raising a host zombie alarm'
