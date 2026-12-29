"""Exercise Coordinator.swift without an app, provider or access to real user preferences.
Run with python3 Tests/test_schedule.py. The fake worker only reads the generated fixtures.
"""
import json
import os
import subprocess
import tempfile
from pathlib import Path

root = Path(__file__).resolve().parents[1]
source = (root/'Coordinator.swift').read_text()
source = source.replace('FileManager.default.homeDirectoryForCurrentUser',
                        'URL(fileURLWithPath:ProcessInfo.processInfo.environment["HOME"]!)')
source = source.replace('Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/relay-worker")',
                        'URL(fileURLWithPath:CommandLine.arguments[1])')
assert 'Contents/MacOS/relay-worker' not in source

worker = r"""#!/bin/sh
set -eu
[ "$1" = sync ]
printf '%s\n' "$*" >> "$HOME/invocations"
reply="$HOME/$3"
if [ "$2" = receipts ]; then
  while [ -f "$HOME/block-receipt" ]; do /bin/sleep 0.05; done
  reply="$HOME/$3-uploaded"
elif [ "$2" = review ]; then
  reply="$HOME/$3-held"
elif [ "$2" = run ] && [ -e "$HOME/delay-$3" ]; then
  while [ -f "$HOME/delay-$3" ]; do /bin/sleep 0.05; done
fi
/bin/cat "$reply"
"""

harness = r"""
import AppKit
import CoreServices
func name(_ path: String) -> String { (path as NSString).lastPathComponent }
struct FakePrefs {
    func bool(forKey: String) -> Bool { false }
    func set(_ value: Any?, forKey: String) {}
    func data(forKey: String) -> Data? { nil }
    func removeObject(forKey: String) {}
}
let prefs = FakePrefs()
@main enum TestSchedule {
    static func main() throws {
        let c = SyncCoordinator()
        let fail = ProcessInfo.processInfo.environment["BLOOD_DRIVE_TEST_WATCH_FAIL"] != nil
        let calls = RelayPaths.home.appendingPathComponent("invocations")
        func lines()->[String] {
            (try? String(contentsOf:calls,encoding:.utf8).split(separator:"\n").map(String.init)) ?? []
        }
        func check(_ condition:Bool,_ message:String) {
            if !condition {
                print("Failed:",message,c.problems,c.receiptProblems,c.progress,c.shortStatus,lines())
                exit(1)
            }
        }
        func until(_ seconds:Double=20,_ condition:()->Bool) {
            let stop=Date().addingTimeInterval(seconds)
            while Date()<stop && !condition() {
                RunLoop.main.run(until:Date().addingTimeInterval(0.01))
            }
            check(condition(),"Timeout")
        }
        let block = RelayPaths.home.appendingPathComponent("block-receipt")
        try Data().write(to:block)
        let began = Date()
        c.load()
        until { !c.loading && c.pairs.count == 6 }
        let elapsed = Date().timeIntervalSince(began)
        check(c.watcherConnecting && !c.watcherHealthy && c.reports.count == 6,
              "Cached status should be available before watcher startup")
        check(lines().isEmpty,"A comparison started before registration")
        print("Saved six-pair view in", Int(elapsed*1000), "ms with an artificial watcher delay")
        let a = c.pairs[0], b = c.pairs[1]
        check(a.removalPolicy == "review" && !a.paused,"Protected settings failed to load")
        until { !c.watcherConnecting && c.receiptJob != nil && !c.busy }
        check(c.watcherHealthy != fail,"Unexpected watcher health")
        // Under load the fallback may have started while registration was still
        // pending. Registration then has to close the gap with a complete pass.
        let startup = lines()
        check(c.pairs.allSatisfy { p in startup.contains("sync run "+p.id) },"Initial reconciliation missing")
        c.schedule(id:b.id)
        check(c.running == b.id && c.receiptJob != nil,"Provider query blocked another pair")
        try FileManager.default.removeItem(at:block)
        until { !c.busy && c.receiptJob == nil }
        check(c.reports[a.id]?.cloudConfirmed == 1, "Receipt failed")
        check(c.reports[a.id]?.completedAt == 1000 && c.reports[a.id]?.receiptAt == 1010,
              "A receipt changed the comparison timestamp")
        check(!lines().dropFirst(startup.count).contains("sync run "+a.id),"Status-only retry walked both trees")
        check(c.timer?.isValid == true && c.timer?.timeInterval == 0,"No single-shot timer")
        let interval = fail ? 240.0 : 1200.0
        let now = Date()
        for p in c.pairs {
            let advance = c.next[p.id]!.timeIntervalSince(now)
            check(advance <= interval + 1 && advance > interval - 12,"Wrong safety scan interval")
        }
        // Replay the local root and excluded-directory metadata pattern that
        // can accompany a burst of writes inside an ignored developer tree.
        // This controller never starts a worker or loads the local account.
        let probe = SyncCoordinator()
        probe.pairs = [a,b]
        let metadata = FSEventStreamEventFlags(
            kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemInodeMetaMod
        )
        let root = a.left, sub = root+"/Codex", nested = sub+"/private/ignored"
        var batches = 0
        let input = ChangeMonitor { paths, only, gap in
            check(!gap,"Unexpected event gap in live pattern")
            probe.changed(paths,metadataOnly:only)
            batches += 1
        }
        func feed(_ paths:[String],_ flags:[FSEventStreamEventFlags]) {
            let ids = Array(repeating:FSEventStreamEventId(2000+batches),count:paths.count)
            input.consume(paths,flags,ids,paths.count)
        }
        let metadataBatch = [root,sub,nested]
        let metadataFlags = [metadata,metadata,metadata]
        let ceiling = Date().addingTimeInterval(1200)
        probe.next[a.id] = ceiling
        probe.next[b.id] = ceiling
        feed(metadataBatch,metadataFlags)
        let limit = probe.next[a.id]!
        check((237...240.1).contains(limit.timeIntervalSinceNow),
              "Paired metadata failed to get a bounded recheck")
        for _ in 0..<1000 { feed(metadataBatch.reversed(),metadataFlags) }
        check(probe.next[a.id] == limit && probe.next[b.id] == ceiling,
              "Noise postponed its own deadline or affected another pair")
        feed(metadataBatch+[b.left+"/file.pdf"],metadataFlags+[0])
        check(probe.next[b.id]!.timeIntervalSinceNow < 2.1 && probe.next[a.id] == limit,
              "Another pair did not respond to its real edit")
        let removal = Date().addingTimeInterval(15)
        probe.next[a.id] = removal
        feed(metadataBatch,metadataFlags)
        check(probe.next[a.id] == removal,"Metadata extended an earlier deadline")
        feed([a.left+"/file.pdf"],[0])
        let edit = probe.next[a.id]!
        feed(metadataBatch,metadataFlags)
        check(probe.next[a.id] == edit && edit.timeIntervalSinceNow < 2.1,
              "Metadata postponed a real edit")
        func prompt(_ paths: [String], _ flags: [FSEventStreamEventFlags]) {
            probe.next[a.id] = ceiling
            feed(paths,flags)
            check(probe.next[a.id]!.timeIntervalSinceNow < 2.1,
                  "A change that may affect contents or access was delayed")
        }
        prompt([root],[metadata])
        for local in [sub, root+"/Photos Library.photoslibrary",root+"/GitHub",root+"/Developer",root+"/Projects"] {
            probe.next[a.id] = ceiling
            feed([local],[metadata])
            check((237...240.1).contains(probe.next[a.id]!.timeIntervalSinceNow),
                  "Ignored directory metadata did not receive a bounded recheck")
            prompt([local],[metadata | FSEventStreamEventFlags(kFSEventStreamEventFlagItemRenamed)])
            prompt([root,local],[0,metadata])
            prompt([local,a.right+"/changed.pdf"],[metadata,0])
        }
        prompt([a.right+"/Photos Library.photoslibrary"],[metadata])
        prompt([root,root+"/Ordinary"],[metadata,metadata])
        prompt([a.right,a.right+"/Codex"],[metadata,metadata])
        for name in ["file.pdf",".relayignore",".gitignore","node_modules","Codex2",".git"] {
            prompt(metadataBatch+[root+"/"+name],metadataFlags+[metadata])
        }
        for extra in [kFSEventStreamEventFlagItemCreated,kFSEventStreamEventFlagItemRemoved,
                      kFSEventStreamEventFlagItemRenamed,kFSEventStreamEventFlagItemChangeOwner,
                      kFSEventStreamEventFlagItemModified,kFSEventStreamEventFlagItemXattrMod,
                      kFSEventStreamEventFlagItemFinderInfoMod,kFSEventStreamEventFlagItemIsSymlink] {
            let strong = metadata | FSEventStreamEventFlags(extra)
            for path in [root,sub] {
                prompt([path]+metadataBatch,[strong]+metadataFlags)
                prompt(metadataBatch+[path],metadataFlags+[strong])
            }
        }
        var project = a
        project.profile = "project"
        probe.pairs = [project]
        prompt(metadataBatch,metadataFlags)
        input.invalidate()
        print("Passed excluded-directory metadata grouping, 1,000 repeated signals, mixed events and existing deadlines")
        let t = c.timer
        c.changed([a.left+"/Codex/ignored.log",a.right+"/x/.relay-tmp-test.tmp"])
        check(c.timer === t,"Ignored events rearmed the timer")
        c.changed([a.left+"/.relayignore"])
        let first = c.next[a.id]
        c.changed((0..<1000).map { a.left+"/burst/\($0).pdf" })
        check(first!.timeIntervalSinceNow <= 2.1 && c.next[a.id]!.timeIntervalSinceNow <= 3.3,
              "Ordinary or dense changes exceeded their initial deadline")
        let stamp = Date(timeIntervalSince1970: 1200)
        var burst = SyncCoordinator.EventBurst(first: stamp, ceiling: .distantFuture, due: .distantFuture)
        burst.receive(1, at: stamp, lastStart: .distantPast)
        check(burst.due == stamp.addingTimeInterval(0.6), "Slow first interactive edit")
        burst.receive(1, at: stamp.addingTimeInterval(0.4), lastStart: stamp)
        check(burst.due == stamp.addingTimeInterval(2), "Repeated edit started too early")
        for i in 0..<1000 {
            burst.receive(1, at: stamp.addingTimeInterval(Double(i)/200), lastStart: stamp)
        }
        check(burst.due == stamp.addingTimeInterval(4.5), "A continuous import starved the comparison")
        let hard = stamp.addingTimeInterval(0.45)
        burst = SyncCoordinator.EventBurst(first: stamp, ceiling: hard, due: hard)
        burst.receive(1000, at: stamp, lastStart: stamp)
        check(burst.due == hard, "An import postponed a manual or safety deadline")
        let manual = Date()
        c.next[a.id] = manual
        c.changed([a.left+"/final.txt"])
        check(c.next[a.id] == manual, "An event postponed an immediate comparison")
        var r = c.reports[a.id]!
        r.waiting = 1; r.review = true; r.held = 1; r.deadline = 0
        r.cloudErrors = 1; r.errors = 1; r.cloudPending = 1
        let late = SyncCoordinator.nextComparison(r,healthy:true,now:stamp)
        check(late.timeIntervalSince(stamp) == 1200, "Held item or provider error rescheduled a walk")
        r.deadline = stamp.timeIntervalSince1970 + 61
        check(SyncCoordinator.nextComparison(r,healthy:true,now:stamp).timeIntervalSince(stamp) == 61,
              "Timed removal lost its own deadline")
        r.deadline = 0; r.syncErrors = 1
        check(SyncCoordinator.nextComparison(r,healthy:true,now:stamp).timeIntervalSince(stamp) == 45,
              "Missing local error retry")
        var losses = 0
        var changed = Set<String>()
        let monitor = ChangeMonitor { paths,_,loss in
            if loss { losses += 1 } else { changed.formUnion(paths) }
        }
        monitor.consume(["a","b","a"],[0,0,0],[1000,1004,1001],3)
        monitor.consume(["c","d"],[0,0],[1002,1010],2)
        monitor.consume(["e"],[0],[1010],1)
        check(losses == 0 && changed == Set(["a","b","c","d","e"]),
              "Reordered events in a progressing batch triggered fallback or lost paths")
        monitor.consume(["reset"],[0],[8],1)
        monitor.consume(["resumed"],[0],[9],1)
        check(losses == 1 && changed.contains("resumed"),"Counter regression must reconcile once and reset")
        for flag in [kFSEventStreamEventFlagRootChanged,kFSEventStreamEventFlagUserDropped,
                     kFSEventStreamEventFlagKernelDropped,kFSEventStreamEventFlagEventIdsWrapped,
                     kFSEventStreamEventFlagMustScanSubDirs,kFSEventStreamEventFlagMount,kFSEventStreamEventFlagUnmount] {
            let count = losses
            monitor.consume(["first","flag","last"],[0,FSEventStreamEventFlags(flag),0],[100,102,101],3)
            check(losses == count+1,"Missed explicit stream loss or root change")
            monitor.consume(["resumed"],[0],[1],1)
            check(losses == count+1,"Loss recovery retained the old event counter")
        }
        let priorLosses = losses
        monitor.consume([],[0],[2],1)
        check(losses == priorLosses+1,"Malformed event batch failed to reconcile")
        monitor.invalidate()
        c.togglePause()
        let before = lines().count
        c.wake()
        c.changed([b.left+"/test.txt"])
        check(!c.busy && c.timer == nil && lines().count == before, "Pause permitted a wakeup")
        c.networkChanged(reachable:false)
        c.togglePause()
        until { !c.watcherConnecting && !c.busy }
        check(!lines().dropFirst(before).contains("sync run "+a.id),"Compared Drive while offline")
        check(lines().count == before+5, "Offline state blocked a local pair")
        c.networkChanged(reachable:true)
        until { !c.busy && c.receiptJob == nil && lines().count >= before+7 }
        check(lines().dropFirst(before).contains("sync receipts "+a.id),"Missing confirmation after reconnect")
        let after = lines().count
        c.eventGap()
        until { !c.busy && c.receiptJob == nil && lines().count >= after+7 }
        check(!c.watcherHealthy && lines().count == after+7, "Gap did not request all pairs")
        check(c.next[b.id]!.timeIntervalSinceNow < 241,"Gap lost four-minute fallback")
        let delay = RelayPaths.home.appendingPathComponent("delay-"+b.id)
        try Data().write(to: delay)
        c.schedule(id:b.id)
        c.run("review",a,extra:["hold","drive","batch","selection"])
        c.hold(b,extra:["hold","drive","batch","same-pair"])
        c.setQuitting(true)
        c.scheduleAll()
        c.wake()
        c.run("run",a)
        c.reload { check(false,"Reload rescheduled a check during quit") }
        until { !c.holding.contains(a.id) }
        check(c.busy && c.holding.contains(b.id) && c.reports[a.id]?.held == 1,
              "Another pair blocked the hold or same-pair check was interrupted")
        try FileManager.default.removeItem(at:delay)
        until { !c.busy && c.holding.isEmpty }
        check(lines().contains("sync review "+a.id+" hold drive batch selection"),
              "Lost the review operation or selected scope")
        check(c.reports[b.id]?.held == 1 && lines().last == "sync review "+b.id+" hold drive batch same-pair",
              "Old comparison replaced the newer hold")
        check(!c.paused && c.timer == nil && c.receiptJob == nil && lines().count == after+10,
              "Quitting changed pause preferences, dropped work or launched new work")
        c.togglePause()
        c.setQuitting(false)
        until { !c.loading }
        c.networkChanged(reachable:false)
        c.hold(a,extra:["hold","drive","batch","offline"])
        until { c.holding.isEmpty }
        check(lines().last == "sync review "+a.id+" hold drive batch offline", "Pause blocked a hold")
        print("Passed",fail ? "fallback":"healthy", "scheduling, timing, coalescing, pause, wake, offline, loss, holds and quit")
    }
}
"""


def fixture(home):
    for i in range(6):
        name = f'Folder-{i}'
        identifier = f'{i:020d}'
        left = home/name
        right = home/('Library/CloudStorage/GoogleDrive-fixture/My Drive/' if i==0 else 'Mirror')/name
        left.mkdir()
        right.mkdir(parents=True)
        pair = dict(id=identifier,left=str(left),right=str(right),paused=False,enabled=True,profile='personal')
        if not i:
            pair.update(enabled=False,paused=True,protectedEnabled=True,protectedPaused=False,removalPolicy='review')
        report = dict(id=identifier,at=999,count=1,waiting=0,review=False,errors=0,up=0,down=0,
                      conflicts=0,skipped=0,batch='',recent=[],skips=[],missing=[],issues=[],recovery='',
                      providerWarning=False,provider=not i,pendingCloud=0,lastChange=0,cloudConfirmed=0,
                      cloudPending=0 if i else 1,completedAt=1000,receiptDue=1000)
        directory = home/'Library/Application Support/RelayBackups/Pairs'/identifier
        directory.mkdir(parents=True)
        (directory/'pair.json').write_text(json.dumps(pair))
        (directory/'report.json').write_text(json.dumps(report))
        for suffix in ('','-uploaded'):
            if suffix:
                report.update(cloudConfirmed=1,cloudPending=0,receiptAt=1010,receiptDue=0)
            (home/(identifier+suffix)).write_text(json.dumps(dict(kind='result',data=report))+'\n')
        report.update(held=1,waiting=1,review=True,deadline=0)
        (home/(identifier+'-held')).write_text(json.dumps(dict(kind='result',data=report))+'\n')


with tempfile.TemporaryDirectory(prefix='BDSchedule') as d:
    temp = Path(d).resolve()
    (temp/'Coordinator.swift').write_text(source)
    (temp/'Harness.swift').write_text(harness)
    fake = temp/'worker'
    fake.write_text(worker)
    fake.chmod(0o700)
    exe = temp/'test'
    subprocess.run(['swiftc','-swift-version','5','-DTESTING','-parse-as-library',
                    temp/'Coordinator.swift',temp/'Harness.swift','-o',exe],check=True)
    for mode in ('healthy','fallback'):
        home = temp/mode
        home.mkdir()
        fixture(home)
        environment = {**os.environ,'HOME':str(home),'BLOOD_DRIVE_TEST_WATCH_DELAY':'1.2'}
        if mode=='fallback':
            environment['BLOOD_DRIVE_TEST_WATCH_FAIL'] = '1'
        subprocess.run([exe,fake],env=environment,check=True,timeout=120)
