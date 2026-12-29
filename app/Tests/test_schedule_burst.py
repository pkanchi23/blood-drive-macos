"""Optional real-FSEvents benchmark for one large save and two 1,000-file bursts.

python3 Tests/test_schedule_burst.py /path/to/optimized-test-worker results.json --rounds 2

Each round uses an isolated local pair, no network or Drive account. Worker CPU
and all full walks include follow-up checks. Wall time includes the writer unless
measured from the last write. Load, APFS and event batching affect these samples.
"""
import argparse
import json
import os
import shutil
import subprocess
import tempfile
from pathlib import Path


HARNESS = r"""
import AppKit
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
func elapsed() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
func workerCPU() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_CHILDREN, &usage)
    return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * 1000 +
           Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1000
}
final class Trace {
    var starts = [Double]()
    var batches = [Double]()
    var losses = 0
}
let trace = Trace()

@main enum BurstBenchmark {
    static func main() throws {
        let c = SyncCoordinator()
        let id = CommandLine.arguments[2]
        let output = URL(fileURLWithPath: CommandLine.arguments[3])
        let left = RelayPaths.home.appendingPathComponent("Documents")
        let right = RelayPaths.home.appendingPathComponent("Mirror")
        var results = [[String:Any]]()
        let observeRetry = CommandLine.arguments.contains("--observe-retry")
        var staleWhileWriting = false

        func wait(_ note: String, _ ready: () -> Bool) throws {
            let limit = elapsed() + 300
            while !ready() {
                // The native walker rejects a directory that changes mid-list.
                // Strict mode fails immediately. The optional retry drill may
                // wait for this exact error in the synthetic input directory.
                // The harness never requests a comparison.
                let stale = observeRetry && (note == "burst1000" || note == "spread1000") &&
                    c.problems.count == 1 &&
                    c.problems[id] == "Read Small — " + String(cString: strerror(ESTALE)) &&
                    c.reports[id]?.errors == 0 && c.reports[id]?.review == false
                if stale { staleWhileWriting = true }
                guard elapsed() < limit, (!c.hasError || stale), c.receiptJob == nil else {
                    let problem = c.problems[id] ?? c.reports[id]?.issues.first?.last ?? "No clean completion"
                    throw UserProblem("Comparison stopped or timed out during " + note + " (" + problem + ")")
                }
                RunLoop.main.run(until: Date().addingTimeInterval(0.025))
            }
        }
        func settle() throws {
            try wait("settling") {
                let last = trace.batches.last ?? 0
                let close = c.reports[id]?.completedAt ?? 0
                return !c.busy && (c.timer?.fireDate.timeIntervalSinceNow ?? 0) > 60 &&
                    elapsed() - last > 1.2 && Date().timeIntervalSince1970 - close > 1.3
            }
        }

        c.load()
        try wait("initial comparison") {
            !c.loading && !c.busy && c.watcherHealthy && c.reports[id]?.count == 1001
        }
        try settle()
        for test in ["large", "burst1000", "spread1000"] {
            trace.starts.removeAll()
            trace.batches.removeAll()
            trace.losses = 0
            staleWhileWriting = false
            var seen = c.reports[id]?.completedAt ?? 0
            let large = test == "large"
            let expected = Data(repeating: large ? 0x7A : (test == "burst1000" ? 0x62 : 0x63),
                                count: large ? 32*1024*1024 : 2048)
            let names = large ? ["archive.bin"] : (0..<1000).map { "Small/\($0).txt" }
            // Stage outside the pair so the burst measures replacement, not file generation.
            let staging = RelayPaths.home.appendingPathComponent("staging-" + test)
            if !large {
                try FileManager.default.createDirectory(at: staging.appendingPathComponent("Small"),
                                                        withIntermediateDirectories: true)
                for rel in names { try expected.write(to: staging.appendingPathComponent(rel)) }
            }
            let before = workerCPU(), begin = elapsed()
            var finish: Double?
            var writeError: Error?
            DispatchQueue.global(qos: .utility).async {
                do {
                    for (i, rel) in names.enumerated() {
                        if test == "spread1000" && i > 0 && i % 100 == 0 { Thread.sleep(forTimeInterval: 0.4) }
                        let destination = left.appendingPathComponent(rel)
                        if large { try expected.write(to: destination, options: .atomic) }
                        else if Darwin.rename(staging.appendingPathComponent(rel).path, destination.path) != 0 {
                            throw UserProblem("Cannot replace synthetic file.")
                        }
                    }
                    let time = elapsed()
                    DispatchQueue.main.async { finish = time }
                } catch { DispatchQueue.main.async { writeError = error } }
            }
            try wait(test) {
                if writeError != nil { return true }
                guard finish != nil, !c.hasError, !c.busy, let r = c.reports[id], (r.completedAt ?? 0) > seen,
                      r.errors == 0, r.waiting == 0, r.conflicts == 0 else { return false }
                seen = r.completedAt!
                return names.allSatisfy { (try? Data(contentsOf: right.appendingPathComponent($0))) == expected }
            }
            if let error = writeError { throw error }
            let done = elapsed(), passes = trace.starts.count
            try settle()
            guard let end = finish, passes > 0, !c.hasError else { throw UserProblem("Incomplete comparison.") }
            for n in names {
                guard try Data(contentsOf: left.appendingPathComponent(n)) == expected,
                      try Data(contentsOf: right.appendingPathComponent(n)) == expected else {
                    throw UserProblem("A final byte comparison failed.")
                }
            }
            let row: [String:Any] = [
                "case":test, "observedStaleDirectory":staleWhileWriting, "files":names.count, "eachBytes":expected.count, "bytesVerified":true,
                "watcherHealthy":c.watcherHealthy, "lossCallbacks":trace.losses, "batches":trace.batches.count,
                "writerSec":end-begin, "fromFirstWriteSec":done-begin, "fromLastWriteSec":done-end,
                "walksUntilVerified":passes, "walksAfterVerification":trace.starts.count-passes,
                "totalWalks":trace.starts.count, "starts":trace.starts.map { $0-begin }, "cpuMS":workerCPU()-before
            ]
            results.append(row)
            try JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted, .sortedKeys])
                .write(to: output, options: .atomic)
            print(test, done-begin, "seconds to verified bytes,", trace.starts.count, "total walks")
            fflush(stdout)
        }
        c.setQuitting(true)
    }
}
"""


def instrument():
    source = (Path(__file__).resolve().parents[1] / "Coordinator.swift").read_text()
    hooks = {
        "FileManager.default.homeDirectoryForCurrentUser":
            'URL(fileURLWithPath: ProcessInfo.processInfo.environment["HOME"]!)',
        'Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/relay-worker")':
            'URL(fileURLWithPath: CommandLine.arguments[1])',
        "lastStart[id] = Date()": "lastStart[id] = Date(); trace.starts.append(elapsed())",
        "func changed(_ changes: [String], metadataOnly: Set<String> = []) {":
            "func changed(_ changes: [String], metadataOnly: Set<String> = []) { trace.batches.append(elapsed())",
        "func eventGap() {": "func eventGap() { trace.losses += 1",
    }
    for original, replacement in hooks.items():
        if original not in source:
            raise RuntimeError("Update the benchmark hook for " + original)
        source = source.replace(original, replacement)
    if any(x in source for x in ("homeDirectoryForCurrentUser", "Contents/MacOS/relay-worker", "UserDefaults.")):
        raise RuntimeError("Coordinator still refers to production paths or preferences.")
    return source


def run(worker, result, rounds, observe_retry=False):
    if rounds < 1 or b"BLOOD_DRIVE_TEST_PROVIDER" not in worker.read_bytes():
        raise ValueError("Use a -DTESTING worker and at least one round.")
    result.parent.mkdir(parents=True, exist_ok=True)
    report = dict(state="preparing", observeRetry=observe_retry, rounds=rounds, realFSEvents=True, provider="none",
                  samples=[], includesInitialComparison=False, filesPerSide=1001)
    result.write_text(json.dumps(report))
    with tempfile.TemporaryDirectory(prefix="BDBurst") as d:
        temp = Path(d).resolve()
        executable = temp / "test-worker"
        shutil.copy2(worker, executable)
        (temp / "Harness.swift").write_text(HARNESS)
        (temp / "Coordinator.swift").write_text(instrument())
        controller = temp / "controller"
        subprocess.run(["swiftc", "-swift-version", "5", "-DTESTING", "-parse-as-library", "-O",
                        "-whole-module-optimization", temp / "Coordinator.swift", temp / "Harness.swift",
                        "-o", controller], check=True)
        for iteration in range(1, rounds + 1):
            with tempfile.TemporaryDirectory(prefix="pair-", dir=temp) as folder:
                home = Path(folder)
                env = {k: v for k, v in os.environ.items() if not k.startswith("BLOOD_DRIVE_")}
                env["HOME"] = str(home)
                left, right = home / "Documents", home / "Mirror"
                for root in (left, right):
                    (root / "Small").mkdir(parents=True)
                    for i in range(1000):
                        (root / "Small" / f"{i}.txt").write_bytes(b"a" * 2048)
                    (root / "archive.bin").write_bytes(b"original")
                response = subprocess.run([executable, "sync", "link", left, right], env=env,
                                          text=True, capture_output=True, check=True, timeout=60)
                pair = json.loads(response.stdout.splitlines()[-1])["data"]
                if pair["left"] != str(left) or pair["right"] != str(right):
                    raise RuntimeError("Unexpected test pair.")
                output = home / "result.json"
                cmd = [controller, executable, pair["id"], output]
                if observe_retry:
                    cmd.append("--observe-retry")
                run = subprocess.run(cmd, env=env, timeout=2100)
                samples = json.loads(output.read_bytes()) if output.exists() else []
                report["samples"].extend(dict(s, round=iteration) for s in samples)
                valid = not run.returncode and len(samples) == 3 and all(
                    s["bytesVerified"] and s["watcherHealthy"] and s["lossCallbacks"] == 0 for s in samples)
                report["state"] = ("passed" if iteration == rounds else "running") if valid else "failed"
                result.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")
                if not valid:
                    raise RuntimeError("Burst benchmark failed. Inspect the sample report.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("worker", type=Path)
    parser.add_argument("result", type=Path)
    parser.add_argument("--rounds", type=int, default=1)
    parser.add_argument("--observe-retry", action="store_true", help="Wait for automatic recovery from ESTALE on the synthetic import directory")
    args = parser.parse_args()
    run(args.worker, args.result, args.rounds, args.observe_retry)
