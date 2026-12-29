import Darwin
import Foundation

private let staleDecision = Problem(
    "The selection changed or the decision already ran. Check Recovery for saved copies and review the updated list.")

// A Hold request can arrive while another worker owns the lock. Persist a
// bounded receipt with the index so we can report the actual result on retry.
struct DecisionOutcome: Codable, Equatable {
    let id: String
    let side: String
    let removed: Bool

    var message: String {
        let whereTo = side == "mac" ? "Mac" : "Drive"
        return removed
            ? "The " + whereTo + " copy already moved to local Recovery. Open Recovery to restore a separate copy."
            : "The missing " + whereTo + " copy was already put back. No further changes were made."
    }
}

func decisionSnapshot(_ pair: Pair) throws -> Snapshot {
    let path = pair.dir + "/index.json"
    if try metadata(path) == nil, try metadata(pair.dir + "/report.json") != nil {
        throw Problem("The saved comparison is missing. Review the pair and Recovery before continuing.")
    }
    let snapshot = try load(path, Snapshot(roots: pair.roots))
    try snapshot.validateReview(pair)
    return snapshot
}

// A selection is resolved from signed-in pair state, never from an arbitrary filename supplied by the UI.
struct ReviewSelection {
    let operation, side, batch: String
    let ids: Set<String>

    init(_ args: [String]) throws {
        guard args.count >= 6, ["hold", "recover", "remove"].contains(args[2]),
            ["mac", "drive"].contains(args[3]), Set(args.dropFirst(5)).count == args.count - 5
        else { throw Problem("Choose a single action and side, and at least one distinct item.") }
        operation = args[2]
        side = args[3]
        batch = args[4]
        ids = Set(args.dropFirst(5))
    }

    func keys(_ snapshot: Snapshot, _ pair: Pair) throws -> Set<String> {
        if let outcome = snapshot.resolved?.first(where: { ids.contains($0.id) }) { throw Problem(outcome.message) }
        guard batch == reviewID(try snapshot.members()) else { throw staleDecision }
        var keys = Set<String>()
        for (key, row) in snapshot.pending where row.suspended != true {
            guard let item = snapshot.items[key] else { throw staleDecision }
            let id = try row.selectionID(pair, key, item)
            if ids.contains(id) {
                guard side == (operation == "recover" ? row.missing : row.remaining) else { throw staleDecision }
                keys.insert(key)
            }
        }
        guard keys.count == ids.count else { throw staleDecision }
        return keys
    }
}

extension Pending {
    func selectionID(_ pair: Pair, _ key: String, _ item: IndexEntry) throws -> String {
        let fields = [
            pair.id, String(pair.created.bitPattern), pair.left, pair.right, pair.profile, pair.policy,
            key, name, action, item.sha, original ?? "", instance ?? "", held == true ? "held" : "timed",
            String(since.bitPattern), try encoder.encode(survivor).base64EncodedString(),
        ] + pair.roots.map(String.init)
        return digest(try encoder.encode(fields))
    }
}

extension Snapshot {
    func outcome(_ pair: Pair, _ change: Change, scoped: Bool) throws -> DecisionOutcome? {
        let removed = change.action == "lostLeft" || change.action == "lostRight"
        guard removed || scoped, let row = pending[change.key], let item = items[change.key] else { return nil }
        return try DecisionOutcome(id: row.selectionID(pair, change.key, item),
            side: removed ? row.remaining : row.missing, removed: removed)
    }

    func members(includeSuspended: Bool = false) throws -> [[String]] {
        try pending.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }.compactMap { key -> [String]? in
            guard let row = pending[key], let item = items[key], item.stat.count == 2,
                validRelative(row.name), folded(row.name) == key, row.since.isFinite, row.since >= 0,
                row.held == true || (row.original == nil && row.explicit != true && row.suspended != true),
                row.action == "lostLeft" || row.action == "lostRight"
            else { throw Problem("Invalid pending removal. Review this pair before continuing.") }
            if row.suspended == true && !includeSuspended { return nil }
            return [key, row.action, item.sha]
        }
    }

    var hasHolds: Bool { pending.values.contains { $0.held == true } }

    // Preserve the original decision context even as rows are resolved one at a time.
    // All held rows have their own guard. Never derive their state solely from today's count.
    mutating func hold(_ keys: Set<String>, explicit: Bool) throws {
        guard !keys.isEmpty else { return }
        let members = try members()
        let batch = reviewID(members)
        for key in keys {
            guard var row = pending[key], let item = items[key] else { throw staleDecision }
            if row.held != true || row.original == nil {
                if originals == nil { originals = [:] }
                if originals?[batch] == nil { originals?[batch] = members }
                row.original = batch
            }
            row.held = true
            if explicit { row.explicit = true }
            if row.instance == nil { row.instance = token() }
            if row.survivor == nil { row.survivor = item.stat[row.remaining == "mac" ? 0 : 1] }
            pending[key] = row
        }
    }

    mutating func pruneBatches() {
        guard let originals = originals else { return }
        let retained = Set(pending.values.compactMap(\.original))
        let keep = originals.filter { retained.contains($0.key) }
        self.originals = keep.isEmpty ? nil : keep
    }

    func validateReview(_ pair: Pair) throws {
        guard roots == pair.roots else { throw Problem("The saved index belongs to different folders.") }
        if !pending.isEmpty { _ = try members(includeSuspended: true) }
        if hasHolds {
            guard pair.guarded else { throw Problem("A compatibility guard is missing. Keep this pair paused.") }
            var checked = [String: Set<[String]>]()
            for (key, row) in pending where row.held == true {
                guard let id = row.original, let entries = originals?[id], let item = items[key],
                    row.instance != nil, row.survivor != nil else { throw staleDecision }
                if checked[id] == nil {
                    guard reviewID(entries) == id else { throw staleDecision }
                    checked[id] = Set(entries)
                }
                guard checked[id]?.contains([key, row.action, item.sha]) == true else { throw staleDecision }
            }
        }
    }

    func updateDecisions(_ report: inout Object, _ pair: Pair) throws {
        let batch = reviewID(try members())
        var rows = [Object]()
        var missing = [[String]]()
        var earliest = Double.infinity, held = 0
        for (key, row) in pending.sorted(by: { $0.value.name < $1.value.name }) {
            if row.suspended == true { continue }
            guard let item = items[key] else { throw staleDecision }
            let isHeld = row.held == true || pair.policy == "review"
            let deadline = isHeld ? 0 : row.since + 300
            if isHeld { held += 1 } else { earliest = min(earliest, deadline) }
            let id = try row.selectionID(pair, key, item)
            rows.append([
                "id": id, "name": row.name, "action": row.action, "missing": row.missing, "survivor": row.remaining,
                "held": isHeld, "since": row.since, "deadline": deadline, "batch": row.original ?? batch,
                "bytes": row.survivor?.size ?? item.stat[row.remaining == "mac" ? 0 : 1].size,
            ])
            missing.append([row.name, row.missing == "mac" ? "Missing on Mac" : "Missing on Drive"])
        }
        report["removalPolicy"] = pair.policy
        report["removals"] = rows
        report["batch"] = batch
        report["missing"] = missing
        report["waiting"] = rows.count
        report["suspendedRemovals"] = pending.count - rows.count
        report["review"] = held > 0
        report["held"] = held
        report["timed"] = rows.count - held
        report["deadline"] = earliest.isFinite ? earliest : 0
    }
}

// The guard commits before an incompatible index. Only drop it after every
// hold has been resolved and the replacement index has been flushed.
func commitDecisions(_ pair: Pair, _ snapshot: Snapshot) throws -> Object {
    let protect = pair.policy == "review" || snapshot.hasHolds
    if protect { try savePair(pair, protect: true) }
    try save(snapshot, pair.dir + "/index.json")
    var report = try object(pair.dir + "/report.json")
    if !report.isEmpty {
        try snapshot.updateDecisions(&report, pair)
        try saveObject(report, pair.dir + "/report.json")
    }
    if !protect { try savePair(pair, protect: false) }
    return report
}

func changePolicy(_ pair: Pair, _ choice: String) throws -> Pair {
    guard ["review", "timed"].contains(choice) else { throw Problem("Choose review or timed removals.") }
    var snapshot = try decisionSnapshot(pair)
    var updated = pair
    updated.removalPolicy = choice
    if choice == "review" { try snapshot.hold(Set(snapshot.pending.keys), explicit: true) }
    // Switching back to timed only affects future losses.
    _ = try commitDecisions(updated, snapshot)
    return try readPair(pair.id)
}

// Holding never changes a user's files. It remains available while paused or offline.
// Wait for a concurrent run to checkpoint, then either durably hold the exact rows or
// report stale state (the item may already have moved into Recovery).
func holdSelection(_ pair: Pair, _ selection: ReviewSelection) throws -> Object {
    var snapshot = try decisionSnapshot(pair)
    let keys = try selection.keys(snapshot, pair)
    try snapshot.hold(keys, explicit: true)
    return try commitDecisions(pair, snapshot)
}

// Reject the entire selection before the first write if any direction, version,
// participant, or batch has changed. Compatibility commands can only handle a
// complete, untouched, homogeneous legacy batch. They cannot bypass a scoped hold.
func reviewedChanges(
    _ pair: Pair, _ prior: Snapshot, _ losses: [Change], _ batch: String, _ selection: ReviewSelection?, _ want: String?
) throws -> [Change] {
    let selected: Set<String>
    if let selection = selection {
        selected = try selection.keys(prior, pair)
        guard selection.batch == batch else { throw staleDecision }
    } else {
        guard want == batch, pair.policy == "timed", Set(losses.map(\.action)).count == 1,
            prior.pending.values.allSatisfy({ $0.held == true && $0.original == batch && $0.explicit != true })
        else { throw staleDecision }
        selected = Set(prior.pending.keys)
    }
    guard !losses.isEmpty, try reviewID(prior.members()) == batch else { throw staleDecision }
    let rows = losses.filter { selected.contains($0.key) }
    guard rows.count == selected.count else { throw staleDecision }
    for loss in rows {
        guard let row = prior.pending[loss.key], let item = loss.a ?? loss.b,
            row.action == loss.action, row.name == loss.name,
            item.sha == prior.items[loss.key]?.sha, row.survivor == item.stat else { throw staleDecision }
    }
    return rows
}

// Re-read the rule chain and the actual directory entries at the point of
// publication. A new ignore rule, case variant, marker, symlink, unavailable
// folder, replacement or reappearing copy invalidates the earlier observation.
func revalidateLoss(_ pair: Pair, _ loss: Change) throws {
    try pair.validateRoots()
    for (side, root) in pair.sources.enumerated() {
        let view = try Inventory(root, side, pair.kind, focus: loss.key)
        try view.scan()
        guard !view.blocked.contains(""), !view.ignored(loss.name, loss.key), view.unavailable.isEmpty,
            !view.directories.contains(loss.key) else { throw staleDecision }
        let saved = side == 0 ? loss.a : loss.b
        if let item = saved {
            guard let current = view.files[loss.key], current.rel == item.rel, !current.placeholder,
                current.sig == item.stat else { throw staleDecision }
        } else if view.files[loss.key] != nil { throw staleDecision }
        try ensureStable(join(root, loss.name), saved)
    }
}
