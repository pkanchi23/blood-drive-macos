import Darwin
import Foundation

/// The Google Drive transport is the existing, restricted rclone binary. Launch it
/// only on explicit connection, direct backup, verification or restore operations.
private let toolPath = parent(URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path) + "/rclone"
private let configPath = state + "/google.conf"
private var child: Process?
private var interrupt: DispatchSourceSignal?

func enableCancellation() {
    signal(SIGTERM, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
    source.setEventHandler {
        if let job = child, job.isRunning { job.terminate() }
        exit(130)
    }
    source.resume()
    interrupt = source
}
private func command(_ args: [String]) -> Process {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: toolPath)
    task.arguments = args
    task.environment = ProcessInfo.processInfo.environment.filter { key, _ in
        let name = key.uppercased()
        return !["RCLONE_", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY"].contains(where: { name.hasPrefix($0) })
    }
    task.standardOutput = FileHandle.nullDevice
    task.standardInput = FileHandle.nullDevice
    return task
}
private func connect() throws {
    let folder = state + "/stage-" + token()
    try makeFolder(folder)
    defer { try? fm.removeItem(atPath: folder) }
    let config = folder + "/google.conf"
    event("status", ["text": "Finish signing in with Google in your browser."])
    let task = command([
        "--config", config, "config", "create", "relay", "drive", "scope", "drive.file", "config_is_local", "true",
    ])
    task.standardError = FileHandle.nullDevice
    child = task
    defer { child = nil }
    try task.run()
    let timeout = DispatchWorkItem { if task.isRunning { task.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + 300, execute: timeout)
    task.waitUntilExit()
    timeout.cancel()
    guard task.terminationStatus == 0, let data = try? safeRead(config, limit: 1_048_576),
        String(decoding: data, as: UTF8.self).contains("token =")
    else { throw Problem("Google sign-in did not finish. Try connecting again.") }
    try saveData(data, configPath)
    try saveObject(["id": token()], state + "/account.json")
    event("connected")
}
private func transfer(_ args: [String], _ quiet: Bool) throws {
    var base = [
        "--config", configPath, "--drive-skip-shortcuts", "--use-json-log", "--stats", "1s", "--stats-log-level",
        "NOTICE", "--transfers", "3", "--checkers", "6", "--retries", "3", "--low-level-retries", "6",
        "--retries-sleep", "3s", "--contimeout", "15s", "--timeout", "90s",
    ]
    if quiet { base += ["--bwlimit", "1M"] }
    let task = command(base + args)
    let pipe = Pipe()
    task.standardError = pipe
    child = task
    defer { child = nil }
    try task.run()
    var buffer = Data()
    var errors = [String]()
    func line(_ row: Data) {
        if let obj = try? JSONSerialization.jsonObject(with: row) as? Object {
            if let stats = obj["stats"] as? Object {
                event(
                    "progress",
                    [
                        "done": stats["bytes"] ?? 0, "total": stats["totalBytes"] ?? 0, "rate": stats["speed"] ?? 0,
                        "count": stats["transfers"] ?? 0, "errors": stats["errors"] ?? 0,
                    ])
            }
            if let level = obj["level"] as? String,
                ["error", "critical", "alert", "emergency", "fatal", "warning"].contains(level)
            {
                let text = (obj["object"] as? String ?? "") + " " + (obj["msg"] as? String ?? "")
                errors.append(String(text.prefix(350)))
                if errors.count > 3 { errors.removeFirst() }
            }
        }
    }
    while true {
        let block = pipe.fileHandleForReading.availableData
        if block.isEmpty { break }
        buffer.append(block)
        while let nl = buffer.firstIndex(of: 10) {
            line(buffer[..<nl])
            buffer.removeSubrange(...nl)
        }
    }
    if !buffer.isEmpty { line(buffer) }
    task.waitUntilExit()
    guard task.terminationStatus == 0 else {
        throw Problem(errors.isEmpty ? "Transfer interrupted. Run again to retry." : errors.joined(separator: " • "))
    }
}
private func validateBackup(_ root: String) throws {
    let _ = try identity(root)
    let normalized = folded(root)
    guard !under(folded(home), normalized), normalized != folded(home + "/Library"), try metadata(root)?.dataless == false else {
        throw Problem("Choose a specific, downloaded folder.")
    }
    for folder in [state, cloud, home + "/Library/Mobile Documents", home + "/Library/Keychains"] {
        if overlap(normalized, folded(folder)) { throw Problem("Choose a folder outside cloud storage and Blood Drive settings.") }
    }
    try checkParts(root, .backup)
}
private func backupID(_ root: String) -> String { String(digest(Data(root.utf8)).prefix(10)) }
private func backupName(_ root: String) -> String {
    let clean = leaf(root).replacingOccurrences(of: #"[^\w .()-]"#, with: "_", options: .regularExpression)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return (clean.isEmpty ? "Folder" : String(clean.unicodeScalars.prefix(95))) + " • " + backupID(root)
}
private func restore(_ root: String, _ destination: String, _ quiet: Bool) throws {
    try requireAbsolute(destination)
    guard let folder = try metadata(destination) else { throw Problem("Choose an existing folder.") }
    try checkRestoreDestination(destination, folder, excluding: [root])
    _ = try regular(configPath)
    let remote = "relay:Relay Backups/" + backupName(root) + "/Current"
    let suffix = String(token().prefix(8))
    // Keep unverified data in the private work area on the same volume. An
    // external volume needs its own staging directory for atomic publication.
    let sameVolume = try metadata(state)?.dev == folder.dev
    let base = sameVolume ? state : destination
    let tmp = join(base, (sameVolume ? "stage-" : ".relay-tmp-restore-") + token())
    let stage = try openFolder(base)
    defer { close(stage) }
    let dest = try openFolder(destination)
    defer { close(dest) }
    try checkFolderFD(destination, dest)
    if mkdirat(stage, leaf(tmp), 0o700) != 0 { try check(errno, "Prepare restore folder") }
    let id = try identity(tmp)
    defer {
        // Only clean the unique temporary directory this command created.
        if (try? identity(tmp)) == id { try? fm.removeItem(atPath: tmp) }
    }
    event("status", ["text": "Downloading a fresh copy…"])
    try transfer(["copy", remote, tmp, "--immutable", "--fast-list"], quiet)
    event("status", ["text": "Verifying the downloaded files…"])
    try transfer(["check", remote, tmp, "--fast-list"], quiet)
    let final = join(destination, leaf(root) + " - Restored " + suffix)
    try exclusive(state + "/settings.lock") {
        try checkRestoreDestination(destination, folder, excluding: [root])
        try checkFolderFD(base, stage)
        try checkFolderFD(destination, dest)
        guard try identity(tmp) == id, try !fm.contentsOfDirectory(atPath: tmp).isEmpty else {
            throw Problem("No verified files found in Current.")
        }
        if renameatx_np(stage, leaf(tmp), dest, leaf(final), UInt32(RENAME_EXCL)) != 0 {
            try check(errno, "Publish restored folder")
        }
    }
    event("restored", ["text": "Verified a separate copy in " + final, "path": final])
}
private struct Manifest: Codable {
    var files = [String: Signature]()
    var last = ""
}
private func backup(_ mode: String, _ root: String, _ quiet: Bool) throws {
    let account = try object(state + "/account.json")["id"] as? String ?? "pending"
    guard !account.isEmpty, account.utf8.allSatisfy({ (48...57).contains($0) || (97...122).contains($0) || $0 == 45 })
    else { throw Problem("Invalid backup account identifier.") }
    let name = backupName(root)
    let remote = "relay:Relay Backups/" + name
    let manifest = state + "/" + account + "-" + backupID(root) + ".json"
    // Version 0.2 also used an empty object to invalidate the manifest after a failed audit.
    let stored = try object(manifest)
    var previous = Manifest()
    if stored["files"] != nil { previous = try load(manifest, Manifest()) }
    event("status", ["text": "Reading file names and ignore rules…"])
    let view = try Inventory(root, 0, .backup)
    try view.scan()
    var rows: [[Any]] = view.skips.keys.sorted().map { [$0, view.skips[$0] ?? "Skipped", 0] }
    var files = [String: Signature]()
    var jobs = [String]()
    var bytes: Int64 = 0
    let audit = mode == "audit"
    for k in view.files.keys.sorted() {
        guard let item = view.files[k] else { continue }
        let rel = item.rel
        let sig = item.sig
        files[rel] = sig
        let queue = try core(relay_transfer(audit ? 1 : 0, previous.files[rel] == sig ? 1 : 0)) == 2
        if queue {
            jobs.append(rel)
            bytes += sig.size
        }
        rows.append([rel, queue ? "Queued" : "Unchanged", sig.size])
    }
    event(
        "plan",
        [
            "rows": rows, "pending": jobs.count, "included": files.count, "skipped": view.skips.count, "size": bytes,
            "folder": name, "last": previous.last,
        ])
    if mode == "preview" { return }
    guard account != "pending", try metadata(configPath)?.kind == 1 else {
        throw Problem("Connect Google Drive first.")
    }
    if jobs.isEmpty {
        guard !files.isEmpty else { throw Problem("No eligible files in this folder.") }
        event("complete", ["text": "No local changes. Use Verify all to recheck Drive."])
        return
    }
    if audit {
        try save(Manifest(), manifest)
    } else if !previous.files.isEmpty {
        try save(Manifest(files: previous.files.filter { files[$0.key] == $0.value }, last: previous.last), manifest)
    }
    let tmp = state + "/stage-" + token()
    let tree = tmp + "/files"
    try makeFolder(tree)
    defer { try? fm.removeItem(atPath: tmp) }
    event("status", ["text": "Preparing a temporary copy of selected files…"])
    for rel in jobs {
        let d = try outputParent(tree, rel)
        defer { close(d) }
        guard let sig = files[rel] else { throw Problem("Unexpected backup input.") }
        let source = join(root, rel)
        try writeStage(source, sig, d, leaf(rel), allowClone: true)
        guard try regular(source) == sig, try regular(join(tree, rel)).size == sig.size else {
            throw Problem("File changed before backup. Rescan " + rel)
        }
    }
    if !audit {
        let rev = stamp("yyyyMMdd'T'HHmmss.SSS'Z'", utc: true) + "-" + String(token().prefix(6))
        event("status", ["text": "Copying changes…"])
        try transfer(
            [
                "copy", tree, remote + "/Current", "--checksum", "--backup-dir", remote + "/Versions/" + rev,
                jobs.count < 32 ? "--no-traverse" : "--fast-list",
            ], quiet)
    }
    event("status", ["text": "Checking the destination against the local copy…"])
    let report = tmp + "/matches"
    var args = ["check", tree, remote + "/Current", "--one-way", "--match", report]
    if jobs.count < 32 {
        let names = tmp + "/paths"
        try saveData(Data((jobs.joined(separator: "\n") + "\n").utf8), names)
        args += ["--files-from-raw", names]
    } else {
        args += ["--fast-list"]
    }
    try transfer(args, quiet)
    let matches = Set(String(decoding: try safeRead(report), as: UTF8.self).split(separator: "\n").map(String.init))
    for item in jobs where !matches.contains(item) { throw Problem("Could not verify " + item) }
    let after = try Inventory(root, 0, .backup)
    try after.scan()
    guard after.files.count == files.count, after.files.values.allSatisfy({ files[$0.rel] == $0.sig }) else {
        try save(Manifest(), manifest)
        throw Problem("The folder changed during transfer. Run again to capture the latest edits.")
    }
    let date = stamp("MMM dd, HH:mm")
    try save(Manifest(files: files, last: date), manifest)
    event(
        "complete",
        ["last": date, "text": "\(jobs.count) " + (jobs.count == 1 ? "file" : "files") + " verified at " + date + "."])
}
func backupCommand(_ args: [String]) throws {
    guard let mode = args.first else { throw Problem("Missing operation.") }
    try privateState()
    enableCancellation()
    try exclusive(state + "/lock") {
        for n in try fm.contentsOfDirectory(atPath: state) where n.hasPrefix("stage-") && n.count == 38 {
            let p = join(state, n)
            if try metadata(p)?.kind == 2 { try fm.removeItem(atPath: p) }
        }
        if mode == "connect" {
            try connect()
            return
        }
        guard args.count >= 2 else { throw Problem("Select a source folder.") }
        let root = args[1]
        let quiet = args.dropFirst(2).contains("--quiet")
        try validateBackup(root)
        if mode == "restore", args.count >= 3 {
            try restore(root, args[2], quiet)
            return
        }
        guard ["preview", "backup", "audit"].contains(mode) else { throw Problem("Unknown backup operation.") }
        try backup(mode, root, quiet)
    }
}
