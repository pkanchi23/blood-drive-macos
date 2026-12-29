"""Exercise direct backup through the shipped transport pointed at a local alias."""
from pathlib import Path
import tempfile,sys,json,unittest,shutil,os,subprocess,hashlib,time
worker=Path(os.environ["RELAY_WORKER"]).resolve()
class Backup(unittest.TestCase):
    def setUp(self):
        t=tempfile.TemporaryDirectory(prefix="RelayBackup")
        self.addCleanup(t.cleanup)
        self.top=Path(t.name).resolve()
        self.home=self.top/"Mac";self.root=self.home/"proj"
        self.dst=self.top/"Destination"
        self.root.mkdir(parents=True);self.dst.mkdir()
        self.state=self.home/"Library/Application Support/RelayBackups"
        self.state.mkdir(parents=True)
        self.env={**os.environ,"HOME":str(self.home)}
        (self.state/"account.json").write_text('{"id":"localtest"}')
        (self.state/"google.conf").write_text("[relay]\ntype = alias\nremote = "+str(self.dst)+"\n")
        suffix=hashlib.sha256(str(self.root).encode()).hexdigest()[:10]
        self.current=self.dst/"Relay Backups"/("proj • "+suffix)/"Current"
        self.manifest=self.state/("localtest-"+suffix+".json")
    def put(self,path,s="example"):
        p=self.root/path;p.parent.mkdir(parents=True,exist_ok=True);p.write_text(s);return p
    def go(self,mode="backup",*args,fail=False):
        p=subprocess.run([worker,'backup',mode,self.root,*args],env=self.env,capture_output=True,text=True,timeout=60)
        self.assertEqual(p.returncode,int(fail),(p.stdout[-650:],p.stderr[-350:]))
        self.events=[json.loads(line) for line in p.stdout.splitlines()]
        if fail:self.assertEqual(self.events[-1]['kind'],'error')
        return self.events[-1]
    def test_filters(self):
        for k in ['.git/config','node_modules/abc','ui/.next/foo','dist/prod','target/bin','foo.pem','.env.local','private/item','tmp.bin','src/ignore.log','src/skip.ts','.ssh/config','venv/python','data.nosync/foo']:self.put(k)
        self.put('.gitignore','private/\n*.bin\n')
        self.put('src/.gitignore','!ok.bin\n')
        self.put('src/.relayignore','skip.ts\n')
        for k in ['package.json','.env.example','package-lock.json','src/app.ts','src/ok.bin','main.blood']:self.put(k)
        (self.root/'link').symlink_to(self.root/'.env.local')
        result=self.go('preview')
        self.assertEqual(result["included"],9,result)
        self.assertEqual(list(self.dst.iterdir()),[])
        self.go()
        got={str(x.relative_to(self.current)) for x in self.current.rglob('*') if x.is_file()}
        self.assertEqual(got,{'.gitignore','src/.gitignore','src/.relayignore','package.json','.env.example','package-lock.json','src/app.ts','src/ok.bin','main.blood'})
    def test_versions_and_audit(self):
        self.put('README','one');self.put('src/é- ⭐️.txt','hi');self.put('abc','')
        self.go()
        self.assertIn('No local changes',self.go()['text'])
        self.put('README','two');(self.root/'abc').unlink()
        self.go()
        self.assertEqual((self.current/'README').read_text(),'two')
        self.assertTrue((self.current/'abc').exists())
        self.assertEqual(next((self.current.parent/'Versions').rglob('README')).read_text(),'one')
        self.go('audit')
        (self.current/'README').write_text('bad')
        self.go('audit',fail=True)
        self.go()
        self.assertEqual((self.current/'README').read_text(),'two')
    def test_restore(self):
        self.put('nested/one','v1');self.go();self.put('nested/one','v2')
        dst=Path(self.go('restore',self.home)['path'])
        self.assertEqual((dst/'nested/one').read_text(),'v1')
        self.assertEqual((self.root/'nested/one').read_text(),'v2')
        self.go("restore",self.root,fail=True)
    def slow_copy(self,interrupt):
        source=self.put('movie.txt','a'*4*1024*1024)
        p=subprocess.Popen([worker,"backup","backup",self.root,"--quiet"],env=self.env,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
        try:
            for line in p.stdout:
                if "Copying changes" in line:
                    time.sleep(0.25)
                    if interrupt:p.terminate()
                    else:source.write_text("updated")
                    break
            o,e=p.communicate(timeout=25)
            self.assertNotEqual(p.returncode,0,(o,e))
            if not interrupt:self.assertIn("folder changed",o)
            if self.manifest.exists():self.assertFalse(json.loads(self.manifest.read_text()).get("files"))
        finally:
            if p.poll() is None:p.kill();p.wait()
        self.go()
        self.assertFalse(list(self.state.glob("stage-*")))
        self.assertEqual(source.read_bytes(),(self.current/source.name).read_bytes())
    def test_interruption(self):self.slow_copy(True)
    def test_mid_transfer_edit(self):self.slow_copy(False)
    def test_unsafe(self):
        self.put("foo")
        (self.root/'.gitignore').symlink_to('foo')
        self.go("backup",fail=True)
        self.assertFalse(self.current.exists())
    def test_many(self):
        for i in range(120):self.put(f'src/{i}.txt',str(i))
        self.go()
        self.assertEqual(len(list(self.current.rglob('*.txt'))),120)
    def test_missing_credentials_preview_only(self):
        self.put("hello.txt")
        (self.state/"google.conf").unlink()
        self.assertEqual(self.go("preview")["pending"],1)
        self.go("backup",fail=True)
        self.assertEqual(list(self.dst.iterdir()),[])
if __name__=="__main__":unittest.main()
