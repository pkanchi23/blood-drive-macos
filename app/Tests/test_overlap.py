"""Change a pending import while the first entry is being published.
Requires a testing worker. Uses a disposable home and real FSEvents.
"""
from pathlib import Path
import json,os,subprocess,sys,tempfile,shutil,hashlib
from test_schedule_burst import instrument

harness=r"""
import AppKit
import Combine
import Foundation
func name(_ path: String) -> String { (path as NSString).lastPathComponent }
struct FakePrefs {
    func bool(forKey: String) -> Bool { false }
    func set(_ value: Any?, forKey: String) {}
    func data(forKey: String) -> Data? { nil }
    func removeObject(forKey: String) {}
}
let prefs = FakePrefs()
func elapsed() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
final class Trace {
    var starts=[Double](), batches=[Double]()
    var losses=0
}
let trace=Trace()

@main enum Overlap {
    static func main() throws {
        let c=SyncCoordinator()
        let id=CommandLine.arguments[2]
        let output=URL(fileURLWithPath:CommandLine.arguments[3])
        let left=RelayPaths.home.appendingPathComponent("Source")
        let right=RelayPaths.home.appendingPathComponent("Target")
        let names=(0..<256).map { String(format:"%04d.txt",$0) }
        let first=right.appendingPathComponent(names[0])
        let last=names.last!
        let old=Data(repeating:97,count:2048)
        let importing=Data(repeating:98,count:2048)
        let latest=Data(repeating:99,count:2048)
        func wait(_ limit:Double,_ ready:()->Bool) throws {
            let until=elapsed()+limit
            while !ready() {
                guard elapsed()<until else { throw UserProblem("Automatic comparison timed out.") }
                RunLoop.main.run(until:Date().addingTimeInterval(0.02))
            }
        }
        c.load()
        try wait(100) { c.watcherHealthy && !c.hasError && !c.busy && c.reports[id]?.count==names.count }
        trace.starts.removeAll()
        trace.batches.removeAll()
        var transient=false
        var unexpected=false
        var staleWrites=0
        let observer=c.$reports.sink { rows in
            guard let report=rows[id] else {return}
            if report.errors>0 {
                if report.errors==1 && report.issues.count==1 && report.issues[0].first==last &&
                    report.issues[0].last?.lowercased().contains("changed")==true {
                    transient=true
                } else { unexpected=true }
            }
            if report.waiting>0 || report.conflicts>0 || report.down>0 {unexpected=true}
            if (try? Data(contentsOf:right.appendingPathComponent(last)))==importing {staleWrites+=1}
        }
        defer {observer.cancel()}
        for n in names {try importing.write(to:left.appendingPathComponent(n),options:.atomic)}
        try wait(120) { (try? Data(contentsOf:first))==importing }
        let start=elapsed()
        guard c.busy, try Data(contentsOf:right.appendingPathComponent(last))==old else {
            throw UserProblem("Did not overlap the worker.")
        }
        try latest.write(to:left.appendingPathComponent(last),options:.atomic)
        // No manual comparison. The next pass must come from the watcher or a
        // bounded retry, and no later result can erase an observed conflict.
        try wait(150) {
            !c.busy && !c.hasError && (try? Data(contentsOf:right.appendingPathComponent(last)))==latest
        }
        guard !unexpected && transient && staleWrites==0 && trace.losses==0 &&
              c.watcherHealthy && trace.starts.count>=2 else {
            throw UserProblem("Expected one deferred file and a clean automatic retry.")
        }
        let result:[String:Any]=["files":names.count,"transientChangeDetected":transient,
            "comparisons":trace.starts.count,"events":trace.batches.count,"lostEvents":trace.losses,
            "recoverySeconds":elapsed()-start,"staleCopiesInReports":staleWrites,
            "watcherHealthy":c.watcherHealthy,"provider":"none","manualRechecks":0]
        try JSONSerialization.data(withJSONObject:result).write(to:output,options:.atomic)
        c.setQuitting(true)
    }
}
"""
def run(worker,output):
    if b"BLOOD_DRIVE_TEST_PROVIDER" not in worker.read_bytes():
        raise ValueError("Use the isolated -DTESTING worker.")
    with tempfile.TemporaryDirectory(prefix='BDOverlap') as tmp:
        root=Path(tmp).resolve()
        home=root/'user'
        home.mkdir()
        exe=root/'test-worker'
        shutil.copy2(worker,exe)
        (root/'Coordinator.swift').write_text(instrument())
        (root/'Harness.swift').write_text(harness)
        ctl=root/'controller'
        subprocess.run(['swiftc','-swift-version','5','-DTESTING','-parse-as-library',root/'Coordinator.swift',root/'Harness.swift','-o',ctl],check=True)
        env={k:v for k,v in os.environ.items() if not k.startswith('BLOOD_DRIVE_')}
        env["HOME"]=str(home)
        left=home/'Source'
        right=home/'Target'
        for side in (left,right):
            side.mkdir()
            for n in range(256):(side/f'{n:04d}.txt').write_bytes(b'a'*2048)
        pair=json.loads(subprocess.run([exe,'sync','link',left,right],check=True,capture_output=True,env=env).stdout)['data']
        assert pair['left']==str(left) and pair['right']==str(right)
        f=root/'result.json'
        subprocess.run([ctl,exe,pair['id'],f],env=env,check=True,timeout=460)
        index=json.loads((home/'Library/Application Support/RelayBackups/Pairs'/pair['id']/'index.json').read_bytes())
        assert len(index['items'])==256 and not index.get('pending') and not index.get('unresolved')
        assert all(len(list(p.iterdir()))==256 for p in (left,right))
        for n in range(256):
            name=f'{n:04d}.txt'
            expected=(b'b' if n!=255 else b'c')*2048
            assert (left/name).read_bytes()==(right/name).read_bytes()==expected
            assert index['items'][name]['sha']==hashlib.sha256(expected).hexdigest()
        values=json.loads(f.read_bytes())
        values.update(state='passed',allBytesAndHashesVerified=True)
        output.write_text(json.dumps(values,indent=2,sort_keys=True)+'\n')
        print(output.read_text())
if __name__=="__main__":
    run(Path(sys.argv[1]).resolve(),Path(sys.argv[2]).resolve())
