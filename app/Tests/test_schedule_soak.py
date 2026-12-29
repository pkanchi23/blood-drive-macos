"""Optional one-hour, six-pair idle soak with real macOS file events.

python3 Tests/test_schedule_soak.py /path/to/test-worker /path/to/results.json
Uses no Drive account, app bundle, preference domain or production folders.
The initial six reconciliations count toward the 22-comparison release gate.
"""
import argparse
import json
import os
import shutil
import subprocess
import tempfile
import time
from pathlib import Path

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('worker', type=Path)
parser.add_argument('result', type=Path)
args = parser.parse_args()
assert args.worker.is_file()
source = (Path(__file__).resolve().parents[1]/'Coordinator.swift').read_text()
source = source.replace('FileManager.default.homeDirectoryForCurrentUser',
                        'URL(fileURLWithPath:ProcessInfo.processInfo.environment["HOME"]!)')
source = source.replace('Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/relay-worker")',
                        'URL(fileURLWithPath:CommandLine.arguments[1])')
assert 'Contents/MacOS/relay-worker' not in source
harness = r"""
import AppKit
import Combine
func name(_ path: String) -> String { (path as NSString).lastPathComponent }
struct FakePrefs {
    func bool(forKey: String) -> Bool { false }
    func set(_ value: Any?, forKey: String) {}
    func data(forKey: String) -> Data? { nil }
    func removeObject(forKey: String) {}
}
let prefs = FakePrefs()
@main enum SoakTest {
    static func main() throws {
        let c = SyncCoordinator()
        let output = URL(fileURLWithPath: CommandLine.arguments[2])
        let startsLog = RelayPaths.home.appendingPathComponent("starts")
        var connected: UInt64?
        var wall = Date()
        var lostHealth = false
        let observed = c.$watcherHealthy.sink { healthy in
            if healthy && connected == nil {
                connected = DispatchTime.now().uptimeNanoseconds
                wall = Date()
            } else if !healthy && connected != nil { lostHealth = true }
        }
        let limit = Date().addingTimeInterval(45)
        c.load()
        while connected == nil && Date() < limit { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        guard let start = connected, c.pairs.count == 6 else { print("Watcher failed to start"); exit(1) }
        func elapsed() -> Double { Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9 }
        func record(_ final: Bool) throws -> Bool {
            let ids = (try? String(contentsOf: startsLog, encoding: .utf8).split(separator: "\n").map(String.init)) ?? []
            let reportCount = c.reports.values.filter { ($0.completedAt ?? 0) >= wall.timeIntervalSince1970 }.count
            let counts = c.pairs.map { pair in ids.filter { $0 == pair.id }.count }
            let healthy = c.watcherHealthy && !lostHealth
            let valid = healthy && !c.hasError && c.receiptJob == nil && !c.busy && reportCount == 6
                && ids.count <= 22 && counts.allSatisfy { $0 >= 3 } && counts.reduce(0,+) == ids.count
                && c.reports.values.allSatisfy { $0.count == 3 && $0.errors == 0 && $0.waiting == 0 }
            let result: [String:Any] = [
                "state": final ? (valid ? "passed" : "failed") : "running",
                "startedAt": wall.timeIntervalSince1970,
                "observedAt": Date().timeIntervalSince1970,
                "awakeSeconds": elapsed(),
                "wallSeconds": Date().timeIntervalSince(wall),
                "pairs":6, "filesPerSidePerPair":3, "healthyWatcherThroughout":healthy,
                "realFSEvents":true, "provider":"none", "includesLaunch":true,
                "fullComparisons":ids.count, "startsPerPair":counts, "maxAllowed":22,
                "pairsCompared":reportCount, "workerActive":c.busy, "error":c.hasError
            ]
            try JSONSerialization.data(withJSONObject:result,options:[.sortedKeys,.prettyPrinted]).write(to:output,options:.atomic)
            return valid
        }
        _ = try record(false)
        print("FSEvents connected. Counting all six startup checks and the next 3,600 awake seconds.")
        fflush(stdout)
        while elapsed() < 3600 {
            // The measurement observer wakes once a minute to save progress.
            // It never calls tick, schedule, or any sync action.
            let remaining = max(0,3600-elapsed())
            RunLoop.main.run(until:Date().addingTimeInterval(min(60,remaining)))
            _ = try record(false)
        }
        let passed = try record(true)
        c.togglePause()
        withExtendedLifetime(observed) {}
        guard passed else { exit(1) }
    }
}
"""
wrapper = r"""#!/bin/sh
set -eu
[ "$1" = sync ] && [ "$2" = run ] || exit 65
printf '%s\n' "$3" >> "$HOME/starts"
exec "$HOME/worker" "$@"
"""


def stamps(paths):
    return [(p.stat().st_ino, p.stat().st_size, p.stat().st_mtime_ns, p.read_bytes()) for p in paths]


result = args.result.resolve()
result.parent.mkdir(parents=True,exist_ok=True)
result.write_text(json.dumps(dict(state='preparing',observedAt=time.time())))
with tempfile.TemporaryDirectory(prefix='BDSixPairSoak') as d:
    temp = Path(d).resolve()
    home = temp/'user'
    home.mkdir()
    worker = home/'worker'
    shutil.copy2(args.worker, worker)
    environment = {k:v for k,v in os.environ.items() if not k.startswith('BLOOD_DRIVE_')}
    environment.update(HOME=str(home))
    paths=[]
    for folder in ['Desktop','Documents','Downloads','Movies','Music','Pictures']:
        left = home/folder
        right = home/'Mirror'/folder
        for side in (left,right):
            side.mkdir(parents=True)
            for i in range(3):
                file = side/f'item-{i}.txt'
                file.write_text(f'{folder}, file {i}')
                paths.append(file)
        request = subprocess.run([worker,'sync','link',left,right],env=environment,text=True,capture_output=True,check=True)
        assert json.loads(request.stdout)['kind'] == 'result'
    before = stamps(paths)
    (temp/'Coordinator.swift').write_text(source)
    (temp/'Harness.swift').write_text(harness)
    launcher = temp/'start-log'
    launcher.write_text(wrapper)
    launcher.chmod(0o700)
    exe = temp/'controller'
    subprocess.run(['swiftc','-swift-version','5','-DTESTING','-parse-as-library','-O',
                    temp/'Coordinator.swift',temp/'Harness.swift','-o',exe],check=True)
    check = subprocess.run([exe,launcher,result],env=environment)
    value = json.loads(result.read_bytes())
    value['fileContentsAndIdentityUnchanged'] = stamps(paths) == before
    if not value['fileContentsAndIdentityUnchanged'] or check.returncode:
        value['state'] = 'failed'
    result.write_text(json.dumps(value,indent=2,sort_keys=True))
    print(result.read_text())
    assert value['state'] == 'passed'
