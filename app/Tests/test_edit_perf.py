"""Time 100 real FSEvents-driven 1 MiB edits through a disposable local pair.

python3 Tests/test_edit_perf.py /path/to/optimized-test-worker results.json

The normal coordinator's scheduler, event stream and worker launch path run
unchanged. Only the test HOME, executable path and preferences are injected.
The -DTESTING coordinator disables live network monitoring. No provider runs.
"""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time


HARNESS = r"""
import AppKit
import Combine
import CryptoKit
import Darwin
import Foundation

func name(_ path: String) -> String { (path as NSString).lastPathComponent }
struct FakePrefs {
    func bool(forKey: String) -> Bool { false }
    func set(_ value: Any?, forKey: String) {}
    func data(forKey: String) -> Data? { nil }
    func removeObject(forKey: String) {}
}
let prefs = FakePrefs()

@main enum EditBenchmark {
    static func main() throws {
        let c = SyncCoordinator()
        let results = URL(fileURLWithPath: CommandLine.arguments[2])
        let pairID = CommandLine.arguments[3]
        let file = "Sample.dat"
        let source = RelayPaths.home.appendingPathComponent("Documents/" + file)
        let destination = RelayPaths.home.appendingPathComponent("Mirror/" + file)
        let index = RelayPaths.data.appendingPathComponent("Pairs/" + pairID + "/index.json")
        let size = 1024 * 1024
        let forceFollowUp = CommandLine.arguments.contains("--verify-follow-up")
        let trials = forceFollowUp ? 3 : 100
        var samples = [Double]()
        var followedByRecheck = 0
        var began = Date()
        func writeReport(_ state: String, reason: String = "") throws {
            let ordered = samples.sorted()
            let n = ordered.count
            let median = n == 0 ? 0 : (ordered[(n - 1) / 2] + ordered[n / 2]) / 2
            let p95 = n == 0 ? 0 : ordered[Int(ceil(Double(n) * 0.95)) - 1]
            let result: [String: Any] = [
                "state": state, "reason": reason, "provider": "none", "pairs": 1, "realFSEvents": true,
                "trials": trials, "bytesPerEdit": size, "verifiedCopies": n, "includesInitialComparison": false,
                "startedAt": began.timeIntervalSince1970, "observedAt": Date().timeIntervalSince1970,
                "p95MS": p95, "medianMS": median, "maxMS": ordered.last ?? 0, "targetP95MS": 5000,
                "samplesMS": samples, "watcherHealthy": c.watcherHealthy,
                "forcedFollowUp": forceFollowUp, "editsWithFollowUp": followedByRecheck,
                "measurement": "Atomic save through successful comparison report, exact byte equality and index SHA-256."
            ]
            try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
                .write(to: results, options: .atomic)
        }
        func waitFor(_ predicate: () -> Bool, seconds: Double) throws {
            let end = Date().addingTimeInterval(seconds)
            while !predicate() {
                guard !c.hasError, c.receiptJob == nil else { throw UserProblem("Unexpected sync or provider error.") }
                guard Date() < end else { throw UserProblem("Timed out waiting for an automatic comparison.") }
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
        }
        do {
            c.load()
            try waitFor({
                c.watcherHealthy && !c.busy && !c.loading && c.pairs.count == 1 &&
                    (c.reports[pairID]?.completedAt ?? 0) > 0
            }, seconds: 45)
            guard let initial = c.reports[pairID], initial.count == 1, initial.up == 0,
                  initial.down == 0, !initial.provider, initial.errors == 0 else {
                throw UserProblem("Initial comparison must find one unchanged local file.")
            }
            // Observe every report. A queued second pass can start in the same
            // main-thread turn as a successful publication, so a poll that
            // requires both idle and up == 1 can miss a verified transfer.
            var reports = [PairReport]()
            let observation = c.$reports.sink { values in
                guard let report = values[pairID], report.completedAt != reports.last?.completedAt else { return }
                reports.append(report)
            }
            defer { observation.cancel() }
            // The timed benchmark makes no scheduling calls. The separate
            // regression drill forces an immediate pass after each write.
            var injected = false
            if forceFollowUp {
                c.refreshed = { [weak c] in
                    guard let c = c, c.running == pairID, !injected else { return }
                    injected = true
                    c.schedule(id:pairID)
                }
            }
            began = Date()
            try writeReport("running")
            var previous = initial.completedAt ?? 0
            for iteration in 1...trials {
                var payload = Data(count: size)
                payload.withUnsafeMutableBytes { p in arc4random_buf(p.baseAddress!, p.count) }
                let digest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
                let first = reports.count
                injected = false
                let start = DispatchTime.now().uptimeNanoseconds
                try payload.write(to: source, options: .atomic)
                try waitFor({
                    !c.busy && reports.dropFirst(first).contains { ($0.completedAt ?? 0) > previous && $0.up == 1 }
                }, seconds: 20)
                let completed = reports.dropFirst(first)
                guard completed.filter({ $0.up == 1 }).count == 1,
                      completed.allSatisfy({ ($0.completedAt ?? 0) > previous && $0.count == 1 && $0.errors == 0 &&
                          $0.down == 0 && $0.waiting == 0 && $0.conflicts == 0 && !$0.provider }),
                      let report = c.reports[pairID], c.watcherHealthy, !c.hasError, report.errors == 0,
                      report.count == 1, report.down == 0, report.conflicts == 0, report.waiting == 0,
                      !report.provider, c.receiptJob == nil, try Data(contentsOf: destination) == payload,
                      try Data(contentsOf: source) == payload,
                      let record = try JSONSerialization.jsonObject(with: Data(contentsOf: index)) as? [String:Any],
                      let files = record["items"] as? [String: [String:Any]], files.count == 1,
                      files[file.lowercased()]?["sha"] as? String == digest else {
                    throw UserProblem("Expected a verified copy of the current edit on both sides.")
                }
                samples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
                if report.up == 0 { followedByRecheck += 1 }
                previous = report.completedAt ?? previous
                try writeReport("running")
                if iteration % 10 == 0 {
                    print("Verified", iteration, "of", trials, "edits")
                    fflush(stdout)
                }
            }
            if forceFollowUp {
                guard followedByRecheck == trials else { throw UserProblem("Did not exercise an immediate follow-up for every edit.") }
            } else {
                guard samples.sorted()[94] < 5000 else { throw UserProblem("p95 exceeded the five-second target.") }
            }
            try writeReport("passed")
            c.togglePause()
        } catch {
            try writeReport("failed", reason: error.localizedDescription)
            if !c.paused { c.togglePause() }
            print("Edit verification stopped:", error.localizedDescription)
            exit(1)
        }
    }
}
"""


def run(worker, result, force_follow_up=False):
    if b"BLOOD_DRIVE_TEST_PROVIDER" not in worker.read_bytes():
        raise ValueError("Use a -DTESTING worker to isolate the benchmark.")
    source = (Path(__file__).resolve().parents[1] / "Coordinator.swift").read_text()
    source = source.replace("FileManager.default.homeDirectoryForCurrentUser",
                            'URL(fileURLWithPath: ProcessInfo.processInfo.environment["HOME"]!)')
    source = source.replace('Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/relay-worker")',
                            'URL(fileURLWithPath: CommandLine.arguments[1])')
    assert "Contents/MacOS/relay-worker" not in source
    assert "homeDirectoryForCurrentUser" not in source
    assert "UserDefaults." not in source
    result.parent.mkdir(parents=True, exist_ok=True)
    result.write_text(json.dumps({"state": "preparing", "observedAt": time.time()}))
    with tempfile.TemporaryDirectory(prefix="BDSingleEdit") as directory:
        temp = Path(directory).resolve()
        home = temp / "User"
        home.mkdir()
        candidate = temp / "test-worker"
        shutil.copy2(worker, candidate)
        env = {k: v for k, v in os.environ.items() if not k.startswith("BLOOD_DRIVE_")}
        env["HOME"] = str(home)
        left = home / "Documents"
        right = home / "Mirror"
        initial = os.urandom(1024 * 1024)
        for folder in (left, right):
            folder.mkdir()
            (folder / "Sample.dat").write_bytes(initial)
        job = subprocess.run([candidate, "sync", "link", left, right], env=env, text=True,
                             capture_output=True, check=True, timeout=20)
        pair = json.loads(job.stdout.splitlines()[-1])["data"]
        assert pair["left"] == str(left) and pair["right"] == str(right)
        (temp / "Coordinator.swift").write_text(source)
        (temp / "Harness.swift").write_text(HARNESS)
        controller = temp / "controller"
        subprocess.run(["swiftc", "-swift-version", "5", "-DTESTING", "-parse-as-library", "-O",
                        temp / "Coordinator.swift", temp / "Harness.swift", "-o", controller], check=True)
        proc = subprocess.run([controller, candidate, result, pair["id"]] + (["--verify-follow-up"] if force_follow_up else []), env=env, timeout=2100)
        value = json.loads(result.read_text())
        print(json.dumps({key: item for key, item in value.items() if key != "samplesMS"}, indent=2))
        if proc.returncode or value["state"] != "passed":
            raise RuntimeError("The single-edit benchmark did not pass.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("worker", type=Path)
    parser.add_argument("result", type=Path)
    parser.add_argument("--verify-follow-up", action="store_true", help="Three forced immediate rechecks instead of the timed benchmark")
    options = parser.parse_args()
    run(options.worker.resolve(), options.result.resolve(), options.verify_follow_up)
