"""Run worker safety tests under isolated HOMEs. No test touches a real Drive.

Set RELAY_WORKER to the worker under test. BLOOD_DRIVE_BASELINE can point to the
0.3.1 worker to exercise genuine upgrade and downgrade behavior on local fixtures.
Provider scenarios are enabled only when the binary contains the -DTESTING hook.
"""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest

WORKER = Path(os.environ['RELAY_WORKER']).resolve()
BASELINE = os.environ.get('BLOOD_DRIVE_BASELINE')
STUBBED = b'BLOOD_DRIVE_TEST_PROVIDER' in WORKER.read_bytes()


class Fixture(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix='BDReview')
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name).resolve()
        self.env = {**os.environ, 'HOME': str(self.home), 'BLOOD_DRIVE_BACKUP_ROOTS': '[]'}
        for name in ('BLOOD_DRIVE_TEST_PROVIDER', 'BLOOD_DRIVE_TEST_DATALESS'):
            self.env.pop(name, None)
        self.left = self.home / 'Documents'
        self.right = self.home / 'Mirror'
        self.state = self.home / 'Library/Application Support/RelayBackups'
        self.left.mkdir()
        self.configure()
        self.right.mkdir(parents=True)
        self.tag = self.sync('link', self.left, self.right)['id']
        self.pair = self.state / 'Pairs' / self.tag

    def configure(self):
        pass

    def sync(self, *args, fail=False, worker=WORKER):
        result = subprocess.run([worker, 'sync', *args], env=self.env, text=True,
                                capture_output=True, timeout=40)
        self.assertEqual(result.returncode, int(fail), (args, result.stdout[-1500:], result.stderr[-500:]))
        final = json.loads(result.stdout.splitlines()[-1])
        self.assertEqual(final['kind'], 'error' if fail else 'result')
        return final['text' if fail else 'data']

    def cmd(self, action='run', *args, **kwargs):
        return self.sync(action, self.tag, *args, **kwargs)

    def review(self, report, verb, side, *names, **kwargs):
        ids = {r['name']: r['id'] for r in report['removals']}
        return self.cmd('review', verb, side, report['batch'], *(ids[n] for n in names), **kwargs)

    def age(self):
        path = self.pair / 'index.json'
        index = json.loads(path.read_text())
        for item in index['pending'].values():
            item['since'] -= 600
        path.write_text(json.dumps(index))

    def snapshot(self):
        return {str(p): (p.stat().st_mtime_ns, p.read_bytes() if p.is_file() else None)
                for p in self.home.rglob('*')}

    def put(self, rel, value='latest', side=None):
        path = (side or self.left) / rel
        path.parent.mkdir(exist_ok=True, parents=True)
        path.write_text(value)
        return path

    def loss(self, name='Trip.pdf', side=None):
        self.put(name)
        result = self.cmd()
        self.assertEqual(result['errors'], 0, result)
        ((side or self.left) / name).unlink()
        return self.cmd()


class Review(Fixture):
    def test_verify_audit_and_previews_never_apply_any_changes(self):
        self.put('edit.txt', 'v1')
        self.loss()
        self.age()
        self.put('edit.txt', 'v2')
        self.put('new.txt')
        self.put('other.txt', side=self.right)
        before = self.snapshot()
        for mode in ['verify', 'audit', 'preview', 'peek']:
            result = self.cmd(mode)
            self.assertTrue(result['readOnly'])
            self.assertEqual((result['up'], result['down'], result['removed']), (0, 0, 0))
            self.assertEqual(len(result['rows']), 4)
            self.assertEqual(self.snapshot(), before, mode)

    def test_timed_hold_persists_across_pause_restart_and_downgrade(self):
        report = self.loss()
        self.assertEqual((report['timed'], report['held'], report['matched']), (1, 0, 0))
        row = report['removals'][0]
        self.assertEqual((row['missing'], row['survivor']), ('mac', 'drive'))
        self.assertEqual(row['deadline'], row['since'] + 300)
        self.assertEqual(row['deadline'], report['deadline'])
        self.cmd('pause')
        held = self.review(report, 'hold', 'drive', 'Trip.pdf')
        self.assertEqual((held['deadline'], held['timed'], held['held']), (0, 0, 1))
        self.review(held, 'remove', 'drive', 'Trip.pdf', fail=True)
        self.cmd('resume')
        legacy = json.loads((self.pair / 'pair.json').read_text())
        self.assertEqual((legacy['enabled'], legacy['paused']), (False, True))
        self.assertFalse(self.sync('list')[0]['paused'])
        self.age()
        if BASELINE:
            self.cmd('run', worker=BASELINE, fail=True)
            self.cmd('resume', worker=BASELINE, fail=True)
        result = self.cmd()
        self.assertEqual((result['held'], result['removed']), (1, 0))
        self.cmd('approve', result['batch'], fail=True)
        self.assertTrue((self.right / 'Trip.pdf').exists())
        restored = self.review(result, 'recover', 'mac', 'Trip.pdf')
        self.assertEqual((restored['waiting'], restored['down']), (0, 1))
        self.assertEqual((self.left / 'Trip.pdf').read_text(), 'latest')
        self.assertTrue(json.loads((self.pair / 'pair.json').read_text())['enabled'])

    def test_late_hold_reports_resolution_instead_of_claiming_success(self):
        original = self.loss()
        self.review(original, 'remove', 'drive', 'Trip.pdf')
        late = self.review(original, 'hold', 'drive', 'Trip.pdf', fail=True)
        self.assertIn('Drive copy already moved to local Recovery', late)
        self.assertEqual(len(self.cmd('recovery')['items']), 1)
        second = self.loss('Replacement.pdf', side=self.right)
        self.review(second, 'recover', 'drive', 'Replacement.pdf')
        late = self.review(second, 'hold', 'mac', 'Replacement.pdf', fail=True)
        self.assertIn('Drive copy was already put back', late)

    def test_partial_mixed_batch_never_applies_unrelated_queued_changes(self):
        for i in range(16):
            self.put(str(i), str(i))
        self.cmd()
        for i in range(8):
            ((self.left if i < 6 else self.right) / str(i)).unlink()
        report = self.cmd()
        self.assertEqual(report['held'], 8)
        original = report['batch']
        self.put('extra')
        self.put('new-on-drive', side=self.right)
        self.put('12', 'queued edit')
        self.review(report, 'recover', 'mac', '0', '6', fail=True)
        self.review(report, 'recover', 'mac', '0', '0', fail=True)
        self.review(report, 'remove', 'mac', '0', fail=True)
        self.cmd('approve', original, fail=True)
        r = self.review(report, 'recover', 'mac', '0', '2', '4', '5')
        self.assertEqual((r['held'], r['timed'], r['down'], r['up']), (4, 0, 4, 0))
        self.review(report, 'remove', 'drive', '1', fail=True)
        r = self.review(r, 'remove', 'mac', '6', '7')
        self.assertEqual((r['removed'], r['held']), (2, 2))
        self.assertTrue(all(x['batch'] == original for x in r['removals']))
        self.assertFalse((self.left / '6').exists())
        self.assertFalse((self.left / '7').exists())
        self.assertFalse((self.right / 'extra').exists())
        self.assertFalse((self.left / 'new-on-drive').exists())
        self.assertEqual((self.right / '12').read_text(), '12')
        self.assertEqual(len(self.cmd('recovery')['items']), 2)
        self.age()
        if BASELINE:
            self.cmd('run', worker=BASELINE, fail=True)
        self.assertEqual(self.cmd()['held'], 2)
        for i in ('1', '3'):
            self.assertTrue((self.right / i).is_file())
        self.assertTrue((self.right / 'extra').exists())

    def test_review_policy_is_immediate_and_switching_back_keeps_holds(self):
        self.loss()
        self.assertEqual(self.cmd('policy', 'review')['removalPolicy'], 'review')
        report = json.loads((self.pair / 'report.json').read_text())
        self.assertEqual((report['held'], report['timed']), (1, 0))
        self.cmd('policy', 'timed')
        self.age()
        self.assertEqual(self.cmd()['held'], 1)
        self.assertEqual(self.loss('Another.pdf')['timed'], 1)

    def test_interrupted_guard_is_recovered_without_restarting_an_expired_timer(self):
        self.loss()
        self.age()
        config = self.pair / 'pair.json'
        settings = json.loads(config.read_text())
        # Interruption after the disabled guard reached disk, before the index update.
        settings.update(enabled=False, paused=True, protectedEnabled=True, protectedPaused=False)
        config.write_text(json.dumps(settings))
        report = self.cmd()
        self.assertEqual((report['held'], report['removed']), (1, 0))
        self.assertTrue((self.right / 'Trip.pdf').exists())
        (self.pair / 'index.json').unlink()
        self.cmd('run', fail=True)
        self.cmd('policy', 'timed', fail=True)
        self.assertFalse((self.left / 'Trip.pdf').exists())
        self.assertFalse((self.pair / 'index.json').exists())

    def test_reversed_direction_does_not_release_a_hold(self):
        held = self.review(self.loss(), 'hold', 'drive', 'Trip.pdf')
        self.put('Trip.pdf')
        (self.right / 'Trip.pdf').unlink()
        self.review(held, 'remove', 'drive', 'Trip.pdf', fail=True)
        changed = self.cmd()
        self.assertEqual((changed['held'], changed['removals'][0]['missing']), (1, 'drive'))
        self.age()
        self.assertEqual(self.cmd()['removed'], 0)
        self.assertTrue((self.left / 'Trip.pdf').exists())

    def test_exclusion_suspends_a_hold_without_releasing_it(self):
        held = self.review(self.loss(), 'hold', 'drive', 'Trip.pdf')
        rule = self.put('.relayignore', 'Trip.pdf\n')
        report = self.cmd()
        self.assertEqual((report['waiting'], report['suspendedRemovals']), (0, 1))
        rule.unlink()
        self.age()
        current = self.cmd()
        self.assertEqual((current['held'], current['removed']), (1, 0))
        self.review(held, 'remove', 'drive', 'Trip.pdf', fail=True)
        self.assertTrue((self.right / 'Trip.pdf').exists())

    def test_same_content_new_signature_or_rule_requires_new_decision(self):
        self.cmd('policy', 'review')
        report = self.loss()
        self.put('Trip.pdf', side=self.right)
        self.review(report, 'remove', 'drive', 'Trip.pdf', fail=True)
        fresh = self.cmd()
        self.put('.relayignore', 'Trip.pdf\n')
        self.review(fresh, 'remove', 'drive', 'Trip.pdf', fail=True)
        self.assertTrue((self.right / 'Trip.pdf').exists())
        self.assertEqual(self.cmd()['waiting'], 0)

    def test_stale_or_replaced_roots_and_unknown_rows_are_refused(self):
        r = self.loss()
        self.cmd('review', 'remove', 'drive', r['batch'], 'invalid', fail=True)
        self.right.rename(self.home / 'Original')
        self.right.mkdir()
        self.put('Trip.pdf', side=self.right)
        self.review(r, 'remove', 'drive', 'Trip.pdf', fail=True)
        self.assertTrue((self.right / 'Trip.pdf').exists())

    def test_recovery_failure_preserves_last_copy(self):
        self.cmd('policy', 'review')
        r = self.loss()
        (self.state / 'Recovery').symlink_to(self.home)
        updated = self.review(r, 'remove', 'drive', 'Trip.pdf')
        self.assertEqual((updated['held'], updated['errors'], updated['removed']), (1, 1, 0))
        self.assertTrue((self.right / 'Trip.pdf').exists())

    def test_restore_is_verified_separate_and_survives_unlink(self):
        r = self.loss('Notes/Trip.pdf')
        done = self.review(r, 'remove', 'drive', 'Notes/Trip.pdf')
        self.assertEqual((done['removed'], done['waiting']), (1, 0))
        archive = self.cmd('recovery')
        saved = archive['items'][0]
        self.assertEqual((archive['bytes'], saved['name'], saved['side']), (6, 'Notes/Trip.pdf', 'drive'))
        self.assertTrue(saved['at'] > 0)
        out = self.home / 'Restored'
        out.mkdir()
        alias = self.home / 'Alias'
        alias.symlink_to(out)
        for dest in (alias, self.left, self.right, self.state, Path(saved['path']).parent):
            self.cmd('restore-copy', saved['id'], dest, fail=True)
        self.env['BLOOD_DRIVE_BACKUP_ROOTS'] = json.dumps([str(out)])
        self.cmd('restore-copy', saved['id'], out, fail=True)
        self.env['BLOOD_DRIVE_BACKUP_ROOTS'] = '[]'
        settings = self.home / 'Library/Preferences/app.relayfiles.desktop.plist'
        settings.parent.mkdir(parents=True)
        settings.write_bytes(plistlib.dumps({'automatic': [str(out)]}))
        self.cmd('restore-copy', saved['id'], out, fail=True)
        settings.unlink()
        self.cmd('unlink')
        self.assertFalse(self.sync('list'))
        self.assertFalse(self.sync('list', 'all')[0]['enabled'])
        self.assertEqual(self.cmd('recovery'), archive)
        result = self.cmd('restore-copy', saved['id'], out)
        self.assertEqual(Path(result['path']).read_text(), 'latest')
        (out / 'Trip.pdf').write_text('keep')
        self.cmd('restore-copy', saved['id'], out, fail=True)
        self.assertEqual((out / 'Trip.pdf').read_text(), 'keep')
        (out / 'Trip.pdf').unlink()
        Path(saved['path']).write_text('changed')
        self.cmd('restore-copy', saved['id'], out, fail=True)
        self.assertFalse((out / 'Trip.pdf').exists())

    @unittest.skipUnless(BASELINE, 'Provide the original Relay 0.3.1 worker')
    def test_old_batch_that_shrank_before_first_upgrade_scan_stays_held(self):
        for i in range(8):
            self.put(str(i))
        self.cmd('run', worker=BASELINE)
        for p in self.left.iterdir():
            p.unlink()
        batch = self.cmd('run', worker=BASELINE)['batch']
        self.age()
        for i in range(7):
            self.put(str(i))
        r = self.cmd()
        self.assertEqual((r['held'], r['removed'], r['removals'][0]['batch']), (1, 0, batch))
        self.cmd('run', worker=BASELINE, fail=True)
        self.assertTrue((self.right / '7').exists())


@unittest.skipUnless(STUBBED, 'Requires local stubs in a -DTESTING binary')
class ProviderSafety(Fixture):
    def configure(self):
        self.right = self.home / 'Library/CloudStorage/GoogleDrive-fixture@example.invalid/My Drive/Bundle/Pair'
        stub = self.home / 'fake-provider'
        stub.write_text("""#!/bin/sh
set -eu
test "$1" = evaluate
shared=0
if test "$2" = "$BAD_PATH"; then
    case "$FLAGS" in
        shared) shared=1 ;;
        unknown) exit 0 ;;
        incomplete) echo 'isShared = 0;'; exit 0 ;;
        stage)
            for f in "$HOME/Library/Application Support/RelayBackups/Staging"/.relay-tmp-*; do
                if test -e "$f"; then shared=1; fi
            done ;;
    esac
fi
echo "isShared = $shared;"
printf '%s\\n' 'isTrashed = 0;' 'isExcludedFromSync = 0;' 'hasUnresolvedConflicts = 0;' 'isUploaded = 1;' 'isUploading = 0;'
""")
        stub.chmod(0o700)
        self.env.update(BLOOD_DRIVE_TEST_PROVIDER=str(stub), BAD_PATH='', FLAGS='')

    def test_shared_subfolder_existing_file_and_parent_change(self):
        self.assertEqual(self.sync('list')[0]['removalPolicy'], 'review')
        self.put('Sub/Plan.pdf')
        (self.right / 'Sub').mkdir()
        self.env.update(BAD_PATH=str(self.right / 'Sub'), FLAGS='shared')
        self.assertGreater(self.cmd()['errors'], 0)
        self.assertFalse((self.right / 'Sub/Plan.pdf').exists())
        self.env['FLAGS'] = ''
        self.assertEqual(self.cmd()['up'], 1)
        self.put('Sub/Plan.pdf', 'update')
        for target in [self.right / 'Sub/Plan.pdf', self.right.parent]:
            self.env.update(BAD_PATH=str(target), FLAGS='shared')
            self.assertGreater(self.cmd()['errors'], 0)
            self.assertEqual((self.right / 'Sub/Plan.pdf').read_text(), 'latest')

    def test_change_during_staging_and_incomplete_flags(self):
        self.put('Sub/Plan.pdf')
        (self.right / 'Sub').mkdir()
        for flags in ['stage', 'incomplete', 'unknown']:
            self.env.update(BAD_PATH=str(self.right / 'Sub'), FLAGS=flags)
            self.assertGreater(self.cmd()['errors'], 0)
            self.assertEqual(list((self.right / 'Sub').iterdir()), [])
        self.assertFalse(list((self.state / 'Staging').iterdir()))

    def test_scoped_restore_checks_actual_drive_parent(self):
        report = self.loss('Sub/Plan.pdf', side=self.right)
        self.env.update(BAD_PATH=str(self.right / 'Sub'), FLAGS='shared')
        self.review(report, 'recover', 'drive', 'Sub/Plan.pdf', fail=True)
        self.assertFalse((self.right / 'Sub/Plan.pdf').exists())
        self.env['FLAGS'] = ''
        self.assertEqual(self.review(report, 'recover', 'drive', 'Sub/Plan.pdf')['up'], 1)

    def test_conflict_does_not_publish_under_shared_parent(self):
        self.put('Sub/Plan.pdf')
        self.cmd()
        self.put('Sub/Plan.pdf', 'first edit')
        self.put('Sub/Plan.pdf', 'second edit', self.right)
        self.env.update(BAD_PATH=str(self.right / 'Sub'), FLAGS='shared')
        self.assertGreater(self.cmd()['errors'], 0)
        for side, value in [(self.left, 'first edit'), (self.right, 'second edit')]:
            self.assertEqual((side / 'Sub/Plan.pdf').read_text(), value)
            self.assertEqual(len(list((side / 'Sub').iterdir())), 1)

    def test_no_placeholder_hydration_in_verify_or_removal(self):
        report = self.loss()
        self.env['BLOOD_DRIVE_TEST_DATALESS'] = str(self.right / 'Trip.pdf')
        v = self.cmd('verify')
        self.assertEqual((v['downloadCount'], v['downloadBytes']), (1, 6))
        self.assertGreater(v['errors'], 0)
        self.review(report, 'remove', 'drive', 'Trip.pdf', fail=True)
        self.assertTrue((self.right / 'Trip.pdf').exists())

    def test_new_online_only_items_are_fetched(self):
        # The real refusal can't be staged here, so the test worker gives it unless
        # the read asked macOS to fetch.
        film = self.put('Results/Cut 1/film.mp4', 'x' * 3_000_000, self.right)
        for item, name in ((film, 'film.mp4'), (film.parent, 'more.txt')):
            self.put('Results/Cut 1/' + name, 'x' * 3_000_000, self.right)
            self.env['BLOOD_DRIVE_TEST_DATALESS'] = str(item)
            r = self.cmd()
            self.assertEqual((r['errors'], r['down'], r['up'], r['removed']), (0, 1, 0, 0), r['issues'])
            self.assertEqual((self.left / 'Results/Cut 1' / name).stat().st_size, 3_000_000)

    def test_local_exclusion_does_not_require_remote_content(self):
        self.put('Note.md', 'password: only-a-test-fixture')
        remote = self.put('Note.md', 'different text', self.right)
        self.env['BLOOD_DRIVE_TEST_DATALESS'] = str(remote)
        # verify refuses to fetch, so even trying to read this placeholder would be an error.
        result = self.cmd('verify')
        self.assertEqual((result['errors'], result['downloadCount'], result['checked']), (0, 0, 0))
        report = self.cmd()
        self.assertEqual((report['up'], report['down'], report['removed'], report['errors']), (0, 0, 0, 0))
        self.assertEqual(remote.read_text(), 'different text')

    def test_download_hash_handles_empty_short_and_chunked_binary_files(self):
        for i, data in enumerate((b'', b'one', bytes(range(256)) * 8201 + b'unaligned')):
            name = f'Clip-{i}.mp4'
            remote = self.right / name
            remote.write_bytes(data)
            self.env['BLOOD_DRIVE_TEST_DATALESS'] = str(remote)
            report = self.cmd()
            self.assertEqual((report['down'], report['errors']), (1, 0), report['issues'])
            row = json.loads((self.pair/'index.json').read_bytes())['items'][name.lower()]
            self.assertEqual(row['sha'], hashlib.sha256(data).hexdigest())
            self.assertEqual((self.left / name).read_bytes(), data)

    def test_download_keeps_text_and_archive_checks(self):
        for name, data in [('Draft.md', 'a' * (1024 * 1024 - 6) + ' password: only-a-test-fixture'),
                           ('Data.zip', 'invalid zip data')]:
            remote = self.put(name, data, self.right)
            self.env['BLOOD_DRIVE_TEST_DATALESS'] = str(remote)
            report = self.cmd()
            self.assertEqual((report['errors'], report['down'], report['up']), (0, 0, 0))
            self.assertFalse((self.left / name).exists())
            self.assertIn(name, [skip[0] for skip in report['skips']])

    def test_placeholder_changed_ctime_never_inherits_digest(self):
        self.put('Trip.pdf', 'before')
        self.cmd()
        path = self.right / 'Trip.pdf'
        mtime = path.stat().st_mtime_ns
        path.write_text('edited')
        os.utime(path, ns=(mtime, mtime))
        self.env['BLOOD_DRIVE_TEST_DATALESS'] = str(path)
        r = self.cmd()
        self.assertEqual((r['matched'], r['pendingCloud'], r['down'], r['cloudConfirmed']), (0, 1, 0, 0))
        self.assertEqual((self.left / 'Trip.pdf').read_text(), 'before')
        self.env.pop('BLOOD_DRIVE_TEST_DATALESS')
        self.assertEqual(self.cmd()['down'], 1)
        self.assertEqual((self.left / 'Trip.pdf').read_text(), 'edited')


@unittest.skipUnless((WORKER.parent / 'rclone').is_file(), 'Include the bundled rclone next to the worker')
class DirectBackupRestore(Fixture):
    """The only configured endpoint is a local alias inside the disposable home."""
    def setUp(self):
        super().setUp()
        self.source = self.home / 'Project'
        self.source.mkdir()
        (self.source / 'invoice.pdf').write_text('copy me')
        self.output = self.home / 'Independent'
        self.output.mkdir()
        self.alias = self.home / 'Alias'
        self.alias.mkdir()
        (self.state / 'account.json').write_text('{"id":"localtest"}')
        (self.state / 'google.conf').write_text('[relay]\ntype = alias\nremote = ' + str(self.alias) + '\n')

    def backup(self, action, *args, fail=False):
        result = subprocess.run([WORKER, 'backup', action, self.source, *args], env=self.env, text=True,
                                capture_output=True, timeout=60)
        self.assertEqual(result.returncode, int(fail), (result.stdout[-1200:], result.stderr[-500:]))
        return json.loads(result.stdout.splitlines()[-1])

    def test_direct_restore_cannot_reenter_a_managed_root(self):
        self.assertEqual(self.backup('backup')['kind'], 'complete')
        linked_child = self.left / 'Another folder'
        linked_child.mkdir()
        for path in [self.left, self.right, linked_child, self.source, self.state]:
            self.assertEqual(self.backup('restore', path, fail=True)['kind'], 'error')
        self.env['BLOOD_DRIVE_BACKUP_ROOTS'] = json.dumps([str(self.output)])
        self.assertEqual(self.backup('restore', self.output, fail=True)['kind'], 'error')
        self.assertEqual(list(self.output.iterdir()), [])
        self.env['BLOOD_DRIVE_BACKUP_ROOTS'] = '[]'
        result = self.backup('restore', self.output)
        self.assertEqual((Path(result['path']) / 'invoice.pdf').read_text(), 'copy me')

    def test_destination_becomes_managed_during_download(self):
        (self.source / 'large.pdf').write_bytes(b'x' * (2 * 1024 * 1024))
        self.assertEqual(self.backup('backup')['kind'], 'complete')
        prefs = self.home / 'Library/Preferences/app.relayfiles.desktop.plist'
        prefs.parent.mkdir(parents=True)
        proc = subprocess.Popen([WORKER, 'backup', 'restore', self.source, self.output, '--quiet'],
                                env=self.env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            for line in proc.stdout:
                if 'Downloading' in line:
                    prefs.write_bytes(plistlib.dumps({'automatic': [str(self.output)]}))
                    break
            output, errors = proc.communicate(timeout=60)
            self.assertTrue(prefs.exists())
            self.assertEqual(proc.returncode, 1, (output, errors))
            self.assertIn('outside sync', json.loads(output.splitlines()[-1])['text'])
            self.assertEqual(list(self.output.iterdir()), [])
            self.assertEqual(list(self.state.glob('stage-*')), [])
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()


if __name__ == '__main__':
    unittest.main()
