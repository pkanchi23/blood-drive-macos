"""Race a workspace comparison with startup and a preview pass in disposable homes.

Run with python3 Tests/test_results_refresh.py /path/to/isolated-testing-worker.
No app launch, notification permission, real provider, or real workspace.
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

source = Path(__file__).resolve().parents[1]
worker = Path(sys.argv[1]).resolve()
assert b"BLOOD_DRIVE_TEST_GOOGLE" in worker.read_bytes(), "Use the -DTESTING worker."

# The first status took its snapshot before sync finished. Each preview waits
# at an item boundary until the controller yields it or lets it complete.
stub = r"""#!/bin/sh
set -eu
cd "$HOME"
[ "$1" = workspace ]
wait_for() {
    remaining=1000
    while [ ! -e "$1" ]; do
        [ "$remaining" -gt 0 ]
        remaining=$((remaining-1))
        sleep 0.02
    done
}
[ -e count ] || echo 0 > count
n=$(cat count)
if [ "$2" = status ]; then
    n=$((n+1)); echo "$n" > count
    if [ "$n" = 1 ]; then
        touch loading
        wait_for loaded
    fi
else
    [ "$2" = previews ]
    if [ "$n" = 3 ]; then
        [ $# = 2 ]
        touch protected
        wait_for finished
    else
        [ "$3" = background ]
        touch "working-$n"
        read -r unused || touch "yielded-$n"
    fi
fi
pending=1
case "$n" in
  1) ids='' ;;
  2) ids='"one"' ;;
  3) ids='"one","two"' ;;
  4) ids='"one","two","three"' ;;
  *) ids='"one","two","three","four"'; pending=0 ;;
esac
printf '{"kind":"result","data":{"path":"%s/Space","pending":%d,"ids":[%s]}}\n' "$HOME" "$pending" "$ids"
"""

harness = r"""
import AppKit
@main @MainActor enum RefreshTest {
    static func main() throws {
        let home = RelayPaths.home
        func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: home.appendingPathComponent(path).path) }
        func touch(_ path: String) throws { try Data().write(to: home.appendingPathComponent(path)) }
        let model = WorkspaceModel()
        func until(_ what: String, _ condition: () -> Bool) {
            let end = Date().addingTimeInterval(10)
            while Date() < end && !condition() { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            precondition(condition(), "\(what) \(model.refreshProblem)")
        }
        let pair = FolderPair(id: "w", left: home.path + "/Space", right: home.path + "/Drive", paused: false, enabled: true)
        var other = pair
        other.left += "2"
        func received(_ file: String) throws -> Bool {
            try JSONDecoder().decode(PairReport.self, from: Data(contentsOf: home.appendingPathComponent(file))).receivedResult == true
        }
        let first = try received("arrival"), stale = try received("other"), idle = try received("idle")
        precondition(first && !stale && !idle, "old result confused with the latest transfer")
        model.refresh()
        until("initial status") { exists("loading") }
        model.compared(other)
        model.compared(pair, receivedResult: first)
        try touch("loaded")
        until("raced startup listing was not refreshed") { exists("working-2") && model.fresh == ["one"] }
        model.compared(other, receivedResult: true)
        model.compared(pair, receivedResult: stale)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        precondition(!exists("yielded-2"), "ordinary comparisons interrupted previews")
        for _ in 0..<50 { model.compared(pair, receivedResult: true) }
        until("fresh results waiting on previews") { exists("yielded-2") && exists("protected") && model.news == 2 }
        for _ in 0..<50 { model.compared(pair, receivedResult: true) }
        try touch("finished")
        until("background work did not resume") { exists("working-4") && model.news == 3 }
        model.compared(pair, receivedResult: true)
        until("later arrival could not yield") { exists("yielded-4") && model.news == 4 }
        precondition(model.refreshProblem.isEmpty && model.info.pending == 0)
        model.stop()
    }
}
"""


def check_controller(lab, env):
    home = lab / "home"
    home.mkdir()
    stub_path = lab / "worker"
    stub_path.write_text(stub)
    stub_path.chmod(0o700)
    # Exercise the one-pass hint even if a large batch displaced its activity row.
    def sync(*args):
        result = subprocess.run([worker, "sync", *args], env=dict(env, HOME=str(home)), check=True,
                                stdin=subprocess.DEVNULL, capture_output=True, timeout=30)
        return json.loads(result.stdout.splitlines()[-1])["data"]

    local = home / "Space"
    drive = home / "Drive"
    local.mkdir()
    drive.mkdir()
    pair = sync("link", local, drive)["id"]
    (drive / "Results/Site").mkdir(parents=True)
    (drive / "Results/Site/Handoff 2026-12-29 0238 UTC Codex.md").write_text("new")
    for i in range(175):
        (drive / f"zz-extra-{i}.txt").write_text("another file")
    report = sync("run", pair)
    assert report["down"] == 176 and len(report["recent"]) == 150 and report["receivedResult"]
    report["recent"] = [r for r in report["recent"] if not r[0].startswith("Results/")]
    (home / "arrival").write_text(json.dumps(report))
    (local / "Results/upload.txt").write_text("upload")
    (drive / "Results-old").mkdir()
    (drive / "Results-old/old.txt").write_text("download")
    (home / "other").write_text(json.dumps(sync("run", pair)))
    (home / "idle").write_text(json.dumps(sync("run", pair)))
    domain = "app.relayfiles.refresh-tests." + str(uuid.uuid4())
    files = [source / n for n in ("Relay.swift", "Coordinator.swift", "Desktop.swift")] + list((source / "UI").glob("*.swift"))
    for path in files:
        code = path.read_text().replace("FileManager.default.homeDirectoryForCurrentUser",
                                       'URL(fileURLWithPath:ProcessInfo.processInfo.environment["HOME"]!)')
        code = code.replace('Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/relay-worker")',
                            'URL(fileURLWithPath:CommandLine.arguments[1])')
        if path.name == "Relay.swift":
            assert "let prefs = UserDefaults.standard" in code
            code = code.replace("let prefs = UserDefaults.standard", f'let prefs = UserDefaults(suiteName:"{domain}")!')
        assert "Contents/MacOS/relay-worker" not in code and "let prefs = UserDefaults.standard" not in code
        (lab / path.name).write_text(code)
    (lab / "Test.swift").write_text(harness)
    binary = lab / "refresh"
    subprocess.run(["swiftc", "-swift-version", "5", "-target", "arm64-apple-macos26.0", "-DTESTING",
                    "-parse-as-library", "-j", "1", *sorted(lab.glob("*.swift")), "-o", binary], check=True)
    try:
        subprocess.run([binary, stub_path], env=dict(env, HOME=str(home)), check=True, timeout=60, cwd=lab)
        assert (home / "count").read_text().strip() == "5", "duplicate listings"
    finally:
        (home / "loaded").touch()
        (home / "finished").touch()
        subprocess.run(["defaults", "delete", domain], capture_output=True)
    print("Passed startup comparison race, stale transfers, burst coalescing and protected progress", flush=True)


def check_worker(lab, env):
    home = lab / "media-home"
    home.mkdir()
    space = home / "Space"
    env = dict(env, HOME=str(home), BLOOD_DRIVE_TEST_PRESSURE="1", BLOOD_DRIVE_TEST_FREE=str(10**12))
    fixture = lab / "fixture"
    subprocess.run(["swiftc", "-swift-version", "5", "-parse-as-library", source / "Tests/MediaFixtures.swift", "-o", fixture], check=True)
    subprocess.run([fixture, home], env=env, check=True)

    def run(*args):
        p = subprocess.run([worker, "workspace", *args], env=env, stdin=subprocess.DEVNULL,
                           capture_output=True, check=True, timeout=90)
        return json.loads(p.stdout.splitlines()[-1])["data"]

    run("init", space)
    for i in range(8):
        shutil.copy(home / "plain.jpg", space / f"Media/{i}.jpg")
    assert run("status")["pending"] == 8
    first = space / "Previews/0.jpg.jpg"
    with subprocess.Popen([worker, "workspace", "previews", "background"], env=env, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE) as p:
        deadline = time.monotonic() + 60
        while not first.exists() and p.poll() is None and time.monotonic() < deadline:
            time.sleep(0.005)
        p.stdin.close()
        p.stdin = None
        start = time.monotonic()
        (space / "Results/Report.md").write_text("ready")
        stdout, _ = p.communicate(timeout=90)
        assert p.returncode == 0 and first.exists()
        result = json.loads(stdout.splitlines()[-1])["data"]
        assert 0 < result["pending"] < 8, result
    before = first.stat()
    assert run("status")["results"][0][0] == "Results/Report.md"
    print(f"Pass yielded and listed the result in {time.monotonic() - start:.2f}s with {result['pending']} previews pending", flush=True)
    assert run("previews")["pending"] == 0, "plain CLI passes must ignore EOF"
    assert before.st_ino == first.stat().st_ino and before.st_mtime_ns == first.stat().st_mtime_ns
    assert len(list((space / "Previews").glob("*.jpg"))) == 8
    assert not (home / "Library/Application Support/RelayBackups/Workspace/previews-pending.json").exists()
    print("Passed real-worker checkpoint, resume and ordinary CLI EOF", flush=True)


with tempfile.TemporaryDirectory(prefix="ResultsRefresh") as temp:
    environment = {k: v for k, v in os.environ.items() if not k.startswith("BLOOD_DRIVE_TEST")}
    check_controller(Path(temp).resolve(), environment)
    check_worker(Path(temp).resolve(), environment)
