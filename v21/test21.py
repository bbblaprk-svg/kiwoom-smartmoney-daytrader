import unittest,tempfile,datetime as dt,json,os
from pathlib import Path
from unittest.mock import patch
import agent as a
T=dt.datetime(2026,12,22,10,0,5,tzinfo=a.K)
codes=list(a.META)[:10]
def tick(c,v='KRX',t='100002',p=1.,avg='100'):
 return {'rt':T.isoformat(),'type':'0B','values':{'10':'100','20':t,'12':str(p),'620':avg,'9081':v},'item':c}
def evaluate(rows,flows=None):
 return a.analyze({('KRX',r['item']):a.parse(r,T) for r in rows},codes,T,'KRX',False,flows or {c:(1,1) for c in codes})
class Tests(unittest.TestCase):
 def test_clock(self):
    for t in ('100006','095901','250000',''):
        with self.assertRaises(ValueError):a.parse(tick(codes[0],t=t),T)
 def test_venue(self):
    for c,v in [('005930_NX','KRX'),('005930','SOR')]:
        with self.assertRaises(ValueError):a.parse(tick(c,v),T)
 def test_scope(self):
    d=a.plan(codes);self.assertEqual(len(d),24);self.assertEqual(d[:10],codes);self.assertEqual(a.plan(d),d)
 def test_concentration(self):
    r=evaluate([tick(c) for c in codes])
    self.assertEqual(sum(not x['why'] for x in r['items']),3)
 def test_market(self):
    self.assertEqual(evaluate([tick(c,p=-2) for c in codes])['mood'],'약세')
 def test_chase(self):
    for v in [dict(avg=''),dict(avg='96'),dict(p=6)]:
        self.assertTrue(evaluate([tick(c,**v) for c in codes])['items'][0]['why'])
 def test_stale_flow(self):
    self.assertTrue(all(x['why'] for x in evaluate([tick(c) for c in codes],{c:(1,2000) for c in codes})['items']))
 def test_coverage(self):
    self.assertEqual(evaluate([tick(c) for c in codes[:3]])['mood'],'표본 부족')
 def test_files(self):
    with tempfile.TemporaryDirectory() as t:
        d=Path(t)/'20261222';d.mkdir()
        (d/'rt_0B.jsonl').write_text(''.join(json.dumps(tick(c,v))+'\n' for c in codes for v in ('KRX','NXT'))+'{')
        data=a.snapshot(Path(t),codes,T)
        self.assertEqual([data[v]['fresh'] for v in ['KRX','NXT']],[10,10])
        self.assertFalse(data['orders'])
 def test_guard(self):
    with tempfile.TemporaryDirectory() as t:
        p=Path(t)/'poller.py';p.write_text('unknown')
        with self.assertRaises(ValueError):a.generate(p)
class Migration(unittest.TestCase):
 def rollout(self,fail=False):
    class Night(dt.datetime):
        @classmethod
        def now(cls,tz):return cls(2026,12,22,21,0,tzinfo=tz)
    sim=[b'old',codes]
    def write(old,new):
        assert sim[0]==old
        sim[0]=new
    def watch(new=None):
        if new:
            sim[1]=new
            if fail and len(new)==24:raise ValueError()
        return sim[1]
    with tempfile.TemporaryDirectory() as t,patch.object(a,'APP',Path(t)),patch.object(a,'getpoll',lambda:sim[0]),patch.object(a,'putpoll',write),patch.object(a,'watch',watch),patch.object(a.dt,'datetime',Night),patch.object(a,'generate',lambda p:p.with_name('poller_v19.py').write_bytes(b'new')):
        if fail:
            with self.assertRaises(ValueError):a.upgrade()
        else:
            a.upgrade()
            self.assertEqual(len(sim[1]),24)
            a.upgrade(True)
        self.assertEqual(sim,[b'old',codes])
 def test_rollback(self):self.rollout(True)
 def test_undo(self):self.rollout()
