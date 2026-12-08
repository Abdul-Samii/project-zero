import json
import sys
import urllib.error
import urllib.request
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

stage, folder = sys.argv[1:]
folder = Path(folder)

def attempt(key):
    headers = {} if key is None else {'Idempotency-Key': key}
    req = urllib.request.Request('http://127.0.0.1:8080/bookings', data=b'', headers=headers, method='POST')
    try:
        response = urllib.request.urlopen(req, timeout=30)
    except urllib.error.HTTPError as error:
        response = error
    with response:
        return {'key': key, 'status': response.code, 'body': json.load(response), 'replayed': response.headers.get('Idempotency-Replayed')}

def batch(keys):
    with ThreadPoolExecutor(max_workers=16) as ex:
        return list(ex.map(attempt, keys))

def save(name, value):
    (folder / (name + '.json')).write_text(json.dumps(value, indent=2))

def counts(rows):
    return Counter(row['status'] for row in rows)

if stage == 'before':
    same = batch(['same-operation'] * 40)
    save('same-key', same)
    assert counts(same) == {201: 1, 200: 39}, counts(same)
    assert len({r['body']['booking_id'] for r in same}) == 1
    assert {r['body']['available'] for r in same} == {19}
    assert all(r['replayed'] == ('true' if r['status'] == 200 else 'false') for r in same)
    print('PASS: 40 concurrent retries created one booking')
    invalid = batch(['bad key', 'x' * 129])
    save('invalid-keys', invalid)
    assert counts(invalid) == {400: 2}, invalid
    legacy = attempt(None)
    save('legacy', legacy)
    assert legacy['status'] == 201 and legacy['body']['available'] == 18, legacy
    distinct = batch([f'operation-{i}' for i in range(40)])
    save('different-keys', distinct)
    assert counts(distinct) == {201: 18, 409: 22}, counts(distinct)
    created = [r for r in distinct if r['status'] == 201]
    assert len({r['body']['booking_id'] for r in created} | {same[0]['body']['booking_id'], legacy['body']['booking_id']}) == 20
    assert {r['body']['available'] for r in created} == set(range(18))
    print('PASS: distinct keys and unkeyed request respect inventory')
    replay = attempt('same-operation')
    save('sold-out-replay', replay)
    assert replay['status'] == 200 and replay['body'] == same[0]['body'] and replay['replayed'] == 'true'
    print('PASS: replay succeeds even after sellout')
elif stage == 'after':
    same = json.loads((folder / 'same-key.json').read_text())
    rows = json.loads((folder / 'different-keys.json').read_text())
    successful = [r for r in rows if r['status'] == 201] + [same[0]]
    replay = batch([r['key'] for r in successful])
    save('restart-replay', replay)
    assert counts(replay) == {200: 19}, counts(replay)
    assert all(r['body'] == original['body'] and r['replayed'] == 'true' for r, original in zip(replay, successful))
    new = attempt('new-after-restart')
    save('restart-sold-out', new)
    assert new['status'] == 409, new
    print('PASS: all 19 keyed operations replay after API recreation')
else:
    raise SystemExit('unknown stage')
