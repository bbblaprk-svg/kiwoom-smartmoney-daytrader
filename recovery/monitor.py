"""Read V23 locally. Update a single private issue with aggregate data only."""
import sys, os, json, re, datetime as dt, getpass, subprocess, tempfile, shutil, urllib.request, urllib.error, math, collections
from pathlib import Path
ROOT=Path('/var/lib/kiwoom24')
SRC=Path('/var/lib/kiwoom23')
BIN=Path('/usr/local/lib/kiwoom24/monitor.py')
UNIT=Path('/etc/systemd/system')
K=dt.timezone(dt.timedelta(hours=9))
LABEL='KIWOOM24\n'
def load(p):
    if not p.exists():return {}
    if p.stat().st_size>35000000:raise ValueError('oversize')
    return json.loads(p.read_bytes())
def save(path,value):
    with tempfile.NamedTemporaryFile(dir=path.parent,delete=False,mode='w') as f:
        json.dump(value,f,allow_nan=False)
    os.replace(f.name,path)
def score(db,day,v,s):
    if db.get('day')!=day:return None
    rule=db['policy']['active']
    if not re.fullmatch(r'PAUSE|(?:BASE|POWER|EARLY|ROTATION|NET)_(?:10|30|60)',rule):raise ValueError()
    def matches(x):
        return (x.get('venue'),x.get('part'),x.get('date'),x.get('rule'))==(v,s,day,rule)
    rows=[x for x in db['log'] if matches(x)]
    ok=[x for x in rows if 'net' in x and x.get('seconds',0)>0 and math.isfinite(x['net'])]
    total=sum(x['net'] for x in ok)
    loss=collections.Counter(x['tag'] if x.get('tag') in ('PRICE_DOWN','COST','LOW_COVERAGE','MARKET_WEAK') else 'OTHER' for x in ok if x['net']<0)
    return dict(rule=rule,days=int(db['policy']['days']),trained_n=int(db.get('model',{}).get('n',0)),completed=len(ok),
        missing=len(rows)-len(ok),unresolved=sum(matches(x) for x in db['pending'].values()),
        mean_pct=round(100*total/len(ok),4) if ok else None,
        per_hour_pct=round(360000*total/sum(x['seconds'] for x in ok),4) if ok else None,loss_context=dict(loss))
def state(v,t,old):
    r=load(SRC/(v+'.json'))
    if not r:return "WAIT" if (t.hour==8 and t.minute<9) else "NO_SCAN"
    age=t.timestamp()-int(r['ts'])
    if r.get('venue')!=v or age< -30:return 'INVALID'
    if age>540:return 'STALE'
    if r['status']=='QUEUED':return 'BUSY' if age<180 else 'STUCK'
    return r['status'] if r['status'] in ('PENDING','WARMUP','DELTA_PENDING','WATCH_ONLY','BLOCKED','CLOSED','NO_MATCHING','MONITOR_ONLY','NO_V21_TICKS','STALE_V21') else 'UNKNOWN'
def summary(t,prev,active,low):
    day=t.date().isoformat()
    a=dict(kst=t.isoformat(timespec='seconds'),timer=active,low_disk=low,orders=False,results={},scan={},alerts=[])
    if not active:a['alerts'].append('TIMER_OFF')
    if low:a['alerts'].append('LOW_DISK')
    for v in ['KRX','NXT']:
        try:
            status=state(v,t,prev.get('scan')) if t.weekday()<5 and 8<=t.hour<20 else 'OFF_HOURS'
        except Exception:status='READ_ERROR'
        last=prev.get('scan',{}).get(v,{})
        bad=status in ('STALE','PENDING','INVALID','STUCK','READ_ERROR','NO_SCAN','UNKNOWN')
        runs=last.get('failures',0)
        runs=runs+1 if bad else runs if status=='BUSY' else 0
        a['scan'][v]=dict(status=status,failures=runs)
        if runs>=2:a['alerts'].append(v+'_CHECK')
        for s in (['MAIN','AFTER'] if v=='KRX' else ['PRE','MAIN','AFTER']):
            key=v+'_'+s
            try:
                x=score(load(SRC/(key+'.json')),day,v,s)
                if x:a['results'][key]=x
            except Exception:a['alerts'].append(key+'_READ_ERROR')
    return a
class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self,*args):return None
def api(cfg,path='',body=None):
    u='https://api.github.com/repos/'+cfg['repo']+path
    req=urllib.request.Request(u,data=json.dumps({'body':body}).encode() if body else None,method='PATCH' if body else 'GET',
        headers={'Authorization':'Bearer '+cfg['token'],'Accept':'application/vnd.github+json','Content-Type':'application/json','User-Agent':'kiwoom24'})
    with urllib.request.build_opener(urllib.request.ProxyHandler({}),NoRedirect).open(req,timeout=10) as f:
        return json.load(f)
def publish(cfg,a):
    meta=api(cfg)
    if meta.get('private') is not True or meta['id']!=cfg['rid'] or meta['full_name']!=cfg['repo']:raise ValueError('visibility')
    path='/issues/'+str(cfg['num'])
    issue=api(cfg,path)
    if issue['id']!=cfg['iid'] or issue['state']!='open' or not (issue.get('body') or '').replace(chr(13),'').startswith(LABEL) or 'pull_request' in issue:raise ValueError('target')
    body=LABEL+'\n관찰 통계 · 비용 가정 0.30% · 실계좌 손익 및 거래소 시각 미확인\n\n```json\n'+json.dumps(a,indent=1,allow_nan=False)+'\n```'
    if api(cfg,path,body).get('body','').splitlines()!=body.splitlines():raise ValueError('write')
import time, warnings, fcntl, socket
from email.utils import parsedate_to_datetime
def delay(e,now):
    if isinstance(e,urllib.error.HTTPError):
        h=e.headers or {}
        if e.code not in (403,429,408) and e.code<500:return None
        if e.code==403 and not h.get('Retry-After') and h.get('X-RateLimit-Remaining')!='0':return None
        wait=300
        if h.get('X-RateLimit-Remaining')=='0':
            wait=max(wait,int(h.get('X-RateLimit-Reset',now+3600))-now+2)
        if h.get('Retry-After'):
            v=h['Retry-After']
            wait=max(wait,int(v) if v.isdigit() else int(parsedate_to_datetime(v).timestamp())-now+2)
        return wait
    if isinstance(e,(urllib.error.URLError,TimeoutError,ConnectionError,socket.gaierror)):return 300
    return None
def linkstate():return load(ROOT/'delivery.json')
def deliver(cfg,a,now,first=False):
    d=linkstate()
    if d.get('retry_at',0)>now:return 'WAIT_RETRY'
    if d.get('manual') and not first:return 'CHECK_AUTH_OR_TARGET'
    if not first and d.get('status')=='OK' and 0<=now-d['ts']<840 and d.get('alerts')==a['alerts']:return 'CURRENT'
    try:publish(cfg,a)
    except Exception as e:
        wait=delay(e,now)
        n=min(5,d.get('count',0)+1)
        status='HTTP_'+str(e.code) if isinstance(e,urllib.error.HTTPError) else 'CONNECTION' if wait else 'CHECK_TARGET'
        save(ROOT/'delivery.json',dict(status=status,count=n,manual=wait is None,
             retry_at=now+max(wait,min(1800,300*2**(n-1))) if wait else 0,last_success=d.get('last_success')))
        return status
    save(ROOT/'delivery.json',dict(status='OK',ts=now,last_success=now,alerts=a['alerts']))
    return 'OK'
def inspect_local():
    t=dt.datetime.now(K)
    try:prev=load(ROOT/'health.json')
    except ValueError:prev={}
    on=subprocess.run(['systemctl','is-active','--quiet','kiwoom23.timer']).returncode==0
    a=summary(t,prev,on,shutil.disk_usage(ROOT).free<2**30)
    if not SRC.is_dir():a['alerts'].append('SOURCE_MISSING')
    save(ROOT/'health.json',a)
    return a
def read_token():
    if not sys.stdin.isatty() or not sys.stderr.isatty():raise ValueError()
    with warnings.catch_warnings():
        warnings.simplefilter('error',getpass.GetPassWarning)
        s=getpass.getpass('V24 PRIVATE INPUT (hidden) - GitHub token or Enter to skip: ').strip()
    if s and not re.fullmatch(r'github_pat_[a-zA-Z0-9_]{40,240}',s):raise ValueError()
    return s
def run(new=None):
    with (ROOT/'lock').open('a') as lock:
        fcntl.flock(lock,fcntl.LOCK_EX)
        a=inspect_local()
        cfg=new or load(ROOT/'config.json')
        if not cfg:return 'LOCAL ONLY'
        result=deliver(cfg,a,int(time.time()),new is not None)
        if new and result=='OK':save(ROOT/'config.json',cfg)
        return result
def connect():
    target=load(ROOT/'target.json')
    print('Repository',target['repo'],'issue',target['num'])
    token=read_token()
    if not token:print('Skipped. Local monitor active.');return
    result=run(dict(target,token=token))
    if result=='OK':print('PRIVATE ISSUE UPDATED / ORDERS OFF')
    else:sys.exit('NOT LINKED / '+result+' / retry with sudo kwlink')
SERVICE="""[Unit]
Description=Kiwoom aggregate health report
After=network-online.target
[Service]
Type=oneshot
ExecStart=/usr/bin/python3 -I -B /usr/local/lib/kiwoom24/monitor.py tick
TimeoutStartSec=70
ProtectSystem=strict
ReadWritePaths=/var/lib/kiwoom24
ProtectHome=yes
PrivateTmp=yes
NoNewPrivileges=yes
UMask=0077
MemoryMax=150M
"""
TIMER="""[Unit]
Description=Kiwoom continuous five minute check
[Timer]
OnCalendar=*-*-* *:02/5:00
AccuracySec=3s
Persistent=true
[Install]
WantedBy=timers.target
"""
def write_file(p,b,mode):
    with tempfile.NamedTemporaryFile(dir=p.parent,delete=False) as f:
        f.write(b)
        os.fchmod(f.fileno(),mode)
    os.replace(f.name,p)
def install(repo,rid,num,iid):
    if not re.fullmatch(r'[A-Za-z0-9_-]+/[A-Za-z0-9_-]+',repo) or not SRC.is_dir():raise ValueError()
    ctl=lambda *args:subprocess.run(['systemctl',*args],check=True)
    ROOT.mkdir(mode=0o700,exist_ok=True)
    if ROOT.is_symlink() or ROOT.stat().st_uid!=0:raise ValueError()
    os.chmod(ROOT,0o700)
    BIN.parent.mkdir(mode=0o755,parents=True,exist_ok=True)
    target=dict(repo=repo,rid=int(rid),num=int(num),iid=int(iid))
    paths={BIN:(Path(__file__).read_bytes(),0o600),
           UNIT/'kiwoom24.service':(SERVICE.encode(),0o644),
           UNIT/'kiwoom24.timer':(TIMER.encode(),0o644),
           ROOT/'target.json':(json.dumps(target).encode(),0o600)}
    link=Path('/usr/local/bin/kwlink')
    launcher=b'#!/bin/sh\nexec /usr/bin/python3 -I -B /usr/local/lib/kiwoom24/monitor.py connect\n'
    if link.is_symlink() or (link.exists() and link.read_bytes()!=launcher):raise ValueError()
    paths[link]=(launcher,0o700)
    current=load(ROOT/'config.json')
    if current and not all(current.get(k)==v for k,v in target.items()):raise ValueError()
    if any(p.is_symlink() for p in paths):raise ValueError()
    backup={p:(p.read_bytes(),p.stat().st_mode&0o777) if p.exists() else None for p in paths}
    active=subprocess.run(['systemctl','is-active','--quiet','kiwoom24.timer']).returncode==0
    enabled=subprocess.run(['systemctl','is-enabled','--quiet','kiwoom24.timer']).returncode==0
    try:
        for p,(b,mode) in paths.items():write_file(p,b,mode)
        ctl('daemon-reload')
        ctl('enable','--now','kiwoom24.timer')
        ctl('is-active','kiwoom24.timer')
        ctl('start','kiwoom24.service')
        if not (ROOT/'health.json').exists():raise ValueError()
    except Exception:
        if not active:subprocess.run(['systemctl','stop','kiwoom24.timer'])
        if not enabled:subprocess.run(['systemctl','disable','kiwoom24.timer'])
        for p,prior in backup.items():
            if prior:write_file(p,*prior)
            else:p.unlink(missing_ok=True)
        subprocess.run(['systemctl','daemon-reload'])
        raise
    print('LOCAL MONITOR ACTIVE / ORDERS OFF')
    if not current:connect()
    else:print('Existing config preserved',linkstate().get('status'))
if __name__=='__main__':
    os.umask(0o077)
    try:
        cmd=sys.argv[1]
        if cmd=='install':install(*sys.argv[2:])
        elif cmd=='connect':connect()
        elif cmd=='tick':print(run())
        elif cmd=='status':print(load(ROOT/'health.json'),linkstate())
    except (Exception,KeyboardInterrupt) as e:sys.exit('V24 STOP '+type(e).__name__)
