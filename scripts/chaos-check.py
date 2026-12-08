#!/usr/bin/env python3
"""Local-only bounded fault experiment. No production endpoints."""
import http.client
import concurrent.futures
import json
import os
import pathlib
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request

folder = pathlib.Path(sys.argv[1])
start = time.monotonic()
lock = threading.Lock()
stop = threading.Event()
results = {}
errors = []

def record(event, **fields):
    with lock, (folder / 'events.jsonl').open('a') as f:
        f.write(json.dumps(dict(t=round(time.monotonic()-start, 3), event=event, **fields))+'\n')

def compose(*args):
    result = subprocess.run(['docker','compose',*args], check=True, capture_output=True, text=True, timeout=90)
    record('compose', args=list(args), output=result.stdout[-3000:], stderr=result.stderr[-3000:])
    return result.stdout.strip()

def request(path, key=None):
    headers = {'Idempotency-Key':key} if key else {}
    req = urllib.request.Request('http://127.0.0.1:8080'+path, data=b'' if key else None, headers=headers)
    t = time.monotonic()
    try:
        try:
            response = urllib.request.urlopen(req, timeout=2)
        except urllib.error.HTTPError as e:
            response = e
        with response:
            status = response.code
            age = response.headers.get('X-Snapshot-Age-Ms')
            body = json.load(response)
            row = dict(status=status, body=body, age=age, replay=response.headers.get('Idempotency-Replayed'))
    except (OSError, ValueError, urllib.error.URLError, http.client.HTTPException) as e:
        # Connection loss and timeouts are expected while faults are active.
        row = dict(status=0, error=type(e).__name__+': '+str(e))
    row['latency_ms'] = round((time.monotonic()-t)*1000, 2)
    return row

def wait_ready(timeout=45):
    t = time.monotonic()
    while time.monotonic()-t < timeout:
        health = request('/health')
        tickets = request('/tickets')
        if health['status']==200 and tickets['status']==200:
            record('ready', elapsed_s=round(time.monotonic()-t,3))
            return
        time.sleep(.25)
    raise RuntimeError('API/DB did not recover within readiness window')

def book(key, timeout=75):
    deadline = time.monotonic()+timeout
    while time.monotonic()<deadline and not stop.is_set():
        r = request('/bookings', key)
        record('booking_attempt', key=key, **r)
        if r['status'] in (200,201):
            if not isinstance(r.get('body',{}).get('booking_id'),int):
                raise AssertionError('missing booking ID')
            if r.get('replay') != ('true' if r['status']==200 else 'false'):
                raise AssertionError('invalid replay header')
            with lock:
                previous = results.setdefault(key, r['body'])
                if previous != r['body']:
                    raise AssertionError('booking response changed for '+key)
            return r
        if r['status'] not in (0,500,502,503,504):
            raise AssertionError('unexpected booking response: '+str(r))
        time.sleep(.2)
    raise RuntimeError('booking retry deadline exceeded: '+key)

def probe():
    while not stop.is_set():
        r = request('/tickets')
        record('read_probe', **r)
        if r['status']==200:
            b=r['body']
            try:
                assert b['capacity']==500 and 0<=b['available']<=500 and b['booked']+b['available']==500
                assert 0<=int(r['age'])<=250
            except (AssertionError, KeyError, TypeError, ValueError):
                with lock: errors.append('invalid successful read: '+str(r))
        elif r['status'] not in (0,500,502,503,504):
            with lock: errors.append('unexpected read status: '+str(r))
        stop.wait(.15)

def fault_stage(name, down, up):
    # Start workers only once the fault is active, so requests definitely cross it.
    record('fault_start', name=name)
    down()
    record('fault_active', name=name)
    keys=[f'{name}-{i:02d}' for i in range(24)]
    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as executor:
        futures=[executor.submit(book,k) for k in keys]
        try:
            time.sleep(5)
        finally:
            record('restore_start', name=name)
            up()
            record('restore_command_complete', name=name)
        wait_ready()
        record('fault_recovered', name=name)
        for f in futures: f.result()
    return keys

thread = threading.Thread(target=probe, daemon=True)
try:
    wait_ready()
    thread.start()
    # Simulate a lost acknowledgement by deliberately not reading the response.
    key='discarded-response'
    with socket.create_connection(('127.0.0.1',8080), timeout=3) as sock:
        sock.sendall(('POST /bookings HTTP/1.1\r\nHost: localhost\r\nIdempotency-Key: '+key+'\r\nContent-Length: 0\r\nConnection: close\r\n\r\n').encode())
        # Confirm DB commit without consuming the HTTP response.
        deadline=time.monotonic()+10
        while time.monotonic()<deadline:
            row=compose('exec','-T','db','psql','-U','zero','-d','zero','-At','-v','ON_ERROR_STOP=1','-c',"SELECT id,available_after FROM bookings WHERE event_id=1 AND idempotency_key='discarded-response';")
            if row: break
            time.sleep(.2)
        else: raise RuntimeError('discarded-response booking did not commit')
    record('ack_discarded', db_row=row)
    r=book(key)
    assert r['status']==200 and r['body']==dict(zip(('booking_id','available'),map(int,row.split('|'))))
    api_keys=fault_stage('api', lambda:compose('kill','-s','SIGKILL','api'), lambda:compose('up','-d','--no-deps','api'))
    db_keys=fault_stage('db', lambda:compose('stop','-t','5','db'), lambda:compose('up','-d','--wait','db'))
    # No API restart during DB fault/recovery; verify persistence and response equality.
    for k in [key]+api_keys+db_keys:
        assert book(k)['status']==200
    wait_ready()
    sql="SELECT idempotency_key,id,available_after FROM bookings WHERE event_id=1 ORDER BY idempotency_key;"
    rows=compose('exec','-T','db','psql','-U','zero','-d','zero','-At','-v','ON_ERROR_STOP=1','-c',sql)
    (folder/'db-bookings.txt').write_text(rows+'\n')
    actual={}
    for line in rows.splitlines():
        k,ident,available=line.split('|')
        assert k not in actual
        actual[k]={'booking_id':int(ident),'available':int(available)}
    assert len(actual)==49 and actual==results
    assert len({v['booking_id'] for v in actual.values()})==49
    inv=compose('exec','-T','db','psql','-U','zero','-d','zero','-At','-v','ON_ERROR_STOP=1','-c','SELECT capacity,available FROM events WHERE id=1;')
    (folder/'inventory-after.txt').write_text(inv+'\n')
    assert inv=='500|451',inv
    assert not errors,errors[:5]
    print('PASS: 49 distinct operations, matching DB IDs, 451 tickets remain.')
finally:
    stop.set()
    if thread.is_alive(): thread.join(timeout=4)
    (folder/'logical-results.json').write_text(json.dumps(results,indent=2))
    (folder/'probe-errors.json').write_text(json.dumps(errors,indent=2))
