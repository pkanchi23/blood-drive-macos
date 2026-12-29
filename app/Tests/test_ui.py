"""Offscreen UI and worker-bridge checks on synthetic data only.

Run with python3 Tests/test_ui.py /path/to/relay-worker --samples 100 --output /path/to/results.json.
The startup test artificially stalls watcher registration. No screen capture,
Apple event, production preferences, login item or cloud account is used.
"""
import argparse, json, math, os, statistics, subprocess, tempfile, time, uuid
import concurrent.futures
from pathlib import Path
p=argparse.ArgumentParser()
p.add_argument('worker',type=Path)
p.add_argument('--samples',type=int,default=0)
p.add_argument('--output',type=Path)
p.add_argument('--debug',action='store_true')
p.add_argument('--spacing',type=float,default=0,help='Minimum seconds between cold test exits and launches.')
p.add_argument('--stress',type=int,default=0,help='Only the photo library test, this many times, four at once.')
args=p.parse_args()
root=Path(__file__).resolve().parents[1]
worker=args.worker.resolve()
assert worker.is_file() and b"BLOOD_DRIVE_TEST_GOOGLE" in worker.read_bytes(), "Use a -DTESTING worker."
with tempfile.TemporaryDirectory(prefix="DriveUiSmoke") as scratch:
    lab=Path(scratch).resolve()
    home=lab/'home'
    home.mkdir()
    env={**os.environ,'HOME':str(home),'BLOOD_DRIVE_TEST_WATCH_DELAY':'30','BLOOD_DRIVE_MENU_OUTPUT':str(lab/'warm.json')}
    for i in range(6):
        left=home/('Mac '+str(i))
        right=home/('Drive '+str(i))
        left.mkdir();right.mkdir()
        (left/'example.txt').write_text('test-'+str(i))
        def run(*items):
            q=subprocess.run([worker,'sync',*items],env=env,capture_output=True,check=True,text=True,timeout=60)
            return json.loads(q.stdout.splitlines()[-1])['data']
        item=run('link',left,right)
        assert run('run',item['id'])['count']==1
    sources=[root/s for s in ('Relay.swift','Coordinator.swift','Desktop.swift','Tests/Interface.swift','Tests/LibraryInterface.swift')]+sorted((root/'UI').glob('*.swift'))
    domain='app.relayfiles.ui-tests.'+str(uuid.uuid4())
    for source in sources:
        text=source.read_text()
        text=text.replace('FileManager.default.homeDirectoryForCurrentUser','URL(fileURLWithPath:ProcessInfo.processInfo.environment["HOME"]!)')
        text=text.replace('Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/relay-worker")','URL(fileURLWithPath:CommandLine.arguments[1])')
        if source.name=='Relay.swift':
            assert 'let prefs = UserDefaults.standard' in text
            text=text.replace('let prefs = UserDefaults.standard',f'let prefs = UserDefaults(suiteName:ProcessInfo.processInfo.environment["BLOOD_DRIVE_TEST_DEFAULTS"] ?? "{domain}")!')
        assert 'FileManager.default.homeDirectoryForCurrentUser' not in text
        assert 'Contents/MacOS/relay-worker' not in text
        (lab/source.name).write_text(text)
    binary=lab/'offscreen'
    try:
        subprocess.run(['swiftc','-swift-version','5','-target','arm64-apple-macos26.0','-DTESTING','-parse-as-library','-j','2',*(['-O','-whole-module-optimization'] if not args.debug else []),*sorted(lab.glob('*.swift')),'-o',binary],check=True)
        # The photo library gets a home of its own, with a pretend Google Drive.
        def photo_home(tag):
            second=lab/('library-home'+tag); drive=second/'Library/CloudStorage/GoogleDrive-a@example.com/My Drive/Relay/Mac'
            drive.mkdir(parents=True)
            stub=lab/'provider'
            stub.write_text('#!/bin/sh\nprintf "isUploaded = 1;\\nisUploading = 0;\\nisShared = 0;\\nisTrashed = 0;\\nisExcludedFromSync = 0;\\nhasUnresolvedConflicts = 0;\\n"\n')
            stub.chmod(0o755)
            library={**env,'HOME':str(second),'BLOOD_DRIVE_TEST_PROVIDER':str(stub),'BLOOD_DRIVE_TEST_QUIET':'0','BLOOD_DRIVE_TEST_PRESSURE':'1','BLOOD_DRIVE_TEST_FREE':str(10**12),'BLOOD_DRIVE_TEST_CAPTION':'A quiet lake.','BLOOD_DRIVE_TEST_DEFAULTS':domain+tag}
            def setup(*items):
                q=subprocess.run([worker,*items],env=library,capture_output=True,text=True,timeout=60)
                assert q.returncode==0,q.stdout
                return json.loads(q.stdout.splitlines()[-1])['data']
            space=second/'Agent Workspace'; setup('workspace','init',space)
            for left in (space,second/'Documents'):
                left.mkdir(exist_ok=True); right=drive/left.name; right.mkdir(); setup('sync','link',left,right)
            return library
        def app(mode,where): return subprocess.run([binary,worker,mode],env=where,capture_output=True,text=True,timeout=560)
        if args.stress:
            tags=['-'+str(i) for i in range(args.stress)]
            try:
                with concurrent.futures.ThreadPoolExecutor(4) as pool: results=list(pool.map(lambda tag:app('library',photo_home(tag)),tags))
            finally:
                for tag in tags: subprocess.run(['defaults','delete',domain+tag],capture_output=True)
            print(sum(r.returncode==0 for r in results),'of',len(results),'passed'); print(*{(r.stdout+r.stderr).strip()[-900:] for r in results if r.returncode} or {''},[r.returncode for r in results],sep='\n')
            raise SystemExit(any(r.returncode for r in results))
        with concurrent.futures.ThreadPoolExecutor() as pool:
            jobs={pool.submit(app,mode,where):mode for mode,where in [('library',photo_home('')),('ui',env)]}
            failures=[]
            for job in concurrent.futures.as_completed(jobs):
                done=job.result()
                print(done.stdout+done.stderr,end='',flush=True)
                if done.returncode: failures.append((jobs[job],done.returncode))
            assert not failures,failures
        summary={'real_provider':False,'pairs':6,'watcher_delay_s':30,'optimized':not args.debug,'samples':args.samples,'cold_measurement':'From application entry to layout with all six reports and a stalled watcher, offscreen, excluding process loader.','windows_visible':False,**json.loads((lab/'warm.json').read_text()),'cached_window_ms':[],'first_menu_ms':[],'process_to_exit_ms':[]}
        summary['spacing_s']=max(0,args.spacing)
        summary['host_load_one_minute']=[]
        phase_keys=['cached_window_ms','first_menu_ms','appkit_ms','setup_ms','window_layout_ms','reports_runloop_ms','final_layout_ms']
        for i in range(args.samples):
            if args.spacing>0:time.sleep(args.spacing)
            summary['host_load_one_minute'].append(round(os.getloadavg()[0],1))
            start=time.perf_counter()
            out=subprocess.run([binary,worker,'cold'],env=env,check=True,text=True,capture_output=True,timeout=40)
            end=time.perf_counter()
            phases=list(map(float,out.stdout.strip().splitlines()[-1].split()))
            assert len(phases)==len(phase_keys)
            for key,value in zip(phase_keys,phases):
                summary.setdefault(key,[]).append(value)
            summary['process_to_exit_ms'].append(round((end-start)*1000,3))
        for k,data in list(summary.items()):
            if k.endswith('_ms') and data:
                median=round(statistics.median(data),3)
                p95=sorted(data)[math.ceil(len(data)*.95)-1]
                summary[k+'_median']=median
                summary[k+'_p95']=p95
                print(k,round(median,3),'median',round(p95,3),'p95',len(data),'samples')
        if args.output:args.output.write_text(json.dumps(summary,indent=2)+'\n')
    finally:
        subprocess.run(['defaults','delete',domain],capture_output=True)
