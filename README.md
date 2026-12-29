<img src="assets/blood-drive.png" alt="" width="80" height="80">

# Blood Drive

**Intelligent Google Drive sync for agentic development. Use the storage you already pay for.**

Keep a project brief, a finished video and the latest handoff available to Claude and Codex. Blood Drive runs on your Mac and filters out detected code projects, dependencies and temporary files from personal sync. Google Drive for desktop handles the cloud transfer.

[Download for Mac](https://github.com/pkanchi23/blood-drive-macos/releases/latest) · [Setup and recovery](app/README.md) · [Build and test](app/README.md#build-and-test)

**Apple silicon · macOS 26 or later · Google Drive for desktop**

<img src="assets/folders.png" width="790" alt="Blood Drive showing folder sync status, online-only files and the number of excluded files.">

## Try it with one folder

1. Sign in to Google Drive for desktop. Confirm the correct account and **My Drive** in Finder.
2. Download and unzip the app. The release is ad hoc signed and has not been notarized by Apple. macOS may block it. The release includes a SHA-256 checksum and the [build guide](app/README.md#build-and-test) explains how to build locally.
3. In **Folders → Add folder**, choose a small test folder and an empty, private destination. Preview the changes in both directions before starting sync.
4. Save a document. Use **Check a file** to see whether it was skipped, matched locally or reported uploaded by Drive. Local matches alone do not confirm cloud delivery.

## Pick up where an agent left off

Open **Projects** to create an Agent Workspace. Blood Drive prepares a draft for Claude or Codex. You choose when to send it. Keep code in Git and save deliverables and a short handoff in `Results/<Project>/` so the next session can find them.

<img src="assets/projects.png" width="790" alt="Example agent projects with Claude and Codex handoff buttons and returned files.">

*Both screenshots use sample folders, accounts and projects.*

## Before syncing real files

- **Review removals.** Two-way sync can propagate deletions. New pairs ask for review by default. Keep a separate backup of important files.
- **Check exclusions.** Personal sync also reads local `.gitignore` and `.relayignore` rules. Filters can miss sensitive material. Keep secrets outside synced folders. Google's separate computer backup can still upload a folder Blood Drive skips.
- **Check access.** Agent instructions guide behavior. The connected account determines access. An agent with broader account permissions may see more than the workspace.
- **Photos are optional.** Enabling the Apple Photos library feature can share previews and automatically supply full-size photos requested by path within the daily limit. Google Photos uses separate authorization. Read [Agent access and photos](app/README.md#agent-access-and-photos) before enabling either.
- **Keep local state private.** Account files, sign-in tokens, sync records and Recovery data can live under `~/Library/Application Support/RelayBackups`. Google tokens are stored in local files outside Keychain. Keep that directory, personal filenames and unredacted logs out of bug reports.

## Inside the app

[Blood](app/Core/) implements traversal and selection rules. The [Swift worker](app/Worker/) checks files, stages copies and handles recovery. [SwiftUI and AppKit](app/UI/) power the window and menu bar. The optional one-way backup route uses a pinned rclone helper with a separate sign-in.

See the [implementation notes](app/README.md#implementation) and [tests](app/Tests/). Third-party notices for [Blood](app/Blood-NOTICES.md), [rclone](app/COPYING.rclone) and [its dependencies](app/rclone-dependencies.txt) are included.
