import os,sys,json,datetime as dt,re,time,stat,tempfile,subprocess,math,shutil
from pathlib import Path
from statistics import median
K=dt.timezone(dt.timedelta(hours=9))
ROOT=Path('/opt/kiwoom-relay/data')
APP=Path('/usr/local/lib/kiwoom21')
STATE=Path('/var/lib/kiwoom21')
UNIT=Path('/etc/systemd/system/kiwoom21.service')
GROUPS={'반도체':'005930 000660 240810 042700','자동차':'005380 000270 012330','금융':'105560 055550 086790','전력':'010120 267260 015760','바이오':'068270 207940 196170','배터리':'006400 373220 247540','방산':'012450 079550 272210','조선':'009540 010140 042660'}
META={c:g for g,s in GROUPS.items() for c in s.split()}
ADD=[s.split()[i] for i in range(3) for s in GROUPS.values()]
def valid(codes):
    return type(codes)==list and 0<len(codes)<=100 and all(type(c)==str and re.fullmatch('[0-9A-Z]{6}',c) for c in codes) and len(set(codes))==len(codes)
def plan(codes):
    if not valid(codes):raise ValueError('watchlist')
    return (codes+[x for x in ADD if x not in codes])[:max(len(codes),24)]
def stamp(r,now):
    x=dt.datetime.fromisoformat(r['rt']).astimezone(K) if re.search(r'[+-]\d\d:\d\d$',r['rt']) else None
    if not x or x.date()!=now.date() or x>now:raise ValueError('time')
    return x
def parse(r,now):
    v=r['values'];item=r['item'];venue=v['9081'].strip()
    if r['type']!='0B' or not re.fullmatch('[0-9A-Z]{6}(_NX|_AL)?',item) or venue not in ('KRX','NXT') or item.endswith('_NX') and venue!='NXT':raise ValueError('venue')
    recv=stamp(r,now)
    t=v['20'].strip()
    if not re.fullmatch('[0-9]{6}',t):raise ValueError('clock')
    at=recv.replace(hour=int(t[:2]),minute=int(t[2:4]),second=int(t[4:]),microsecond=0)
    lag=(recv-at).total_seconds()
    if lag<0 or lag>15:raise ValueError('lag')
    p=abs(int(v['10']));pct=float(v['12']);avg=abs(float(v.get('620') or 0))
    if not 0<p<1e9 or not -31<=pct<=31 or not 0<=avg<1e9:raise ValueError('price')
    return dict(code=item[:6],venue=venue,t=t,at=at.timestamp(),lag=round(lag,2),price=p,pct=pct,avg=avg)
def tail(p,limit):
    if not stat.S_ISREG(p.lstat().st_mode):raise ValueError('file')
    with os.fdopen(os.open(p,os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK),'rb') as f:
        size=os.fstat(f.fileno()).st_size;start=max(0,size-limit)
        f.seek(start)
        lines=f.read(limit).split(b'\n')
    return lines[int(start>0):-1],bool(start)
def flow(day,code,kind,now):
    try:
        lines,_=tail(day/(kind+'_'+code+'.jsonl'),524288)
        r=json.loads(lines[-1])
        if kind=='invchart' and (r.get('unit') not in ('qty','amt_mil_won') or not r.get('rows')):return None
        return int((now-stamp(r,now)).total_seconds())
    except Exception:return None
def direction(a):
    if len(a)<2:return '표본 부족'
    up=sum(x>0 for x in a)/len(a)
    if up>=.6 and median(a)>0:return '강세'
    if up<=.4 and median(a)<0:return '약세'
    return '혼조'
def analyze(rows,codes,now,venue,broken=False,flows=None):
    items=[]
    for c in codes:
        x=dict(rows.get((venue,c),{}),code=c,group=META.get(c,'미분류'))
        x['age']=round(now.timestamp()-x['at'],2) if 'at' in x else None
        x['fresh']=x['age'] is not None and 0<=x['age']<=15
        items.append(x)
    good=[x for x in items if x['fresh']]
    ready=not broken and len(good)>=6 and len(good)>=len(codes)*.7
    mood=direction([x['pct'] for x in good]) if ready else '표본 부족'
    for x in items:
        peers=[y['pct'] for y in good if y['code']!=x['code'] and y['group']==x['group']!='미분류']
        x['peers']=direction(peers)
        why=[]
        if not x['fresh']:why.append('체결 대기')
        if mood!='강세':why.append('시장 표본 '+mood)
        if x['peers']!='강세':why.append('동종 '+x['peers'])
        if x['fresh']:
            if x['pct']>=5:why.append('급등')
            if not x['avg']:why.append('평균가 없음')
            elif x['price']>1.015*x['avg']:why.append('추격 위험')
            elif x['price']<x['avg']:why.append('평균가 하회')
        a,b=(flows or {}).get(x['code'],(None,None))
        if a is None or a>180 or b is None or b>1800:why.append('수급 대기')
        x['why']=why
    good.sort(key=lambda x:(bool(x['why']),-x['pct'],x['code']))
    used=set()
    for x in good:
        if not x['why']:
            if x['group'] in used:x['why'].append('동일 업종 중복')
            else:used.add(x['group'])
    return dict(mood=mood,fresh=len(good),up=sum(x['pct']>0 for x in good),items=items)
def snapshot(root,codes,now):
    day=root/now.strftime('%Y%m%d')
    if day.is_symlink() or not valid(codes):raise ValueError('input')
    rows={};bad=0
    try:lines,limited=tail(day/'rt_0B.jsonl',2097152)
    except Exception:lines=[];limited=False;bad=1
    for line in lines:
        try:
            x=parse(json.loads(line),now);key=x['venue'],x['code']
            if key not in rows or rows[key]['at']<=x['at']:rows[key]=x
        except Exception:bad+=1
    out=dict(kst=now.isoformat(timespec='seconds'),errors=bad,limited=limited,orders=False,flow={})
    for c in codes:out['flow'][c]=[flow(day,c,k,now) for k in ('prog','invchart')]
    for v in ('KRX','NXT'):
        out[v]=analyze(rows,codes,now,v,bad>0,out['flow'])
    return out

HTML='<!doctype html><html lang=ko><meta charset=utf-8><meta name=viewport content="width=device-width,initial-scale=1"><meta http-equiv="Content-Security-Policy" content="default-src \'none\'; style-src \'unsafe-inline\'; script-src \'unsafe-inline\'; connect-src \'self\'">\n<title>정리 · 키움 주식 관제</title><style>\n*{box-sizing:border-box}body{margin:0 auto;background:#0a1320;color:#eef5ff;font:15px/1.55 system-ui;max-width:740px;padding:24px 16px}header,nav,.line{display:flex;align-items:center;justify-content:space-between;gap:8px}small,p{color:#aac0d8;font-size:13px}b{color:#68e1c5}h1{letter-spacing:-1px;margin:8px 0 16px;font-size:26px}section,article,details{border:1px solid #283b54;background:#112034;padding:16px;margin:12px 0;border-radius:17px}section{background:linear-gradient(120deg,#15364a,#102438)}button,select,textarea{border:1px solid #344962;padding:11px;background:#14263d;color:inherit;border-radius:10px;font:inherit;max-width:100%}button{cursor:pointer;flex:1}button.on{background:#70e4cb;color:#092136;font-weight:700}textarea{width:100%;margin:10px auto}strong{font-size:21px}em{font-style:normal;color:#ffcd8a;font-size:13px}summary{cursor:pointer}p{margin:5px 0}#state{margin:14px 0;color:#ffcd8a}.bar{height:6px;background:#3c5268;border-radius:5px;margin:12px 0}.bar div{background:#64e1c1;height:100%;border-radius:5px}article{margin:8px 0}#sector{width:100%}\n</style>\n<header><b>정리 AI\u3000/\u3000V21</b><small>읽기 전용 · 주문 꺼짐</small></header>\n<h1>키움 주식 관제</h1><nav><button id=k class=on>KRX</button><button id=n>NXT</button></nav>\n<div id=state>연결 대기</div><main id=top></main>\n<section id=history><small>원장 연결 전 · 서버 결과를 가져오세요</small></section>\n<details id=load><summary>서버 결과 붙여넣기</summary><p>터미널의 V21 코드만 붙여넣으세요. 계좌 정보나 키를 넣지 마세요.</p><textarea id=raw placeholder="V21…END"></textarea><button id=apply>기록 열기</button></details>\n<select id=sector aria-label="업종"><option>전체 업종</option></select><div id=rows></div>\n<p>강약은 관심 종목 표본 기준입니다. 시각은 한국시간이며 거래일은 수신일로 추정합니다. 프로그램·투자자 기록은 거래소 구분이 없습니다. 수급 나이는 마지막 파일 기록 기준입니다.</p>\n<script>\nconst $=s=>document.getElementById(s),add=(p,t,s)=>{let a=document.createElement(t);a.textContent=s;p.append(a);return a};\nlet data=null,v=\'KRX\',manual=false\nconst age=a=>a==null?\'미확인\':a>=3600?(a/3600).toFixed(1)+\'시간\':a>=60?Math.floor(a/60)+\'분\':a+\'초\'\nfunction render(){\n $(\'top\').replaceChildren();$(\'rows\').replaceChildren()\n $(\'history\').hidden=!!data; if(!data){$(\'state\').textContent=\'서버 미연결 · 기록을 불러오세요\';return}\n let z=data[v],a=z.items,elapsed=(Date.now()-Date.parse(data.kst))/1000,old=manual||!(elapsed>=0&&elapsed<=15)\n $(\'state\').textContent=(old?\'저장 기록 · 실시간 판단 중지\':\'수신 점검 중\')+\'\u3000\'+data.kst.slice(0,19).replace(\'T\',\' \')\n let box=add($(\'top\'),\'section\',\'\');add(box,\'small\',v+\' 관심 종목 표본 · 조회 당시\');add(box,\'strong\',\'\u3000\'+z.mood)\n add(box,\'div\',\'15초 내 체결 \'+z.fresh+\' / \'+a.length+\'개\u3000상승 \'+z.up+\'개\')\n let bar=add(box,\'div\',\'\');bar.className=\'bar\';add(bar,\'div\',\'\').style.width=100*z.fresh/a.length+\'%\'\n let count=(i,t)=>a.filter(x=>data.flow[x.code][i]!=null&&data.flow[x.code][i]<=t).length\n add(box,\'p\',\'프로그램 3분 내 \'+count(0,180)+\'개\u3000투자자 30분 내 \'+count(1,1800)+\'개\')\n add(box,\'p\',\'체결 제외 \'+data.errors+\'행\'+(data.limited?\' · 최근 2MiB만 검사\':\'\'))\n let sel=$(\'sector\'),prev=sel.value;sel.replaceChildren()\n for(let g of [\'전체 업종\',...new Set(a.map(x=>x.group))])add(sel,\'option\',g)\n sel.value=Array.from(sel.options).some(x=>x.value===prev)?prev:\'전체 업종\'\n if(sel.selectedIndex>0){\n let g=a.filter(x=>x.group===sel.value),b=g.filter(x=>x.fresh),u=b.filter(x=>x.pct>0).length,l=b.filter(x=>x.pct<0).length\n let mood=b.length<2||b.length/g.length<.7||data.errors||sel.value===\'미분류\'?\'판단 보류\':u/b.length>=.6?\'강세\':l/b.length>=.6?\'약세\':\'혼조\'\n add(box,\'p\',sel.value+\' \'+mood+\' · 상승 \'+u+\' / 보합 \'+(b.length-u-l)+\' / 하락 \'+l+\' · 미확인 \'+(g.length-b.length))}\n for(let x of a.filter(x=>sel.selectedIndex===0||x.group===sel.value)){\n let card=add($(\'rows\'),\'article\',\'\'),line=add(card,\'div\',\'\');line.className=\'line\'\n add(line,\'b\',x.code+\' · \'+x.group);add(line,\'span\',x.pct==null?\'—\':x.pct.toFixed(2)+\'%\')\n add(card,\'p\',x.t?\'체결 \'+x.t.replace(/(..)(..)(..)/,\'$1:$2:$3\')+\' · \'+x.price.toLocaleString()+\'원 · 수신 지연 \'+x.lag+\'초\':\'검증된 체결 없음\')\n let f=data.flow[x.code];add(card,\'p\',\'프로그램 \'+age(f[0])+\' · 투자자 \'+age(f[1]))\n add(card,\'em\',x.why.join(\' · \')||\'추가 검토 전용\')\n }}\nfor(let b of [\'k\',\'n\'])$(b).onclick=()=>{v=b===\'k\'?\'KRX\':\'NXT\';$(\'k\').classList.toggle(\'on\',b===\'k\');$(\'n\').classList.toggle(\'on\',b===\'n\');render()}\n$(\'sector\').onchange=render\n$(\'apply\').onclick=async()=>{try{\nlet value=$(\'raw\').value.replace(/\\s/g,\'\').match(/V21:([A-Za-z0-9+/=]+):END/)[1]\nif(value.length>50000)throw Error()\nlet stream=new Blob([Uint8Array.from(atob(value),c=>c.charCodeAt(0))]).stream().pipeThrough(new DecompressionStream(\'gzip\'))\ndata=await new Response(stream).json();manual=true;render();$(\'load\').open=false;$(\'raw\').value=\'\'\n}catch{data=null;render();$(\'state\').textContent=\'기록을 읽을 수 없습니다. 코드 전체를 확인하세요.\'}}\nasync function sync(){if(manual)return;try{let d=await(await fetch(\'/snapshot\',{cache:\'no-store\',signal:AbortSignal.timeout(4500)})).json();if(!manual){data=d;render()}}catch{if(!manual){data=null;render()}}}\nrender();if(location.protocol.startsWith(\'http\')){sync();setInterval(sync,5000)}else $(\'load\').open=true\n</script></html>\n'
"""Run python3 Kiwoom_Flow_V19.py /path/to/relay/poller.py to generate a NEW poller_v19.py next to a verified source. Never restarts or overwrites. Review and rebuild separately."""
import hashlib,sys
from pathlib import Path
def generate(src):
    buf=src.read_bytes()
    if hashlib.sha256(buf).hexdigest()!='91af0ee516bdaf68428e2f6f5ab730e10f0154705c8854fa42e82b1b2789920a':
        raise ValueError('SOURCE_MISMATCH')
    s=buf.decode()
    start=s.index('    def _changed(')
    end=s.index('    def cycle(',start)
    s=s[:start]+'''    def _read_flow(self, tr, path, body, field, kind, code, unit, day):
        k=tr+"_"+unit
        try:
            j=self.kw.call(tr,path,body)
            rows=j.get(field)
            if not isinstance(rows,list) or not all(isinstance(r,dict) and r for r in rows):
                self.state.incr("poll",k+"_invalid")
                return
            self.state.upd("poll",**{k+"_last_response_ts":time.time()})
            if not rows:
                self.state.incr("poll",k+"_empty")
                return
            self.state.upd("poll",**{k+"_last_nonempty_ts":time.time()})
            if schedule.today()!=day:
                self.state.incr("poll",k+"_day_changed")
                return
            key=(kind,code,unit)
            payload={"unit":unit,"rows":rows} if kind=="invchart" else rows[0]
            signature=(day,hashlib.sha256(json.dumps(payload,sort_keys=True,separators=(",",":"),allow_nan=False).encode()).digest())
            if self.seen.get(key)==signature:
                self.state.incr("poll",k+"_unchanged")
                return
            rec=dict(payload,rt=schedule.now().isoformat(timespec="seconds"))
            if not self.store.append("%s_%s.jsonl"%(kind,code),rec,kind=kind,code=code):
                self.state.incr("poll",k+"_write_failed")
                return
            self.seen[key]=signature
            self.state.incr("poll","rows_written")
            self.state.upd("poll",**{k+"_last_write_ts":time.time()})
        except Exception:
            self.state.incr("poll",k+"_errors")
            raise

    def poll_code(self,code):
        today=schedule.today()
        for tp,unit in (("2","qty"),("1","amt_mil_won")):
            self._read_flow("ka10064",C,{"mrkt_tp":"000","amt_qty_tp":tp,"trde_tp":"0","stk_cd":code},"opmr_invsr_trde_chart","invchart",code,unit,today)
        self._read_flow("ka90008",M,{"amt_qty_tp":"2","stk_cd":code,"date":today},"stk_tm_prm_trde_trnsn","prog",code,"qty",today)

'''+s[end:]
    s=s.replace("import json, time","import hashlib, json, time")
    compile(s,'poller_v19.py','exec')
    with src.with_name('poller_v19.py').open('x') as f:f.write(s)

import base64,gzip,hashlib,threading
from http.server import HTTPServer,BaseHTTPRequestHandler
def read_codes():
    f=ROOT/'watchlist.json'
    if f.is_symlink():raise ValueError()
    codes=json.loads(f.read_bytes())['codes'] if f.exists() else json.loads((APP/'initial.json').read_text())
    if not valid(codes):raise ValueError()
    return codes
def serve():
    class Handler(BaseHTTPRequestHandler):
        def log_message(self,*a):pass
        def do_GET(self):
            if self.headers.get('Host') not in ('localhost:18221','127.0.0.1:18221') or self.path not in ('/','/snapshot'):
                self.send_error(404);return
            page=self.path=='/'
            self.send_response(200)
            self.send_header('Cache-Control','no-store')
            self.send_header('X-Frame-Options','DENY')
            self.send_header('Content-Type','text/html; charset=utf-8' if page else 'application/json')
            self.end_headers()
            self.wfile.write(HTML.encode() if page else self.server.latest)
    server=HTTPServer(('127.0.0.1',18221),Handler)
    server.latest=b'{}'
    threading.Thread(target=server.serve_forever,daemon=True).start()
    while True:
        try:
            report=snapshot(ROOT,read_codes(),dt.datetime.now(K))
            payload=json.dumps(report,ensure_ascii=False,allow_nan=False,separators=(',',':')).encode()
            tmp=STATE/'new'
            tmp.write_bytes(payload);tmp.replace(STATE/'latest')
            server.latest=payload
        except Exception as exc:
            server.latest=b'{}'
            print(type(exc).__name__,flush=True)
        time.sleep(5)
def display(export=False):
    raw=(STATE/'latest').read_bytes()
    d=json.loads(raw)
    if export:
        print('V21:'+base64.b64encode(gzip.compress(raw)).decode()+':END');return
    print('KST',d['kst'],'errors',d['errors'],'tail_only',d['limited'])
    for v in ('KRX','NXT'):
        x=d[v];print(v,x['fresh'],'/',len(x['items']),x['mood'])
    print('PROGRAM/INV recent',*[sum(pair[i]!=None and pair[i]<=t for pair in d['flow'].values()) for i,t in enumerate((180,1800))])
    print('ORDERS OFF')
UNIT_TEXT="""[Unit]
Description=Local Kiwoom market monitor v21
After=local-fs.target
[Service]
Type=simple
ExecStart=/usr/bin/python3 -I -B /usr/local/lib/kiwoom21/agent.py serve
Restart=on-failure
RestartSec=15
DynamicUser=yes
StateDirectory=kiwoom21
StateDirectoryMode=0700
UMask=0077
ProtectHome=yes
ProtectSystem=strict
PrivateDevices=yes
PrivateTmp=yes
NoNewPrivileges=yes
CapabilityBoundingSet=CAP_DAC_READ_SEARCH
AmbientCapabilities=CAP_DAC_READ_SEARCH
TemporaryFileSystem=/opt:ro
BindReadOnlyPaths=/opt/kiwoom-relay/data
InaccessiblePaths=-/run/docker.sock
IPAddressDeny=any
IPAddressAllow=localhost
RestrictAddressFamilies=AF_INET
MemoryMax=80M
CPUQuota=35%
[Install]
WantedBy=multi-user.target
"""
def run(*args,body=None):
    return subprocess.run(args,input=body,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,timeout=45,check=True).stdout
def inside(code,body=None,admin=False):
    return run('docker','exec','-i',*(['-u','0'] if admin else []),'kiwoom-relay','python','-I','-B','-c',code,body=body)
def watch(codes=None):
    cmd="""import os,sys,json,http.client
c=http.client.HTTPConnection('127.0.0.1',int(os.environ['PORT']),timeout=8)
data=sys.stdin.buffer.read() or None
c.request('POST' if data else 'GET','/watchlist',body=data,headers={'Authorization':'Bearer '+os.environ['RELAY_TOKEN'],'Content-Type':'application/json'})
r=c.getresponse()
if r.status!=200:raise ValueError()
print(json.dumps(json.loads(r.read())['codes']))"""
    out=json.loads(inside(cmd,json.dumps({'codes':codes}).encode() if codes else b''))
    if not valid(out):raise ValueError('watchlist')
    return out
def install():
    if APP.exists() or UNIT.exists() or os.path.lexists(STATE):raise SystemExit('V21 path exists, no overwrite')
    if ROOT.resolve()!=ROOT or not ROOT.is_dir():raise SystemExit('Confirm data path')
    codes=watch()
    if inside("import os;print(os.environ.get('DATA_DIR'))").strip()!=b'/data':raise ValueError('Unexpected data root')
    mounts=json.loads(run('docker','inspect','--format','{{json .Mounts}}','kiwoom-relay'))
    if not any(x['Destination']=='/data' and x['Source']==str(ROOT) for x in mounts):raise ValueError('Unconfirmed bind mount')
    if not (Path('/run/systemd/system').is_dir() and os.getuid()==0):raise SystemExit('sudo required')
    if not os.path.isfile('/usr/bin/python3'):raise SystemExit('python3 required')
    APP.mkdir(mode=0o755)
    try:
        (APP/'agent.py').write_bytes(Path(__file__).read_bytes())
        (APP/'initial.json').write_text(json.dumps(codes))
        APP.chmod(0o755)
        for f in APP.iterdir():f.chmod(0o644)
        with UNIT.open('x') as f:f.write(UNIT_TEXT)
        run('systemctl','daemon-reload')
        run('systemctl','enable','--now',UNIT.name)
        for _ in range(25):
            if (STATE/'latest').exists():break
            time.sleep(1)
        run('systemctl','is-active',UNIT.name)
        display()
    except Exception:
        if UNIT.exists() and UNIT.read_text()==UNIT_TEXT:
            subprocess.run(['systemctl','disable','--now',UNIT.name])
            UNIT.unlink();run('systemctl','daemon-reload')
        shutil.rmtree(APP)
        raise
def getpoll():
    return inside("import sys;sys.stdout.buffer.write(open('/app/relay/poller.py','rb').read())")
def putpoll(before,after):
    code="""import os,hashlib,sys,tempfile,stat
p='/app/relay/poller.py'
st=os.lstat(p)
if not stat.S_ISREG(st.st_mode) or hashlib.sha256(open(p,'rb').read()).hexdigest()!='HASH':raise ValueError()
data=sys.stdin.buffer.read()
compile(data,p,'exec')
with tempfile.NamedTemporaryFile(dir='/app/relay',delete=False) as t:
 t.write(data)
 os.fchown(t.fileno(),st.st_uid,st.st_gid)
 os.fchmod(t.fileno(),0o644)
os.replace(t.name,p)""".replace('HASH',hashlib.sha256(before).hexdigest())
    inside(code,after,True)
    if getpoll()!=after:raise ValueError('verify')
    run('docker','restart','kiwoom-relay')
    for _ in range(15):
        try:watch();return
        except Exception:time.sleep(1)
    raise RuntimeError('relay health')
def upgrade(undo=False):
    now=dt.datetime.now(K)
    if 740<=now.hour*100+now.minute<2010:raise SystemExit('Outside maintenance window: use 20:10 through 07:39 KST')
    backup=APP/'before.py';lst=APP/'before.json'
    if undo:
        original=backup.read_bytes();codes=json.loads(lst.read_bytes())
    else:
        if os.path.lexists(backup):raise SystemExit('Backup exists. No change.')
        original=getpoll();codes=watch()
    with tempfile.TemporaryDirectory() as t:
        p=Path(t)/'poller.py';p.write_bytes(original);generate(p)
        patched=(Path(t)/'poller_v19.py').read_bytes()
    new=plan(codes)
    if not undo:
        if watch()!=codes or getpoll()!=original:raise SystemExit('Changed before patch')
        with backup.open('xb') as f:f.write(original)
        lst.write_text(json.dumps(codes));lst.chmod(0o600)
    if getpoll() not in (original,patched) or watch() not in (codes,new):raise SystemExit('Relay drift, stopped')
    try:
        target=original if undo else patched
        if getpoll()!=target:putpoll(patched if undo else original,target)
        desired=codes if undo else new
        if watch() not in (new,codes):raise RuntimeError('Watchlist changed')
        if watch()!=desired:watch(desired)
        if watch()!=desired or getpoll()!=target:raise RuntimeError('verification')
        print('WATCH',len(desired),'RESTORED' if undo else 'PATCHED','verify receipts during next session')
    except Exception:
        if getpoll()==patched:putpoll(patched,original)
        if watch()==new:watch(codes)
        raise
if __name__=='__main__':
    cmd=sys.argv[1]
    if cmd=='all':
        if not APP.exists():install()
        elif (APP/'agent.py').read_bytes()!=Path(__file__).read_bytes():raise SystemExit('version conflict')
        upgrade()
    else:{'serve':serve,'install':install,'upgrade':upgrade,'undo':lambda:upgrade(True),'status':display,'copy':lambda:display(True)}[cmd]()
