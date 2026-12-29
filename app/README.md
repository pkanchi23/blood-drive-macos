# Blood Drive 0.11.0 · build 17

Blood Drive syncs your Mac folders with Google Drive. Start a project with Claude or Codex and pick it up later with either agent.

- **Projects** opens drafts and shows the files your agents send back.
- **Folders** shows sync status. Choose **Check a file** for one file, or click a folder to see exclusions, review changes and open either copy.
- **Settings** controls agent instructions, sharing exceptions, photos, alerts and startup.

The menu bar drop shows status and lets you pause, resume or sync now. For a timed pause, use **Sync → Pause For**. Closing the window keeps sync running. Click the Dock icon to reopen it. Quitting stops sync and scheduled backups.

## Projects

1. The first time, choose **Create folder** and preview the Google Drive connection for `~/Agent Workspace`. Start sync after checking the proposed changes.
2. Choose **New project** or click **Claude** or **Codex** beside an existing project. Add your task, check the cloud account and send the draft. Blood Drive never sends it for you.
3. Click a project name to read the handoff or copy its prompt. Click a file in **Results** to show it in Finder. **Open folder** opens the workspace, including previous handoffs under `Results`.

Draft links may include Drive URLs and folder names in browser history. The handoff text stays out of the link. If a direct draft is unavailable, Blood Drive copies the prompt and opens the web composer.

For a connection test, go to **Settings → Agent connection**. Send the test draft and wait for its matching Markdown file. Setup replies appear there and stay out of project alerts.

## Understand two different upload queues

Google Drive for desktop can back up a Mac folder under **Computers** while Blood Drive pairs that same folder with **My Drive**. Google’s computer backup can include projects, dependencies and other files that Blood Drive skips. Pausing Blood Drive affects only its own pairs.

When Blood Drive detects this overlap, open **Folders → Check queue**. The total and folder rows show Google's separate queued uploads. An excluded folder appears when it accounts for queued files and the last comparison identified it. The sizes describe files in the queue. Staged files can share disk space with the originals, so the total does not measure space you can reclaim. Use the refresh button for a new snapshot.

Blood Drive checks local Drive settings when opening Folders, previewing a pair or checking a file. It reads Google's queue metadata only on request. These read-only checks depend on the installed Drive version and can be unavailable. They never upload files, clear temporary storage, change Google's settings or count as confirmation that a file reached the server. To change computer backups, use Google Drive's preferences. Check that files excluded from Blood Drive have another backup first.

## Find a file

Choose **Folders → Check a file** and type a filename or path. Search covers saved comparisons, recent exclusions, pending decisions and local Recovery. A skipped project contributes only its folder name. To check a document inside it, choose the file directly or drop it into the window.

| What you see | What it tells you |
| --- | --- |
| Left out of this pair | An exclusion applies to this path or an ancestor. Check the reason. A previously uploaded copy may remain online. Other sync apps and backups have separate rules. |
| Copies match | The two folder copies still match the saved version on this Mac. Open the folder detail to compare contents if needed. |
| Drive reported this upload | Google Drive for desktop reported this version uploaded at the time shown. That timestamp records the observation. |
| Unknown or pending | Check again for the selected file. Verify the account and look at Google Drive’s sync activity if the report remains unavailable. |
| Needs review | Use Review to see the affected side and decide what to do with the remaining copy. |

The file checker reads available local evidence. It does not start a sync, approve a deletion or request a download. A recheck can query the File Provider for one file. A folder comparison that may download online-only content asks separately. Finder, Google Drive and other applications can manage local availability independently.

## Set up a pair

1. Keep Google Drive for desktop signed in. Check its account in Finder. Avoid also mirroring your working folder through Google’s computer backup feature or another service. Those routes can upload items Blood Drive excludes.
2. Choose **Folders → Add folder**, pick one working folder and explicitly choose the Google account. A new setup proposes `My Drive/Blood Drive/<Mac>/<folder>`. An upgrade keeps existing Relay paths. You can choose an existing private destination.
3. Choose **Preview changes**. Check the location, copies in each direction, estimated file sizes, conflicts and exclusions. Local sizes do not predict cloud quota, cache storage or transfer time. Existing destination files can be copied back to this Mac.
4. Choose **Start two-way sync**. Blood Drive rechecks the plan and destination before enabling the pair. A changed plan needs a fresh decision. If the account, folder identity or access cannot be verified, resolve that before trying again.

Personal sync skips detected development projects, hidden items, symlinks, common generated files and some private material. Local `.gitignore` and `.relayignore` rules can exclude more. Filters are heuristics. Keep sensitive items outside the pair. Examples of ignore rules include `*.scratch` and `/Private/`. A rule change affects future matching and does not recall a copy that has already reached Drive. Existing project-profile pairs keep their profile.

The folder row shows the last comparison on this Mac. **Folders → Activity → Drive reports** separates Google's last upload reports from folder changes. The optional review alerts omit file and account names. Right-click a folder row to open either copy in Finder.

## Agent access and photos

In **Settings**, **Synced folders** tells agents to use the folders listed in `START HERE.md`. **Workspace only** restricts their instructions to Agent Workspace and removes the photo previews from Drive. Agents using your Google account may still have broader permissions. For a hard limit, use a separate account and share only the folders it needs.

**Settings → Photos → Start…** puts search previews of your photo library in Drive. Each video gets a still image. Nothing leaves Photos before you approve it.

**Photo Library** is written by Blood Drive and never syncs back:

| In the folder | What it holds |
| --- | --- |
| `2026-08/IMG_0042.jpg` | A copy of up to 1024 pixels, by the month it was taken. A video is one still frame |
| `Index/2026-08.md`, `.json` | A line for each item: description, tags, words, size, light, faces, where the main subject is |
| `Sheets/2026-08 part 1.jpg` | 30 labelled pictures in one small image |

- An agent asks for originals by writing their paths in `Results/Photo request.md`. Blood Drive sends them to `Media` without asking you, within the daily limit. Delete the request file to stop what hasn’t been sent yet. An original you deleted there is not sent again that way.
- Hidden photos, shared albums and location are left out, and so is a picture that seems to show a password. That check can miss one. If the full-size original turns out to show a password, its small copy is removed and that photo stays out. You can still send it yourself with **Add photos…**.
- A photo you edit, delete or hide is updated or removed in Drive. If Photos can’t be read, or more than a tenth of the copies would go at once, nothing is removed and the app asks you.
- **Settings → Photos → Remove previews…** takes every small copy out again. If you quit halfway or Drive is offline, Blood Drive keeps trying until they are gone. Google keeps removed files in Drive’s Trash for 30 days, and originals already sent stay in Agent Workspace.
- If you delete the `Photo Library` folder in Drive, copying stops until you click **Start again** or remove it for good. After signing in to Google Drive again, **Start again** goes on with the copies that are already there.
- If the folder that holds your synced folders is shared, everyone it is shared with can see the photo copies too. The app says so before you start, and when you add another folder there.
- Copies are made four at a time and written straight to disk. Descriptions follow in the background, newest first. A large library takes many hours to describe, and can be searched by date, tags and words before that. With iCloud Photos set to optimize storage, Photos downloads a small version of each item once.

What an agent finds in Agent Workspace, starting from its `START HERE.md`:

| In the folder | Why agents want it |
| --- | --- |
| `Catalog/Index/*.md` | Every photo and video in plain text: a written description, tags, visible words, measured light and colors, where the main subject sits (through time in a video), and a suggested vertical crop. `At a glance.md` has one line per item. Many Drive tools return only text, so this is enough to shortlist shots and plan crops |
| `Catalog/Sheets/*.jpg` | Up to 30 labelled pictures in one small image |
| `Previews/` | A small copy of each item. Videos also get a poster and nine moments in one image |
| `Catalog/catalog.json` | The same facts for agents that can run code |
| `Results/` | Where agents save work. Ordinary files come back to this Mac. Google Docs and source code stay in Drive, and a file like `requirements.txt` keeps its whole folder there, which the app points out. A file named `Photo request.md` asks you for photos and appears in the app |
| `Results/<Project>/Handoff ….md` | Where one agent leaves off and the next begins: goal, what is done, files, the code's branch and commit, and the next step. Each is a new file, because many Drive tools can't edit one another's files. The next agent reads it straight from Drive, so this works while the Mac is off. The project buttons prepare the next draft |

- **Descriptions** come from the language model built into macOS 27, and tags, words and scores from Apple's Vision. All of it runs on this Mac. They are guesses, and the guide tells agents to check the picture before final work. On macOS 26 everything except descriptions still works.
- **Memory.** The language model uses a few GB while it runs. It starts only when memory pressure is normal and the Mac isn't hot or in Low Power Mode, works for up to 45 seconds, then rests so the memory is returned. Previews and tags come first. Between passes the catalog is rewritten only when files change, or every ten minutes, so Drive isn't sent each step.
- **Private text.** If words in a picture look like a password or key, they are left out of the catalog and index. The picture is also left off the contact sheets, and the app points it out. The picture itself still syncs, because you chose it. This check can miss a password, so look before you add a picture of one. A file whose own name looks like a key is left out of the catalog until you rename it.
- **Previews** belong to Blood Drive. A missing or changed one is made again. If another file is using a preview's name, it moves to `RelayBackups/Workspace/Recovery` on this Mac.
- Use **Settings → Photos → Google Photos** to import selected items. It opens Google's own picker, and its sign-in first when needed. Blood Drive receives only the items you choose. It needs a one-time JSON file for a “Desktop app” OAuth client from your Google Cloud project, with the Photos Picker and Photos Library APIs enabled. Google removes location data and delivers a high-quality conversion of each video, not the original file. The picker does not report sizes in advance.
- **Full-size originals** from Apple Photos arrive when an agent asks by path, when you choose them with **Add photos…**, or from an album you pick in **Settings → Photos**. They are copied one at a time, without location data. Removing an item from that album leaves the workspace copy. If you delete a workspace copy it stays deleted, unless you pick that photo again with **Add photos…**. Blood Drive never deletes or edits anything in Photos.
- **Results** go to Google Photos only after you approve that file. Uploads count toward your Google storage.
- Imports stream to disk, skip items already imported and resume after an interruption. They pause at critical memory pressure, below 10 GB of free space or below 20% battery without power. The default limit is 5 GB a day.
- Syncing normally stops if a Drive folder becomes shared. **Settings → Agent connection → Different → Allow sharing** makes an exception for Agent Workspace, or with **Synced folders** for the folder that holds all your synced folders. It must still be private above that folder. A folder’s own page shows when this is on and can turn it off. An agent signed in to your own account may still be able to see the rest of your Drive.

Google sign-in tokens are stored in a file that only your macOS account can read, under `RelayBackups/Workspace`. They are not in the Keychain.

## Pause, review and recover

- Pausing two-way sync lets work in progress finish. Google can still transfer files already handed to it. Automatic backups have an independent schedule. Pausing for 15 minutes survives a relaunch.
- New pairs default to **Review every removal**. A missing file leaves the other copy in place. Older pairs keep their previous policy. Under the timed policy a small removal can proceed after five minutes. Groups of at least eight, or at least three representing a quarter of the prior index, need review. Switch the policy in that folder’s details.
- **Hold removal** requests a persistent stop for the specific decision. Wait for **Held**. If it already completed, check Recovery. Filtering or closing Review leaves the existing timers and holds alone.
- **Put back** restores the missing side from its surviving copy. **Remove** preserves a verified local Recovery copy before removing the named survivor. Removing the Drive copy may affect other devices. Each decision is scoped to the selected version and file. A changed selection requires a fresh check.
- **Recovery → Restore a copy** saves a separate file outside paired folders and known automatic backup roots. Existing files are left in place. Local Recovery lives on this Mac and uses disk space. In a crash, hidden staging files may remain. Blood Drive skips them to avoid discarding an unexpected edit.
- If both sides change independently, the worker keeps a conflict copy. Unlinking a folder leaves existing copies on both sides. Changes already handed to Google may still propagate.

Two-way sync can propagate deletions. If you need a separate one-way backup, use **Folders → One-way backups** and its independent sign-in. Check the preview as its filters can include source files. That route uses the bundled rclone helper and `My Drive/Relay Backups/…/Current` plus `Versions`. Deleting a local file leaves its last backup in Current. Restore currently depends on the original configured source path.

The app targets Apple silicon and macOS 26.0 or later. It has an ad hoc signature and has not been notarized for distribution. The app contains no Python runtime.

## Implementation

[Blood](https://github.com/anomalyco/blood) 0.0.25 builds a static library for directory traversal, selection and text rules, comparison decisions, removal safeguards and backup scheduling. See `Core/`. The Swift worker handles macOS paths, staged copies, local state, provider checks and the optional backup transport. `Worker/Native.c` reads bulk directory records. AppKit and SwiftUI implement the menu, window and keyboard commands. The interface draws on [Hex’s design guide](https://github.com/anomalyco/hex/blob/dev/docs/design-system.md).

The controller reads saved reports before waiting for watcher registration. FSEvents bring forward complete comparisons. Ordinary saves settle for about 0.6 seconds. Dense bursts coalesce for up to 4.5 seconds before the next eligible pass. With healthy events the normal idle safety interval is 20 minutes. Missed events can wait that long, plus any queue time. Watcher failure falls back to four minutes. Wake, event loss and identity changes trigger reconciliation. File events alone never authorize removals.

For personal pairs, macOS may update directory metadata at the top of an excluded project or Photos library while you work inside it. Blood Drive groups those local notifications into one check due within four minutes of the first signal, plus queue time. It recognizes only the exact directory metadata flags for a known excluded folder, optionally accompanied by the same flags on the local root. An ordinary file edit, a rule change, a rename, a notification for the root alone or a relevant Drive-side change triggers the usual faster check. The grouping cannot extend an existing deadline.

When a new Drive file is online-only, the worker enables downloading just for the file or folder it needs. If the Mac copy fails content checks, the worker skips its Drive counterpart. For binary files it computes the digest during download and reuses it when the full file signature stays stable. A changed signature requires another check. Text screening, archive checks and verification of the staged copy still apply. Previews, reviews and ordinary file checks leave online-only content alone. **Download and verify** explicitly allows downloads.

To compare local processing costs, run `python3 -B Tests/test_download_perf.py previous/relay-worker current/relay-worker` with two test builds. It uses synthetic files and a simulated online-only flag in disposable folders.

Upload checks use the macOS File Provider metadata exposed by `fileproviderctl evaluate`. Missing, ambiguous or stale flags cannot confirm the current version. That diagnostic interface may change with macOS or the provider. Retries query up to 24 candidates without walking both folder trees. Positive evidence is tied to the pair and file version. A report from Google Drive is different from downloading and independently comparing a remote copy.

The application identity remains `app.relayfiles.desktop`. Existing state stays in `~/Library/Application Support/RelayBackups`. The login agent `app.relayfiles.sync` invokes the same app with `--background`. The shared instance lock prevents two coordinators. A pair with review-only settings or durable holds is disabled to pre-0.4 workers. Keep the current index through upgrades and rollbacks. Restoring an old index over newer edits can cause data loss.

## Build and test

Use an Apple silicon Mac, Xcode Command Line Tools with the macOS 27 SDK or newer for the Foundation Models image APIs, and [Blood 0.0.25 for macOS arm64](https://github.com/anomalyco/blood/releases/tag/v0.0.25) on PATH with its standard library intact. The deployment target is macOS 26. The compiler archive used here had SHA-256 `d480f13c805a11a829297fd5dcc9cb0cef71fbcbbacae87725dd3edaabdbe566`. The build reuses the pinned rclone helper from an installed Blood Drive or Relay app. Alternatively set `RELAY_TRANSPORT` to its absolute path inside an extracted, trusted release. The build checks the arm64 helper hash, compiles and tests the Blood library, links native components and verifies the extracted signed archive. The main build never downloads the transport. The separate legacy Go recipe in `compile-helper.sh` is included for reference.

If you do not already have an installed copy, download `Blood-Drive-0.11.0.zip` and `SHA256SUMS` from the [0.11.0 release](https://github.com/pkanchi23/blood-drive-macos/releases/tag/v0.11.0). In a terminal, run the following from the repository root, with the downloads together in `~/Downloads`. The helper is checked against a fixed SHA-256 digest during the build.

```sh
(cd "$HOME/Downloads" && shasum -a 256 -c SHA256SUMS)
```

Continue only if the checksum matches. Use the same terminal for the remaining commands.

```sh
helper_dir="$(mktemp -d -t BloodDriveHelper)"
ditto -x -k "$HOME/Downloads/Blood-Drive-0.11.0.zip" "$helper_dir"
export RELAY_TRANSPORT="$helper_dir/Blood Drive.app/Contents/MacOS/rclone"
```

From the repository root, build and run the release checks. The test scripts need Python 3.9 or newer. Use only trusted archives since the tests execute code from them.

```sh
cd app
./build.sh
./Tests/run.sh ../Blood-Drive-0.11.0.zip
./Tests/render.sh "$(mktemp -d -t BloodDriveGallery)"
```

The remaining examples run from `app/`. Optional compatibility tests require your own previous Relay archives. Skip this block for a fresh build.

```sh
RELAY_LAST="$PWD/../Relay-0.3.1.zip" ./Tests/run.sh ../Blood-Drive-0.11.0.zip "$PWD/../Relay-0.2.0-rollback.zip"
```

Several provider and interruption scenarios need the isolated worker below. That binary accepts test fixtures. Keep it outside Applications. The release build excludes these hooks.

```sh
lab="$(mktemp -d -t BloodDriveTest)"
./Tests/build-worker.sh "$lab" "${RELAY_TRANSPORT:-$HOME/Applications/Blood Drive.app/Contents/MacOS/rclone}"
export RELAY_WORKER="$lab/relay-worker"
for suite in test_sync test_engine test_review test_inspection test_private_names test_handoffs test_workspace; do
    python3 -B "Tests/$suite.py"
done
python3 -B Tests/test_interruptions.py "$lab"
python3 -B Tests/test_results_refresh.py "$RELAY_WORKER"
python3 -B Tests/test_schedule_receipts.py "$RELAY_WORKER" --bench
python3 -B Tests/test_ui.py "$RELAY_WORKER" --samples 100 --output "$lab/ui.json"
python3 -B Tests/test_inspection_perf.py "$RELAY_WORKER"
python3 -B Tests/test_edit_perf.py "$RELAY_WORKER" "$lab/edits.json"
python3 -B Tests/test_edit_perf.py "$RELAY_WORKER" "$lab/forced-rechecks.json" --verify-follow-up
python3 -B Tests/test_schedule_burst.py "$RELAY_WORKER" "$lab/bursts.json" --rounds 2
python3 -B Tests/test_schedule_burst.py "$RELAY_WORKER" "$lab/retry-imports.json" --rounds 2 --observe-retry
python3 -B Tests/test_overlap.py "$RELAY_WORKER" "$lab/overlap.json"
python3 -B Tests/test_schedule_soak.py "$RELAY_WORKER" "$lab/idle-hour.json"
```

The default import test stops on the first error. Its optional retry drill allows the scheduler to recover from a rejected directory listing in the synthetic import. It checks both copies of every file after the writer finishes. The final test takes one awake hour. Keep generated measurements and diagnostic logs outside the source tree. The visual fixtures use invented account and file names. The app and source packages omit accounts, credentials, private indexes, Recovery data and local upgrade snapshots.
