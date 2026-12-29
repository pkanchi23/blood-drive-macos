"""Black-box tests for diagnosis and pair setup. All files live in disposable HOMEs.

The Google-shaped fixtures require a worker built with -DTESTING. They never
invoke the actual provider or ask it to evaluate a path on this Mac.
"""
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import tempfile
import unittest


WORKER = Path(os.environ["RELAY_WORKER"]).resolve()
FAKE_PROVIDER = b"BLOOD_DRIVE_TEST_PROVIDER" in WORKER.read_bytes()


class Sandbox(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="BDInspect")
        self.addCleanup(temporary.cleanup)
        self.home = Path(temporary.name).resolve()
        self.env = {**os.environ, "HOME": str(self.home), "BLOOD_DRIVE_BACKUP_ROOTS": "[]"}
        self.env.pop("BLOOD_DRIVE_TEST_DATALESS", None)
        self.env.pop("BLOOD_DRIVE_TEST_PROVIDER", None)
        self.store = self.home / "Library/Application Support/RelayBackups"
        self.local = self.home / "Documents"
        self.local.mkdir()

    def call(self, *args, error=False):
        proc = subprocess.run([WORKER, "sync", *args], env=self.env, text=True,
                              capture_output=True, timeout=30)
        self.assertEqual(proc.returncode, int(error), (args, proc.stdout[-1500:], proc.stderr[-500:]))
        message = json.loads(proc.stdout.splitlines()[-1])
        self.assertEqual(message["kind"], "error" if error else "result")
        return message["text"] if error else message["data"]

    def put(self, path, content="draft"):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content)
        return path

    def pair(self, profile="personal"):
        self.remote.mkdir(parents=True, exist_ok=True)
        self.pid = self.call("link", self.local, self.remote, profile)["id"]
        self.config = self.store / "Pairs" / self.pid

    def snapshot(self):
        return {str(x.relative_to(self.home)): (x.lstat().st_mtime_ns,
                x.read_bytes() if x.is_file() and not x.is_symlink() else None)
                for x in self.home.rglob("*") if x.name != "provider-events"}

    def drive_store(self, name, schema):
        file = self.home / "Library/Application Support/Google/DriveFS" / name
        file.parent.mkdir(parents=True, exist_ok=True)
        store = sqlite3.connect(file, isolation_level=None)
        self.addCleanup(store.close)
        store.execute("pragma journal_mode=wal")
        store.executescript(schema)
        return store

    def drive_roots(self):
        db = self.drive_store("root_preference_sqlite.db", """
          CREATE TABLE roots(root_id, last_seen_absolute_path, account_token, state, sync_type,
                             destination, one_shot, is_my_drive);
        """)
        db.execute("INSERT INTO roots VALUES(1,?,'12345',2,1,1,0,0)", [str(self.local)])
        return db


class DriveActivity(Sandbox):
    def setUp(self):
        super().setUp()
        self.remote = self.home / "Other"
        self.pair()
        self.roots = self.drive_roots()
        self.db = self.drive_store("12345/mirror_sqlite.db", """
          CREATE TABLE root_config(root_id, local_stable_id, root_state, is_my_drive);
          CREATE TABLE mirror_item(local_stable_id INTEGER PRIMARY KEY, parent_local_stable_id,
                                   local_filename, inode, is_root);
          CREATE TABLE queued_uploads(local_stable_id, size);
          INSERT INTO root_config VALUES(1,10,1,0),(2,20,1,0);
          INSERT INTO mirror_item VALUES(10,-1,'Documents',0,1),(20,-2,'Unrelated',0,1),
             (11,10,'Codex',0,0),(12,11,'Work',0,0),(13,12,'hidden-title',0,0),
             (14,12,'another-title',0,0),(15,10,'top-level',0,0),(21,20,'private',0,0);
          INSERT INTO queued_uploads VALUES(13,9),(14,4000000000),(15,7),(21,8000);
        """)
        self.db.execute("UPDATE mirror_item SET inode=? WHERE local_stable_id=10", [self.local.stat().st_ino])

    def test_only_overlapping_roots_and_aggregate_metadata(self):
        self.roots.execute("INSERT INTO roots VALUES(2,?,'12345',2,1,1,0,0)", [str(self.home / "Documents-old")])
        self.put(self.local / "Codex/Work/hidden-title")
        self.call("run", self.pid)
        baseline = self.snapshot()
        self.assertEqual(self.call("drive-activity"), [{"path": str(self.local)}])
        self.assertEqual(self.call("drive-activity", "queue"), [
            {"path": str(self.local), "count": 3, "bytes": 4000000016, "excluded": "Codex", "excludedCount": 2}])
        detail = self.call("check-file", self.local / "Codex/Work/hidden-title")
        self.assertTrue(detail["driveMirror"])
        self.assertFalse(detail["confirmed"])
        self.assertEqual(detail["state"], "excluded")
        # SQLite readers can update coordination bytes in shared memory.
        def durable(snapshot):
            return {k: v for k, v in snapshot.items() if not k.endswith("-shm")}
        self.assertEqual(durable(baseline), durable(self.snapshot()))
        self.db.execute("DELETE FROM queued_uploads")
        self.assertEqual(self.call("drive-activity", "queue"), [
            {"path": str(self.local), "count": 0, "bytes": 0}])

    def test_incomplete_or_invalid_results_never_show_zero(self):
        def unknown():
            self.assertEqual(self.call("drive-activity", "queue"), [{"path": str(self.local)}])
        self.db.execute("INSERT INTO queued_uploads VALUES(404,55)")
        unknown()
        self.db.execute("DELETE FROM queued_uploads")
        self.db.execute("UPDATE mirror_item SET inode=0")
        unknown()
        self.db.execute("DROP TABLE queued_uploads")
        unknown()
        self.call("drive-activity", "erase", error=True)

    def test_inactive_moved_unpaired_and_untrusted_paths(self):
        self.roots.execute("UPDATE roots SET state=0")
        self.assertEqual(self.call("drive-activity"), [])
        self.roots.execute("UPDATE roots SET state=2, account_token='../other'")
        self.assertEqual(self.call("drive-activity"), [])
        self.roots.execute("UPDATE roots SET account_token='12345', last_seen_absolute_path=?",
                           [str(self.local / "Deep")])
        self.assertFalse(self.call("check-file", self.local / "Elsewhere/a.txt")["driveMirror"])
        self.assertTrue(self.call("check-file", self.local / "Deep/b.txt")["driveMirror"])
        self.call("unlink", self.pid)
        self.assertEqual(self.call("drive-activity", "queue"), [])


class FileCheck(Sandbox):
    def setUp(self):
        super().setUp()
        self.remote = self.home / "Other"
        self.pair()

    def test_inside_outside_and_tampered_paths(self):
        outside = self.put(self.home / "Documents-old/secret.txt")
        (self.local / "Shortcut").symlink_to(self.home / "Documents-old")
        before = self.snapshot()
        self.assertEqual(self.call("check-file", outside)["state"], "outside")
        for path in [str(self.local) + "/../Documents-old/secret.txt", "file.txt", str(self.local) + "//file.txt"]:
            self.call("check-file", path, error=True)
        report = self.call("check-file", self.local / "Shortcut/secret.txt", "recheck")
        self.assertEqual((report["state"], report["rule"]), ("excluded", "Symbolic link"))
        self.assertEqual(self.snapshot(), before)

    def test_project_exclusion_without_scanning_siblings_or_descendants(self):
        path = self.put(self.local / "Portfolio/pitch/Proposal.pdf")
        self.put(self.local / "Portfolio/package.json")
        for root in [self.local / "Portfolio/pitch", self.local / "Other"]:
            root.mkdir(exist_ok=True)
            (root / ".gitignore").symlink_to(self.home / "not-allowed")
        self.env["BLOOD_DRIVE_BACKUP_ROOTS"] = json.dumps([str(self.local / "Portfolio"), str(self.home / "Docs")])
        before = self.snapshot()
        result = self.call("check-file", path)
        self.assertEqual((result["state"], result["rule"], result["excludedBy"]),
                         ("excluded", "Portfolio/package.json", "Portfolio"))
        self.assertTrue(result["projectExclusion"])
        self.assertEqual(result["backups"], [str(self.local / "Portfolio")])
        # A full scan would trip the sibling's broken ignore file.
        self.assertEqual(self.call("check-file", self.local / "absent.pdf")["state"], "missing")
        self.assertEqual(self.snapshot(), before)

    def test_rule_details_and_reinclusion(self):
        self.put(self.local / ".gitignore", "*.draft\n")
        self.put(self.local / "Family/.relayignore", "!ok.draft\nprivate/\n*.pdf\n")
        good = self.put(self.local / "Family/ok.draft")
        peer = self.put(self.remote / "Family/Drive.pdf")
        distant = self.put(self.remote / "Family/private/nested/net.pdf")
        excluded = self.put(self.local / "Family/private/note.txt")
        self.assertEqual(self.call("check-file", good)["state"], "newMac")
        self.assertEqual(self.call("check-file", peer)["rule"], "Family/.relayignore · *.pdf")
        row = self.call("check-file", excluded)
        self.assertEqual((row["excludedBy"], row["rule"]), ("Family/private", "Family/.relayignore · private/"))
        excluded.unlink()
        excluded.parent.rmdir()
        self.assertEqual(self.call("check-file", distant)["excludedBy"], "Family/private")
        (self.local / "Family/.relayignore").unlink()
        self.assertEqual(self.call("check-file", good)["rule"], ".gitignore · *.draft")
        self.assertEqual(self.call("check-file", peer)["state"], "newDrive")

    def test_no_side_effects_even_for_paused_or_pending_pairs(self):
        path = self.put(self.local / "Notes/trip.pdf")
        self.put(self.local / "Notes/filter.md", "password: example-not-real")
        self.call("run", self.pid)
        self.assertEqual(self.call("check-file", path)["state"], "matched")
        sensitive = self.call("check-file", self.local / "Notes/filter.md")
        self.assertEqual(sensitive["rule"], "Possible credential")
        self.assertFalse(sensitive["projectExclusion"])
        path.unlink()
        self.call("run", self.pid)
        self.call("pause", self.pid)
        before = self.snapshot()
        row = self.call("check-file", self.remote / "Notes/trip.pdf", "recheck")
        self.assertTrue(row["paused"])
        self.assertEqual(row["state"], "review")
        self.assertEqual(self.call("find-file", "Trip")["rows"][0]["source"], "review")
        self.assertEqual(self.snapshot(), before)
        index = self.config / "index.json"
        saved = json.loads(index.read_text())
        saved["pending"]["notes/trip.pdf"]["suspended"] = True
        index.write_text(json.dumps(saved))
        self.assertEqual(self.call("find-file", "Trip")["rows"][0]["source"], "index")
        self.assertEqual(self.call("check-file", path)["state"], "unavailable")

    def test_search_can_explain_saved_exclusions_without_scanning_descendants(self):
        self.put(self.local / "SampleLab/package.json", "{}")
        self.put(self.local / "SampleLab/unindexed.pdf", "not read")
        self.put(self.local / "staging.scratch", "ignored")
        self.put(self.local / ".relayignore", "*.scratch\n")
        report = self.call("run", self.pid)
        self.assertEqual(report["up"], 0)
        self.assertFalse((self.remote / "staging.scratch").exists())
        before = self.snapshot()
        self.assertEqual(self.call("find-file", "SampleLab")["rows"][0]["source"], "excluded")
        self.assertEqual(self.call("find-file", "staging.scratch")["rows"][0]["source"], "excluded")
        self.assertEqual(self.call("find-file", "unindexed.pdf")["rows"], [])
        self.assertEqual(self.snapshot(), before)

    def test_search_duplicates_recovery_and_corrupt_index(self):
        for folder in ("A", "B"):
            self.put(self.local / folder / "Café.pdf")
        self.call("run", self.pid)
        self.put(self.local / "A/Café.pdf", "edited")
        self.call("run", self.pid)
        before = self.snapshot()
        result = self.call("find-file", "CAFÉ")
        self.assertEqual(sorted(r["source"] for r in result["rows"]), ["index", "index", "recovery"])
        self.assertTrue(all(r["path"].startswith(str(self.local) + "/") for r in result["rows"]))
        self.assertEqual(self.call("find-file", "unknown")["rows"], [])
        self.assertEqual(self.snapshot(), before)
        self.put(self.config / "index.json", "{")
        result = self.call("find-file", "Café")
        self.assertTrue(result["incomplete"])
        self.assertEqual(result["rows"][0]["source"], "recovery")
        self.assertFalse(self.call("check-file", self.local / "A/Café.pdf")["confirmed"])
        self.call("unlink", self.pid)
        result = self.call("find-file", "Café")
        self.assertFalse(result["incomplete"])
        self.assertEqual([r["source"] for r in result["rows"]], ["recovery"])

    def test_replaced_root_and_project_profile(self):
        source = self.put(self.local / "Work/package.json")
        self.assertEqual(self.call("check-file", source)["state"], "excluded")
        self.call("unlink", self.pid)
        self.pair("project")
        self.assertEqual(self.call("check-file", source)["state"], "newMac")
        self.remote.rename(self.home / "Old")
        self.remote.mkdir()
        self.assertEqual(self.call("check-file", source)["state"], "unavailable")


@unittest.skipUnless(FAKE_PROVIDER, "Requires an isolated -DTESTING provider worker")
class Preview(Sandbox):
    def setUp(self):
        super().setUp()
        self.drive = self.home / "Library/CloudStorage/GoogleDrive-alex@example.test/My Drive"
        self.drive.mkdir(parents=True)
        self.remote = self.drive / "Blood Drive/This Mac/Documents"
        self.events = self.home / "provider-events"
        self.events.touch()
        self.env["BLOOD_DRIVE_TEST_PROVIDER"] = str(self.home / "provider")
        self.provider = self.put(self.home / "provider", """#!/bin/sh
set -eu
test "$1" = evaluate
printf '%s\\n' "$2" >> "$HOME/provider-events"
case "$MODE" in
    missing) exit 0 ;;
    shared) echo 'isShared = 1;' ; exit 0 ;;
    incomplete) echo 'isUploaded = 1;' ; exit 0 ;;
    edit) printf 'edited during query' >> "$HOME/Documents/Trip.pdf" ;;
    new-unverified) test "$2" = "$DEST" && exit 0 ;;
esac
printf '%s\\n' 'isShared = 0;' 'isTrashed = 0;' 'isExcludedFromSync = 0;' 'hasUnresolvedConflicts = 0;'
if test "$MODE" = waiting; then
    printf '%s\\n' 'isUploaded = 0;' 'isUploading = 1;'
else
    printf '%s\\n' 'isUploaded = 1;' 'isUploading = 0;'
fi
""")
        self.provider.chmod(0o700)
        self.env.update(MODE="private", DEST=str(self.remote))

    def preview(self):
        return self.call("pair-preview", self.local, self.remote)

    def activate(self, plan):
        return self.call("pair-activate", self.local, self.remote, plan["token"])

    def test_mirror_added_after_preview_needs_a_new_look(self):
        self.put(self.local / "Trip.pdf")
        initial = self.preview()
        self.assertFalse(initial["driveMirror"])
        self.drive_roots()
        revised = self.activate(initial)
        self.assertTrue(revised["changed"] and revised["driveMirror"])
        self.assertFalse(revised["activated"] or self.remote.exists())
        self.assertTrue(self.activate(revised)["activated"])

    def test_virtual_destination_stable_preview_then_activation(self):
        self.put(self.local / "Trip.pdf", "flight")
        self.put(self.local / "Project/package.blood")
        self.put(self.local / "Project/photo.jpg")
        self.put(self.local / "note.txt", "password: only-a-test-value")
        self.env["BLOOD_DRIVE_BACKUP_ROOTS"] = json.dumps([str(self.local / "Project")])
        before = self.snapshot()
        p = self.preview()
        self.assertEqual(self.snapshot(), before)
        self.assertEqual((p["existing"], p["ready"], p["up"], p["upBytes"], p["skipped"]),
                         (False, True, 1, 6, 2), p)
        self.assertEqual(p["backups"], [str(self.local / "Project")])
        self.assertEqual(p["token"], self.preview()["token"])
        self.assertFalse(self.store.exists())
        self.assertFalse(self.remote.exists())
        result = self.activate(p)
        self.assertTrue(result["activated"], result)
        self.assertEqual(list(self.remote.iterdir()), [])
        linked = self.call("list")
        self.assertEqual(len(linked), 1)
        self.assertEqual((linked[0]["removalPolicy"], linked[0]["right"]), ("review", str(self.remote)))
        self.call("pair-preview", self.local, self.remote, error=True)

    def test_existing_first_link_direction_bytes_and_conflicts(self):
        self.remote = self.drive / "Existing"
        self.put(self.local / "note.txt", "123")
        self.put(self.remote / "cloud.pdf", "12345678")
        self.put(self.local / "both.txt", "one")
        self.put(self.remote / "both.txt", "second")
        self.put(self.local / "same.txt")
        self.put(self.remote / "same.txt")
        before = self.snapshot()
        p = self.preview()
        self.assertTrue(p["ready"], p)
        self.assertEqual((p["up"], p["down"], p["same"], p["removals"], p["conflicts"]), (1, 1, 1, 0, 1))
        self.assertEqual((p["upBytes"], p["downBytes"]), (3 + 3 + 6, 8 + 6))
        self.assertEqual(self.snapshot(), before)
        self.assertTrue(self.activate(p)["activated"])
        self.assertEqual((self.local / "both.txt").read_text(), "one")
        self.assertEqual((self.remote / "both.txt").read_text(), "second")

    def test_custom_mac_location_and_legacy_destination(self):
        self.local = self.home / "Invoices from 2026"
        self.remote = self.drive / "Relay/Office Mac/Invoices"
        self.put(self.local / "Winter.pdf")
        plan = self.preview()
        self.assertTrue(plan["ready"], plan)
        self.assertTrue(self.activate(plan)["activated"])
        self.assertFalse((self.drive / "Blood Drive").exists())

    def test_edited_input_ancestor_rule_account_or_destination_reject_stale_approval(self):
        path = self.put(self.local / "Trip.pdf", "v1")
        p = self.preview()
        original = path.stat()
        path.write_text("v2")
        os.utime(path, ns=(original.st_atime_ns, original.st_mtime_ns))
        update = self.activate(p)
        self.assertTrue(update["changed"] and not update["activated"])
        self.assertNotEqual(update["token"], p["token"])
        self.put(self.local / ".relayignore", "*.pdf\n")
        newer = self.activate(update)
        self.assertEqual(newer["up"], 0)
        self.assertFalse(newer["activated"])
        self.assertFalse(self.store.exists())
        self.put(self.remote / "unexpected.txt")
        incoming = self.activate(newer)
        self.assertTrue(incoming["changed"])
        self.assertEqual(incoming["down"], 1)
        self.remote.rename(self.remote.with_name("Replaced"))
        self.put(self.remote / "unexpected.txt")
        self.assertFalse(self.activate(incoming)["activated"])
        self.assertFalse(self.store.exists())

    def test_blocked_privacy_without_modifying_content_or_enabling_a_pair(self):
        self.put(self.local / "Trip.pdf")
        p = self.preview()
        for mode in ("shared", "missing", "incomplete"):
            self.env["MODE"] = mode
            result = self.activate(p)
            self.assertFalse(result["ready"])
            self.assertTrue(result["blocked"])
            self.assertEqual(result["up"], 1)
            self.assertFalse(self.remote.exists())
            self.assertFalse(self.store.exists())
        self.env["MODE"] = "new-unverified"
        denied = self.activate(p)
        self.assertFalse(denied["activated"])
        self.assertTrue(denied["blocked"])
        self.assertEqual(list(self.remote.iterdir()), [])
        self.assertEqual(self.call("list"), [])

    def test_reject_invalid_cloud_destinations_and_overlaps(self):
        outside = self.home / "Other Account"
        outside.mkdir()
        (self.drive / "Shortcut").symlink_to(outside)
        for path in (outside, self.drive, self.drive / "Shortcut", self.drive / "Blood Drive",
                     self.drive / "Relay Backups/Current", self.drive / "unmanaged-new-folder"):
            self.call("pair-preview", self.local, path, error=True)
        self.assertFalse(self.store.exists())
        self.pair()
        other = self.local / "Nested"
        other.mkdir()
        self.call("pair-preview", other, self.drive / "Blood Drive/New/Nested", error=True)
        self.call("pair-preview", outside, self.remote / "Nested", error=True)

    def test_shared_child_or_mismatched_folder_name_blocks_activation(self):
        self.put(self.local / "Work/a.pdf")
        self.put(self.local / "Work/b.pdf")
        folder = self.remote / "Work"
        folder.mkdir(parents=True)
        first = self.preview()
        self.assertEqual((first["ready"], first["up"]), (True, 2))
        self.assertEqual(self.events.read_text().splitlines().count(str(folder)), 1)
        self.env.update(MODE="new-unverified", DEST=str(folder))
        denied = self.activate(first)
        self.assertTrue(denied["blocked"])
        self.assertFalse(denied["activated"])
        self.assertEqual(list(folder.iterdir()), [])
        self.assertFalse(self.store.exists())
        self.env["MODE"] = "private"
        folder.rename(self.remote / "work")
        mismatch = self.preview()
        self.assertFalse(mismatch["ready"])
        self.assertGreater(mismatch["unknown"], 0)

    def test_unavailable_items_never_opened_or_confirmed(self):
        item = self.put(self.remote / "online.pdf", "abc")
        self.env["BLOOD_DRIVE_TEST_DATALESS"] = str(item)
        before = self.snapshot()
        p = self.preview()
        self.assertEqual((p["downloads"], p["downloadBytes"], p["ready"]), (1, 3, False), p)
        self.assertEqual(self.snapshot(), before)
        self.pair()
        self.events.write_text("")
        result = self.call("check-file", item, "recheck")
        self.assertEqual(result["state"], "placeholder", result)
        self.assertEqual(self.events.read_text(), "")
        skipped = self.put(self.local / "local.pdf", "12345")
        self.env["BLOOD_DRIVE_TEST_DATALESS"] = str(skipped)
        result = self.call("check-file", skipped)
        self.assertEqual((result["state"], result["bytes"]), ("placeholder", 5))

    def test_single_scoped_recheck_and_receipt_binding(self):
        self.pair()
        file = self.put(self.local / "Trip.pdf")
        self.put(self.local / "Other.pdf")
        self.call("run", self.pid)
        self.events.write_text("")
        before = self.snapshot()
        p = self.call("check-file", file)
        self.assertTrue(p["matched"] and not p["confirmed"])
        self.assertEqual(self.events.read_text(), "")
        for mode, expected in (("private", "uploaded"), ("waiting", "waiting"),
                               ("incomplete", "unknown"), ("missing", "unknown"), ("shared", "review")):
            self.env["MODE"] = mode
            self.events.write_text("")
            report = self.call("check-file", file, "recheck")
            self.assertEqual((report["state"], report["confirmed"]), (expected, expected == "uploaded"), report)
            self.assertEqual(self.events.read_text().splitlines(), [str(self.remote / "Trip.pdf")])
            self.assertEqual(self.snapshot(), before)
        item = json.loads((self.config / "index.json").read_text())["items"]["trip.pdf"]
        self.put(self.config / "cloud.json", json.dumps({"trip.pdf": {}}))
        self.assertFalse(self.call("check-file", file)["confirmed"])
        receipt = {"sha": item["sha"], "stat": item["stat"][1], "status": "uploaded", "at": 1000.0}
        self.put(self.config / "cloud.json", json.dumps({"trip.pdf": receipt}))
        self.assertEqual(self.call("check-file", file)["uploadedAt"], 1000)
        for field, bad in (("scope", "another-pair"), ("sha", "0" * 64), ("stat", [1, 2, 3, 4])):
            self.put(self.config / "cloud.json", json.dumps({"trip.pdf": {**receipt, field: bad}}))
            self.assertFalse(self.call("check-file", file)["confirmed"])
        self.put(self.config / "cloud.json", json.dumps({"trip.pdf": receipt}))
        self.env["MODE"] = "edit"
        race = self.call("check-file", file, "recheck")
        self.assertEqual((race["confirmed"], race["matched"]), (False, False))
        self.events.write_text("")
        current = self.call("check-file", file, "recheck")
        self.assertEqual((current["state"], current["uploadedAt"], current["previousAt"]), ("changed", 0, 1000))
        self.assertEqual(self.events.read_text(), "")

    def test_historical_upload_is_not_reused_for_the_next_edit(self):
        self.pair()
        path = self.put(self.local / "Résumé 🎫.pdf")
        self.call("run", self.pid)
        self.call("receipts", self.pid)
        first = self.call("check-file", path)
        self.assertTrue(first["confirmed"], first)
        self.put(path, "changed after upload")
        self.call("run", self.pid)
        self.env["MODE"] = "waiting"
        for phase in ["before", "after"]:
            if phase == "after":
                self.call("receipts", self.pid)
            current = self.call("check-file", path)
            self.assertEqual((current["state"], current["matched"], current["confirmed"]),
                             ("waiting", True, False), current)
            self.assertEqual(current["previousAt"], first["uploadedAt"])
        index = self.config / "index.json"
        saved = json.loads(index.read_text())
        saved["unresolved"] = list(saved["items"].keys())
        index.write_text(json.dumps(saved))
        self.events.write_text("")
        self.assertEqual(self.call("check-file", path, "recheck")["state"], "review")
        self.assertFalse(self.events.read_text())


if __name__ == "__main__":
    unittest.main()
