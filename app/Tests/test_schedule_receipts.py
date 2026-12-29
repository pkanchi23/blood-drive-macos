"""Run with a -DTESTING worker. Every file, account and provider response is synthetic."""
import json
import os
import resource
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path

worker = Path(sys.argv[1]).resolve()
assert b'BLOOD_DRIVE_TEST_PROVIDER' in worker.read_bytes(), 'Use a -DTESTING worker. Never run against a live provider.'

provider = """#!/bin/sh
set -eu
[ "$1" = evaluate ]
case "$2" in "$HOME"/*) ;; *) exit 1 ;; esac
printf '%s\\n' "$2" >> "$HOME/queries"
read -r mode < "$HOME/status"
uploaded=1
sharing=0
paused=0
if [ -f "$2" ]; then
    case "$mode" in
        waiting) uploaded=0 ;;
        paused) paused=1 ;;
        shared) sharing=1 ;;
        incomplete) printf 'isUploaded = 1;\\n'; exit 0 ;;
        timeout) exec /bin/sleep 12 ;;
        duplicate) printf 'isShared = 1;\\n' ;;
        localedit) printf 'new edit' >> "$HOME/Desktop/${2##*/}" ;;
        driveedit) printf 'new edit' >> "$2" ;;
        blocked) exit 2 ;;
        relink) /bin/mv "$HOME/other-account" "$PAIR_CONFIG" ;;
        rename) /bin/mv "$2" "$2.moved" ;;
    esac
fi
printf 'isUploaded = %d;\\nisUploading = 0;\\nisShared = %d;\\nisTrashed = 0;\\nisExcludedFromSync = 0;\\nhasUnresolvedConflicts = 0;\\nisSyncPaused = %d;\\n' "$uploaded" "$sharing" "$paused"
"""


def call(*args, fail=False):
    if 'PAIR_CONFIG' in env:
        assert state.is_relative_to(home)
    result = subprocess.run([worker, 'sync', *args], env=env, capture_output=True, text=True, timeout=60)
    assert (result.returncode != 0) == fail, (args, result.stderr, result.stdout[-800:])
    reply = json.loads(result.stdout.splitlines()[-1])
    return reply.get('data', reply)


def status(value='ok'):
    (home/'status').write_text(value+'\n')
    (home/'queries').write_text('')


def queries():
    return (home/'queries').read_text().splitlines()


def prepare(d, count):
    global local, drive, home, state, tag, env, cloud, report, index
    home = Path(d).resolve()
    local = home/'Desktop'
    drive = home/'Library/CloudStorage/GoogleDrive-test@example.invalid/My Drive/Fixture'
    local.mkdir(parents=True)
    drive.mkdir(parents=True)
    fake = home/'provider'
    fake.write_text(provider)
    fake.chmod(0o700)
    env = {**os.environ, 'HOME':str(home), 'BLOOD_DRIVE_TEST_PROVIDER':str(fake)}
    for i in range(count):
        name = f'item-{i:04d}.pdf'
        for root in (local, drive):
            (root/name).write_text(f'paired item {i}')
    status()
    tag = call('link',local,drive)['id']
    state = home/'Library/Application Support/RelayBackups/Pairs'/tag
    env['PAIR_CONFIG'] = str(state/'pair.json')
    cloud = state/'cloud.json'
    report = state/'report.json'
    index = state/'index.json'
    status()
    r = call('run', tag)
    assert r['count'] == count and r['cloudQueued'] == count
    assert all(Path(q).is_dir() for q in queries()), 'A comparison launched per-file checks'
    return r


def reset():
    if cloud.exists():
        cloud.unlink()
    status()
    call('run', tag)
    status()


def test_receipts():
    with tempfile.TemporaryDirectory(prefix='BDReceipt') as d:
        r = prepare(d, 29)
        # An unrelated forbidden rule would fail an inventory, proving receipts bypass scans.
        (local/'.relayignore').write_bytes(b'\xff\xfe')
        before = index.read_bytes()
        status()
        one = call('receipts', tag)
        assert len(queries()) == 24 and one['cloudConfirmed'] == 24 and one['cloudQueued'] == 5
        assert one['at'] == r['at'] and one['elapsedMS'] == r['elapsedMS']
        assert one.get('completedAt') == r.get('completedAt') and one['receiptAt'] >= one['at']
        status()
        two = call('receipts', tag)
        assert len(queries()) == 5 and two['cloudConfirmed'] == 29 and two['cloudPending'] == 0
        assert two['receiptDue'] == 0 and two['oldestReceiptAt'] <= two['receiptAt']
        assert index.read_bytes() == before
        stamps = [p.stat().st_mtime_ns for p in (report, index, cloud)]
        status()
        call('receipts', tag)
        assert not queries()
        assert stamps == [p.stat().st_mtime_ns for p in (report, index, cloud)], 'No-op rewrote status'
        # Simulate a crash after cloud.json committed and before report.json
        # did. The next invocation must reconcile counts without any new query.
        report.write_text(json.dumps(one))
        recovered = call('receipts', tag)
        assert not queries() and recovered['cloudConfirmed'] == 29 and recovered['cloudPending'] == 0
        assert recovered['at'] == r['at']
        (local/'.relayignore').unlink()
        # A cached acknowledgement must survive a normal comparison without a process per file.
        status()
        same = call('run', tag)
        assert same['cloudConfirmed'] == 29 and same['receiptAt'] == two['receiptAt']
        assert all(Path(q).is_dir() for q in queries())
        # Simulate a legacy receipt from the same pair. Rebind it once to the complete identity.
        prior = json.loads(cloud.read_bytes())
        legacy = {k: {f:v[f] for f in ('sha','stat','at','status')} for k,v in prior.items()}
        cloud.write_text(json.dumps(legacy))
        assert call('run', tag)['cloudConfirmed'] == 29
        assert all('scope' in v for v in json.loads(cloud.read_bytes()).values())
        # A new generation must not pick up the previous generation's evidence.
        path = state/'pair.json'
        pair = json.loads(path.read_bytes())
        pair['created'] += 60
        path.write_text(json.dumps(pair))
        changed = call('run', tag)
        assert changed['cloudConfirmed'] == 0 and changed['cloudQueued'] == 29
        status('waiting')
        call('receipts',tag)
        assert not any('priorUpload' in v for v in json.loads(cloud.read_bytes()).values())
        print('Passed 24-check cap, zero walks, idle no-op, date preservation, migration and relink')

    with tempfile.TemporaryDirectory(prefix='BDReceipt') as d:
        prepare(d, 1)
        for mode, field in [('incomplete', 'cloudUnknown'), ('paused', 'cloudUnknown'),
                            ('duplicate', 'cloudUnknown'), ('shared', 'cloudErrors'),
                            ('waiting', 'cloudWaiting'), ('blocked', 'cloudUnknown')]:
            reset()
            status(mode)
            r = call('receipts', tag)
            assert r[field] == 1 and r['cloudConfirmed'] == 0 and r['cloudPending'] == 1
            assert r['receiptDue'] > time.time()+5
            status()
            retry = call('receipts', tag)
            assert not queries() and retry['receiptDue'] == r['receiptDue']
        reset()
        status('timeout')
        start = time.perf_counter()
        delayed = call('receipts',tag)
        assert delayed['cloudUnknown'] == 1 and time.perf_counter() - start < 5
        reset()
        status('relink')
        relink = json.loads((state/'pair.json').read_bytes())
        relink['right'] = str(drive).replace('test@example.invalid','new@example.invalid')
        relink['created'] += 1
        (home/'other-account').write_text(json.dumps(relink))
        before = report.read_bytes()
        call('receipts', tag, fail=True)
        assert report.read_bytes() == before and not cloud.exists()
        print('Passed incomplete, ambiguous, shared, offline, paused, timeout and retry outcomes')

    for mode in ('localedit', 'driveedit', 'rename'):
        with tempfile.TemporaryDirectory(prefix='BDReceipt') as d:
            prepare(d, 1)
            status(mode)
            response = call('receipts', tag)
            assert response['cloudConfirmed'] == 0 and response['cloudUnknown'] == 1
            assert 'receiptAt' not in response
            assert json.loads(cloud.read_bytes())['item-0000.pdf']['status'] == 'unknown'
        print('Discarded response during', mode)

    with tempfile.TemporaryDirectory(prefix='BDReceipt') as d:
        prepare(d, 1)
        ack = call('receipts',tag)
        for f in (local,drive):
            (f/'item-0000.pdf').write_text('new version')
        changed = call('run',tag)
        assert changed['cloudConfirmed'] == 0 and changed['cloudQueued'] == 1
        assert 'receiptAt' not in changed
        status('waiting')
        pending = call('receipts', tag)
        check = json.loads(cloud.read_bytes())['item-0000.pdf']
        assert check['priorUpload'] == ack['receiptAt'] and check['priorSHA'] != check['sha']
        assert pending['cloudConfirmed'] == 0
        print('Kept the last positive report only as previous-version evidence')


def benchmark(count=3200, samples=11):
    # Alternate a full comparison with an isolated status retry of the same
    # pending item. Both include one local provider process and a report commit.
    # These are two paths through this build, not a benchmark of an older release.
    with tempfile.TemporaryDirectory(prefix='BDBench') as d:
        prepare(d, count)
        snapshot = json.loads(index.read_bytes())['items']
        seed = {k:{'sha':v['sha'], 'stat':v['stat'][1], 'status':'uploaded', 'at':time.time()-86400}
                for k,v in snapshot.items()}
        cloud.write_text(json.dumps(seed))
        assert call('run',tag)['cloudConfirmed'] == count
        checks = json.loads(cloud.read_bytes())
        checks['item-0000.pdf'].update(status='waiting', at=time.time()-3600)
        pending = json.dumps(checks).encode()
        cloud.write_bytes(pending)
        setup = call('run',tag)
        assert setup['cloudWaiting'] == 1 and len(setup['receiptWindow']['items']) == 1
        original = report.read_bytes()
        base_time = cloud.stat().st_mtime_ns
        numbers = {'comparison_ms':[], 'receipt_ms':[], 'comparison_cpu_ms':[], 'receipt_cpu_ms':[]}
        def cpu_seconds():
            r = resource.getrusage(resource.RUSAGE_CHILDREN)
            return r.ru_utime + r.ru_stime
        for i in range(samples+1):
            for mode in (['run','receipts'] if i%2 == 0 else ['receipts','run']):
                report.write_bytes(original)
                status()
                cpu = cpu_seconds()
                t0 = time.perf_counter_ns()
                output = call(mode, tag)
                ms = (time.perf_counter_ns()-t0) / 1e6
                cpu_ms = (cpu_seconds()-cpu)*1e3
                if mode == 'receipts':
                    assert output['cloudConfirmed'] == count and queries() == [str(drive/'item-0000.pdf')]
                    assert output['at'] == setup['at']
                    assert cloud.stat().st_mtime_ns == base_time
                    label = 'receipt_ms'
                else:
                    assert output['cloudWaiting'] == 1 and all(Path(p).is_dir() for p in queries())
                    label = 'comparison_ms'
                if i:
                    numbers[label].append(round(ms,2))
                    numbers[label.replace('_ms','_cpu_ms')].append(round(cpu_ms,2))
        # A completed compact retry becomes normal evidence on the next full scan.
        report.write_bytes(original)
        status()
        assert call('receipts',tag)['cloudConfirmed'] == count
        file_status = call('check-file',local/'item-0000.pdf')
        assert file_status['confirmed'] and file_status['state'] == 'uploaded'
        assert queries() == [str(drive/'item-0000.pdf')]
        assert call('run', tag)['cloudConfirmed'] == count
        assert json.loads(cloud.read_bytes())['item-0000.pdf']['status'] == 'uploaded'
        assert 'receiptWindow' not in json.loads(report.read_bytes())
        result = dict(files_per_side=count, samples_per_case=samples, provider='synthetic', samples=numbers)
        for k,v in numbers.items():
            result['median_'+k] = round(statistics.median(v),2)
        print(json.dumps(result))


if __name__ == '__main__':
    test_receipts()
    if '--bench' in sys.argv:
        benchmark()
