"""Stop the test worker at precise persistence boundaries on disposable folders.

python3 -B Tests/test_interruptions.py /absolute/path/to/test-worker-build-directory

Requires the artifacts of Tests/build-worker.sh. The injected source and test
process only exist inside a temporary folder. No production test switch, account,
or cloud provider is used. This models process exits and failed space checks,
not power loss or a volume that is really full.
"""
from pathlib import Path
import json
import os
import shutil
import subprocess
import sys
import tempfile

base = Path(__file__).resolve().parents[1]
build = Path(sys.argv[1]).resolve()
normal = build / 'relay-worker'
assert b'BLOOD_DRIVE_TEST_PROVIDER' in normal.read_bytes()
assert all((build / name).is_file() for name in ('Native.o', 'core.a', 'RelayCore.h'))

def add_after(text, anchor, snippet):
    assert text.count(anchor) == 1, anchor
    return text.replace(anchor, anchor + '\n' + snippet)

def binary(folder):
    copy = folder / 'Worker'
    shutil.copytree(base / 'Worker', copy)
    files = copy / 'Files.swift'
    code = files.read_text()
    code = add_after(code, '    try check(rl_space(d, src.stat.size), "Insufficient disk space")', '''
    let drill = ProcessInfo.processInfo.environment["DRILL"] ?? ""
    let testingDestination = ProcessInfo.processInfo.environment["DESTINATION"] == dest
    if (drill == "full" && testingDestination) || (drill == "recoveryFull" && dest.hasPrefix(state + "/Recovery/")) {
        try check(ENOSPC, "Save test file")
    }''')
    code = add_after(code, '    try writeStage(from, src.stat, staging, tmp, allowClone: false)', '''
    if drill == "stage" && testingDestination { _exit(88) }''')
    code = add_after(code, 'if renameatx_np(staging, tmp, d, name, UInt32(RENAME_SWAP)) != 0 { try check(errno, "Exchange file") }', '''
        if drill == "swap" && testingDestination { _exit(88) }''')
    code = add_after(code, 'if renameatx_np(src, name, staging, temp, UInt32(RENAME_EXCL)) != 0 { try check(errno, "Stage removal") }', '''
    if ProcessInfo.processInfo.environment["DRILL"] == "archive" { _exit(88) }''')
    files.write_text(code)
    sync = copy / 'Sync.swift'
    sync.write_text(add_after(sync.read_text(), '        next.pruneBatches()', '''
        if ProcessInfo.processInfo.environment["DRILL"] == "beforeIndex" { _exit(88) }'''))
    exe = folder / 'interrupted'
    subprocess.run(['swiftc', '-swift-version', '5', '-target', 'arm64-apple-macos26.0',
                    '-parse-as-library', '-j', '2', '-DTESTING', '-I', build,
                    '-import-objc-header', copy/'Native.h', *sorted(copy.glob('*.swift')),
                    build/'Native.o', build/'core.a', '-larchive', '-o', exe], check=True)
    return exe

def exercise(exe, folder, point, removal=False, reverse=False):
    folder.mkdir()
    left, right = folder/'Documents', folder/'Mirror'
    left.mkdir()
    right.mkdir()
    source, dest = (right, left) if reverse else (left, right)
    side = 'mac' if reverse else 'drive'
    env = {k:v for k,v in os.environ.items() if not k.startswith('BLOOD_DRIVE_')}
    env.update(HOME=str(folder), BLOOD_DRIVE_BACKUP_ROOTS='[]', DESTINATION=str(dest))
    def call(kind, *args, drill=False):
        attempt = subprocess.run([exe if drill else normal, 'sync', kind, *args],
                                 env={**env, 'DRILL': point if drill else ''},
                                 capture_output=True, timeout=45)
        if drill and point not in ['full', 'recoveryFull']:
            assert attempt.returncode == 88, (point, attempt.returncode, attempt.stdout[-500:])
            return
        assert attempt.returncode == 0, (kind, attempt.stdout[-500:], attempt.stderr[-500:])
        return json.loads(attempt.stdout.splitlines()[-1])['data']
    tag = call('link', left, right)['id']
    name = 'Plan.txt'
    old, new = b'Original version', b'Revision'
    (source/name).write_bytes(old)
    if removal:
        for i in range(7):
            (source/f'Stay-{i}.txt').write_bytes(old)
    assert call('run', tag)['errors'] == 0
    assert (dest/name).read_bytes() == old
    failed = point in ('full', 'recoveryFull')
    if removal:
        for p in source.glob('*.txt'):
            p.unlink()
        report = call('run', tag)
        assert report['held'] == 8 and report['timed'] == 0
        row = next(r for r in report['removals'] if r['name'] == name)
        result = call('review', tag, 'remove', side, report['batch'], row['id'], drill=True)
        assert (dest/name).exists() == failed
        if failed:
            assert result['errors'] == 1 and (dest/name).read_bytes() == old
        refreshed = call('run', tag)
        assert refreshed['errors'] == 0, refreshed['issues']
        assert refreshed['timed'] == 0 and refreshed['held'] == (8 if failed else 7), refreshed
        for i in range(7):
            assert (dest/f'Stay-{i}.txt').read_bytes() == old
        assert not (source/name).exists()
        if not failed:
            assert not (dest/name).exists()
    else:
        (source/name).write_bytes(new)
        result = call('run', tag, drill=True)
        assert (source/name).read_bytes() == new
        assert (dest/name).read_bytes() == (old if point in ('stage', 'full', 'recoveryFull') else new)
        if failed:
            assert result['errors'] == 1
        refreshed = call('run', tag)
        assert not any(refreshed[k] for k in ['errors', 'waiting', 'conflicts', 'removed'])
        assert (source/name).read_bytes() == (dest/name).read_bytes() == new
    versions = call('recovery', tag)['items']
    if not (removal and failed):
        assert any(v['name'] == name and Path(v['path']).read_bytes() == old for v in versions)
    # A forced exit bypasses defer. Old staging files are deliberately
    # ignored rather than guessing whether a concurrent writer owns them.
    temporary = list(folder.rglob('.relay-tmp-*'))
    expected = {'archive': old, 'swap': old, 'stage': new}
    assert len(temporary) == int(point in expected), (point, temporary)
    for file in temporary:
        assert file.read_bytes() == expected[point] and str(source) not in str(file)
    state = folder/'Library/Application Support/RelayBackups/Pairs'/tag
    assert '.relay-tmp-' not in (state/'index.json').read_text()
    print('Verified', 'removal' if removal else 'replacement', side, point, flush=True)

with tempfile.TemporaryDirectory(prefix='BloodDriveInterruption') as temp:
    root = Path(temp).resolve()
    probe = binary(root)
    for is_removal, points in [(False, ('stage','swap','beforeIndex','full','recoveryFull')),
                                (True, ('archive','beforeIndex','recoveryFull'))]:
        for point in points:
            for reverse in [False, True]:
                exercise(probe, root/f'case-{int(is_removal)}-{point}-{int(reverse)}',
                         point, is_removal, reverse)
    print('All 16 forced-exit and failed-space cases passed.')
