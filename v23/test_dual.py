from scan import *
import unittest
from unittest.mock import patch
def t(h,m,s=0):return dt.datetime(2026,12,23,h,m,s,tzinfo=K)
class Dual(unittest.TestCase):
 def test_clock(self):
    for v,a,b,label in [('NXT',t(8,0),t(8,50),'PRE'),('NXT',t(9,0,30),t(15,20),'MAIN'),('KRX',t(9,0),t(15,20),'MAIN'),('KRX',t(15,20),t(15,30),'CLOSING'),('KRX',t(8,30),t(8,40),'PRE_FIXED'),('KRX',t(15,40),t(16,0),'POST_FIXED'),('NXT',t(15,30),t(15,40),'ACCEPT_ONLY'),('NXT',t(15,40),t(20,0),'AFTER'),('KRX',t(16,0),t(20,0),'AFTER')]:
        one=dt.timedelta(seconds=1)
        self.assertEqual(phase(a,v),label);self.assertEqual(phase(b-one,v),label)
        self.assertNotEqual(phase(a-one,v),label);self.assertNotEqual(phase(b,v),label)
 def test_holiday(self):
    for day in [25,26,31]:self.assertFalse(session(t(11,0).replace(day=day)))
    self.assertFalse(session(dt.datetime(2027,1,4,9,0)))
 def test_unverified(self):
    for v,c in [('NXT','005930'),('KRX','005930_NX'),('NXT','005930_AL')]:self.assertIsNone(source(c,v,{}))
    self.assertEqual(source('005930','NXT',{'9081':'NXT'}),'005930')
 def test_nxt(self):
    def call(api,params):
        if api=='ka10099':
            return [dict(code=params['mrkt_tp'].zfill(2)+str(i).zfill(4),nxtEnable='Y' if i<7 else 'N') for i in range(10)]
        self.assertTrue(all(c.endswith('_NX') for c in params['stk_cd'].split('|')))
        return [dict(stk_cd=c,cur_prc='10',flu_rt='1',trde_qty=100,trde_prica=23) for c in params['stk_cd'].split('|')]
    x=records(call,'NXT','PRE');self.assertEqual(len(x['q']),14);self.assertEqual(x['excluded'],6)
 def test_mixed(self):
    with self.assertRaises(Stop):isolated(dict(ts=t(8,48).timestamp(),venue='NXT',part='PRE',q={}), 'NXT','MAIN',t(9,5))
    with self.assertRaises(Stop):isolated(dict(ts=t(16,5).timestamp(),venue='NXT',part='AFTER',q={}), 'KRX','AFTER',t(16,5))
 def test_forward(self):
    logs=[dict(date=str(i),rule='POWER_30',net=.025,stress=.0225,weight=.08,seconds=1800) for i in range(100,160) for j in range(2)]
    self.assertEqual(evaluate(logs,'159')['active'],'BASE_10')
    self.assertEqual(evaluate(logs,'160')['active'],'POWER_30')
    for r in logs[-40:]:r.update(net=-.03,stress=-.035,tag='loss')
    self.assertEqual(evaluate(logs,'160')['active'],'PAUSE')
 def test_hours(self):
    r=dict(group='전력',pct=1.2,price=30000,code='000010',volume_x=4,value_x=3,shift_pp=1)
    for h,m,n in [(8,13,8),(8,35,4),(8,40,0),(10,0,12),(19,10,8)]:
        stamp=t(h,m).timestamp();db=dict(log=[]);r.update(received=stamp)
        report={'_pool':[r]};x={'q':{r['code']:[30000,1.2,100,100,stamp]},'ts':stamp}
        evolve(report,x,db,'2026-12-23','NXT',phase(t(h,m),'NXT'))
        self.assertEqual(len(db['pending']),n)
        self.assertTrue(all(w['qty']==0 for w in report['watch']))
 def test_separate(self):
    with tempfile.TemporaryDirectory() as d,patch('scan.HOME',Path(d)):
        for venue in ('KRX','NXT'):
            x=dict(venue=venue,part='AFTER',ts=t(17,0).timestamp(),q={},meta={},invalid=0,duplicates=0)
            record(x,venue,'AFTER',t(17,0))
        self.assertEqual(len(list(Path(d).glob('*.json'))),2)
class Net(unittest.TestCase):
 def test_fit(self):
    rows=[]
    for i in range(200):
        good=i%2
        rows.append(dict(date=str(100+i//10),code=str(i),received=i,horizon=1800,seconds=1800,rule='BASE_30',stress=.005 if good else -.005,vector=[float(good),0,0,0,0,0]))
    self.assertEqual(fit(rows,'119'),{})
    net=fit(rows,'120')
    self.assertEqual(net['through'],'119')
    self.assertEqual(len(net['weights']),3)
    self.assertGreater(forward(net['weights'],[1,0,0,0,0,0])[-1][0],forward(net['weights'],[0]*6)[-1][0])
    self.assertEqual(fit(rows+[dict(rows[0],date='121',stress=1000)],'120'),net)
 def test_wait(self):
    self.assertEqual(neural_rank([],{},10),[])
