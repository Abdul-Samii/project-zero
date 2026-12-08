#!/usr/bin/env python3
"""Local Docker CPU quota controller; run from the project root."""
import argparse
import json
import signal
import subprocess
import time
from pathlib import Path

STOP = False
STEP = 10
MIN_API, MAX_API = 40, 80


def stop(*_):
    global STOP
    STOP = True


def docker(*args):
    return subprocess.check_output(['docker', *args], text=True, timeout=15).strip()


def read_state(cid):
    info = json.loads(docker('inspect', cid))[0]
    if not info['State']['Running']:
        raise RuntimeError(f'{cid} is not running')
    quota = info['HostConfig']['NanoCpus']
    if quota <= 0 or quota % 10_000_000:
        raise RuntimeError(f'Unexpected CPU quota: {quota}')
    actual = docker('exec', cid, 'cat', '/sys/fs/cgroup/cpu.max').split()
    if actual[0] == 'max' or int(actual[0]) * 100 != (quota // 10_000_000) * int(actual[1]):
        raise RuntimeError(f'cgroup quota does not match Docker configuration: {actual}')
    return quota // 10_000_000, info['HostConfig']['Memory']


def verify(ids, expected):
    state = {s: read_state(cid) for s, cid in ids.items()}
    actual = {s: v[0] for s, v in state.items()}
    if actual != expected or sum(actual.values()) > 100:
        raise RuntimeError(f'Unexpected resource configuration {actual}; expected {expected}')
    if state['api'][1] != 384 * 1024**2 or state['db'][1] != 640 * 1024**2:
        raise RuntimeError(f'Unexpected memory budget: {state}')
    return actual


def sample(cid):
    raw = docker('exec', cid, 'cat', '/sys/fs/cgroup/cpu.stat')
    return time.monotonic(), {k: int(v) for k, v in (line.split() for line in raw.splitlines())}


def metrics(old, new, percent):
    t0, a = old
    t1, b = new
    usage = b['usage_usec'] - a['usage_usec']
    periods = b['nr_periods'] - a['nr_periods']
    throttled = b['nr_throttled'] - a['nr_throttled']
    if min(usage, periods, throttled) < 0 or t1 <= t0:
        raise RuntimeError('CPU counters reset or invalid sample')
    util = usage / (1e6 * (t1 - t0) * percent / 100)
    return {'utilization': round(util, 4),
            'throttled_fraction': round(throttled / periods, 4) if periods else 0,
            'cpu_seconds': round(usage / 1e6, 6), 'periods': periods}


def direction(m, api, policy="legacy"):
    # The donor must have headroom; do not blindly transfer on throttle alone.
    def busy(x):
        return x['utilization'] >= .85 or x['throttled_fraction'] >= .30
    def spare(x):
        return x['utilization'] <= .75 and x['throttled_fraction'] <= .15
    if api > MIN_API and busy(m['db']) and spare(m['api']):
        return -1
    # During dual saturation, prefer the authoritative database, but reserve
    # at least 0.60 vCPU for the API for this exception. Normal transfers
    # with a spare donor still use the original 0.40–0.80 range.
    if (policy == 'db-priority' and api > 60 and busy(m['api'])
            and m['db']['utilization'] >= .90
            and m['db']['throttled_fraction'] >= .70):
        return -1
    if api < MAX_API and busy(m['api']) and spare(m['db']):
        return 1
    return 0


def transfer(ids, current, target_api, emit):
    target = {'api': target_api, 'db': 100 - target_api}
    if not MIN_API <= target_api <= MAX_API or abs(target_api-current['api']) != STEP:
        raise RuntimeError('Invalid quota transfer')
    verify(ids, current)
    donor = 'api' if target_api < current['api'] else 'db'
    recipient = 'db' if donor == 'api' else 'api'
    # Decrease first. A failed operation stops the controller; never blindly increase.
    for service in (donor, recipient):
        docker('update', '--cpus', f'{target[service]/100:.2f}', ids[service])
        current = dict(current, **{service: target[service]})
        verify(ids, current)
        emit('quota_applied', service=service, quotas=current, total=sum(current.values()))
    return current


def main():
    p = argparse.ArgumentParser()
    p.add_argument('--mode', choices=['static', 'adaptive'], required=True)
    p.add_argument('--policy', choices=['legacy', 'db-priority'], default='legacy')
    p.add_argument('--initial-api', type=int, choices=[40,50,60,70,80], required=True)
    p.add_argument('--ready', type=Path, required=True)
    args = p.parse_args()
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    t0 = time.monotonic()
    def emit(event, **fields):
        print(json.dumps({'event': event, 'epoch_s': time.time(),
                          'elapsed_s': round(time.monotonic()-t0, 3), **fields}), flush=True)
    try:
        ids = {s: docker('compose', 'ps', '-q', s) for s in ('api','db')}
        if any(not x or '\n' in x for x in ids.values()):
            raise RuntimeError('Expected exactly one running container per service')
        current = {'api': args.initial_api, 'db': 100-args.initial_api}
        verify(ids, current)
        previous = {s: sample(cid) for s,cid in ids.items()}
        emit('start', mode=args.mode, policy=args.policy, quotas=current, container_ids=ids)
        args.ready.touch()
        streak = last_direction = 0
        last_change = -float('inf')
        while not STOP:
            time.sleep(2)
            if STOP:
                break
            snapshots = {s: sample(cid) for s,cid in ids.items()}
            m = {s: metrics(previous[s], snapshots[s], current[s]) for s in ids}
            previous = snapshots
            d = direction(m, current['api'], args.policy) if args.mode == 'adaptive' else 0
            streak = (streak+1 if d == last_direction else 1) if d else 0
            last_direction = d
            emit('sample', quotas=current, metrics=m, direction=d, streak=streak)
            if STOP:
                break
            if d and streak >= 2 and time.monotonic()-last_change >= 4:
                emit('decision', direction=d, from_api=current['api'], to_api=current['api']+d*STEP)
                current = transfer(ids, current, current['api']+d*STEP, emit)
                # Do not compute a utilization ratio across a quota change.
                previous = {s: sample(cid) for s,cid in ids.items()}
                last_change = time.monotonic()
                streak = last_direction = 0
        emit('stop', quotas=current)
    except Exception as exc:
        emit('error', message=str(exc))
        raise SystemExit(1)


if __name__ == '__main__':
    main()
