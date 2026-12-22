"""V23 KRX and NXT research only. No account, order or public listener."""
import datetime as dt,os,sys,time,math,json,stat,re,collections,statistics,subprocess,csv,tempfile,urllib.request
from pathlib import Path
BEGAN=time.monotonic()
K=dt.timezone(dt.timedelta(hours=9))
HOME=Path('/var/lib/kiwoom23')
APP=Path('/usr/local/lib/kiwoom23')
UNITS=Path('/etc/systemd/system')
def now():return dt.datetime.now(K)
CLOSED={'2026-12-25','2026-12-31','2027-01-01'}
def phase(t,venue):
    if t.tzinfo:t=t.astimezone(K)
    day=t.date().isoformat()
    if t.weekday()>4 or day in CLOSED:return ''
    sec=t.hour*3600+t.minute*60+t.second
    delay=3600 if day=='2027-01-04' else 0
    if venue=='NXT':
        if not delay and 28800<=sec<31800:return 'PRE'
        if 32430+delay<=sec<55200:return 'MAIN'
        if 55800<=sec<56400:return 'ACCEPT_ONLY'
        if 56400<=sec<72000:return 'AFTER'
    if venue=='KRX':
        if 30600+delay<=sec<31200+delay:return 'PRE_FIXED'
        if 32400+delay<=sec<55200:return 'MAIN'
        if 55200<=sec<55800:return 'CLOSING'
        if 56400<=sec<57600:return 'POST_FIXED'
        if 57600<=sec<72000:return 'AFTER'
    return ''
def session(t):return any(phase(t,v) in ('PRE','MAIN','AFTER') for v in ('KRX','NXT'))
def source(c,venue,x):
    if c.startswith('A') and len(c) in (7,10):c=c[1:]
    explicit=str(x.get('9081') or x.get('stex_tp') or '').strip().upper()
    if explicit in ('KRX','NXT','SOR') and explicit!=venue:return None
    if c.endswith('_AL'):return None
    if c.endswith('_NX'):return c[:-3] if venue=='NXT' else None
    if venue=='NXT' and explicit!='NXT':return None
    return c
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
        if phase(now(),sys.argv[2])!=sys.argv[3] or time.monotonic()-BEGAN>140:raise Stop('outside_window')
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
def records(fetch=pages,venue="KRX",part="MAIN"):
    if venue not in ("KRX","NXT"):raise Stop("invalid_venue")
    excluded=0
    meta={};bad=0
    for board,m in [('KOSPI','0'),('KOSDAQ','10')]:
        n=0
        for x in fetch('ka10099',{'mrkt_tp':m}):
            c=str(x.get('code','')).strip()
            if not re.fullmatch('[0-9A-Z]{6}',c) or c in meta:bad+=1;continue
            if venue=='NXT' and str(x.get('nxtEnable','')).strip().upper() not in ('Y','1'):
                excluded+=1;continue
            meta[c]=[board,str(x.get('name') or '').strip()[:50],str(x.get('upName') or '').strip()[:45],str(x.get('state') or '')[:80],str(x.get('listCount') or '')]
            n+=1
        if n<1:raise Stop('empty_'+board)
    codes=sorted(meta);quotes={};sep=None;duplicates=set()
    def pull(block,delim):
        got={}
        for x in fetch('ka10095',{'stk_cd':delim.join(c+('_NX' if venue=='NXT' else '') for c in block)}):
            c=str(x.get('stk_cd','')).strip()
            c=source(c,venue,x)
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
    return dict(meta=meta,q=quotes,invalid=bad,duplicates=len(duplicates),ts=int(time.time()),venue=venue,part=part,excluded=excluded)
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
    if any((s.get('venue'),s.get('part'))!=(x.get('venue'),x.get('part')) for s in history):raise Stop('mixed_history')
    prev=history[-2]['q'] if len(history)>1 else {}
    fresh={c:r for c,r in q.items() if c in meta and 0<=stamp-r[4]<=180}
    active={c:r for c,r in fresh.items() if (not prev or (c in prev and r[2]>prev[c][2] and r[3]>prev[c][3])) and r[2]>0 and r[3]>0}
    thin=x.get('part') in ('PRE','AFTER')
    boards={};coverage=True
    for b in ('KOSPI','KOSDAQ'):
        codes=[c for c,v in meta.items() if v[0]==b]
        d=direction([active[c][1] for c in codes if c in active])
        d.update(total=len(codes),returned=sum(c in q for c in codes))
        d['enough']=len(codes)>=(30 if x.get("venue")=="NXT" else 300) and d['returned']>=len(codes)*.95 and d['n']>=max(20,len(codes)*(.05 if thin else .30))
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
    comparable=len(rates)>=.70*len(active)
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
    result['_pool']=pool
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
# CPU-only Huber regression, two tanh hidden layers, fixed input scaling.
def features(r,minutes):
    return [min(4,r['volume_x']/3)-1,min(4,r['value_x']/3)-1,
            min(3,r['shift_pp']*2),r['pct']/1.5-1,
            math.log(max(1,r['price'])/50000)/4,minutes/30-1]
def forward(net,vector):
    values=[vector]
    for i,layer in enumerate(net):
        aug=values[-1]+[1.]
        y=[sum(a*b for a,b in zip(row,aug)) for row in layer]
        values.append([math.tanh(a) for a in y] if i<2 else y)
    return values
def fit(log,day):
    import random
    data={}
    for r in log:
        if r['date']>=day or 'stress' not in r or 'vector' not in r or r['rule'].startswith('NET_'):continue
        data[r['date'],r['code'],r['received'],r['horizon']]=r
    rows=sorted(data.values(),key=lambda r:r['received'])[-1200:]
    if len(rows)<200 or len({r['date'] for r in rows})<20:return {}
    rng=random.Random(23)
    net=[[[rng.uniform(-.3,.3) for _ in range(a+1)] for _ in range(b)] for a,b in [(6,8),(8,4),(4,1)]]
    for epoch in range(5):
        rng.shuffle(rows)
        for r in rows:
            y=forward(net,r['vector'])
            target=r['stress']*100*3600/r['seconds']
            grad=[min(1,max(-1,y[-1][0]-target))]
            for i in range(2,-1,-1):
                layer=net[i]
                if i:prev=[(1-v*v)*sum(g*w[j] for g,w in zip(grad,layer)) for j,v in enumerate(y[i])]
                for g,w in zip(grad,layer):
                    for j,a in enumerate(y[i]+[1.]):w[j]-=.008/(epoch+1)*(g*a+.0005*w[j])
                if i:grad=prev
    return dict(weights=net,n=len(rows),through=max(r['date'] for r in rows))
def neural_rank(pool,model,minutes):
    if not model:return []
    rows=[];groups=set()
    for r in pool:
        pred=forward(model['weights'],features(r,minutes))[-1][0]
        if math.isfinite(pred) and pred>0:rows.append(dict(r,qty=0,estimate=round(pred,5)))
    chosen=[]
    for r in sorted(rows,key=lambda r:r['estimate'],reverse=True):
        if r['group'] in groups:continue
        chosen.append(r);groups.add(r['group'])
        if len(chosen)==3:break
    return chosen

METHODS=('BASE','EARLY','POWER','ROTATION')
RULES=tuple(m+'_'+str(h) for m in METHODS+("NET",) for h in (10,30,60))
def variants(rows):
    pools={}
    for method in METHODS:
        def rank(r):
            strength=min(r['value_x'],r['volume_x'])
            return {'BASE':(r['shift_pp'],strength),'EARLY':(-r['pct'],strength),
                'POWER':(strength,r['shift_pp']),'ROTATION':(r['shift_pp']/(1+r['pct']),strength)}[method]
        chosen=[];seen=set()
        for r in sorted(rows,key=rank,reverse=True):
            if method=='EARLY' and r['pct']>1.8:continue
            if method=='POWER' and min(r['value_x'],r['volume_x'])<3:continue
            if r['group'] in seen:continue
            chosen.append(dict(r,qty=0));seen.add(r['group'])
            if len(chosen)==3:break
        pools[method]=chosen
    return pools
def evaluate(log,day,observed=()):
    past=[r for r in log if r['date']<day]
    days=sorted({r['date'] for r in past}|{d for d in observed if d<day})[-90:]
    split=days[:-20];hold=days[-20:]
    def stats(name,window):
        xs=[r for r in past if r['rule']==name and r['date'] in window]
        ok=[r for r in xs if 'net' in r]
        daily=collections.Counter()
        total_secs=sum(r['seconds'] for r in ok)
        per_hour=sum(r['net'] for r in ok)*3600/total_secs if total_secs else 0
        for r in ok:daily[r['date']]+=r['stress']*r['weight']
        vals=[daily[d] for d in window]
        edge=statistics.mean(vals) if vals else 0
        sd=statistics.stdev(vals) if len(vals)>1 else 0
        peak=bal=dd=0
        for v in vals:
            bal+=v;peak=max(peak,bal);dd=max(dd,peak-bal)
        pf=sum(max(r['net'],0)*r['weight'] for r in ok)/max(1e-9,sum(max(-r['net'],0)*r['weight'] for r in ok))
        return dict(n=len(ok),days=len(daily),missing=len(xs)-len(ok),edge=edge,net_per_position_hour=per_hour,net_return=sum(r['net']*r['weight'] for r in ok),
            conservative=edge-2*sd/math.sqrt(max(1,len(vals))),drawdown=dd,pf=min(999,round(pf,3)),
            wins=sum(r['net']>0 for r in ok),loss_tags=dict(collections.Counter(r['tag'] for r in ok if r['net']<0)))
    train={n:stats(n,split) for n in RULES};test={n:stats(n,hold) for n in RULES}
    def safe(s,n,d):
        return s['n']>=n and s['days']>=d and s['missing']<=s['n']/10 and s['edge']>0 and s['drawdown']<=.05 and s['pf']>=1.3
    active='BASE_10';why='COLLECTING'
    if len(days)>=60:
        names=[n for n in RULES if safe(train[n],70,35) and train[n]['conservative']>0]
        active='PAUSE';why='NO_ROBUST_RULE'
        if names:
            peak=max(train[n]['conservative'] for n in names)
            best=max((n for n in names if train[n]['conservative']>=.95*peak),key=lambda n:train[n]['net_per_position_hour'])
            if safe(test[best],30,15) and (best=='BASE_10' or test[best]['edge']>test['BASE_10']['edge']+.0005):
                active=best;why='VALIDATED_RESEARCH'
            elif 'BASE_10' in names and safe(test['BASE_10'],30,15):active='BASE_10';why='KEEP_BASE'
    if active in RULES:
        last=stats(active,days[-5:])
        if last['n']>=5 and (last['drawdown']>=.02 or last['edge']<=-.005):
            active='PAUSE';why='RECENT_LOSS'
    return dict(active=active,reason=why,days=len(days),training=train,validation=test)
def evolve(report,x,db,day,venue,part):
    if db.get('day')!=day:
        for row in db.get('pending',{}).values():db['log'].append(dict(row,tag='SESSION_ENDED'))
        db.update(day=day,pending={},seen=[],history=[])
        obs=db.get('observed',[])[-90:]
        db['log']=[r for r in db['log'] if r['date'] in obs]
        db['model']=fit(db['log'],day)
        db['policy']=evaluate(db['log'],day,obs)
        db['observed']=obs+[day]
        db['audit']=(db.get('audit',[])+[dict(day=day,rule=db['policy']['active'],reason=db['policy']['reason'])])[-180:]
    for key,row in list(db['pending'].items()):
        horizon=row['horizon']
        tick=x['q'].get(row['code']);elapsed=(tick[4] if tick else x['ts'])-row['received']
        if elapsed<horizon:continue
        if elapsed>horizon+240:row.update(tag='MISSING')
        elif not tick or tick[2]<=row['volume']:continue
        else:
            gross=tick[0]/row['price']-1
            tag='COST' if gross>=0 else 'LOW_COVERAGE' if not report['coverage'] else 'MARKET_WEAK' if not report['market_ok'] else 'PRICE_DOWN'
            row.update(net=gross-.003,stress=gross-.0055,tag=tag,seconds=elapsed)
        db['log'].append(row);del db['pending'][key]
    pool=report.pop('_pool',[])
    choices=variants(pool)
    report['neural']={k:v for k,v in db['model'].items() if k!='weights'}
    policy=db['policy']
    selected=[]
    for rule in RULES:
        method,minutes=rule.split('_')
        horizon=int(minutes)*60
        busy=[r for r in db['pending'].values() if r['rule']==rule]
        candidates=neural_rank(pool,db['model'],int(minutes)) if method=='NET' else choices[method]
        for r in candidates:
            c=r['code'];key=rule+'_'+c
            if key in db['seen'] or len(busy)>=3 or any(z['group']==r['group'] for z in busy):continue
            end=clock(r['received']+horizon+240)
            if phase(end,venue)!=part or not 0<=x['ts']-r['received']<=120:continue
            budget=2500 if '반도체' in r['group'] else 3333
            qty=min(200000//r['price'],budget*10000//(405*r['price']))
            if not qty:continue
            db['seen'].append(key)
            row=dict(vector=features(r,int(minutes)),rule=rule,date=day,venue=venue,part=part,code=c,group=r['group'],received=r['received'],volume=x['q'][c][2],price=r['price'],horizon=horizon,weight=qty*r['price']/1000000)
            db['pending'][key]=row
            busy.append(row)
            if rule==policy['active']:selected.append(dict(r,minutes=int(minutes)))
    report.update(policy=policy,watch=selected,pending=len(db['pending']),risk='NO_ACCOUNT_DATA')
def clock(ts):return dt.datetime.fromtimestamp(ts,K)
def isolated(x,venue,part,t):
    if (x.get('venue'),x.get('part'))!=(venue,part) or phase(t,venue)!=part or not part:raise Stop('session_changed')
    for ts in [x['ts']]+[r[4] for r in x['q'].values()]:
        if clock(ts).date()!=t.date() or phase(clock(ts),venue)!=part or not 0<=t.timestamp()-ts<=180:raise Stop('stale_or_mixed')
def fixed(venue,part,t):
    # V21 source is already filtered by exchange FID. Only current-session prints.
    d=read(Path('/var/lib/kiwoom21/latest'))
    if not d:return dict(status='NO_V21_TICKS')
    seen=dt.datetime.fromisoformat(d['kst'])
    if not 0<=(t-seen).total_seconds()<=30:return dict(status='STALE_V21')
    symbols=[r['code'] for r in d[venue]['items'] if r.get('fresh') and 0<=t.timestamp()-r['at']<=30 and phase(clock(r['at']),venue)==part]
    return dict(status='MONITOR_ONLY',recent_ticks=symbols,scope='V21')
def record(x,venue,part,t):
    isolated(x,venue,part,t)
    path=HOME/(venue+'_'+part+'.json')
    db=read(path);day=t.date().isoformat()
    if not db:db={'log':[]}
    hist=db['history'] if db.get('day')==day else []
    if hist and (not 60<=x['ts']-hist[-1]['ts']<=420 or any((s.get('venue'),s.get('part'))!=(venue,part) for s in hist)):hist=[]
    hist=(hist+[{k:x[k] for k in ('q','venue','part','ts')}])[-5:]
    result=analyze(hist[:-1]+[x],int(t.timestamp()))
    result.update(verified_exchange_time=False,universe_excluded=x.get('excluded',0))
    if len(hist)>=2:
        prev=hist[-2]['q']
        result['changed']=sum(c in prev and r[2]>prev[c][2] and r[3]>prev[c][3] for c,r in x['q'].items())
    evolve(result,x,db,day,venue,part)
    db['history']=hist
    save(path,db)
    return result
def collect(venue,part):
    cmd=['/usr/bin/docker','exec','-i','kiwoom-relay','python','-I','-B','-','worker',venue,part]
    raw=subprocess.run(cmd,input=Path(__file__).read_bytes(),timeout=max(3,153-int(time.monotonic()-BEGAN)),stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,check=True).stdout
    if len(raw)>8000000:raise Stop('payload')
    x=json.loads(raw)
    if 'failure' in x:raise Stop(x['failure'] if re.fullmatch('[A-Za-z_0-9]{1,45}',x['failure']) else 'worker')
    return x
def cycle():
    start=now()
    for v in ('KRX','NXT'):
        save(HOME/(v+'.json'),dict(venue=v,part=phase(start,v),ts=int(start.timestamp()),status='QUEUED',orders=False,watch=[]))
    for v in ('NXT','KRX'):
        t=now();p=phase(t,v)
        report=dict(venue=v,part=p,ts=int(t.timestamp()),status='CLOSED',orders=False,watch=[])
        try:
            if not p:pass
            elif p=='ACCEPT_ONLY':report['status']='NO_MATCHING'
            elif p in ('PRE_FIXED','POST_FIXED','CLOSING'):report.update(fixed(v,p,t))
            else:
                if os.statvfs(HOME).f_bavail*os.statvfs(HOME).f_frsize<1024**3:raise Stop('low_disk')
                if time.monotonic()-BEGAN>130:raise Stop('budget')
                x=collect(v,p)
                report.update(record(x,v,p,now()))
        except Exception as e:
            report.update(status='PENDING',reason=str(e) if isinstance(e,Stop) else type(e).__name__,watch=[])
        save(HOME/(v+'.json'),report)
        if p:save(HOME/(v+'_'+p+'_last.json'),report)
def display():
    t=now()
    print('KST',t.isoformat(timespec='seconds'),'ORDERS OFF')
    for v in ('KRX','NXT'):
        r=read(HOME/(v+'.json'));p=phase(t,v)
        print(v,p or 'CLOSED',r.get('status','WAITING'),r.get('reason',''))
        if not p or p!=r.get('part') or not 0<=t.timestamp()-r.get('ts',0)<=240:continue
        if 'neural' in r:print('TRAINING',r['neural'] or 'WAITING FOR DATA')
        if 'policy' in r:print('RULE',r['policy']['active'],r['policy']['reason'],'days',r['policy']['days'])
        if 'recent_ticks' in r:print('V21 recent',len(r['recent_ticks']))
        for b,d in r.get('boards',{}).items():print(b,d['returned'],'/',d['total'],'active',d['n'])
        for x in r.get('sectors',[])[:3]:print('sector',x['group'],x['change_pp'],'pp')
        for x in r.get('watch',[]):
            if 0<=t.timestamp()-x['received']<=180:print('RESEARCH',x['code'],x['name'],x['group'],'QTY 0')
SERVICE="""[Unit]
Description=Kiwoom KRX research scan v23
After=docker.service
[Service]
Type=oneshot
ExecStart=/usr/bin/python3 -I -B /usr/local/lib/kiwoom23/scan.py cycle
StateDirectory=kiwoom23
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
Description=Dual market research interval
[Timer]
OnCalendar=Mon..Fri *-*-* 08..19:00/3:00 Asia/Seoul
AccuracySec=2s
Persistent=false
[Install]
WantedBy=timers.target
"""
def install():
    if os.getuid()!=0:raise SystemExit('sudo required')
    if any(subprocess.run(['systemctl',op,'--quiet','kiwoom22.timer']).returncode==0 for op in ('is-active','is-enabled')):raise SystemExit('V22 timer detected; avoid parallel scans')
    units={UNITS/'kiwoom23.service':SERVICE,UNITS/'kiwoom23.timer':TIMER}
    if any(os.path.lexists(p) for p in [APP,HOME,*units]):raise SystemExit('V23 exists, no overwrite')
    subprocess.run(['/usr/bin/docker','exec','kiwoom-relay','python','-I','-B','-c',"import os,sys;sys.exit(0 if os.path.isfile('/data/.token.json') else 1)"],check=True)
    APP.mkdir(mode=0o755);made=[]
    try:
        (APP/'scan.py').write_bytes(Path(__file__).read_bytes())
        for p,body in units.items():
            with p.open('x') as f:made.append(p);f.write(body)
        for params in [['daemon-reload'],['enable','--now','kiwoom23.timer'],['is-active','kiwoom23.timer']]:
            subprocess.run(['systemctl']+params,check=True)
        if not session(now()):subprocess.run(['systemctl','start','kiwoom23.service'],check=True)
        print('V23 TIMER ACTIVE / KRX + NXT / FIRST SCAN PENDING / ORDERS OFF')
    except Exception:
        subprocess.run(['systemctl','disable','--now','kiwoom23.timer'])
        for p in made:p.unlink()
        (APP/'scan.py').unlink();APP.rmdir()
        subprocess.run(['systemctl','daemon-reload'])
        raise
if __name__=='__main__':
    cmd=sys.argv[1]
    if cmd=='worker':
        try:print(json.dumps(records(pages,sys.argv[2],sys.argv[3]),ensure_ascii=False,allow_nan=False))
        except Exception as e:print(json.dumps(dict(failure=str(e) if isinstance(e,Stop) else type(e).__name__)))
    elif cmd=='review':print(json.dumps(review(Path(sys.argv[2])),indent=2))
    else:{'install':install,'cycle':cycle,'status':display}[cmd]()
