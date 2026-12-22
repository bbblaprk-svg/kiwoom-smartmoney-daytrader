"""V22 KRX research only. No account, order or public listener."""
import datetime as dt,os,sys,time,math,json,stat,re,collections,statistics,subprocess,csv,tempfile,urllib.request
from pathlib import Path
BEGAN=time.monotonic()
K=dt.timezone(dt.timedelta(hours=9))
HOME=Path('/var/lib/kiwoom22')
APP=Path('/usr/local/lib/kiwoom22')
UNITS=Path('/etc/systemd/system')
def now():return dt.datetime.now(K)
def session(t):return t.weekday()<5 and 901<=t.hour*100+t.minute<1520
def save(path,d):
    with tempfile.NamedTemporaryFile('w',dir=path.parent,delete=False) as f:
        json.dump(d,f,ensure_ascii=False,allow_nan=False);f.flush();os.fsync(f.fileno())
    os.replace(f.name,path)
def read(path):
    try:return json.loads(path.read_text())
    except FileNotFoundError:return {}
class Stop(Exception):pass
class LocalOnly(urllib.request.HTTPRedirectHandler):
    def redirect_request(self,*a):return None
def pages(api,params):
    if api not in ('ka10099','ka10095'):raise Stop('unsupported')
    path='/api/dostk/stkinfo'
    url='https://api.kiwoom.com'+path
    field='list' if api=='ka10099' else 'atn_stk_infr'
    key='';seen=set()
    opener=urllib.request.build_opener(urllib.request.ProxyHandler({}),LocalOnly())
    for _ in range(50):
        if not session(now()) or time.monotonic()-BEGAN>145:raise Stop('outside_window')
        time.sleep(1.12)
        p=Path('/data/.token.json')
        if not stat.S_ISREG(p.lstat().st_mode):raise Stop('token_file')
        token=read(p)['token']
        if not isinstance(token,str) or not token.strip():raise Stop('token_pending')
        h={'api-id':api,'Authorization':'Bearer '+token,'Content-Type':'application/json;charset=UTF-8','cont-yn':'Y' if key else 'N','next-key':key}
        with opener.open(urllib.request.Request(url,json.dumps(params).encode(),h),timeout=9) as r:
            d=json.loads(r.read(8000000));more=r.headers.get('cont-yn','N');key=r.headers.get('next-key','')
        if str(d.get('return_code'))!='0':raise Stop('broker_'+api)
        if not isinstance(d.get(field),list):raise Stop('format_'+api)
        yield from d[field]
        if more in ('N',''):return
        if more!='Y' or not key or key in seen:raise Stop('pagination')
        seen.add(key)
    raise Stop('page_limit')
def records(fetch=pages):
    meta={};bad=0
    for board,m in [('KOSPI','0'),('KOSDAQ','10')]:
        n=0
        for x in fetch('ka10099',{'mrkt_tp':m}):
            c=str(x.get('code','')).strip()
            if not re.fullmatch('[0-9A-Z]{6}',c) or c in meta:bad+=1;continue
            meta[c]=[board,str(x.get('name') or '').strip()[:50],str(x.get('upName') or '').strip()[:45],str(x.get('state') or '')[:80],str(x.get('listCount') or '')]
            n+=1
        if n<1:raise Stop('empty_'+board)
    codes=sorted(meta);quotes={};sep=None;duplicates=set()
    def pull(block,delim):
        got={}
        for x in fetch('ka10095',{'stk_cd':delim.join(block)}):
            c=str(x.get('stk_cd','')).strip()
            if c.startswith('A') and len(c)==7:c=c[1:]
            if c not in block:continue
            if c in got:duplicates.add(c);continue
            try:
                vals=[abs(int(x['cur_prc'])),float(x['flu_rt']),int(x['trde_qty']),int(x['trde_prica'])]
                if not (0<vals[0]<10**9 and -31<=vals[1]<=31 and min(vals[2:])>=0):continue
                got[c]=vals+[int(time.time())]
            except (KeyError,TypeError,ValueError,OverflowError):pass
        return got
    for delim in ('|',',',';'):
        try:probe=pull(codes[:10],delim)
        except Stop as e:
            if str(e)=='broker_ka10095':continue
            raise
        if len(probe)>=min(7,len(codes)):
            sep=delim;break
    if not sep:raise Stop('multi_quote_unverified')
    for i in range(0,len(codes),50):
        block=codes[i:i+50];batch=pull(block,sep)
        if len(block)>=20 and len(batch)<len(block)*.5:raise Stop('batch_incomplete')
        quotes.update(batch)
    for c in duplicates:quotes.pop(c,None)
    return dict(meta=meta,q=quotes,invalid=bad,duplicates=len(duplicates),ts=int(time.time()),venue='KRX')
def direction(xs):
    if not xs:return dict(n=0,up=0,down=0,breadth=0,median=None,ok=False)
    u=sum(i>0 for i in xs);m=statistics.median(xs)
    return dict(n=len(xs),up=u,down=sum(i<0 for i in xs),breadth=round(u/len(xs),4),median=round(m,3),ok=m>0 and u/len(xs)>=.55)
def eligible(c,v,p):
    market,name,group,status,shares=v
    try:cap=int(shares)*p
    except (TypeError,ValueError):return False
    return bool(name and group and status and cap>=70000000000 and c.isdigit() and c.endswith('0') and not re.search('스팩|리츠|우선주|ETF|ETN|거래정지|관리종목|투자위험|투자경고|정리매매|우[B0-9]*$',name,re.I) and not re.search('거래정지|관리종목|투자위험|투자경고|정리매매|ETF|ETN',status,re.I))
def analyze(history,stamp):
    x=history[-1];meta=x['meta'];q=x['q']
    active={c:r for c,r in q.items() if c in meta and 0<=stamp-r[4]<=180 and r[2]>0 and r[3]>0}
    boards={};coverage=True
    for b in ('KOSPI','KOSDAQ'):
        codes=[c for c,v in meta.items() if v[0]==b]
        d=direction([active[c][1] for c in codes if c in active])
        d.update(total=len(codes),returned=sum(c in q for c in codes))
        d['enough']=len(codes)>=300 and d['returned']>=len(codes)*.95 and d['n']>=len(codes)*.80
        coverage &= d['enough']; boards[b]=d
    gate=coverage and x['invalid']==0 and all(d['ok'] for d in boards.values())
    result=dict(ts=stamp,boards=boards,coverage=coverage,market_ok=gate,missing=sorted(set(meta)-set(q)),inactive_or_old=sorted(set(q)-set(active)),invalid=x['invalid'],duplicates=x['duplicates'],sectors=[],watch=[],blocks={},orders=False)
    if len(history)<5:result['status']='WARMUP';return result
    groups=collections.defaultdict(list);rates={}
    for c,v in active.items():
        if not meta[c][2]:continue
        seq=[s['q'].get(c) for s in history[-5:]]
        if not all(seq):continue
        delta=[]
        for a,z in zip(seq,seq[1:]):
            sec=z[4]-a[4]
            if not 60<=sec<=420 or z[2]<a[2] or z[3]<a[3]:break
            delta.append(((z[2]-a[2])/sec,(z[3]-a[3])/sec))
        if len(delta)!=4:continue
        base=[statistics.median(r[k] for r in delta[:3]) for k in (0,1)]
        groups[meta[c][2]].append(c)
        rates[c]=(delta[-2][1],delta[-1][1],*[delta[-1][k]/base[k] if base[k]>0 else None for k in (0,1)])
    totals=[sum(r[k] for r in rates.values()) for k in (0,1)]
    if min(totals)<=0:result['status']='DELTA_PENDING';return result
    comparable=len(rates)>=.70*len(meta)
    reasons=collections.Counter();pool=[]
    for g,cs in groups.items():
        before,after=[100*sum(rates[c][k] for c in cs)/totals[k] for k in (0,1)]
        d=direction([q[c][1] for c in cs]);shift=after-before
        result['sectors'].append(dict(group=g,share=round(after,3),change_pp=round(shift,3),**d))
        positive=d['up']
        for c in cs:
            p,pct=q[c][:2];vr,ar=rates[c][2:]
            if not gate:why='MARKET'
            elif not comparable:why='COVERAGE'
            elif not eligible(c,meta[c],p):why='FILTER'
            elif not 0<pct<=3:why='PRICE'
            elif len(cs)<4 or shift<=0 or (positive-1)/(len(cs)-1)<.55:why='SECTOR'
            elif vr is None or ar is None or min(vr,ar)<2:why='SURGE'
            elif history[-2]['q'][c][0]>=p:why='NO_ACCEL'
            else:
                pool.append(dict(code=c,name=meta[c][1],group=g,price=p,pct=pct,volume_x=round(vr,2),value_x=round(ar,2),shift_pp=round(shift,3),received=q[c][4]));continue
            reasons[why]+=1
    used=set()
    for row in sorted(pool,key=lambda r:(r['shift_pp'],min(r['value_x'],r['volume_x'])),reverse=True):
        if row['group'] in used:continue
        used.add(row['group']);result['watch'].append(row)
        if len(used)==3:break
    result['sectors'].sort(key=lambda d:d['change_pp'],reverse=True)
    result.update(status='WATCH_ONLY' if gate and comparable else 'BLOCKED',blocks=dict(reasons),comparable=len(rates))
    return result
def size(row,account=None):
    # Research stress assumptions only. Account fields are never fetched.
    if not account:return 0
    try:
        fields=['cash','used','reserved','loss','risk']
        if not all(type(account[k])==int and account[k]>=0 for k in fields):return 0
        if account['reconciled'] is not True or not 0<=account['age']<=15:return 0
        if not all(type(account[k])==list for k in ['holdings','sectors','pending']):return 0
        if account['pending'] or row['code'] in account['holdings'] or not row['group'] or row['group'] in account['sectors']:return 0
        p=row['price']
        if type(p)!=int or p<=0:return 0
        headroom=min(1000000-account['used'],account['cash'])-account['reserved']
        risk=min(2500 if '반도체' in row['group'] else 5000,10000-account['loss']-account['risk'])
        return max(0,min(headroom*1000//(p*1003),200000//p,risk*10000//(p*405)))
    except (KeyError,ValueError,TypeError):return 0
def score(events):
    r=[e['net'] for e in events];n=len(r);wins=sum(x>0 for x in r)
    loss=-sum(min(x,0) for x in r);days=len(set(e['date'] for e in events))
    pos=sum(max(x,0) for x in r)
    eligible=n>=100 and days>=60 and wins/n>=.8 and sum(r)>0 and sum(e['stress'] for e in events)>0 and pos>=1.3*loss
    return dict(n=n,wins=wins,days=days,mean_pct=round(100*sum(r)/n,4) if n else None,
        pf=round(pos/loss,3) if loss else None,stress_mean_pct=round(100*sum(e['stress'] for e in events)/n,4) if n else None,
        loss_tags=dict(collections.Counter(e['tag'] for e in events if e['net']<0)),result='RECHECK_ONLY' if eligible else 'HOLD',orders=False)
def review(path):
    with path.open(encoding='utf-8-sig') as f:
        events=[]
        for row in csv.DictReader(f):
            if row['region']!='KR':continue
            net=float(row['net'])
            tag='STOP_ASSUMPTION' if abs(net+.033)<1e-8 else 'COST_REVERSAL' if -.003<=net<0 else 'CLOSE_BELOW_OPEN'
            events.append(dict(date=row['date'],net=net,stress=float(row['stress']),tag=tag))
    return score(events)
def track(report,x,book,events):
    date=dt.datetime.fromtimestamp(x['ts'],K).date().isoformat()
    for c,entry in book.items():
        if entry.get('done'):continue
        r=x['q'].get(c)
        if not r:continue
        elapsed=r[4]-entry['received']
        if elapsed>2100:entry['done']='MISSED';continue
        if elapsed<1800:continue
        gross=r[0]/entry['price']-1
        tag='COST_REVERSAL' if gross>=0 else 'BROAD_WEAKNESS' if report['coverage'] and not report['market_ok'] else 'MARKET_UNKNOWN' if not report['coverage'] else 'STOCK_WEAKNESS'
        events.append(dict(date=date,code=c,group=entry['group'],net=gross-.003,stress=gross-.0055,tag=tag,seconds=elapsed))
        entry['done']='EVALUATED'
    for w in report['watch']:
        book.setdefault(w['code'],w.copy())
        w['qty']=size(w)
    report['review']=score(events);report['risk']='NO_ACCOUNT_DATA'
def collect():
    command=['/usr/bin/docker','exec','-i','kiwoom-relay','python','-I','-B','-','worker']
    raw=subprocess.run(command,input=Path(__file__).read_bytes(),timeout=155,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,check=True).stdout
    if len(raw)>8000000:raise Stop('payload')
    x=json.loads(raw)
    if 'failure' in x:raise Stop(x['failure'] if re.fullmatch('[A-Za-z_0-9]{1,45}',x['failure']) else 'worker')
    return x
def cycle():
    out=HOME/'report.json';t=now()
    save(out,dict(status='OUTSIDE_WINDOW' if not session(t) else 'SCANNING',ts=int(t.timestamp()),orders=False,watch=[]))
    if not session(t):return
    if os.statvfs(HOME).f_bavail*os.statvfs(HOME).f_frsize<1024**3:raise Stop('low_disk')
    try:
        x=collect()
        if not session(now()) or x['venue']!='KRX':raise Stop('end_window')
        stamp=int(time.time())
        if not 0<=stamp-x['ts']<=30:raise Stop('expired')
        day=t.date().isoformat()
        db=read(HOME/'history.json')
        if db.get('day')!=day:db=dict(day=day,book={},events=db.get('events',[])[-2500:],history=[])
        hist=db['history']
        if hist and not 60<=x['ts']-hist[-1]['ts']<=420:hist=[]
        hist=(hist+[{'ts':x['ts'],'q':x['q']}])[-5:]
        report=analyze(hist[:-1]+[x],stamp)
        track(report,x,db['book'],db['events']);db['history']=hist
        save(HOME/'history.json',db);save(out,report)
    except Exception as exc:
        save(out,dict(status='PENDING',reason=str(exc) if isinstance(exc,Stop) else type(exc).__name__,ts=int(time.time()),orders=False,watch=[]))
def display():
    x=read(HOME/'report.json')
    if not x:return print('NOT STARTED')
    age=time.time()-x['ts']
    print(dt.datetime.fromtimestamp(x['ts'],K).strftime('%m-%d %H:%M KST'),x['status'],x.get('reason',''),'ORDERS OFF')
    if not 0<=age<=240 or not session(now()):print('HISTORICAL ONLY');return
    for key,d in x.get('boards',{}).items():print(key,'quotes',d['returned'],'/',d['total'],'active',d['n'],'up%',round(100*d['breadth'],1))
    for d in x.get('sectors',[])[:3]:
        print('SHARE',d['group'],d['change_pp'],'pp','UP',d['up'],'/',d['n'])
    for r in x['watch']:
        if 0<=time.time()-r['received']<=180:print('RESEARCH',r['code'],r['name'],r['group'],r['volume_x'],r['value_x'],'QTY 0')
    print('30min',x.get('review',{}))
SERVICE="""[Unit]
Description=Kiwoom KRX research scan v22
After=docker.service
[Service]
Type=oneshot
ExecStart=/usr/bin/python3 -I -B /usr/local/lib/kiwoom22/scan.py cycle
StateDirectory=kiwoom22
StateDirectoryMode=0700
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
NoNewPrivileges=yes
RestrictAddressFamilies=AF_UNIX
UMask=0077
TimeoutStartSec=175
MemoryMax=112M
"""
TIMER="""[Unit]
Description=KRX research interval
[Timer]
OnCalendar=Mon..Fri *-*-* 09..15:01/3:00 Asia/Seoul
AccuracySec=2s
Persistent=false
[Install]
WantedBy=timers.target
"""
def install():
    if os.getuid()!=0:raise SystemExit('sudo required')
    units={UNITS/'kiwoom22.service':SERVICE,UNITS/'kiwoom22.timer':TIMER}
    if any(os.path.lexists(p) for p in [APP,HOME,*units]):raise SystemExit('V22 exists, no overwrite')
    subprocess.run(['/usr/bin/docker','exec','kiwoom-relay','python','-I','-B','-c',"import os,sys;sys.exit(0 if os.path.isfile('/data/.token.json') else 1)"],check=True)
    APP.mkdir(mode=0o755);made=[]
    try:
        (APP/'scan.py').write_bytes(Path(__file__).read_bytes())
        for p,body in units.items():
            with p.open('x') as f:made.append(p);f.write(body)
        for params in [['daemon-reload'],['enable','--now','kiwoom22.timer'],['is-active','kiwoom22.timer']]:
            subprocess.run(['systemctl']+params,check=True)
        print('V22 TIMER ACTIVE / KRX ONLY / FIRST SCAN PENDING / ORDERS OFF')
    except Exception:
        subprocess.run(['systemctl','disable','--now','kiwoom22.timer'])
        for p in made:p.unlink()
        (APP/'scan.py').unlink();APP.rmdir()
        subprocess.run(['systemctl','daemon-reload'])
        raise
if __name__=='__main__':
    cmd=sys.argv[1]
    if cmd=='worker':
        try:print(json.dumps(records(),ensure_ascii=False,allow_nan=False))
        except Exception as e:print(json.dumps(dict(failure=str(e) if isinstance(e,Stop) else type(e).__name__)))
    elif cmd=='review':print(json.dumps(review(Path(sys.argv[2])),indent=2))
    else:{'install':install,'cycle':cycle,'status':display}[cmd]()
