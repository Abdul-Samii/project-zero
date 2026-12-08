#!/usr/bin/env python3
"""Reconcile k6 business counters against authoritative PostgreSQL counts."""
import json
import pathlib
import sys

prefix = pathlib.Path(sys.argv[1])
record = sys.argv[2]
try:
    lines = pathlib.Path(str(prefix)+'-k6.log').read_text().splitlines()
    marker = next(line for line in reversed(lines) if line.startswith('PROJECT_ZERO_SUMMARY '))
    summary = json.loads(marker.split(' ',1)[1])
    pathlib.Path(str(prefix)+'-summary.json').write_text(json.dumps(summary,indent=2))
    metrics=summary['metrics']
    def count(name):
        return int(metrics[name]['values']['count'])
    capacity, available, rows, distinct_ids, distinct_keys, keyed = map(int, record.split('|'))
    created=count('booking_created')
    replay_attempt=count('replay_attempt')
    replay_ok=count('replay_success')
    mismatch=count('replay_mismatch')
    unexpected=count('booking_unexpected')
    print(f'capacity={capacity} available={available} db_count={rows} distinct_ids={distinct_ids} distinct_keys={distinct_keys} keyed={keyed} new_201={created}')
    print(f'replay_attempts={replay_attempt} replay_success={replay_ok} replay_mismatch={mismatch} booking_unexpected={unexpected}')
    for phase in ('before','spike','recovery'):
        print(f'{phase}_reads={count("read_success{phase:"+phase+"}")}')
    print(f'dropped_reads={count("dropped_iterations{scenario:reads}")} dropped_bookings={count("dropped_iterations{scenario:bookings}")}')
    passed=(capacity==20000 and 0<=available<=capacity and capacity-available==rows==distinct_ids==distinct_keys==keyed==created and replay_attempt>0 and replay_ok==replay_attempt and mismatch==unexpected==0)
except (OSError,ValueError,KeyError,StopIteration,TypeError) as exc:
    print(f'Reconciliation unavailable: {exc}')
    passed=False
print('PASS' if passed else 'FAIL')
sys.exit(0 if passed else 1)
