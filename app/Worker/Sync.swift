import Darwin
import Foundation

struct Pending: Codable, Equatable {
    let since: Double
    let action: String
    let name: String
    var held: Bool? = nil
    var original: String? = nil
    var instance: String? = nil
    var survivor: Signature? = nil
    var explicit: Bool? = nil
    var suspended: Bool? = nil
    var missing: String { action == "lostLeft" ? "mac" : "drive" }
    var remaining: String { action == "lostLeft" ? "drive" : "mac" }
}
struct Snapshot: Codable, Equatable {
    var roots: [UInt64]
    var items = [String: IndexEntry]()
    var pending = [String: Pending]()
    var unresolved: Set<String>? = nil
    var originals: [String: [[String]]]? = nil
    var resolved: [DecisionOutcome]? = nil
}
struct Change {
    let key: String
    let action: String
    let a, b: Item?
    var name: String { (a ?? b)?.rel ?? key }
    var sha: String { (a ?? b)?.sha ?? "" }
    func restoring() -> Change { Change(key: key, action: a == nil ? "down" : "up", a: a, b: b) }
}

func record(_ a: Item, _ b: Item) throws -> IndexEntry {
    guard a.sha == b.sha else { throw Problem("The two copies have different contents.") }
    return IndexEntry(sha: a.sha, stat: [a.stat, b.stat], name: a.rel)
}

func conflictName(_ item: Item) -> String {
    let name = leaf(item.rel) as NSString
    let ext = name.pathExtension
    var stem = String(name.deletingPathExtension.prefix(120))
    while stem.utf8.count > 150 { stem.removeLast() }
    let ending = ext.isEmpty || ext.utf8.count > 35 ? "" : "." + ext
    return join(parent(item.rel), stem + " (Drive conflict " + item.sha.prefix(10) + ")" + ending)
}
private let actions = ["", "same", "up", "down", "conflict", "lostLeft", "lostRight", "gone"]
private let descriptions = [
    "up": "Sent to Drive folder", "down": "Copied to Mac", "lostLeft": "Drive copy moved to Recovery",
    "lostRight": "Mac copy moved to Recovery", "conflict": "Both edits kept",
]
func action(_ a: Item?, _ b: Item?, _ prev: IndexEntry?) throws -> String {
    var mask: UInt32 = 0
    if let a = a {
        mask |= 1
        if a.sha == prev?.sha { mask |= 8 }
    }
    if let b = b {
        mask |= 2
        if b.sha == prev?.sha { mask |= 16 }
    }
    if let a = a, let b = b, a.sha == b.sha { mask |= 4 }
    let value = try core(relay_decide(mask))
    guard value < actions.count else { throw Problem("Unknown plan response.") }
    return actions[Int(value)]
}

/// Hash the names, directions and survivor digests so stale review buttons cannot
/// accidentally approve a different set. Match the previous worker's JSON layout.
func reviewID(_ removals: [Change]) -> String {
    reviewID(removals.map { [$0.key, $0.action, $0.sha] })
}
func reviewID(_ members: [[String]]) -> String {
    func quote(_ s: String) -> String {
        var escaped = "\""
        for c in s.utf16 {
            switch c {
            case 34: escaped += "\\\""
            case 92: escaped += "\\\\"
            case 8: escaped += "\\b"
            case 9: escaped += "\\t"
            case 10: escaped += "\\n"
            case 12: escaped += "\\f"
            case 13: escaped += "\\r"
            case 32...126: escaped.unicodeScalars.append(Unicode.Scalar(c)!)
            default: escaped += String(format: "\\u%04x", c)
            }
        }
        return escaped + "\""
    }
    let rows = members.map { "[" + $0.map(quote).joined(separator: ", ") + "]" }
    return digest(Data(("[" + rows.joined(separator: ", ") + "]").utf8))
}

func synchronize(_ pair: Pair, _ mode: String, _ want: String? = nil, selection: ReviewSelection? = nil,
    now: Double = Date().timeIntervalSince1970) throws
    -> Object
{
    let began = DispatchTime.now().uptimeNanoseconds
    // Check the full selection policy once, including for older saved pairs.
    // The checks around actual writes only need to repeat the identity check.
    guard try validatedRoots(pair.left, pair.right, pair.profile) == pair.roots else {
        throw Problem("A sync folder moved or was replaced. Reconnect the original location.")
    }
    honorSharing(pair)
    let left = pair.left
    let right = pair.right
    let dir = pair.dir
    let verify = mode == "verify" || mode == "audit"
    let preview = mode == "preview" || mode == "peek" || verify
    let scoped = selection != nil || mode == "recover" || mode == "approve"
    let avoidDownloads = (preview && mode != "audit") || scoped
    let remoteProvider = under(right, cloud)
    let flags = remoteProvider ? providerFlags(right) : [:]
    guard !providerBad(flags) else {
        throw Problem("Drive reports sharing, exclusion, trash or a conflict. Resolve it before continuing.")
    }
    let offline = remoteProvider && !providerReady(flags)
    try pair.validateRoots()
    let stored = try decisionSnapshot(pair)
    var prior = stored
    // An upgraded batch can shrink before its first new scan. Migrate the original
    // set first, so external restorations do not convert its survivors to timers.
    let activePending = stored.pending.filter { $0.value.suspended != true }
    let oldBulk = try core(relay_review(UInt64(activePending.count), UInt64(stored.items.count))) == 2
    // If a process died between writing the guard and the index, preserve all
    // possible decisions. An incomplete hold must not turn back into a timer.
    let interrupted = pair.guarded && !stored.hasHolds
    if !preview && (oldBulk || pair.policy == "review" || interrupted) {
        try prior.hold(Set(activePending.keys), explicit: pair.policy == "review" || interrupted)
    }
    let oldSensitive = try load(dir + "/sensitive.json", Sensitive())
    let local = try Inventory(left, 0, pair.kind, inspecting: avoidDownloads)
    let remote = try Inventory(right, 1, pair.kind, inspecting: avoidDownloads)
    local.priorSkips = oldSensitive.left
    remote.priorSkips = oldSensitive.right
    if !preview { event("status", ["text": "Comparing " + leaf(left) + " with Drive…"]) }
    try local.scan()
    try remote.scan()
    guard local.directories.isDisjoint(with: remote.files.keys), remote.directories.isDisjoint(with: local.files.keys)
    else {
        throw Problem("A file and a directory share a name. Rename one to continue.")
    }
    var next = prior
    var unresolved = Set<String>()
    var total = Set(prior.items.keys)
    total.formUnion(local.files.keys)
    total.formUnion(remote.files.keys)
    var changed = [Change]()
    var removals = [Change]()
    var issues = [[String]]()
    var excluded = 0
    var counts = [String: Int]()
    var dirty = stored.pending != prior.pending
    func skip(_ key: String) {
        excluded += 1
        if scoped { unresolved.insert(key); return }
        // A transient placeholder or exclusion cannot release an existing hold.
        // Hide it while ineligible, then require a fresh selection on return.
        if var row = next.pending[key], row.held == true {
            if row.suspended != true { row.suspended = true; row.instance = token() }
            next.pending[key] = row
            unresolved.insert(key)
            return
        }
        next.pending.removeValue(forKey: key)
        if next.items.removeValue(forKey: key) != nil { dirty = true }
    }
    func failed(_ rel: String, _ error: Error) {
        unresolved.insert(folded(rel))
        issues.append([rel, String(error.localizedDescription.prefix(420))])
    }
    for k in total.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
        let priorItem = prior.items[k]
        let name = local.files[k]?.rel ?? remote.files[k]?.rel ?? priorItem?.name ?? k
        if let priorItem = priorItem {
            guard priorItem.stat.count == 2, priorItem.sha.utf8.count == 64,
                priorItem.sha.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                validRelative(priorItem.name), folded(priorItem.name) == k
            else { throw Problem("Invalid saved index. Review this pair before syncing.") }
        }
        if local.ignored(name, k) || remote.ignored(name, k) {
            skip(k)
            continue
        }
        // A Drive eviction can change ctime without an edit. Keep the old
        // baseline intact and defer the decision until the contents are local.
        // Never infer a loss or publish over an uncertain online-only version.
        if !verify, let entry = remote.files[k], entry.placeholder, let old = priorItem,
            entry.sig.samePlaceholder(as: old.stat[1]),
            entry.sig != old.stat[1] || local.files[k]?.sig != old.stat[0] {
            remote.cloudWait += 1
            unresolved.insert(k)
            if !scoped && !preview {
                if var row = next.pending[k], row.held == true {
                    if row.suspended != true { row.suspended = true; row.instance = token() }
                    next.pending[k] = row
                } else { next.pending.removeValue(forKey: k) }
            }
            if preview || scoped || local.files[k]?.sig != old.stat[0] {
                failed(name, Problem("The Drive copy is online-only. Download it in Finder to compare both versions."))
            }
            continue
        }
        do {
            let a = try local.item(k, priorItem, verify, avoidDownloads)
            // Content rules can reject the Mac copy after the name checks. The
            // pair then skips both sides, even if Drive has an online-only copy.
            if local.blocked.contains(k) {
                skip(k)
                continue
            }
            let b = try remote.item(k, priorItem, verify, avoidDownloads)
            if remote.blocked.contains(k) {
                skip(k)
                continue
            }
            if let a = a, let b = b, a.rel != b.rel {
                throw Problem("Case-only name difference. Rename one copy to match.")
            }
            let kind = try action(a, b, priorItem)
            switch kind {
            case "gone":
                if scoped { unresolved.insert(k); continue }
                next.pending.removeValue(forKey: k)
                next.items.removeValue(forKey: k)
                dirty = true
            case "same":
                guard let a = a, let b = b else { throw Problem("Invalid pair state.") }
                if !scoped { next.pending.removeValue(forKey: k) }
                if priorItem?.stat[0] != a.stat || priorItem?.stat[1] != b.stat || priorItem?.name != a.rel {
                    if scoped || preview { unresolved.insert(k) }
                    else {
                        next.items[k] = try record(a, b)
                        dirty = true
                    }
                }
                counts["same", default: 0] += 1
            case "lostLeft", "lostRight": removals.append(Change(key: k, action: kind, a: a, b: b))
            default:
                unresolved.insert(k)
                changed.append(Change(key: k, action: kind, a: a, b: b))
            }
        } catch { failed(name, error) }
    }
    try pair.validateRoots()
    let batch = reviewID(removals)
    let bulk = try core(relay_review(UInt64(removals.count), UInt64(prior.items.count))) == 2
    let skipped = remote.skips.merging(local.skips) { _, local in local }
    if preview {
        let rows = (changed + removals).map { [$0.name, $0.action] }
        let size = changed.reduce(Int64(0)) { $0 + (($1.a ?? $1.b)?.stat.size ?? 0) }
        let downloads = remote.files.filter { key, entry in
            entry.placeholder && !local.ignored(entry.rel, key) && !remote.ignored(entry.rel, key)
        }
        let checked = (counts["same"] ?? 0) + rows.count
        var summary: Object = [
            "id": pair.id, "files": total.count - excluded, "rows": rows, "issues": issues, "skipped": skipped.count,
            "skips": skipped, "bytes": size, "bulk": bulk, "same": counts["same"] ?? 0, "providerWarning": offline,
            "count": counts["same"] ?? 0, "errors": issues.count, "up": 0, "down": 0, "removed": 0,
            "waiting": removals.count, "readOnly": true,
            "checked": checked, "downloadCount": downloads.count,
            "downloadBytes": downloads.values.reduce(Int64(0)) { $0 + $1.sig.size },
            "unknownFolders": remote.unavailable.count,
        ]
        if remoteProvider {
            let cached = try cachedChecks(dir + "/cloud.json")
            let absent = Set(removals.map(\.key))
            summary["cachedUploads"] =
                prior.items.filter { key, item in
                    guard let c = cached[key], !unresolved.contains(key), !absent.contains(key),
                        next.items[key] != nil else { return false }
                    return c.status == "uploaded" && receiptMatches(c, pair: pair, item: item)
                }.count
        }
        return summary
    }
    var scheduled = [Change]()
    if scoped {
        // Validation has compared both trees. Discard the ordinary work list.
        // A review action never grants permission to apply an unrelated change.
        changed.removeAll()
        let selected = try reviewedChanges(pair, prior, removals, batch, selection, want)
        let recover = mode == "recover" || selection?.operation == "recover"
        if !recover && (!issues.isEmpty || offline || !local.unavailable.isEmpty || !remote.unavailable.isEmpty) {
            throw Problem("Check unavailable files and Google Drive before removing a surviving copy.")
        }
        try local.checkInspection()
        try remote.checkInspection()
        for loss in selected {
            guard local.files[loss.key]?.placeholder != true, remote.files[loss.key]?.placeholder != true else {
                throw Problem("Download the surviving copy before reviewing this change.")
            }
            try checkPublication(right, loss.name, uploaded: !recover)
        }
        if recover { changed = selected.map { $0.restoring() } }
        else { scheduled = selected }
    } else {
        var reversedHolds = Set<String>()
        for loss in removals {
            let waiting = prior.pending[loss.key]
            var row: Pending
            if let waiting = waiting, waiting.action == loss.action, waiting.name == loss.name { row = waiting }
            else {
                if waiting?.held == true { reversedHolds.insert(loss.key) }
                row = Pending(since: now, action: loss.action, name: loss.name)
            }
            row.suspended = nil
            if row.instance == nil { row.instance = token() }
            row.survivor = (loss.a ?? loss.b)?.stat
            next.pending[loss.key] = row
        }
        try next.hold(reversedHolds, explicit: true)
        if bulk || pair.policy == "review" {
            try next.hold(Set(removals.map(\.key)), explicit: pair.policy == "review")
        }
        for loss in removals {
            guard let row = next.pending[loss.key] else { continue }
            let mask: UInt32 = (issues.isEmpty ? 0 : 1) | (offline ? 2 : 0) | (row.held == true ? 4 : 0)
            if try core(relay_missing(0, mask, now - row.since)) == 2 { scheduled.append(loss) }
        }
    }
    if remoteProvider && !privateDestination(flags) && !changed.isEmpty {
        throw Problem("Drive could not confirm that this folder is private. Waiting before copying changes.")
    }
    let sensitive = Sensitive(left: local.sensitive, right: remote.sensitive)
    if !scoped && sensitive != oldSensitive { try save(sensitive, dir + "/sensitive.json") }
    let recovery = recoveryRoot(pair)
    let history = recovery + "/" + stamp("yyyy-MM-dd HH.mm.ss") + " " + token().prefix(7)
    func checkpoint() throws {
        try pair.validateRoots()
        next.unresolved = unresolved.isEmpty ? nil : unresolved
        next.pruneBatches()
        try save(next, dir + "/index.json")
    }
    let guardRequired = pair.policy == "review" || next.hasHolds
    if guardRequired && !pair.guarded { try savePair(pair, protect: true) }
    if next.hasHolds && next.pending != stored.pending { try checkpoint() }
    func canWrite() throws {
        try pair.validateRoots()
        if try metadata(dir + "/stop") != nil { throw Problem("Sync paused.") }
    }
    var recent = [[String]]()
    var receivedResult = false
    let selectedLosses = scoped ? Dictionary(uniqueKeysWithValues: removals.map { ($0.key, $0) }) : [:]
    var visited = 0
    var lastTick = Date()
    func copy(_ toMac: Bool, _ item: Item, _ old: Item?, _ rel: String? = nil) throws -> Item {
        try copyChecked(
            toMac ? right : left, item, toMac ? left : right, rel ?? old?.rel ?? item.rel, old: old,
            history: history + (toMac ? "/Mac" : "/Drive")) {
                if scoped, let loss = selectedLosses[folded(item.rel)] { try revalidateLoss(pair, loss) }
                try canWrite()
            }
    }
    for change in changed + scheduled {
        try canWrite()
        var a = change.a
        var b = change.b
        let k = change.key
        do {
            let outcome = try next.outcome(pair, change, scoped: scoped)
            switch change.action {
            case "conflict":
                guard let original = a, let incoming = b else { throw Problem("Missing conflict input.") }
                let alt = conflictName(incoming)
                let key = folded(alt)
                guard !local.ignored(alt, key), !remote.ignored(alt, key) else {
                    throw Problem("Conflict copy would be excluded. Resolve manually.")
                }
                try checkPublication(right, original.rel)
                try checkPublication(right, alt)
                for root in [left, right] {
                    let p = join(root, alt)
                    if try metadata(p) != nil {
                        guard try fingerprint(p, regular(p)) == incoming.sha else {
                            throw Problem("Another conflict copy exists. Review " + alt)
                        }
                    }
                }
                let l = join(left, alt)
                let r = join(right, alt)
                if try metadata(l) == nil { _ = try copy(true, incoming, nil, alt) }
                let ca = Item(rel: alt, stat: try regular(l), sha: incoming.sha)
                if try metadata(r) == nil { _ = try copy(false, ca, nil, alt) }
                let cb = Item(rel: alt, stat: try regular(r), sha: incoming.sha)
                next.items[key] = try record(ca, cb)
                dirty = true
                recent.append([alt, "Conflict copy"])
                b = try copy(false, original, incoming)
            case "up":
                guard let source = a else { throw Problem("Missing local file.") }
                b = try copy(false, source, b)
            case "down":
                guard let source = b else { throw Problem("Missing remote file.") }
                a = try copy(true, source, a)
            case "lostLeft", "lostRight":
                if !issues.isEmpty { continue }
                guard let survivor = a ?? b else { throw Problem("Missing surviving file.") }
                let mac = a != nil
                guard try metadata(join(mac ? right : left, change.name)) == nil else {
                    throw Problem("A missing file reappeared. Retrying next pass.")
                }
                if !scoped { try checkPublication(right, survivor.rel, uploaded: true) }
                try archiveOnly(mac ? left : right, survivor, history + (mac ? "/Mac" : "/Drive")) {
                    try checkPublication(right, survivor.rel, uploaded: true)
                    try revalidateLoss(pair, change)
                    try canWrite()
                }
                next.items.removeValue(forKey: k)
                next.pending.removeValue(forKey: k)
            default: throw Problem("Unexpected action.")
            }
            if let a = a, let b = b { next.items[k] = try record(a, b) }
            if let outcome = outcome { next.resolved = [outcome] + (next.resolved ?? []).prefix(63) }
            next.pending.removeValue(forKey: k)
            unresolved.remove(k)
            dirty = true
            counts[change.action, default: 0] += 1
            if change.action == "down" && change.name.hasPrefix("Results/") { receivedResult = true }
            recent.append([change.name, descriptions[change.action] ?? "Updated"])
        } catch { failed(change.name, error) }
        visited += 1
        if visited % 100 == 0 || Date().timeIntervalSince(lastTick) >= 4 {
            try checkpoint()
            lastTick = Date()
            event(
                "progress",
                ["done": visited, "total": changed.count + scheduled.count, "text": "Checked \(visited) changes"])
        }
    }
    try pair.validateRoots()
    if dirty || stored.pending != next.pending || stored.unresolved ?? [] != unresolved
        || !fm.fileExists(atPath: dir + "/index.json") { try checkpoint() }
    let old = try object(dir + "/report.json")
    let rows = Array((Array(recent.reversed()) + (old["recent"] as? [[String]] ?? [])).prefix(150))
    let newSkips = skipped.keys.sorted().prefix(1500).map { [$0, skipped[$0] ?? "Skipped"] }
    let lastChange = recent.isEmpty ? (old["lastChange"] as? Double ?? 0) : now
    var report: Object = [
        "id": pair.id, "at": now, "count": next.items.count, "same": counts["same", default: 0],
        "up": counts["up", default: 0], "down": counts["down", default: 0], "conflicts": counts["conflict", default: 0],
        "removed": counts["lostLeft", default: 0] + counts["lostRight", default: 0], "skipped": skipped.count,
        "receivedResult": receivedResult,
        "recent": rows, "skips": newSkips, "pendingCloud": local.cloudWait + remote.cloudWait, "lastChange": lastChange,
        "changes": (old["changes"] as? Int ?? 0) + recent.count, "recovery": String(recovery),
        "provider": remoteProvider, "providerWarning": offline,
    ]
    try next.updateDecisions(&report, pair)
    let matched = next.pending.isEmpty && unresolved.isEmpty
        ? next.items : next.items.filter { next.pending[$0.key] == nil && !unresolved.contains($0.key) }
    report["matched"] = matched.count
    let status = try cloudReport(right, dir, matched, false)
    report.merge(status) { _, v in v }
    report["syncIssues"] = Array(issues.prefix(80))
    report["syncErrors"] = issues.count
    if !scoped && issues.isEmpty { report["completedAt"] = Date().timeIntervalSince1970 }
    else if let previous = old["completedAt"] { report["completedAt"] = previous }
    else if old["errors"] as? Int == 0 { report["completedAt"] = old["at"] }
    report["errors"] = issues.count + (status["cloudErrors"] as? Int ?? 0)
    issues.append(contentsOf: status["cloudIssues"] as? [[String]] ?? [])
    report["issues"] = Array(issues.prefix(80))
    report["elapsedMS"] = Int((DispatchTime.now().uptimeNanoseconds - began) / 1_000_000)
    try saveObject(report, dir + "/report.json")
    if (pair.guarded || guardRequired) && pair.policy == "timed" && !next.hasHolds {
        try savePair(pair, protect: false)
    }
    return report
}
