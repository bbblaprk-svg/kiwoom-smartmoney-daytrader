import unittest,tempfile,urllib.error
from unittest.mock import patch
import monitor as m
class Recovery(unittest.TestCase):
    def setUp(self):
        d=tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        p=patch.object(m,'ROOT',m.Path(d.name))
        p.start()
        self.addCleanup(p.stop)
        self.a={'alerts':[]}
    def err(self,status,h={}):return urllib.error.HTTPError('https://api.github.com',status,'x',h,None)
    def test_auth(self):
        with patch.object(m,'publish',side_effect=[self.err(401),None]) as send:
            self.assertEqual(m.deliver({},self.a,100),'HTTP_401')
            self.assertEqual(m.deliver({},self.a,4000),'CHECK_AUTH_OR_TARGET')
            self.assertEqual(send.call_count,1)
            self.assertEqual(m.deliver({},self.a,4001,True),'OK')
    def test_retry(self):
        with patch.object(m,'publish',side_effect=[self.err(503),None]) as send:
            self.assertEqual(m.deliver({},self.a,100),'HTTP_503')
            self.assertEqual(m.deliver({},self.a,399),'WAIT_RETRY')
            self.assertEqual(m.deliver({},self.a,400),'OK')
            self.assertEqual(m.deliver({},self.a,411),'CURRENT')
            self.assertEqual(send.call_count,2)
    def test_limits(self):
        self.assertEqual(m.delay(self.err(429,{'Retry-After':'1200'}),0),1200)
        self.assertGreater(m.delay(self.err(403,{'X-RateLimit-Remaining':'0','X-RateLimit-Reset':'900'}),0),900)
        self.assertIsNone(m.delay(self.err(403),0))
    def test_local_first(self):
        with patch.object(m,'inspect_local',return_value=self.a),patch.object(m,'publish') as mock:
            self.assertEqual(m.run(),'LOCAL ONLY')
            mock.assert_not_called()
    def test_no_tty(self):
        with patch.object(m.sys.stdin,'isatty',return_value=False):
            self.assertRaises(ValueError,m.read_token)
    def test_no_echo_fallback(self):
        def bad(*args):m.warnings.warn('echo',m.getpass.GetPassWarning)
        with patch.object(m.sys.stdin,'isatty',return_value=True),patch.object(m.sys.stderr,'isatty',return_value=True),patch.object(m.getpass,'getpass',side_effect=bad):
            self.assertRaises(m.getpass.GetPassWarning,m.read_token)
    def test_bad_config(self):
        with patch.object(m,'inspect_local',return_value=self.a),patch.object(m,'publish',side_effect=ValueError()):
            self.assertEqual(m.run(dict(token='dummy')),'CHECK_TARGET')
            self.assertFalse((m.ROOT/'config.json').exists())
            self.assertNotIn('dummy',str(m.linkstate()))
    def test_alert(self):
        with patch.object(m,'publish') as send:
            m.deliver({},self.a,200)
            m.deliver({},dict(alerts=['LOW_DISK']),204)
            self.assertEqual(send.call_count,2)
