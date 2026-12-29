import Darwin
import Foundation

// Parse only the requested record rather than materializing thousands of
// unrelated IndexEntry and CloudCheck objects for a single-file question.
private let inspectionKey = CodingUserInfoKey(rawValue: "file-inspection")!
private struct RecordKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

private struct SelectedRecord<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws {
        guard let name = decoder.userInfo[inspectionKey] as? String else { throw Problem("Missing file reference.") }
        let records = try decoder.container(keyedBy: RecordKey.self)
        let key = RecordKey(stringValue: name)
        guard records.contains(key) else { value = nil; return }
        if T.self == CloudCheck.self, try records.nestedContainer(keyedBy: RecordKey.self, forKey: key).allKeys.isEmpty {
            value = nil // An early v0.2 provider record may be {}.
        } else {
            value = try records.decode(T.self, forKey: key)
        }
    }
}

private func scopedDecoder(_ key: String) -> JSONDecoder {
    let reader = JSONDecoder()
    reader.userInfo[inspectionKey] = key
    return reader
}
func selectedRecord<T: Decodable>(_ data: Data, key: String, as: T.Type) throws -> T? {
    try scopedDecoder(key).decode(SelectedRecord<T>.self, from: data).value
}

private struct SelectedSnapshot: Decodable {
    let roots: [UInt64]
    let items: SelectedRecord<IndexEntry>
    let pending: SelectedRecord<Pending>
    let unresolved: Set<String>?
}

private func selectedSnapshot(_ pair: Pair, _ key: String) throws -> SelectedSnapshot? {
    let path = pair.dir + "/index.json"
    guard try metadata(path) != nil else { return nil }
    let snapshot = try scopedDecoder(key).decode(SelectedSnapshot.self, from: safeRead(path))
    guard snapshot.roots == pair.roots else { throw Problem("The comparison belongs to a different folder.") }
    return snapshot
}

/// These routes come from the coordinator's automatic-backup preferences.
/// A match only indicates another possible route, never proof of an upload.
func inspectionBackups(_ path: String, folder: Bool = false) -> [String] {
    guard let raw = ProcessInfo.processInfo.environment["BLOOD_DRIVE_BACKUP_ROOTS"],
          let roots = try? decoder.decode([String].self, from: Data(raw.utf8)) else { return [] }
    let x = folded(path)
    return Set(roots.filter {
        guard $0.hasPrefix("/"), validRelative(String($0.dropFirst())) else { return false }
        return folder ? overlap(x, folded($0)) : under(x, folded($0))
    }).sorted()
}

struct DriveLocation {
    let account: String
    let drive: String
    let parts: [String]
    init(_ path: String) throws {
        try requireAbsolute(path)
        guard path.hasPrefix(cloud + "/") else { throw Problem("Choose a folder inside Google Drive’s My Drive.") }
        let components = path.dropFirst(cloud.count + 1).split(separator: "/").map(String.init)
        guard components.count >= 3, components[0].hasPrefix("GoogleDrive-"),
              components[0].count > "GoogleDrive-".count, components[1] == "My Drive" else {
            throw Problem("Choose a specific folder inside a signed-in account’s My Drive.")
        }
        account = String(components[0].dropFirst("GoogleDrive-".count))
        drive = join(join(cloud, components[0]), components[1])
        parts = Array(components.dropFirst(2))
    }
}

extension Inventory {
    /// Reject evidence if the selected ancestry, local rules or an eligible
    /// entry changed while the other side or the provider was being checked.
    func checkInspection() throws {
        for (rel, signature) in inspectedFolders {
            let path = rel.isEmpty ? root : join(root, rel)
            guard let m = try metadata(path), !m.dataless, m.kind == 2, m.dev == device, m.sig == signature else {
                throw Problem("A folder changed during the check. Check again.")
            }
        }
        for set in rules.values {
            for rule in set {
                guard let m = try metadata(join(root, rule.source)), !m.dataless, m.kind == 1, m.sig == rule.signature else {
                    throw Problem("The ignore rules changed. Check again.")
                }
            }
        }
        for e in files.values {
            let path = join(root, e.rel)
            guard let m = try metadata(path), m.kind == 1, m.sig == e.sig else {
                throw Problem("A file changed during the check. Check again.")
            }
            var unavailable = m.dataless
#if TESTING
            if ProcessInfo.processInfo.environment["BLOOD_DRIVE_TEST_DATALESS"] == path { unavailable = true }
#endif
            guard unavailable == e.placeholder else { throw Problem("File availability changed. Check again.") }
        }
    }

    /// Apply the Mac ancestor rules even when only the Drive copy exists.
    func matchingRule(_ rel: String) -> String? {
        var result: String?
        var base = ""
        var source: String?
        for part in rel.split(separator: "/") {
            if let set = rules[folded(base)] {
                for group in set {
                    if let match = group.apply(rel, to: &result) {
                        source = match.ignore ? group.source + " · " + match.pattern : nil
                    }
                }
            }
            base = join(base, String(part))
        }
        return source
    }
}

private func validIndexRow(_ entry: IndexEntry, key: String) -> Bool {
    entry.stat.count == 2 && entry.sha.utf8.count == 64
        && entry.sha.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        && validRelative(entry.name) && folded(entry.name) == key
}

private func inspectFile(_ path: String, refresh: Bool) throws -> Object {
    try requireAbsolute(path)
    var result: Object = [
        "path": path, "left": "", "right": "", "account": "", "id": "", "relative": "", "profile": "",
        "paused": false, "matched": false, "confirmed": false, "checkedAt": 0, "uploadedAt": 0, "previousAt": 0,
        "rule": "", "excludedBy": "", "bytes": 0, "backups": inspectionBackups(path), "observedAt": 0,
        "projectExclusion": false,
    ]
    func answer(_ state: String, _ title: String, _ detail: String) -> Object {
        var answer = result
        answer["state"] = state
        answer["title"] = title
        answer["detail"] = detail
        answer["checkedAt"] = Date().timeIntervalSince1970
        return answer
    }
    // Match the unmodified reference against a configured root before
    // looking at the filesystem. Never resolve aliases or follow symlinks.
    let owners = try pairs().filter { pair in pair.sources.contains { path.hasPrefix($0 + "/") } }
    guard let pair = owners.first else {
        return answer("outside", "Outside paired folders", "Choose a folder to preview how two-way sync would work.")
    }
    guard owners.count == 1, let root = pair.sources.first(where: { path.hasPrefix($0 + "/") }) else {
        return answer("review", "Overlapping folders", "Review the folder selections before continuing.")
    }
    let rel = String(path.dropFirst(root.count + 1))
    guard validRelative(rel) else { throw Problem("Choose a file within a paired folder.") }
    let key = folded(rel)
    let left = join(pair.left, rel)
    let right = join(pair.right, rel)
    let provider = under(pair.right, cloud)
    result["left"] = left
    result["right"] = right
    result["relative"] = rel
    result["profile"] = pair.profile
    result["id"] = pair.id
    result["paused"] = pair.paused
    result["backups"] = inspectionBackups(left)
    result["driveMirror"] = mirroredByDrive(left)
    do {
        if provider { result["account"] = try DriveLocation(pair.right).account }
        guard try validatedRoots(pair.left, pair.right, pair.profile) == pair.roots else {
            throw Problem("A paired folder was replaced. Reconnect the original folder.")
        }
        try pair.validateRoots()
        let stopped = try metadata(pair.dir + "/stop") != nil
        result["paused"] = pair.paused || stopped

        func excluded(_ part: String, _ reason: String, _ rule: String? = nil) -> Object {
            result["rule"] = rule ?? reason
            result["excludedBy"] = part
            result["projectExclusion"] = reason == "Development project"
            let name = part.isEmpty ? leaf(pair.left) : leaf(part)
            let why: String
            if reason == "Development project", let marker = rule {
                why = "\(name) contains \(leaf(marker)). Personal skips this project."
            } else if let rule = rule {
                why = "\(name) matches \(rule)."
            } else if folded(name).hasSuffix(".photoslibrary") {
                why = "Photos libraries stay out of folder sync."
            } else {
                switch reason {
                case "Symbolic link": why = "Blood Drive skips links and leaves their targets alone."
                case "Possible credential": why = "A previous check found a possible sign-in secret in this version."
                case "Private or system": why = "The name of \(name) matches a private or system file rule."
                case "Developer folder", "Developer file", "Developer archive":
                    why = "Personal skips developer files and folders like \(name)."
                case "Hidden": why = "This profile skips hidden items like \(name)."
                case "Generated": why = "This profile skips generated files and folders like \(name)."
                case "Temporary": why = "This profile skips temporary files like \(name)."
                default: why = "\(name) matches the “\(reason)” rule."
                }
            }
            return answer("excluded", "Left out of this pair", why + " An older copy may remain in Drive.")
        }
        func inspectSkip(_ view: Inventory) -> Object? {
            guard let (part, reason) = view.skips.first else { return nil }
            if let bytes = view.unavailable[part] {
                result["bytes"] = bytes
                result["excludedBy"] = part
                return answer("placeholder", "Needs a local copy", "Make this item available in Finder, then check again. This check didn’t download it.")
            }
            return excluded(part, reason, view.explanations[part])
        }

        let mac = try Inventory(pair.left, 0, pair.kind, focus: key)
        try mac.scan()
        if let explanation = inspectSkip(mac) { return explanation }
        if let rule = mac.matchingRule(rel) {
            var parent = ""
            for component in rel.split(separator: "/").dropLast() {
                parent = join(parent, String(component))
                if let ancestorRule = mac.matchingRule(parent + "/") {
                    return excluded(parent, "Local ignore rules", ancestorRule)
                }
            }
            return excluded(rel, "Local ignore rules", rule)
        }
        let drive = try Inventory(pair.right, 1, pair.kind, focus: key)
        try drive.scan()
        if let explanation = inspectSkip(drive) { return explanation }
        let a = mac.files[key]
        let b = drive.files[key]
        result["bytes"] = a?.sig.size ?? b?.sig.size ?? 0
        if mac.directories.contains(key) || drive.directories.contains(key) {
            return answer("review", "A folder has this name", "Choose a file or open the folder in Finder.")
        }
        guard mac.files.count == (a == nil ? 0 : 1), drive.files.count == (b == nil ? 0 : 1),
              a?.rel ?? rel == rel, b?.rel ?? rel == rel else {
            return answer("review", "Check the name", "A parent is a file, or the two spellings differ. Check the paths in Finder.")
        }

        let sensitive = try load(pair.dir + "/sensitive.json", Sensitive())
        if let a = a, let blocked = sensitive.left[key], blocked.stat == a.sig { return excluded(rel, blocked.reason) }
        if let b = b, let blocked = sensitive.right[key], blocked.stat == b.sig { return excluded(rel, blocked.reason) }

        let snapshot = try selectedSnapshot(pair, key)
        let prior = snapshot?.items.value
        guard prior.map({ validIndexRow($0, key: key) }) ?? true else {
            throw Problem("The saved comparison doesn’t match these folders. Review this pair.")
        }
        let cached = provider ? try cachedCheck(pair.dir + "/cloud.json", key: key) : nil
        if let check = cached, check.at > 0, check.at.isFinite,
           let prior = prior, prior.name == rel,
           receiptMatches(check, pair: pair, item: prior) || receiptBelongsToPath(check, pair: pair, name: rel) {
            if check.status == "uploaded" {
                result["previousAt"] = check.at
            } else if let previous = check.priorUpload, previous > 0, previous.isFinite {
                result["previousAt"] = previous
            }
        }

        func verifyEvidence() throws {
            try mac.checkInspection()
            try drive.checkInspection()
            try pair.validateRoots()
            let current = try readPair(pair.id)
            guard current.enabled, current.sources == pair.sources, current.profile == pair.profile,
                  current.roots == pair.roots, current.paused == pair.paused, current.created == pair.created,
                  try (metadata(pair.dir + "/stop") != nil) == stopped else {
                throw Problem("Pairing changed during the check. Check again.")
            }
        }
        try verifyEvidence()
        if let b = b, b.placeholder {
            result["bytes"] = b.sig.size
            return answer("placeholder", "Needs a local copy", "The Drive item is online-only. Make it available in Finder for a contents check. No download was requested.")
        }
        if snapshot?.pending.value?.suspended == true {
            return answer("unavailable", "Waiting for another comparison",
                          "This item was unavailable or left out at the last check. The remaining copy is on hold.")
        }
        if snapshot?.pending.value != nil {
            return answer("review", "Review this file", "A missing copy is under review. Check the surviving side before deciding.")
        }
        if snapshot?.unresolved?.contains(key) == true {
            return answer("review", "Review this file", "The last comparison couldn’t resolve this file. Review the pair for details.")
        }
        if a == nil && b == nil {
            return answer("missing", prior == nil ? "No record in your paired folders" : "Neither copy is available",
                          "Check Recovery or search Google Drive. This result doesn’t establish what happened.")
        }
        if a == nil || b == nil {
            if prior != nil {
                return answer("review", a == nil ? "Missing on this Mac" : "Missing from the Drive folder",
                              "A previous comparison found two copies. Review the remaining copy.")
            }
            return answer(a != nil ? "newMac" : "newDrive", a != nil ? "New file on this Mac" : "New file in the Drive folder",
                          "Only one copy is present. Sync still needs to check its contents and eligibility.")
        }
        guard let prior = prior, prior.name == rel, prior.stat[0] == a?.sig, prior.stat[1] == b?.sig else {
            return answer("changed", "Change detected", "The current copies haven’t been compared. Earlier upload reports can’t confirm this edit.")
        }
        if !provider {
            result["matched"] = true
            return answer("matched", "Copies match on this Mac", "The saved comparison still matches both files. No Google upload report is available.")
        }
        var status = "waiting"
        var at = 0.0
        if refresh {
            // Never call synchronize or publish a new receipt here. The
            // background worker owns the index and its confirmation queue.
            honorSharing(pair)
            status = try providerStatus(providerFlags(right))
            at = Date().timeIntervalSince1970
            try verifyEvidence()
            guard let latest = try selectedSnapshot(pair, key), latest.items.value == prior, latest.pending.value == nil,
                  latest.unresolved?.contains(key) != true else {
                throw Problem("The saved comparison changed during the check. Check again.")
            }
        } else if let cached = cached, cached.at > 0, cached.at.isFinite, receiptMatches(cached, pair: pair, item: prior) {
            status = cached.status
            at = cached.at
        }
        result["matched"] = true
        result["observedAt"] = at
        switch status {
        case "uploaded":
            result["confirmed"] = true
            result["uploadedAt"] = at
            result["previousAt"] = 0
            return answer("uploaded", "Drive reported this upload", "Both copies still match the version Google Drive reported uploaded.")
        case "error":
            return answer("review", "Check Google Drive", "Check for sharing, Trash, exclusions or unresolved conflicts before continuing.")
        case "waiting":
            return answer("waiting", "Latest edit unconfirmed", "Both copies match on this Mac. Google Drive hasn’t confirmed this version.")
        default:
            return answer("unknown", "Couldn’t confirm", "Both copies match on this Mac. Google Drive didn’t return a complete upload report.")
        }
    } catch {
        return answer("unavailable", "Couldn’t finish checking", error.localizedDescription)
    }
}

private func findFile(_ query: String) throws -> Object {
    let term = folded(query.trimmingCharacters(in: .whitespacesAndNewlines))
    guard !term.isEmpty else { throw Problem("Enter a filename.") }
    var results = [[String: String]]()
    var incomplete = false
    for pair in try pairs(includeDisabled: true) {
        let account = (try? DriveLocation(pair.right).account) ?? ""
        func add(_ name: String, _ source: String, _ recovery: String = "") {
            guard validRelative(name), folded(name).contains(term) else { return }
            results.append([
                "path": join(pair.left, name), "relative": name, "account": account, "id": pair.id,
                "source": source, "recoveryPath": recovery,
            ])
        }
        if pair.enabled {
            do {
                let snapshot = try load(pair.dir + "/index.json", Snapshot(roots: pair.roots))
                guard snapshot.roots == pair.roots else { throw Problem("The comparison belongs to another folder.") }
                for (key, item) in snapshot.items where snapshot.pending[key] == nil {
                    if validIndexRow(item, key: key) {
                        add(item.name, snapshot.unresolved?.contains(key) == true ? "review" : "index")
                    } else { incomplete = true }
                }
                for (key, item) in snapshot.pending {
                    if folded(item.name) == key {
                        add(item.name, item.suspended == true ? "index" : "review")
                    } else { incomplete = true }
                }
                // Search only the bounded path list from the last report. Never
                // descend into a skipped project just to fill search results.
                if let report = try? object(pair.dir + "/report.json"),
                    report["id"] as? String == pair.id,
                    let skips = report["skips"] as? [[String]] {
                    for row in skips {
                        guard let relative = row.first else { continue }
                        let key = folded(relative)
                        if snapshot.items[key] == nil && snapshot.pending[key] == nil {
                            add(relative, "excluded")
                        }
                    }
                }
            } catch { incomplete = true }
        }
        do {
            for saved in try recoveryItems(pair) {
                if let name = saved["name"] as? String, let path = saved["path"] as? String {
                    add(name, "recovery", path)
                }
            }
        } catch { incomplete = true }
    }
    results.sort {
        let a = $0["relative"] ?? "", b = $1["relative"] ?? ""
        let x = folded(leaf(a)) == term, y = folded(leaf(b)) == term
        if x != y { return x }
        if a != b { return a < b }
        return ($0["path"] ?? "", $0["source"] ?? "", $0["recoveryPath"] ?? "")
            < ($1["path"] ?? "", $1["source"] ?? "", $1["recoveryPath"] ?? "")
    }
    return ["rows": Array(results.prefix(100)), "more": results.count > 100, "incomplete": incomplete]
}

func inspectionCommand(_ args: [String]) throws -> Any? {
    switch args.first {
    case "drive-activity":
        guard args.count == 1 || args == ["drive-activity", "queue"] else {
            throw Problem("Choose the folder list or the upload queue.")
        }
        return try driveActivity(queue: args.count == 2)
    case "check-file":
        guard args.count == 2 || (args.count == 3 && args[2] == "recheck") else {
            throw Problem("Choose one file for a read-only check.")
        }
        return try inspectFile(args[1], refresh: args.count == 3)
    case "find-file":
        guard args.count == 2 else { throw Problem("Enter one filename.") }
        return try findFile(args[1])
    case "pair-preview":
        guard args.count == 3 else { throw Problem("Choose the Mac and Drive folders to preview.") }
        return try pairPreview(args[1], args[2])
    case "pair-activate":
        guard args.count == 4 else { throw Problem("Preview the selection first.") }
        return try pairActivate(args[1], args[2], args[3])
    default:
        return nil
    }
}
