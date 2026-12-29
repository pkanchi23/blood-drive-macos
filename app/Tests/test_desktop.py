"""Exercise the actual worker, controller and event stream without opening any windows."""
import tempfile,subprocess,sys,os,shutil,json,zipfile
from pathlib import Path
base=Path(__file__).resolve().parents[1]
src=Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(prefix='RelayCheck') as d:
    temp=Path(d).resolve()
    subprocess.run(['ditto','-x','-k',src,temp],check=True)
    app=temp/'Blood Drive.app'
    worker=app/'Contents/MacOS/relay-worker'
    user=temp/'user'
    local=user/'Desktop';mirror=user/'Drive'
    local.mkdir(parents=True);mirror.mkdir()
    (local/'A.txt').write_text('start')
    (local/'node_modules').mkdir()
    (local/'node_modules'/'skip').write_text('no')
    (local/'Recovery Codes').mkdir()
    (local/'Recovery Codes'/'skip').write_text('no')
    env={**os.environ,'HOME':str(user)}
    job=subprocess.run([worker,'sync','link',local,mirror],env=env,capture_output=True,check=True,text=True)
    assert json.loads(job.stdout)['kind']=='result'
    for swift in ['Relay.swift','Coordinator.swift']:
        text=(base/swift).read_text().replace('FileManager.default.homeDirectoryForCurrentUser','URL(fileURLWithPath:ProcessInfo.processInfo.environment["HOME"]!)').replace('Bundle.main.resourceURL!','URL(fileURLWithPath:CommandLine.arguments[1])')
        text=text.replace('Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/relay-worker")','URL(fileURLWithPath:CommandLine.arguments[1])')
        text=text.replace('let prefs = UserDefaults.standard','let prefs = UserDefaults(suiteName:"app.relayfiles.test."+UUID().uuidString)!')
        (temp/swift).write_text(text)
    (temp/'Headless.swift').write_text(r"""
import SwiftUI
import AppKit
@main enum HeadlessTest {
    static func main()throws {
        let c=SyncCoordinator()
        func check(_ condition:Bool,_ message:String){
            if !condition { print("Failed",message,c.problems,c.progress);exit(1) }
        }
        func until(_ seconds:Double,_ condition:()->Bool){
            let stop=Date().addingTimeInterval(seconds)
            while Date()<stop && !condition() {RunLoop.main.run(until:Date().addingTimeInterval(0.15))}
            check(condition(),"Timeout")
        }
        c.load()
        until(25){!c.loading && c.pairs.count==1}
        let p=c.pairs[0]
        until(25){!c.busy && c.reports[p.id]?.count==1}
        let left=URL(fileURLWithPath:p.left)
        let right=URL(fileURLWithPath:p.right)
        check((try? String(contentsOf:right.appendingPathComponent("A.txt"),encoding:.utf8))=="start","Initial upload")
        check(c.timer?.isValid==true,"No rescan scheduled")
        check(c.timer?.timeInterval==0,"Unexpected polling timer")
        check(c.reports[p.id]?.elapsedMS != nil,"Missing duration")
        let idleTimer=c.timer
        c.changed([p.left+"/Codex/nightly.log",p.right+"/x/.relay-tmp-check.tmp"])
        check(c.timer===idleTimer,"Ignored events should leave the deadline alone")
        check((c.timer?.fireDate.timeIntervalSinceNow ?? 0)>3,"Unexpected early polling")
        print("Initial transfer, native report and filtering passed")
        try "edit from cloud".write(to:right.appendingPathComponent("A.txt"),atomically:true,encoding:.utf8)
        until(30){!c.busy && (try? String(contentsOf:left.appendingPathComponent("A.txt"),encoding:.utf8))=="edit from cloud"}
        check(c.reports[p.id]?.down==1,"Watch cloud changes")
        print("Drive-to-Mac event passed")
        c.togglePause()
        try "wait".write(to:left.appendingPathComponent("B.txt"),atomically:true,encoding:.utf8)
        RunLoop.main.run(until:Date().addingTimeInterval(3.0))
        check(!FileManager.default.fileExists(atPath:right.appendingPathComponent("B.txt").path),"Pause")
        c.togglePause()
        until(25){!c.busy && c.reports[p.id]?.count==2}
        print("Pause and resume passed")
        try "local edit".write(to:left.appendingPathComponent("C.txt"),atomically:true,encoding:.utf8)
        until(30){!c.busy && c.reports[p.id]?.count==3}
        check((try? String(contentsOf:right.appendingPathComponent("C.txt"),encoding:.utf8))=="local edit","Mac-to-Drive event")
        check(c.problems.isEmpty,"No worker errors")
        print("Mac-to-Drive event and controller test passed")
        let model=RelayModel()
        check(model.timer==nil,"Unscheduled backups must not poll")
        model.connected=true;model.paths=[p.left]
        model.setAuto(p.left,true)
        check(model.timer?.timeInterval==0 && (model.timer?.fireDate.timeIntervalSinceNow ?? 0)>890,"Expected a single 15-minute deadline")
        model.setAuto(p.left,false)
        check(model.timer==nil,"Disabled backup timer")
        print("Backup idle timer passed")
    }
}
""")
    subprocess.run(['swiftc','-j','2','-swift-version','5','-DTESTING','-parse-as-library',*sorted(temp.glob('*.swift')),'-o',temp/'controller'],check=True)
    subprocess.run([temp/'controller',worker],env=env,check=True,timeout=110)
