"""Compare two test workers using a simulated online-only file in temporary local pairs.

python3 -B Tests/test_download_perf.py previous/relay-worker current/relay-worker

Times include process startup and a read-only content audit. This measures local
processing with a warm cache. It cannot measure Drive's network throughput.
"""
import json
import os
from pathlib import Path
import resource
import statistics
import subprocess
import sys
import tempfile
import time


def cpu_seconds():
    usage = resource.getrusage(resource.RUSAGE_CHILDREN)
    return usage.ru_utime + usage.ru_stime


def compare(workers, excluded):
    with tempfile.TemporaryDirectory(prefix="BloodDriveRead") as temp:
        home = Path(temp).resolve()
        left, right = home / "Documents", home / "Mirror"
        left.mkdir()
        right.mkdir()
        env = {k: v for k, v in os.environ.items() if not k.startswith("BLOOD_DRIVE_")}
        env.update(HOME=str(home), BLOOD_DRIVE_BACKUP_ROOTS="[]")

        def call(worker, *args):
            result = subprocess.run([worker, "sync", *args], env=env, capture_output=True,
                                    check=True, timeout=60)
            return json.loads(result.stdout.splitlines()[-1])["data"]

        pair = call(workers[0], "link", left, right)["id"]
        remote = right / ("Draft.md" if excluded else "Clip.mp4")
        env["BLOOD_DRIVE_TEST_DATALESS"] = str(remote)
        with remote.open("wb") as f:
            for _ in range(128):
                f.write(bytes(1024 * 1024))
        if excluded:
            (left / remote.name).write_text("password: only-a-test-fixture")
        samples = [[], []]
        for i in range(10):
            for j in ([0, 1] if i % 2 else [1, 0]):
                start, cpu = time.perf_counter(), cpu_seconds()
                report = call(workers[j], "audit", pair)
                sample = (time.perf_counter() - start, cpu_seconds() - cpu)
                assert not report["issues"] and not report["errors"]
                assert report["rows"] == ([] if excluded else [[remote.name, "down"]])
                if i:  # Discard one warm-up per worker.
                    samples[j].append(sample)
        print("Blocked peer" if excluded else "Binary file", "(128 MiB)")
        for name, values in zip(["Before", "After"], samples):
            wall, cpu = (statistics.median(column) * 1000 for column in zip(*values))
            print(f"{name} median wall {wall:.1f} ms, CPU {cpu:.1f} ms")


if __name__ == "__main__":
    workers = [Path(arg).resolve() for arg in sys.argv[1:]]
    if len(workers) != 2 or not all(b"BLOOD_DRIVE_TEST_DATALESS" in w.read_bytes() for w in workers):
        raise SystemExit("Supply two workers built by Tests/build-worker.sh")
    for excluded in [False, True]:
        compare(workers, excluded)
