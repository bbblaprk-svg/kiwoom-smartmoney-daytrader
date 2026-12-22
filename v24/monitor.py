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
def tick(force=False):
    t=dt.datetime.now(K)
    prev=load(ROOT/'health.json')
    on=subprocess.run(['systemctl','is-active','--quiet','kiwoom23.timer']).returncode==0
    a=summary(t,prev,on,shutil.disk_usage(SRC).free<2**30)
    save(ROOT/'health.json',a)
    last=load(ROOT/'sent.json')
    if force or t.timestamp()-last.get('ts',0)>=840 or a['alerts']!=last.get('alerts'):
        publish(load(ROOT/'config.json'),a)
        save(ROOT/'sent.json',dict(ts=int(t.timestamp()),alerts=a['alerts']))
        print('PRIVATE ISSUE UPDATED',a['kst'])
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
def install(repo,rid,num,iid):
    if not re.fullmatch(r'[A-Za-z0-9_-]+/[A-Za-z0-9_-]+',repo) or not sys.stdin.isatty():raise ValueError()
    if not SRC.is_dir():raise ValueError()
    print('Target',repo,num,'PRIVATE ONLY')
    token=getpass.getpass('GitHub fine-grained token (hidden): ').strip()
    if not token.startswith('github_pat_'):raise ValueError()
    ROOT.mkdir(mode=0o700,exist_ok=True)
    os.chmod(ROOT,0o700)
    cfg=dict(repo=repo,rid=int(rid),num=int(num),iid=int(iid),token=token)
    current=ROOT/'config.json'
    before=load(current)
    save(current,cfg)
    try:tick(True)
    except Exception:
        if before:save(current,before)
        else:current.unlink()
        raise
    BIN.parent.mkdir(mode=0o755,parents=True,exist_ok=True)
    shutil.copyfile(__file__,BIN)
    for ext,data in [('service',SERVICE),('timer',TIMER)]:
        (UNIT/('kiwoom24.'+ext)).write_text(data)
    for args in [['daemon-reload'],['enable','--now','kiwoom24.timer'],['is-active','kiwoom24.timer']]:
        subprocess.run(['systemctl']+args,check=True)
    print('V24 TIMER ACTIVE / ORDERS OFF')
if __name__=='__main__':
    os.umask(0o077)
    try:
        if sys.argv[1]=='install':install(*sys.argv[2:])
        elif sys.argv[1]=='tick':tick()
        elif sys.argv[1]=='status':print(load(ROOT/'health.json'),load(ROOT/'sent.json'))
    except urllib.error.HTTPError as e:sys.exit('GitHub HTTP '+str(e.code))
    except Exception as e:sys.exit('V24 FAILED '+type(e).__name__)
