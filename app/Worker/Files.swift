import CryptoKit
import Darwin
import Foundation

struct IndexEntry: Codable, Equatable {
    let sha: String
    let stat: [Signature]
    let name: String
}
struct Item {
    let rel: String
    let stat: Signature
    let sha: String
}
struct Sensitive: Codable, Equatable {
    var left = [String: Exclusion]()
    var right = [String: Exclusion]()
}
let textExt: Set<String> = [
    "txt", "md", "json", "jsonl", "csv", "xml", "conf", "html", "htm", "yaml", "yml", "rtf", "ini", "",
]
func fingerprint(_ path: String, _ sig: Signature, detect: Bool = false) throws -> String? {
    guard try metadata(path)?.dataless == false else { throw Problem("Download this file in Finder before checking it.") }
    let fd = try openRead(path)
    defer { close(fd) }
    let info = try infoFD(fd)
    guard !info.dataless, info.sig == sig else { throw Problem("File changed before reading. Retrying next pass.") }
    let input = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    var sha = SHA256()
    var tail = Data()
    var total: Int64 = 0
    while let data = try input.read(upToCount: 1_048_576), !data.isEmpty {
        if detect {
            var slab = tail
            slab.append(data)
            if hasCredential(slab) { return nil }
            tail = Data(slab.suffix(512))
        }
        sha.update(data: data)
        total += Int64(data.count)
    }
    guard try infoFD(fd).sig == sig, total == sig.size, try regular(path) == sig else {
        throw Problem("File changed while reading. Retrying next pass.")
    }
    return hex(sha.finalize())
}

/// macOS starts login items with the fetching of online-only files turned off, and every
/// process they start inherits that. Without this, anything new in Drive that hasn't been
/// opened on this Mac fails with "Resource deadlock avoided". Only the calls made inside
/// may fetch, so a stray read elsewhere can never pull a whole Drive onto the disk.
func fetching<T>(_ body: () throws -> T) throws -> T {
    let kind = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
    let before = getiopolicy_np(kind, IOPOL_SCOPE_THREAD)
    if setiopolicy_np(kind, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_ON) != 0 { try check(errno, "Turn on downloads") }
    defer { _ = setiopolicy_np(kind, IOPOL_SCOPE_THREAD, max(before, IOPOL_MATERIALIZE_DATALESS_FILES_DEFAULT)) }
    return try body()
}
/// The same rule however the worker was started, from the login item or from a terminal.
func fetchOnlyWhenAsked() {
    _ = setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
}
/// Bring a whole online-only file onto this Mac. Drive fetches large files in pieces as
/// they are read, so one small read is not enough.
private func fetch(_ path: String, _ rel: String, _ expected: Signature, hash: Bool) throws
    -> (signature: Signature, digest: String?) {
    let file = try openRead(path)
    defer { close(file) }
    let before = try infoFD(file).sig
    guard before.samePlaceholder(as: expected) else { throw Problem("File changed before downloading. Retrying next pass.") }
    // Drive keeps its copy and the synced folder gets another.
    try check(rl_space(file, expected.size > .max / 2 ? .max / 2 : expected.size * 2), "Insufficient disk space to download this file")
    if expected.size > 20_000_000 { event("status", ["text": "Downloading \(leaf(rel)) from Google Drive…"]) }
    var buffer = [UInt8](repeating: 0, count: 1_048_576)
    var total: Int64 = 0
    var sha = SHA256()
    try fetching {
        while true {
            var n = read(file, &buffer, buffer.count)
            #if TESTING
            if ProcessInfo.processInfo.environment["BLOOD_DRIVE_TEST_DATALESS"] == path,
                getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD) != IOPOL_MATERIALIZE_DATALESS_FILES_ON {
                n = -1
                errno = EDEADLK
            }
            #endif
            if n == 0 { break }
            if n < 0 {
                if errno == EINTR { continue }
                throw Problem("Google Drive couldn’t download this file yet. Blood Drive will try again. (" + String(cString: strerror(errno)) + ")")
            }
            if hash {
                buffer.withUnsafeBytes { sha.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[..<n])) }
            }
            total += Int64(n)
        }
    }
    // The online-only mark goes away a moment after the last piece arrives.
    var now = try infoFD(file)
    for _ in 0..<20 where now.dataless {
        usleep(100_000)
        now = try infoFD(file)
    }
    guard !now.dataless else { throw Problem("Google Drive hasn’t finished downloading this file. Blood Drive will try again.") }
    guard total == expected.size, now.sig.samePlaceholder(as: expected), try regular(path) == now.sig else {
        throw Problem("File changed while downloading. Retrying next pass.")
    }
    // A changed ctime could be an equal-size edit. Re-read that version after
    // materialization. An unchanged binary file already passed through SHA-256.
    let digest = hash && before == now.sig ? hex(sha.finalize()) : nil
    return (now.sig, digest)
}

extension Inventory {
    func item(_ key: String, _ prior: IndexEntry?, _ full: Bool, _ offlinePreview: Bool = false) throws -> Item? {
        guard let e = files[key] else { return nil }
        let v = e.sig
        let old = prior?.stat[side]
        let priorSkip = priorSkips[key]
        var flags: UInt32 = full ? 1 : 0
        if v == old { flags |= 2 }
        // An eviction and an equal-size edit that preserves mtime can look
        // alike. Never assign the old digest to a different ctime.
        if e.placeholder, v == old { flags |= 4 }
        if prior != nil { flags |= 8 }
        if priorSkip?.stat == v { flags |= 16 }
        let action = try core(relay_refresh(flags))
        func reject(_ reason: String, _ sig: Signature) {
            hide(e.rel, reason)
            sensitive[key] = Exclusion(stat: sig, reason: reason)
        }
        if action == 3, let skip = priorSkip {
            reject(skip.reason, v)
            return nil
        }
        if action == 2, let prior = prior { return Item(rel: e.rel, stat: v, sha: prior.sha) }
        let path = join(root, e.rel)
        let ext = (e.rel as NSString).pathExtension.lowercased()
        let archive = ext == "zip" || ext == "key"
        let detect = v.size < 200 * 1024 * 1024 && textExt.contains(ext)
        var current = v
        var downloaded: String?
        if e.placeholder {
            if offlinePreview { throw Problem("Placeholder needs a download.") }
            guard side == 1 else { throw Problem("Local cloud-only file.") }
            (current, downloaded) = try fetch(path, e.rel, v, hash: !detect && !archive)
        }
        if archive, let why = try archiveIssue(path, current) {
            reject(why, current)
            return nil
        }
        guard let sha = try downloaded ?? fingerprint(path, current, detect: detect) else {
            reject("Possible credential", current)
            return nil
        }
        return Item(rel: e.rel, stat: current, sha: sha)
    }
}

func ensureStable(_ path: String, _ item: Item?) throws {
    if let item = item {
        guard try regular(path) == item.stat else { throw Problem("File changed. Retrying without overwriting it.") }
    } else if try metadata(path) != nil {
        throw Problem("Another file appeared. Retrying without replacing it.")
    }
}
func outputParent(_ root: String, _ rel: String) throws -> Int32 {
    guard validRelative(rel) else { throw Problem("Unexpected relative path.") }
    var fd = try openFolder(root)
    var folder = root
    for part in rel.split(separator: "/").dropLast() {
        let name = String(part)
        if under(root, cloud) {
            do {
                if try metadata(join(folder, name)) == nil { try confirmPrivate(folder) }
            } catch {
                close(fd)
                throw error
            }
        }
        if mkdirat(fd, name, 0o700) != 0 && errno != EEXIST {
            let e = errno
            close(fd)
            throw Problem("Create directory — " + String(cString: strerror(e)))
        }
        let next = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        close(fd)
        if next < 0 { throw Problem("A parent directory moved or became a symbolic link.") }
        fd = next
        folder = join(folder, name)
    }
    return fd
}

/// Stage with a clone where permitted, otherwise copy just the file data. No inherited
/// symlinks, permissions or File Provider metadata are published to the opposite side.
func writeStage(_ source: String, _ expected: Signature, _ dir: Int32, _ tmp: String, allowClone: Bool) throws {
    let src = try openRead(source)
    defer { close(src) }
    guard try infoFD(src).sig == expected else { throw Problem("File changed before staging.") }
    if allowClone && rl_clone(src, dir, tmp) == 0 {
        guard try infoFD(src).sig == expected else { throw Problem("File changed during clone.") }
        return
    }
    let dst = openat(dir, tmp, O_WRONLY | O_EXCL | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard dst >= 0 else { throw Problem("Could not create a new staging file.") }
    defer { close(dst) }
    if fcopyfile(src, dst, nil, copyfile_flags_t(COPYFILE_DATA)) != 0 { try check(errno, "Copy file") }
    try check(rl_setdate(dst, expected.mtime), "Save file timestamp")
    guard try infoFD(src).sig == expected, try infoFD(dst).size == expected.size else {
        throw Problem("File changed while staging.")
    }
    if fsync(dst) != 0 { try check(errno, "Flush file") }
}

/// A parent can be shared even when a sibling is private. Validate the output
/// path independently of the source, including pre-existing files and ancestors.
func confirmPrivate(_ path: String, uploaded: Bool = false) throws {
    guard under(path, cloud) else { return }
    guard let before = try metadata(path) else { throw Problem("The Drive destination disappeared.") }
    let flags = providerFlags(path)
    guard privateDestination(flags), !uploaded || providerReady(flags),
        let after = try metadata(path), after.dev == before.dev, after.ino == before.ino, after.kind == before.kind else {
        throw Problem("Drive could not confirm that “" + leaf(path) + "” is private and available. Check sharing and sync status.")
    }
}

func checkPublication(_ root: String, _ rel: String, uploaded: Bool = false) throws {
    guard under(root, cloud) else { return }
    let drive = try DriveLocation(root)
    var ancestor = drive.drive
    for part in drive.parts.dropLast() {
        ancestor = join(ancestor, part)
        try confirmPrivate(ancestor)
    }
    try confirmPrivate(root, uploaded: uploaded)
    var path = root
    for part in rel.split(separator: "/") {
        path = join(path, String(part))
        guard try metadata(path) != nil else { break }
        try confirmPrivate(path, uploaded: uploaded)
    }
}

func checkFolderFD(_ path: String, _ fd: Int32) throws {
    let original = try infoFD(fd)
    guard let current = try metadata(path), current.kind == 2,
        current.ino == original.ino, current.dev == original.dev else {
        throw Problem("The destination folder moved. Check the path again.")
    }
}

func copyChecked(_ source: String, _ src: Item, _ dest: String, _ rel: String, old: Item? = nil, history: String? = nil,
    beforePublish: () throws -> Void = {})
    throws -> Item
{
    guard validRelative(src.rel), validRelative(rel) else { throw Problem("Invalid copy path.") }
    let from = join(source, src.rel)
    let to = join(dest, rel)
    try ensureStable(from, src)
    // For a brand-new file in an existing directory, no provider write is
    // needed until the final publication check. Avoid a duplicate provider walk.
    if under(dest, cloud), try old != nil || metadata(parent(to)) == nil { try checkPublication(dest, rel) }
    let d = try outputParent(dest, rel)
    defer { close(d) }
    try ensureStable(to, old)
    if let old = old {
        guard let history = history else { throw Problem("Recovery folder is unavailable.") }
        try makeFolder(history)
        _ = try copyChecked(dest, old, history, old.rel)
    }
    try check(rl_space(d, src.stat.size), "Insufficient disk space")
    let tmp = ".relay-tmp-" + token() + ".tmp"
    // Bytes must not enter File Provider until the final privacy check. On a
    // different volume rename will fail closed rather than staging in Drive.
    let provider = under(dest, cloud)
    let stageDir = provider ? state + "/Staging" : parent(to)
    if provider { try makeFolder(stageDir) }
    let staging = provider ? try openFolder(stageDir) : d
    defer { if provider { close(staging) } }
    let staged = join(stageDir, tmp)
    var clean = true
    defer { if clean { unlinkat(staging, tmp, 0) } }
    try writeStage(from, src.stat, staging, tmp, allowClone: false)
    let sig = try regular(staged)
    guard try fingerprint(staged, sig) == src.sha else { throw Problem("Staged copy failed verification.") }
    try checkPublication(dest, rel)
    try beforePublish()
    try checkFolderFD(parent(to), d)
    try checkFolderFD(stageDir, staging)
    try ensureStable(from, src)
    try ensureStable(to, old)
    guard try regular(staged) == sig else { throw Problem("The staged copy changed during verification.") }
    let name = leaf(to)
    if let old = old {
        // Exchange retains a concurrent edit instead of blindly replacing it.
        if renameatx_np(staging, tmp, d, name, UInt32(RENAME_SWAP)) != 0 { try check(errno, "Exchange file") }
        clean = false
        let displaced = try regular(staged)
        guard displaced.inode == old.stat.inode, displaced.size == old.stat.size, displaced.mtime == old.stat.mtime,
            try fingerprint(staged, displaced) == old.sha
        else {
            let unexpected = "Blood Drive concurrent edit " + token() + " " + String(name.prefix(40))
            if renameatx_np(staging, tmp, staging, unexpected, UInt32(RENAME_EXCL)) != 0 {
                throw Problem("An edit was preserved at " + staged + ". Check it before retrying.")
            }
            throw Problem("A concurrent edit was preserved at " + join(stageDir, unexpected))
        }
        clean = true
    } else {
        if renameatx_np(staging, tmp, d, name, UInt32(RENAME_EXCL)) != 0 { try check(errno, "Publish new file") }
        clean = false
    }
    let final = try regular(to)
    guard final.size == src.stat.size, final.inode == sig.inode, final.mtime == sig.mtime else {
        throw Problem("Destination changed during publication. Check again.")
    }
    return Item(rel: rel, stat: final, sha: src.sha)
}

/// A verified, durable local Recovery version must exist before either survivor moves.
func archiveOnly(_ root: String, _ item: Item, _ history: String, beforeRemoval: () throws -> Void) throws {
    try makeFolder(history)
    let path = join(root, item.rel)
    let src = try openFolder(parent(path))
    defer { close(src) }
    let dst = try outputParent(history, item.rel)
    defer { close(dst) }
    let name = leaf(item.rel)
    try ensureStable(path, item)
    guard try metadata(path)?.dataless == false else { throw Problem("Make the survivor available before removing it.") }
    let saved = try copyChecked(root, item, history, item.rel)
    let recovery = join(history, item.rel)
    guard try fingerprint(recovery, saved.stat) == item.sha else { throw Problem("Could not verify the recovery copy.") }
    if fsync(dst) != 0 { try check(errno, "Save Recovery copy") }
    try beforeRemoval()
    try checkFolderFD(parent(path), src)
    try checkFolderFD(parent(recovery), dst)
    try ensureStable(recovery, saved)
    try ensureStable(path, item)
    let temp = ".relay-tmp-" + token() + ".tmp"
    let sameVolume = try infoFD(src).dev == infoFD(dst).dev
    if !sameVolume && under(root, cloud) { throw Problem("A local staging location is required on the Drive volume.") }
    let staging = sameVolume ? dst : src
    let test = join(parent(sameVolume ? recovery : path), temp)
    if renameatx_np(src, name, staging, temp, UInt32(RENAME_EXCL)) != 0 { try check(errno, "Stage removal") }
    do {
        let snapshot = try regular(test)
        guard snapshot.inode == item.stat.inode, try fingerprint(test, snapshot) == item.sha else {
            throw Problem("The file changed during recovery.")
        }
        try ensureStable(recovery, saved)
        if unlinkat(staging, temp, 0) != 0 { try check(errno, "Finish recovery") }
    } catch {
        if renameatx_np(staging, temp, src, name, UInt32(RENAME_EXCL)) != 0 {
            throw Problem("Check the preserved file at " + test)
        }
        throw error
    }
}
