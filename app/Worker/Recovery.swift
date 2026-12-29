import Darwin
import Foundation

func recoveryRoot(_ pair: Pair) -> String {
    join(state + "/Recovery", leaf(pair.left) + " " + String(pair.id.prefix(6)))
}

// The index need not be available after a disk / account change. Recover from
// existing version folders, ignoring symlinks, staging artifacts and special files.
private struct SavedCopy {
    let id, name, side, path: String
    let at: Double
    let stat: Signature
    var object: Object {
        ["id": id, "name": name, "side": side, "at": at, "bytes": stat.size, "path": path]
    }
}

private func savedCopies(_ pair: Pair) throws -> [SavedCopy] {
    let base = recoveryRoot(pair)
    guard let root = try metadata(base) else { return [] }
    guard root.kind == 2, !root.dataless else { throw Problem("Local Recovery is unavailable.") }
    let clock = DateFormatter()
    clock.locale = Locale(identifier: "en_US_POSIX")
    clock.dateFormat = "yyyy-MM-dd HH.mm.ss"
    var copies = [SavedCopy]()
    var todo = [(base, root.ino, "", 0.0)]
    while let (dir, inode, rel, time) = todo.popLast() {
        var list = RLListing()
        defer { rl_free(&list) }
        try check(rl_list(dir, &list, inode), "Read local Recovery")
        for i in 0..<list.count {
            let file = list.items[i]
            guard let leaf = String(validatingCString: file.name), validRelative(leaf), !leaf.contains("/"),
                !leaf.hasPrefix(".relay-tmp-"), !file.dataless, file.dev == root.dev else { continue }
            let sub = join(rel, leaf)
            let path = join(base, sub)
            let parts = sub.split(separator: "/", maxSplits: 2)
            if file.kind == 2 {
                var at = time
                if parts.count == 1 {
                    guard let date = clock.date(from: String(leaf.prefix(19))) else { continue }
                    at = date.timeIntervalSince1970
                } else if !["Mac", "Drive"].contains(parts[1]) { continue }
                todo.append((path, file.ino, sub, at))
            } else if file.kind == 1, file.links == 1, parts.count == 3 {
                let id = digest(try encoder.encode([pair.id, sub, try encoder.encode(file.sig).base64EncodedString()]))
                copies.append(SavedCopy(id: id, name: String(parts[2]), side: parts[1].lowercased(),
                    path: path, at: time, stat: file.sig))
            }
        }
    }
    return copies.sorted { $0.at == $1.at ? $0.path < $1.path : $0.at > $1.at }
}

func recoveryItems(_ pair: Pair) throws -> [Object] { try savedCopies(pair).map(\.object) }

func recoveryList(_ pair: Pair) throws -> Object {
    let copies = try savedCopies(pair)
    return ["items": copies.map(\.object), "bytes": copies.reduce(Int64(0)) { $0 + $1.stat.size }]
}

private func backupRoots() throws -> [String] {
    var roots = [String]()
    if let json = ProcessInfo.processInfo.environment["BLOOD_DRIVE_BACKUP_ROOTS"] {
        roots += try decoder.decode([String].self, from: Data(json.utf8))
    }
    // A worker under a disposable HOME must never query the logged-in user's preferences.
    let domain = "app.relayfiles.desktop"
    let path = home + "/Library/Preferences/" + domain + ".plist"
    var prefs = Object()
    if let record = getpwuid(getuid()), home == String(cString: record.pointee.pw_dir) {
        prefs = UserDefaults.standard.persistentDomain(forName: domain) ?? [:]
    } else if try metadata(path) != nil {
        let raw = try PropertyListSerialization.propertyList(from: safeRead(path), options: [], format: nil)
        guard let values = raw as? Object else { throw Problem("Check the automatic backup settings.") }
        prefs = values
    }
    for key in ["folders", "automatic"] {
        if let paths = prefs[key] {
            guard let list = paths as? [String] else { throw Problem("Check the automatic backup settings.") }
            roots += list
        }
    }
    return roots
}

func checkRestoreDestination(_ folder: String, _ identityAtSelection: RLInfo, excluding: [String] = []) throws {
    try requireAbsolute(folder)
    guard let current = try metadata(folder), current.kind == 2, !current.dataless,
        current.dev == identityAtSelection.dev, current.ino == identityAtSelection.ino else {
        throw Problem("The restore destination moved or is unavailable.")
    }
    let roots = [state, cloud, home + "/Library/Mobile Documents"] + (try pairs().flatMap(\.sources))
        + (try backupRoots()) + excluding
    let normalized = folded(folder)
    var ancestors = Set<UInt64>()
    var path = folder
    while path != "/" {
        if let info = try metadata(path), info.dev == current.dev { ancestors.insert(info.ino) }
        path = parent(path)
    }
    for root in Set(roots) {
        try requireAbsolute(root)
        if under(normalized, folded(root)) {
            throw Problem("Choose a local folder outside sync, backup and Recovery folders.")
        }
        if let info = try metadata(root), info.dev == current.dev, ancestors.contains(info.ino) {
            throw Problem("This location is already managed by a sync or backup job.")
        }
    }
}

func restoreCopy(_ pair: Pair, _ id: String, _ destination: String) throws -> Object {
    guard let file = try savedCopies(pair).first(where: { $0.id == id }) else {
        throw Problem("This saved version changed. Refresh Recovery and choose a version again.")
    }
    try requireAbsolute(destination)
    guard let folder = try metadata(destination) else { throw Problem("Choose an existing folder.") }
    try checkRestoreDestination(destination, folder)
    let name = leaf(file.name)
    let out = join(destination, name)
    guard try metadata(out) == nil else { throw Problem("A file with this name already exists. Choose another folder.") }
    guard let sha = try fingerprint(file.path, file.stat) else { throw Problem("Cannot verify this saved version.") }
    let item = Item(rel: name, stat: file.stat, sha: sha)
    let result = try copyChecked(parent(file.path), item, destination, name) {
        try checkRestoreDestination(destination, folder)
    }
    guard try fingerprint(out, result.stat) == sha else {
        throw Problem("The restored copy changed during verification. The saved version remains in Recovery.")
    }
    return ["path": out, "bytes": result.stat.size]
}
