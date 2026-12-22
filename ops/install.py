"""Kiwoom monitor. Trusted local engine, data-only releases. Ubuntu Python 3.9+."""
import datetime as dt, json, os, shutil, stat, subprocess, sys, tempfile, time, urllib.request
from pathlib import Path
KST=dt.timezone(dt.timedelta(hours=9))
DATA=Path('/opt/kiwoom-relay/data')
APP=Path('/usr/local/lib/kiwoom-ops-v20')
UNIT=Path('/etc/systemd/system')
CACHE=Path('/var/lib/kiwoom-rules20')
OUT=Path('/var/lib/kiwoom-health20')
URL='https://raw.githubusercontent.com/bbblaprk-svg/kiwoom-smartmoney-daytrader/kiwoom-ops-v20/ops/rules.json'
BOUNDS={'version':(1,999999),'tick_seconds':(5,120),'program_seconds':(30,600),'investor_seconds':(60,3600),'disk_percent':(75,95),'memory_mib':(50,300)}
def validate(raw):
    def fields(pairs):
        if len(pairs)!=len(dict(pairs)):raise ValueError('duplicate')
        return dict(pairs)
    if len(raw)>2048:raise ValueError('size')
    obj=json.loads(raw,object_pairs_hook=fields)
    if type(obj)!=dict or obj.keys()!=BOUNDS.keys() or not all(type(obj[k])==int and lo<=obj[k]<=hi for k,(lo,hi) in BOUNDS.items()):raise ValueError('schema')
    return obj
def save(path,obj):
    with tempfile.NamedTemporaryFile('w',dir=path.parent,delete=False) as f:
        json.dump(obj,f,sort_keys=True)
        f.flush()
        os.fsync(f.fileno())
    os.replace(f.name,path)
def read(path):
    with path.open('rb') as f:return validate(f.read(2049))
def current():
    try:return read(CACHE/'rules.json')
    except FileNotFoundError:return read(APP/'rules.json')
def promote(raw):
    new=validate(raw)
    old=current()
    if new==old:return 'CURRENT'
    if new['version']<=old['version']:raise ValueError('version')
    save(CACHE/'previous.json',old)
    save(CACHE/'rules.json',new)
    return 'UPDATED'
def pull():
    class NoRedirect(urllib.request.HTTPRedirectHandler):
        def redirect_request(self,*a):return None
    client=urllib.request.build_opener(urllib.request.ProxyHandler({}),NoRedirect())
    try:
        with client.open(URL,timeout=12) as r:
            if r.status!=200:raise ValueError('http')
            msg=promote(r.read(2049))
    except Exception as exc:
        msg='FAILED_'+type(exc).__name__
    save(CACHE/'sync.json',{'at':int(time.time()),'result':msg})
    print(msg)
    return int(msg.startswith('FAILED'))
def receipt(path,now):
    if not stat.S_ISREG(path.lstat().st_mode):raise ValueError('not regular')
    with os.fdopen(os.open(path,os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK),'rb') as f:
        f.seek(max(0,os.fstat(f.fileno()).st_size-262144))
        lines=f.read(262144).split(b'\n')
    if len(lines)<2:raise ValueError('incomplete')
    d=json.loads(lines[-2])
    stamp=dt.datetime.fromisoformat(d['rt'])
    if stamp.tzinfo is None or stamp.astimezone(KST).date()!=now.date():raise ValueError('date')
    if path.name=='rt_0B.jsonl' and (d.get('type')!='0B' or not isinstance(d.get('values'),dict) or not d['values']):raise ValueError('tick')
    age=(now-stamp).total_seconds()
    if age<0:raise ValueError('future')
    return int(age)
def inspect(root,now,rules):
    day=root/now.strftime('%Y%m%d')
    if day.is_symlink() or not day.is_dir():raise ValueError('no daily folder')
    summary={}
    for field,pattern in [('tick','rt_0B.jsonl'),('program','prog_*.jsonl'),('investor','invchart_*.jsonl')]:
        ages=[];bad=0
        for path in day.glob(pattern):
            try:ages.append(receipt(path,now))
            except Exception:bad+=1
        recent=sum(x<=rules[field+'_seconds'] for x in ages)
        summary[field]={'files':len(ages)+bad,'recent':recent,'unreadable':bad,'newest_sec':min(ages,default=None),'oldest_sec':max(ages,default=None)}
    return summary
def check():
    now=dt.datetime.now(KST)
    report={'kst':now.isoformat(timespec='seconds'),'orders':False,'exchange_verified':False}
    try:
        rules=current()
        report['version']=rules['version']
        disk=shutil.disk_usage(DATA)
        ram=int(next(x for x in Path('/proc/meminfo').read_text().splitlines() if x.startswith('MemAvailable:')).split()[1])//1024
        report.update(available_mib=ram,disk_pct=round(100*disk.used/disk.total,1))
        report['resource_warning']=ram<rules['memory_mib'] or report['disk_pct']>=rules['disk_percent']
        report.update(inspect(DATA,now,rules))
        groups=[report[k] for k in ('tick','program','investor')]
        report['feed']='RECENT_RECEIPTS' if all(x['recent'] and x['recent']==x['files'] for x in groups) else 'REVIEW'
    except Exception as exc:report['feed']='UNKNOWN_'+type(exc).__name__
    save(OUT/'status.json',report)
    print(json.dumps(report))
    return int(report['feed'].startswith('UNKNOWN'))
def units():
    files={}
    for name,cmd,interval in [('kiwoom-health20','check','60s'),('kiwoom-rules20','pull','10min')]:
        isolation=('PrivateNetwork=yes\nCapabilityBoundingSet=CAP_DAC_READ_SEARCH\nRestrictAddressFamilies=AF_UNIX\n' if cmd=='check' else 'DynamicUser=yes\nCapabilityBoundingSet=\nInaccessiblePaths=-/opt -/run/docker.sock\n')
        files[name+'.service']=f"""[Unit]
Description=Kiwoom {cmd} v20
[Service]
Type=oneshot
StateDirectory={name}
StateDirectoryMode=0700
ExecStart=/usr/bin/python3 -I -B {APP}/agent.py {cmd}
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
NoNewPrivileges=yes
ProtectKernelTunables=yes
ProtectControlGroups=yes
UMask=0077
MemoryMax=64M
CPUQuota=20%
TimeoutStartSec=45
{isolation}"""
        files[name+'.timer']=f"""[Unit]
Description=Kiwoom {cmd} timer
[Timer]
OnBootSec=45s
OnUnitActiveSec={interval}
AccuracySec=5s
[Install]
WantedBy=timers.target
"""
    return files
def install():
    if os.geteuid()!=0 or not Path('/run/systemd/system').is_dir() or not DATA.is_dir() or DATA.resolve()!=DATA:raise SystemExit('Requires Lightsail systemd and original Relay data folder')
    files=units()
    if os.path.lexists(APP) or any(os.path.lexists(UNIT/k) for k in files):raise SystemExit('Existing installation: no overwrite')
    ctl=lambda *args:subprocess.run(['/usr/bin/systemctl',*args],check=True)
    timers=[x for x in files if x.endswith('.timer')]
    created=[]
    APP.mkdir(parents=True,mode=0o755)
    try:
        (APP/'agent.py').write_bytes(Path(__file__).read_bytes())
        (APP/'rules.json').write_text('{"version":1,"tick_seconds":30,"program_seconds":180,"investor_seconds":1800,"disk_percent":90,"memory_mib":100}')
        for p in APP.iterdir():p.chmod(0o644)
        APP.chmod(0o755)
        for k,v in files.items():
            with (UNIT/k).open('x') as f:
                created.append(UNIT/k)
                f.write(v)
        ctl('daemon-reload')
        ctl('enable','--now',*timers)
        ctl('is-active',*timers)
    except Exception:
        subprocess.run(['/usr/bin/systemctl','disable','--now',*timers],check=False)
        for p in created:p.unlink()
        shutil.rmtree(APP)
        ctl('daemon-reload')
        raise
    print('Timers installed. Existing relay unchanged.')
    for cmd in ['kiwoom-rules20.service','kiwoom-health20.service']:
        subprocess.run(['/usr/bin/systemctl','start',cmd],check=False)
    status()
def status():
    for path in [CACHE/'sync.json',OUT/'status.json']:
        try:
            val=json.loads(path.read_bytes())
            print(path.name,'age_sec',int(time.time()-path.stat().st_mtime),json.dumps(val))
        except Exception:print(path.name,'PENDING')
if __name__=='__main__':
    raise SystemExit({'install':install,'check':check,'pull':pull,'status':status}[sys.argv[1]]())
