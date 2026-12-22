import unittest,time
from scan import *
def fixture(n=2400):
    meta={str(100000+i*10):['KOSPI' if i%2 else 'KOSDAQ','Sample','chip' if i<20 else 'x','normal','100000000'] for i in range(n)}
    return [dict(q={c:[1000+j,1,100*(j+1)+(200 if j==4 and i<20 else 0),100*(j+1)+(200 if j==4 and i<20 else 0),100000+j*180] for i,c in enumerate(meta)},ts=100000+j*180,meta=meta,invalid=0,duplicates=0) for j in range(5)]
class Test(unittest.TestCase):
 def setUp(self):
    self.h=fixture()
 def analyze(self):return analyze(self.h,self.h[-1]['ts'])
 def test_watch(self):
    a=self.analyze();self.assertEqual(len(a['watch']),1);self.assertEqual(a['watch'][0]['volume_x'],3)
    self.assertAlmostEqual(sum(s['change_pp'] for s in a['sectors']),0)
 def test_conflict(self):
    for c,r in list(self.h[-1]['q'].items())[21::2]:r[1]=-1
    self.assertFalse(self.analyze()['watch'])
 def test_missing(self):
    for c in list(self.h[-1]['q'])[100:500]:del self.h[-1]['q'][c]
    a=self.analyze();self.assertFalse(a['market_ok']);self.assertEqual(len(a['missing']),400)
 def test_stale(self):
    self.assertFalse(analyze(self.h,self.h[-1]['ts']+181)['watch'])
 def test_overheat(self):
    for r in self.h[-1]['q'].values():r[1]=5
    self.assertFalse(self.analyze()['watch'])
 def test_reset(self):
    for r in self.h[-1]['q'].values():r[2]=0
    self.assertFalse(self.analyze()['watch'])
 def test_lag(self):
    for r in self.h[1]['q'].values():r[4]+=300
    self.assertFalse(self.analyze()['watch'])
 def test_risk(self):
    a=dict(cash=1000000,used=0,reserved=0,loss=0,risk=0,holdings=[],pending=[],sectors=[],age=0,reconciled=True)
    r=dict(price=100000,group='금융',code='005930')
    self.assertEqual(size(r,a),1)
    for d in [dict(holdings=['005930']),dict(pending=['a']),dict(sectors=['금융']),dict(loss=10000),dict(used=950000),dict(cash=0),dict(age=16)]:
        self.assertEqual(size(r,{**a,**d}),0)
    self.assertEqual(size(r),0)
 def test_no_cherry_pick(self):
    ev=[dict(net=.002,stress=-.0005,tag='w',date=str(i)) for i in range(90)]+[dict(net=-.04,stress=-.045,tag='l',date=str(i)) for i in range(10)]
    self.assertEqual(score(ev)['result'],'HOLD')
 def test_review(self):
    x=self.analyze();book={};events=[]
    track(x,self.h[-1],book,events)
    self.assertEqual(x['watch'][0]['qty'],0)
    for r in self.h[-1]['q'].values():r[4]+=1900
    track(x,self.h[-1],book,events);track(x,self.h[-1],book,events)
    self.assertEqual(len(events),1)
 def test_api(self):
    def fetch(api,body):
        if api=='ka10099':
            return [dict(code=c,name=v[1],upName=v[2],state=v[3],listCount=v[4]) for c,v in self.h[0]['meta'].items() if v[0]==('KOSPI' if body['mrkt_tp']=='0' else 'KOSDAQ')]
        return [dict(stk_cd=c,cur_prc='-1000',flu_rt='+0.21',trde_qty='123',trde_prica='100') for c in body['stk_cd'].split('|')]
    self.assertEqual(len(records(fetch)['q']),2400)
 def test_window(self):
    self.assertFalse(session(dt.datetime(2026,12,22,23)))
    self.assertFalse(session(dt.datetime(2026,12,26,10)))
