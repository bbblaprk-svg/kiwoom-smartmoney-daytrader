import unittest, tempfile, datetime, json
from unittest.mock import patch
import monitor as m
class Test(unittest.TestCase):
    def setUp(self):
        d=tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        p=patch.object(m,'SRC',m.Path(d.name))
        p.start()
        self.addCleanup(p.stop)
        self.t=datetime.datetime(2026,12,23,10,tzinfo=m.K)
        self.cfg=dict(rid=5,repo='my/project',num=1,iid=9,token='hidden')
        self.row=dict(venue='NXT',part='PRE',date='2026-12-23',rule='BASE_10',net=.002,seconds=720,code='SECRET')
        self.db=dict(day='2026-12-23',policy=dict(active='BASE_10',days=1),log=[self.row],pending={})
    def get(self,prev={}):return m.summary(self.t,prev,True,False)
    def test_score(self):
        self.db['log']+=[dict(self.row,venue='KRX'),dict(self.row,rule='NET_10'),dict(self.row,date='2026-12-22')]
        m.save(m.SRC/'NXT_PRE.json',self.db)
        a=self.get()
        self.assertNotIn('SECRET',json.dumps(a))
        b=a['results']['NXT_PRE']
        self.assertEqual((b['completed'],b['mean_pct'],b['per_hour_pct']),(1,.2,1))
    def test_missing(self):
        del self.row['net']
        a=m.score(self.db,self.db['day'],'NXT','PRE')
        self.assertEqual((a['missing'],a['mean_pct']),(1,None))
    def test_closed(self):
        self.t=self.t.replace(hour=23)
        self.assertFalse(self.get(self.get())['alerts'])
    def test_failure(self):
        self.assertIn('KRX_CHECK',self.get(self.get())['alerts'])
    def test_public(self):
        with patch.object(m,'api',return_value=dict(private=False)) as api:
            self.assertRaises(ValueError,m.publish,self.cfg,{})
            self.assertEqual(api.call_count,1)
    def test_issue(self):
        with patch.object(m,'api',side_effect=[dict(private=True,id=5,full_name='my/project'),dict(id=10)]) as api:
            self.assertRaises(ValueError,m.publish,self.cfg,{})
            self.assertEqual(api.call_count,2)
    def test_write(self):
        def fake(c,path='',body=None):
            if not path:return dict(private=True,id=5,full_name='my/project')
            self.assertEqual(path,'/issues/1')
            self.assertNotIn('hidden',str(body))
            return dict(id=9,state='open',body=body or m.LABEL)
        with patch.object(m,'api',side_effect=fake) as api:
            m.publish(self.cfg,self.get())
            self.assertEqual(api.call_count,3)
if __name__=='__main__':unittest.main()
