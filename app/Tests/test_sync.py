"""Black-box tests of the release executable. Each test gets a disposable HOME."""
import os,sys,unittest,tempfile,zipfile,time,json,contextlib,io,shutil,subprocess,fcntl
from pathlib import Path
worker=Path(os.environ["RELAY_WORKER"]).resolve()
class TwoWay(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory(prefix="RelayTests")
        self.addCleanup(self.temp.cleanup)
        self.top=Path(self.temp.name).resolve()
        self.env={**os.environ,"HOME":str(self.top)}
        self.l=self.top/'Desktop';self.r=self.top/'Drive';self.l.mkdir();self.r.mkdir()
        self.p=self.command(['link',str(self.l),str(self.r)])
        self.store=self.top/'Library/Application Support/RelayBackups'
        self.config=self.store/'Pairs'/self.p["id"]
        self.tick=0
    def command(self,args):
        proc=subprocess.run([worker,"sync",*args],env=self.env,capture_output=True,text=True,timeout=30)
        if not proc.stdout or proc.returncode<0: self.fail((proc.returncode,proc.stderr[-500:]))
        msg=json.loads(proc.stdout.splitlines()[-1])
        if proc.returncode:
            self.assertEqual(msg["kind"],"error")
            raise ValueError(msg["text"])
        self.assertEqual(msg["kind"],"result")
        return msg["data"]
    def link(self,*args):
        return self.command(["link",*args])
    def pairs(self):
        return self.command(["list"])
    def put(self,side,name,value):
        f=side/name
        f.parent.mkdir(exist_ok=True,parents=True);f.write_text(value);return f
    def runpair(self,action='run',want=None):
        if self.tick:
            p=self.config/"index.json"; data=json.loads(p.read_text())
            for missing in data['pending'].values(): missing['since']-=self.tick
            p.write_text(json.dumps(data))
            self.tick=0
        return self.command([action,self.p["id"]]+([want] if want else []))
    def test_both_directions(self):
        self.put(self.l,'Docs/abc.txt','mac')
        self.put(self.r,'Docs/€ 🏎.txt','remote')
        res=self.runpair('preview');self.assertEqual(res['files'],2)
        self.assertFalse((self.l/'Docs/€ 🏎.txt').exists())
        v=self.runpair();self.assertEqual((v['up'],v['down'],v['errors']),(1,1,0),v)
        self.assertEqual((self.l/'Docs/€ 🏎.txt').read_text(),'remote')
        self.assertEqual((self.r/'Docs/abc.txt').read_text(),'mac')
        self.assertEqual(self.runpair()['same'],2)
        self.assertEqual(self.runpair()['same'],2)
        self.put(self.r,'Docs/abc.txt','web')
        self.put(self.l,'Docs/€ 🏎.txt','second')
        v=self.runpair();self.assertEqual(v['errors'],0,v)
        self.assertEqual((self.l/'Docs/abc.txt').read_text(),'web')
        self.assertEqual((self.r/'Docs/€ 🏎.txt').read_text(),'second')
        self.assertEqual({p.read_text() for p in Path(v['recovery']).rglob('*.txt')},{'mac','remote'})
    def test_dev_secrets_placeholders(self):
        for a in ['work/.git/x','work/src.py','Other/build/a','junk/node_modules/a','hw/package.json','hw/file.txt','Recovery Codes/x','Browser-migration-backup/old','private.pem','file/.env','GitHub/sample','m/file.js','example.auth-token.txt','a/backup Codes.txt','My Library.photoslibrary/data','foo.tvlibrary/a','.DS_Store','Photos/Photo.jpg.download','Code/test','docs/notes.md','a/.env.test','key.key','Passwords.txt','hidden/.secret','doc/.gitignore','doc/ignore/skip.txt','Codex/outputs/hello','a/.ssh/key','temp.zip']:
            self.put(self.l,a,'ignored')
        self.put(self.l,'docs/notes.md','refresh_token: "exampletesttoken928251021"')
        self.put(self.l,'doc/.gitignore','ignore/\n')
        self.put(self.l,'.relayignore','private/\n')
        self.put(self.l,'Photos/Photo.jpg','kept')
        self.put(self.r,'private/remote','stay')
        self.put(self.r,'doc/ignore/remote.txt','stay')
        self.put(self.r,'work/important.txt','stay')
        self.put(self.r,'hw/readme.md','stay')
        with zipfile.ZipFile(self.l/'test.zip','w') as z:z.writestr('project/package.json','{}')
        with zipfile.ZipFile(self.l/'open.key','w') as z:z.writestr('Index/Document.iwa','presentation')
        v=self.runpair()
        self.assertEqual(v['up'],2,v)
        self.assertEqual(v['down'],0,v)
        self.assertFalse((self.r/'test.zip').exists())
        self.assertEqual((self.r/'Photos/Photo.jpg').read_text(),'kept')
        self.assertTrue((self.r/'open.key').exists())
    def test_conflict(self):
        self.put(self.l,'Memo.txt','v1');self.runpair()
        self.put(self.l,'Memo.txt','v2')
        self.put(self.r,'Memo.txt','v3')
        v=self.runpair()
        self.assertEqual(v['conflicts'],1,v)
        for p in (self.l,self.r):
            self.assertEqual({f.read_text() for f in p.glob('*.txt')},{'v2','v3'})
        self.assertEqual(self.runpair()['same'],2)
    def test_initial_nonempty(self):
        self.put(self.l,'new.txt','l');self.put(self.r,'new.txt','r')
        self.test_conflict_initial()
    def test_conflict_initial(self):
        if not (self.l/'new.txt').exists():
            self.put(self.l,'new.txt','l');self.put(self.r,'new.txt','r')
        self.assertEqual(self.runpair()['conflicts'],1)
        self.assertEqual(self.runpair()['conflicts'],0)
    def test_deletes(self):
        self.put(self.l,'a','first');self.put(self.r,'b','second')
        self.runpair()
        (self.l/'a').unlink();(self.r/'b').unlink()
        report=self.runpair();self.assertEqual(report['waiting'],2,report)
        self.tick+=300-3;self.assertEqual(self.runpair()['removed'],0)
        self.tick+=6;report=self.runpair();self.assertEqual(report['removed'],2,report)
        self.assertFalse((self.r/'a').exists());self.assertFalse((self.l/'b').exists())
        self.assertEqual({p.read_text() for p in Path(report['recovery']).rglob('*') if p.is_file()},{'first','second'})
        self.assertEqual(self.runpair()['count'],0)
    def test_bulk_guard_and_recovery(self):
        for i in range(12):self.put(self.l,str(i),'x'+str(i))
        self.runpair()
        for f in self.l.iterdir():f.unlink()
        v=self.runpair()
        self.tick+=300+100
        self.assertTrue(self.runpair()['review']);self.assertEqual(len(list(self.r.iterdir())),12)
        with self.assertRaises(ValueError):self.runpair('approve','stale')
        self.assertEqual(self.runpair('recover',v['batch'])['down'],12)
        for f in self.r.iterdir():f.unlink()
        r=self.runpair()
        self.assertEqual(self.runpair('approve',r['batch'])['removed'],12)
        self.assertEqual(len(list(self.l.iterdir())),0)
    def test_delete_vs_update(self):
        self.put(self.l,'a','val');self.runpair()
        (self.l/'a').unlink();self.put(self.r,'a','new')
        self.assertEqual(self.runpair()['down'],1)
        self.assertEqual((self.l/'a').read_text(),'new')
    def test_rule_change_keeps_old(self):
        self.put(self.l,'a','hello');self.runpair()
        self.put(self.l,'.relayignore','a\n')
        (self.l/'a').unlink()
        self.assertEqual(self.runpair()['waiting'],0)
        self.assertTrue((self.r/'a').exists())
        self.assertFalse((self.l/'a').exists())
    def test_symbolic_link(self):
        self.put(self.l,'foo','one');self.runpair()
        (self.l/'foo').unlink()
        (self.l/'foo').symlink_to(self.top/'secret')
        self.put(self.top,'secret','do not touch')
        self.put(self.r,'foo','edit')
        self.runpair()
        self.assertEqual((self.top/'secret').read_text(),'do not touch')
        self.assertTrue((self.l/'foo').is_symlink())
        (self.l/'folder').symlink_to(self.top)
        self.put(self.r,'folder/new.txt','ignore')
        self.runpair();self.assertFalse((self.top/'new.txt').exists())
    def test_missing_root(self):
        self.put(self.l,'a','val');self.runpair();self.r.rename(self.top/'other')
        with self.assertRaises(ValueError):self.runpair()
        self.r.mkdir()
        with self.assertRaises(ValueError):self.runpair()
        self.assertTrue((self.l/'a').exists())

    def test_interruption_retry(self):
        for i in range(7):self.put(self.l,str(i),'abc')
        # Force the destination to refuse an entry while continuing other paths.
        (self.r/'3').mkdir()
        with self.assertRaises(ValueError):self.runpair()
        (self.r/'3').rmdir()
        out=self.runpair()
        self.assertEqual((out["up"],out["errors"]),(7,0))
    def test_staging_race(self):
        f=self.l/'test.dat'
        with f.open("wb") as w:w.truncate(48*1024*1024)
        proc=subprocess.Popen([worker,'sync','run',self.p['id']],env=self.env,stdout=subprocess.PIPE,stderr=subprocess.PIPE)
        try:
            end=time.monotonic()+10
            while proc.poll() is None and time.monotonic()<end:
                if any(self.r.glob('.relay-tmp-*')):
                    with (self.r/f.name).open("xb") as stream:stream.write(b"other")
                    break
                time.sleep(0.0005)
            stdout,stderr=proc.communicate(timeout=15)
            msg=json.loads(stdout.splitlines()[-1])
            self.assertEqual(msg['data']['errors'],1,msg)
            self.assertEqual((self.r/f.name).read_bytes(),b'other')
            self.assertEqual(self.runpair()['conflicts'],1)
        finally:
            if proc.poll() is None:proc.kill();proc.wait()
    def test_same_timestamp(self):
        f=self.put(self.l,'a','first');self.runpair()
        n=f.stat().st_mtime_ns;f.write_text('other');os.utime(f,ns=(n,n))
        self.assertEqual(self.runpair()['up'],1)
        self.assertEqual((self.r/'a').read_text(),'other')
    def test_rename(self):
        f=self.put(self.r,'a','hello');self.runpair()
        f.rename(self.r/'b')
        v=self.runpair();self.assertEqual(v['down'],1);self.assertEqual(v['waiting'],1)
        self.tick+=300+20;self.runpair()
        self.assertFalse((self.l/'a').exists())
        self.assertEqual((self.l/'b').read_text(),'hello')
    def test_nested(self):
        with self.assertRaises(ValueError):self.link(self.l,self.l)
        (self.r/'nested').mkdir()
        with self.assertRaises(ValueError):self.link(self.l,self.r/'nested')
        path=self.l/'sub';path.mkdir()
        with self.assertRaises(ValueError):self.link(path,self.r)
    def test_pause_and_unlink(self):
        tag=self.p['id']
        self.assertEqual(len(self.pairs()),1)
        self.command(['pause',tag])
        with self.assertRaises(ValueError):self.command(['run',tag])
        self.command(['resume',tag])
        self.put(self.l,'foo','hi')
        with contextlib.redirect_stdout(io.StringIO()):self.command(['run',tag])
        self.command(['unlink',tag])
        self.assertEqual(len(self.pairs()),0)
        self.assertEqual((self.r/'foo').read_text(),'hi')
    def test_blood_artifacts(self):
        for n in ["MyApp/main.blood","MyApp/package.blood","MyApp/asset.png","alpha.BLOOD","Sample/workspace.blood","Sample/app.pdf"]:
            self.put(self.l,n,"private code")
        self.put(self.l,"keep.txt","note")
        v=self.runpair()
        self.assertEqual((v["up"],v["count"]),(1,1))
        self.assertEqual(list(self.r.iterdir()),[self.r/'keep.txt'])
    def test_exact_ignore_reuse_preserves_ancestor_decisions(self):
        # In Swift a leading combining mark can join a preceding slash into
        # one grapheme. Keep the original rule traversal for such names.
        self.put(self.l, '.relayignore', '*.txt\n')
        self.put(self.l, 'A/.relayignore', '!*.txt\n')
        for name in ['A/Plain/file.txt', 'A/東京/file.txt', 'A/\u0301x/file.txt']:
            self.put(self.l, name, 'local')
        self.put(self.r, 'A/Remote/peer.txt', 'peer')
        self.put(self.r, 'Outside/still-private.txt', 'peer')
        result = self.runpair('preview')
        self.assertEqual(result['issues'], [])
        self.assertEqual(result['rows'], [['A/Plain/file.txt', 'up'], ['A/Remote/peer.txt', 'down'],
                                         ['A/東京/file.txt', 'up']])

    def test_peer_ignored(self):
        self.put(self.l,".relayignore","/Private/\n*.scratch\n!ok.scratch\npath/**/draft-?.txt\n")
        for n in ["Private/file.txt","skip.scratch","ok.scratch","path/inner/again/draft-a.txt","folder/Private/file.txt"]:
            self.put(self.r,n,"local")
        v=self.runpair()
        self.assertEqual(v["down"],2,v)
        self.assertTrue((self.l/"ok.scratch").exists())
        self.assertTrue((self.l/"folder/Private/file.txt").exists())
    def test_cross_chunk_secret(self):
        self.put(self.l,"sample.txt","a"*(1024*1024-6)+" password: only-a-placeholder")
        v=self.runpair()
        self.assertEqual(v["up"],0)
        self.assertEqual(v["skips"][0][1],"Possible credential")
    def test_locked_pair(self):
        with (self.config/"pair.lock").open('a') as lock:
            fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
            with self.assertRaises(ValueError): self.runpair()
        self.assertEqual(self.runpair()["errors"],0)
    def test_incomplete_scan_stops_removals(self):
        self.put(self.l,"memo","one");self.runpair()
        (self.l/"memo").unlink()
        self.assertEqual(self.runpair()["waiting"],1)
        (self.l/".relayignore").symlink_to(self.r/"memo")
        self.tick=600
        with self.assertRaises(ValueError):self.runpair()
        self.assertEqual((self.r/"memo").read_text(),"one")
    def test_index_corruption_rejected(self):
        self.put(self.l,"x","y");self.runpair()
        index=self.config/"index.json"
        index.write_text("{")
        (self.r/"x").unlink()
        with self.assertRaises(ValueError):self.runpair()
        self.assertTrue((self.l/"x").is_file())
    def test_preview_no_state_change(self):
        self.put(self.l,'saved','one');self.runpair()
        self.put(self.r,'saved','new');self.put(self.r,'second','two')
        snapshots={p:p.read_bytes() for p in self.config.glob("*.json")}
        v=self.runpair("peek")
        self.assertEqual(v["rows"],[["saved","down"],["second","down"]])
        self.assertEqual((self.l/"saved").read_text(),"one")
        self.assertFalse((self.l/"second").exists())
        self.assertEqual(snapshots,{p:p.read_bytes() for p in self.config.glob("*.json")})
    def test_stale_review(self):
        for i in range(9):self.put(self.r,str(i),"content")
        self.runpair()
        for f in self.l.iterdir():f.unlink()
        report=self.runpair()
        self.put(self.r,"1","edited")
        with self.assertRaises(ValueError):self.runpair("approve",report["batch"])
        self.assertEqual(len(list(self.r.iterdir())),9)
    def test_project_profile(self):
        l=self.top/"Working";r=self.top/"Other"
        l.mkdir();r.mkdir()
        profile=self.command(["link",l,r,"project"])
        self.put(l,"main.blood","code");self.put(l,".env","secret");self.put(l,".env.example","sample")
        self.command(["run",profile["id"]])
        self.assertTrue((r/"main.blood").exists())
        self.assertTrue((r/".env.example").exists())
        self.assertFalse((r/".env").exists())
    def test_changed_file_survives_old_removal(self):
        self.put(self.l,"file","a");self.runpair()
        (self.r/"file").unlink()
        self.assertEqual(self.runpair()["waiting"],1)
        self.put(self.l,"file","b")
        self.tick=350
        self.assertEqual(self.runpair()["up"],1)
        self.assertEqual((self.r/"file").read_text(),"b")
    def test_malformed_tag(self):
        with self.assertRaises(ValueError):self.command(["run","../no"])
    def test_mode_failure_guard(self):
        with self.assertRaises(ValueError):self.command(["nonesuch",self.p["id"]])
        self.assertTrue((self.config/"pair.json").is_file())

    def test_archive_private_components_in_both_directions(self):
        for n,member in enumerate(["Notes/.env","folder/.eNv","nested/.env.local",r"data\.ENV",
                                    "nested/service-account-local.json","client_secret_sample.json",
                                    "workspace.blood","sample/main.blood","_meta/secrets.txt","keys/cert.pem"]):
            with zipfile.ZipFile((self.l if n%2 else self.r)/f"pack{n}.zip","w") as z:
                z.writestr(member,"Inert private test data")
        with zipfile.ZipFile(self.l/"notes.zip","w") as z:
            z.writestr("folder/invoice.pdf","a note")
        with zipfile.ZipFile(self.r/"slide.key","w") as z:
            z.writestr("Index/Document.iwa","presentation")
            z.writestr("Data/.env","Inert test data")
        v=self.runpair("peek")
        self.assertEqual(v["rows"],[["notes.zip","up"]],v)
        self.assertEqual(v["skipped"],11)
        for mode in ["run","run","verify"]:
            v=self.runpair(mode)
            self.assertEqual((v["count"],v["skipped"],v["errors"]),(1,11,0))
        self.assertTrue((self.r/"notes.zip").exists())
        self.assertFalse((self.l/"slide.key").exists())
        self.assertEqual(sum(len(list(folder.glob("pack*.zip"))) for folder in (self.l,self.r)),10)
    def test_recheck_exclusion_when_archive_changes(self):
        f=self.l/"docs.zip"
        with zipfile.ZipFile(f,"w") as z:z.writestr(".env","sample")
        self.assertEqual(self.runpair()["skipped"],1)
        with zipfile.ZipFile(f,"w") as z:z.writestr("ok.txt","eligible")
        self.assertEqual(self.runpair()["up"],1)
        with zipfile.ZipFile(f,"w") as z:z.writestr(".env","other sample")
        for mode in ["run","verify"]:
            v=self.runpair(mode)
            self.assertEqual((v["up"],v["down"],v["removed"],v["waiting"]),(0,0,0,0))
        with zipfile.ZipFile(self.r/f.name) as z:self.assertEqual(z.namelist(),["ok.txt"])
    def test_overlap_in_stored_pair(self):
        inner=self.l/"child";inner.mkdir()
        invalid={**self.p,"right":str(inner),"roots":[self.l.stat().st_ino,inner.stat().st_ino]}
        (self.config/"pair.json").write_text(json.dumps(invalid))
        self.put(self.l,"file.txt","private")
        with self.assertRaises(ValueError):self.runpair()
        self.assertEqual(list(inner.iterdir()),[])
    def test_conflict_filename_in_use(self):
        from hashlib import sha256
        self.put(self.l,"memo.txt","initial")
        self.runpair()
        self.put(self.l,"memo.txt","my edit");self.put(self.r,"memo.txt","peer edit")
        suffix=sha256(b"peer edit").hexdigest()[:10]
        alt="memo (Drive conflict "+suffix+").txt"
        self.put(self.l,alt,"existing")
        result=self.runpair()
        self.assertGreater(result["errors"],0)
        self.assertEqual((self.l/"memo.txt").read_text(),"my edit")
        self.assertEqual((self.r/"memo.txt").read_text(),"peer edit")
        self.assertEqual((self.l/alt).read_text(),"existing")
    def test_unsafe_saved_file_record(self):
        self.put(self.l,"item","kept");self.runpair()
        p=self.config/"index.json";ix=json.loads(p.read_bytes())
        ix["items"]["item"]["name"]="../unexpected"
        p.write_text(json.dumps(ix))
        (self.r/"item").unlink()
        with self.assertRaises(ValueError):self.runpair()
        self.assertEqual((self.l/"item").read_text(),"kept")

if __name__=="__main__":unittest.main()
