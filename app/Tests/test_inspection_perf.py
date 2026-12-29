"""Measure local cached file verdicts with synthetic Google Drive metadata.

Usage: python3 -B Tests/test_inspection_perf.py NEW_TEST_WORKER [EARLIER_TEST_WORKER]
Use optimized -DTESTING binaries and an earlier checker build for a paired
comparison. No real provider, sync run, UI or network access is involved.
"""
import hashlib
import json
import math
import os
from pathlib import Path
import statistics
import subprocess
import sys
import tempfile
import time


def benchmark(workers, files=3200, trials=100):
    for worker in workers:
        if b"BLOOD_DRIVE_TEST_PROVIDER" not in worker.read_bytes():
            raise ValueError("Only an isolated -DTESTING worker can run this benchmark.")
    with tempfile.TemporaryDirectory(prefix="CheckBench") as temp:
        home = Path(temp).resolve()
        left = home / "Desktop"
        right = home / "Library/CloudStorage/GoogleDrive-test@example.invalid/My Drive/Relay/Mac/Desktop"
        left.mkdir()
        right.mkdir(parents=True)
        provider = home / "provider"
        provider.write_text("""#!/bin/sh
[ -d "$2" ] || exit 1
echo 'isShared = 0;'
echo 'isTrashed = 0;'
echo 'isExcludedFromSync = 0;'
echo 'isUploaded = 1;'
echo 'isUploading = 0;'
echo 'hasUnresolvedConflicts = 0;'
""")
        provider.chmod(0o700)
        env = {**os.environ, "HOME": str(home), "BLOOD_DRIVE_TEST_PROVIDER": str(provider),
               "BLOOD_DRIVE_BACKUP_ROOTS": "[]"}
        env.pop("BLOOD_DRIVE_TEST_DATALESS", None)

        def call(worker, *args):
            proc = subprocess.run([worker, "sync", *args], env=env, capture_output=True, text=True, timeout=10)
            if proc.returncode != 0:
                raise RuntimeError((proc.stdout, proc.stderr))
            return json.loads(proc.stdout.splitlines()[-1])["data"]

        def write_stat(path):
            path.write_bytes(b"example")
            value = path.stat()
            return [value.st_size, value.st_mtime_ns, value.st_ctime_ns, value.st_ino]

        pair = call(workers[0], "link", left, right)
        root = home / "Library/Application Support/RelayBackups/Pairs" / pair["id"]
        items, reports = {}, {}
        sha = hashlib.sha256(b"example").hexdigest()
        for i in range(files):
            name = f"Trip {i}.pdf"
            stats = [write_stat(src / name) for src in (left, right)]
            items[name.lower()] = {"name": name, "stat": stats, "sha": sha}
            reports[name.lower()] = {"status": "uploaded", "sha": sha, "stat": stats[1], "at": time.time() - 300}
        (root / "index.json").write_text(json.dumps({"items": items, "roots": pair["roots"], "pending": {}}))
        (root / "cloud.json").write_text(json.dumps(reports))
        # Any unexpected metadata probe will now fail instead of refreshing the answer.
        env.pop("BLOOD_DRIVE_TEST_PROVIDER")
        timings = {worker: [] for worker in workers}
        for n in range(-2, trials):
            for worker in (workers if n % 2 == 0 else reversed(workers)):
                start = time.monotonic()
                result = call(worker, "check-file", left / f"Trip {(n * 79) % files}.pdf")
                elapsed = round(1000 * (time.monotonic() - start), 2)
                if result["state"] != "uploaded" or not result["confirmed"]:
                    raise RuntimeError(result)
                if n >= 0:
                    timings[worker].append(elapsed)
        summary = {"filesPerSide": files, "trialsPerWorker": trials, "workers": []}
        for worker, times in timings.items():
            summary["workers"].append({"worker": worker.name, "medianMS": round(statistics.median(times), 2),
                                       "p95MS": sorted(times)[math.ceil(len(times) * 0.95) - 1], "samplesMS": times})
        return summary


if __name__ == "__main__":
    if len(sys.argv) not in (2, 3):
        raise SystemExit("Pass one optimized test worker and, optionally, a baseline.")
    print(json.dumps(benchmark([Path(x).resolve() for x in sys.argv[1:]]), indent=2))
