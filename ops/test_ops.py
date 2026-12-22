import unittest,tempfile,json,datetime as dt
from pathlib import Path
import install as m
class Tests(unittest.TestCase):
 def setUp(self):
    d=tempfile.TemporaryDirectory();self.addCleanup(d.cleanup)
    self.root=Path(d.name)
    m.APP=Path(__file__).resolve().parent
    m.CACHE=m.OUT=m.DATA=self.root
    self.now=dt.datetime(2026,12,22,19,tzinfo=m.KST)
    self.day=self.root/'20261222';self.day.mkdir()
    self.rules=m.current()
 def test_versions(self):
    new=dict(self.rules,version=2)
    self.assertEqual(m.promote(json.dumps(new)),'UPDATED')
    self.assertEqual(m.promote(json.dumps(new)),'CURRENT')
    for bad in (self.rules,dict(new,version=3,tick_seconds=-1),dict(new,cmd='run'),dict(new,version=True)):
        with self.assertRaises(ValueError):m.promote(json.dumps(bad))
    self.assertEqual(m.current(),new)
    self.assertEqual(m.read(m.CACHE/'previous.json'),self.rules)
 def test_file_age(self):
    for i,age in enumerate([2,200]):
        (self.day/f'prog_{i}.jsonl').write_text(json.dumps({'rt':(self.now-dt.timedelta(seconds=age)).isoformat()})+'\n{')
    d=m.inspect(self.root,self.now,self.rules)
    self.assertEqual(d['program'],dict(files=2,recent=1,unreadable=0,newest_sec=2,oldest_sec=200))
    self.assertEqual(d['investor']['files'],0)
 def test_invalid(self):
    (self.day/'prog_0.jsonl').symlink_to(self.root)
    (self.day/'prog_1.jsonl').write_text('bad\n')
    (self.day/'prog_2.jsonl').write_text('{"rt":"2026-12-22T21:00:00+09:00"}\n')
    self.assertEqual(m.inspect(self.root,self.now,self.rules)['program']['unreadable'],3)
 def test_no_source(self):
    m.DATA=self.root/'absent'
    self.assertEqual(m.check(),1)
 def test_tick(self):
    (self.day/'rt_0B.jsonl').write_text(json.dumps(dict(rt=self.now.isoformat(),type='0B',values={'x':1}))+'\n')
    self.assertEqual(m.inspect(self.root,self.now,self.rules)['tick']['recent'],1)
