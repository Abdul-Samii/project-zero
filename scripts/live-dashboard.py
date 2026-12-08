#!/usr/bin/env python3
"""Local read-only telemetry server. No Docker access or control endpoints."""
import argparse
import json
import threading
import time
from collections import deque
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.request import urlopen

KEYS = ('read_ok','read_shed','booking_created','booking_replay','sold_out','other')

def rates(old, new, dt):
    if not old or old['instance'] != new['instance'] or dt <= 0:
        return None
    if any(new[k] < old[k] for k in KEYS):
        return None
    return {k: round((new[k]-old[k])/dt, 1) for k in KEYS}

def events(path):
    if not path.exists(): return []
    result=[]
    for line in path.read_text().splitlines():
        try: result.append(json.loads(line))
        except json.JSONDecodeError: continue # controller may be appending
    return result

def main():
    p=argparse.ArgumentParser(); p.add_argument('directory',type=Path); p.add_argument('--port',type=int,default=8090); p.add_argument('--api-port',type=int,default=8080)
    args=p.parse_args(); folder=args.directory.resolve(); folder.mkdir(parents=True,exist_ok=True)
    html=(Path(__file__).resolve().parent.parent/'dashboard/live.html').read_bytes()
    lock=threading.Lock(); history=deque(maxlen=3600); current={}; stop=threading.Event()
    def collect():
        previous=None; prev_time=0
        while not stop.is_set():
            now=time.monotonic(); epoch=time.time(); sample={'epoch_s':epoch,'metrics':None,'rates':None}
            try:
                with urlopen(f'http://127.0.0.1:{args.api_port}/demo/metrics',timeout=.8) as r: m=json.load(r)
                sample['metrics']=m; sample['rates']=rates(previous,m,now-prev_time); previous=m; prev_time=now
            except Exception as e:
                sample['error']=str(e); previous=None
            ev=events(folder/'controller.jsonl')
            quotas=next((x for x in reversed(ev) if 'quotas' in x),None)
            cpu=next((x for x in reversed(ev) if x.get('event')=='sample'),None)
            sample['quota']=quotas.get('quotas') if quotas else None
            sample['cpu']=cpu.get('metrics') if cpu else None
            sample['cpu_age_s']=round(epoch-cpu['epoch_s'],1) if cpu else None
            try: sample['run']=json.loads((folder/'run.json').read_text())
            except (OSError,ValueError): sample['run']={'status':'initializing'}
            sample['elapsed_s']=round(epoch-sample['run']['launch_epoch'],1) if 'launch_epoch' in sample['run'] else None
            with lock:
                if sample['run'].get('status') in ('ready','initializing'):
                    history.clear()
                elif sample['run'].get('status') == 'running':
                    history.append(sample)
                elif sample['run'].get('status') == 'finished' and (not history or history[-1].get('run', {}).get('status') != 'finished'):
                    # Keep the terminal sample for totals; the UI excludes samples after end_epoch from the plotted window.
                    history.append(sample)
                current.update({'sample':sample,'events':[x for x in ev if x.get('event') in ('start','decision','quota_applied','error','stop')]})
            with (folder/'live-samples.jsonl').open('a') as f: f.write(json.dumps(sample)+'\n')
            stop.wait(max(0,1-(time.monotonic()-now)))
    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path=='/': body=html; kind='text/html; charset=utf-8'
            elif self.path=='/api/state':
                with lock: body=json.dumps(dict(current,history=list(history))).encode()
                kind='application/json'
            else: self.send_error(404); return
            self.send_response(200); self.send_header('Content-Type',kind); self.send_header('Cache-Control','no-store'); self.send_header('Content-Length',str(len(body))); self.end_headers(); self.wfile.write(body)
        def log_message(self,*_): pass
    server=ThreadingHTTPServer(('127.0.0.1',args.port),Handler)
    t=threading.Thread(target=collect,daemon=True); t.start()
    print(f'Live dashboard: http://127.0.0.1:{args.port}',flush=True)
    try: server.serve_forever()
    except KeyboardInterrupt: pass
    finally: stop.set(); server.server_close(); t.join(timeout=3)
if __name__=='__main__': main()
