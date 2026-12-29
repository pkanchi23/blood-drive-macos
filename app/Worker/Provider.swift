import Darwin
import Foundation

// Google Drive for desktop owns the connection. This is a local metadata query.
typealias Flags = [String: Int]
private let flagPattern = try! NSRegularExpression(pattern: #"(?m)^\s*((?:is|has)\w+) = ([01]);"#)
private let problemFlags = ["isShared", "isTrashed", "isExcludedFromSync", "hasUnresolvedConflicts"]
private let uploadFlags = ["isUploaded", "isUploading"] + problemFlags

/// The Drive folder the user chose to share with an agent account: the workspace,
/// or the folder that holds everything synced. Its parents must still be private, and every other provider warning still stops sync.
/// A worker process handles one pair, so this is set once before provider use.
var sharedRoot: String?
func honorSharing(_ pair: Pair) {
    sharedRoot = pair.allowShared != true ? nil : pair.sharedParent == true ? parent(pair.right) : isWorkspace(pair.left) ? pair.right : nil
}

/// A new folder beside folders that may be shared together is shared with them.
/// The person sees that in the preview before anything is sent.
func joinShared(_ right: String) throws -> Bool {
    let place = parent(right)
    guard under(right, cloud), try pairs().contains(where: { $0.allowShared == true && $0.sharedParent == true && parent($0.right) == place }) else { return false }
    sharedRoot = place
    return true
}

func providerFlags(_ path: String, timeout seconds: Double = 5) -> Flags {
    var flags = rawProviderFlags(path, timeout: seconds)
    if let root = sharedRoot, under(path, root), flags["isShared"] == 1 { flags["isShared"] = 0 }
    return flags
}
private func rawProviderFlags(_ path: String, timeout seconds: Double) -> Flags {
    guard under(path, cloud) else { return [:] }
    let tool = Process()
    let pipe = Pipe()
    #if TESTING
    // A test executable must never consult a live provider, including on a missing stub.
    guard let stub = ProcessInfo.processInfo.environment["BLOOD_DRIVE_TEST_PROVIDER"], stub.hasPrefix("/") else {
        return [:]
    }
    tool.executableURL = URL(fileURLWithPath: stub)
    #else
    tool.executableURL = URL(fileURLWithPath: "/usr/bin/fileproviderctl")
    #endif
    tool.arguments = ["evaluate", path]
    tool.standardOutput = pipe
    tool.standardError = pipe
    let began = DispatchTime.now().uptimeNanoseconds
    do { try tool.run() } catch { return [:] }
    let timeout = DispatchWorkItem {
        if tool.isRunning { tool.terminate() }
    }
    DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: timeout)
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    tool.waitUntilExit()
    timeout.cancel()
    guard tool.terminationStatus == 0,
        Double(DispatchTime.now().uptimeNanoseconds - began) < seconds * 1_000_000_000 else { return [:] }
    let raw = String(decoding: data, as: UTF8.self)
    var flags = Flags()
    for m in flagPattern.matches(in: raw, range: NSRange(location: 0, length: raw.utf16.count)) {
        if let k = Range(m.range(at: 1), in: raw), let v = Range(m.range(at: 2), in: raw) {
            let field = String(raw[k])
            let value = Int(raw[v])
            // Two responses with inconsistent values must never yield a positive claim.
            if let prior = flags[field], prior != value { return [:] }
            flags[field] = value
        }
    }
    return flags
}
func providerBad(_ flags: Flags) -> Bool {
    problemFlags.contains { flags[$0] == 1 }
}
func privateDestination(_ flags: Flags) -> Bool {
    flags["isSyncPaused"] != 1 && problemFlags.allSatisfy { flags[$0] == 0 }
}
func providerReady(_ flags: Flags) -> Bool {
    flags["isUploaded"] == 1 && flags["isUploading"] == 0 && privateDestination(flags)
}
func providerStatus(_ flags: Flags) throws -> String {
    var mask: UInt32 = 0
    var set: UInt32 = 0
    for (i, key) in uploadFlags.enumerated() {
        if let n = flags[key], n == 0 || n == 1 {
            mask |= 1 << i
            if n == 1 { set |= 1 << i }
        }
    }
    let code = try core(relay_cloud(mask, set))
    if code == 4 { return "error" }
    guard mask == 63, flags["isSyncPaused"] != 1 else { return "unknown" }
    switch code {
    case 2: return "waiting"
    case 3: return "uploaded"
    default: return "unknown"
    }
}

struct CloudCheck: Codable, Equatable {
    var sha: String
    var stat: Signature
    var at: Double
    var status: String
    // Optional for v0.2 / v0.3.1 readers. Scope includes the account path,
    // pair generation and both roots. Name and signatures bind both file versions.
    var scope: String?
    var name: String?
    var local: Signature?
    var attempts: Int?
    var priorUpload: Double?
    var priorSHA: String?
}

// An old receipt is usable only from this pair's own, validated index.
// New records also distinguish relinks and either-side path or identity changes.
private func receiptScope(_ pair: Pair) -> String {
    let parts = [pair.id, String(pair.created.bitPattern), pair.left, pair.right, pair.profile]
        + pair.roots.map { String($0) } + (pair.devices ?? []).map { String($0) }
    return digest(Data(parts.joined(separator: "\0").utf8))
}
private func matchesReceipt(_ check: CloudCheck, _ scope: String, _ item: IndexEntry) -> Bool {
    guard item.stat.count == 2, check.sha == item.sha, check.stat == item.stat[1], check.at > 0 else { return false }
    if let saved = check.scope {
        return scope == saved && check.name == item.name && check.local == item.stat[0]
    }
    return check.name == nil && check.local == nil
}
func receiptMatches(_ check: CloudCheck, pair: Pair, item: IndexEntry) -> Bool {
    matchesReceipt(check, receiptScope(pair), item)
}
func receiptBelongsToPath(_ check: CloudCheck, pair: Pair, name: String) -> Bool {
    check.scope == receiptScope(pair) && check.name == name
}

// A v0.2 record can be {} until its first provider check.
private func baseChecks(_ path: String) throws -> [String: CloudCheck] {
    guard try metadata(path) != nil else { return [:] }
    let data = try safeRead(path)
    if let existing = try? decoder.decode([String: CloudCheck].self, from: data) { return existing }
    guard let raw = try JSONSerialization.jsonObject(with: data) as? [String: Object] else {
        throw Problem("Invalid provider state.")
    }
    var result = [String: CloudCheck]()
    for (k, row) in raw where !row.isEmpty {
        result[k] = try decoder.decode(CloudCheck.self, from: JSONSerialization.data(withJSONObject: row))
    }
    return result
}

// Small queues live in the same atomic report as their counts and dates. This
// avoids decoding an entire index and rewriting thousands of successful checks
// for a single retry. The next full pass folds the new checks into cloud.json.
// Old workers ignore the new field and can recheck unconfirmed items normally.
private struct ReceiptWindow: Codable {
    let scope: String
    let index, base: Signature
    let items: [String: IndexEntry]
    var checks: [String: CloudCheck]
    let confirmed: Int
    let earliest, latest: Double
    static let capacity = 96
}
private func window(_ report: Object, _ path: String) throws -> ReceiptWindow? {
    guard let raw = report["receiptWindow"] as? Object else { return nil }
    let data = try JSONSerialization.data(withJSONObject: raw)
    let value = try decoder.decode(ReceiptWindow.self, from: data)
    guard value.items.count <= ReceiptWindow.capacity, value.confirmed >= 0,
        value.confirmed <= Int.max - value.items.count,
        value.checks.keys.allSatisfy({ value.items[$0] != nil }),
        try metadata(path)?.sig == value.base else { return nil }
    return value
}
private func mergedChecks(_ base: [String: CloudCheck], _ path: String) throws -> [String: CloudCheck] {
    guard base.count >= 128, let current = try window(object(parent(path) + "/report.json"), path)
    else { return base }
    return base.merging(current.checks) { _, latest in latest }
}
func cachedChecks(_ path: String) throws -> [String: CloudCheck] {
    try mergedChecks(baseChecks(path), path)
}
func cachedCheck(_ path: String, key: String) throws -> CloudCheck? {
    if let current = try window(object(parent(path) + "/report.json"), path), let check = current.checks[key] {
        return check
    }
    guard try metadata(path) != nil else { return nil }
    return try selectedRecord(safeRead(path), key: key, as: CloudCheck.self)
}

private let receiptLimit = 24
private struct ReceiptCandidate {
    let key: String
    let item: IndexEntry
    let due: Double
}

// Derive work from the existing index. No path journal, directory walk or content reads.
// Missing evidence starts immediately. Slow, offline and inconclusive replies back off.
private func retryTime(_ check: CloudCheck, now: Double) -> Double {
    let attempt = min(6, max(1, check.attempts ?? 1)) - 1
    let base = check.status == "waiting" ? 15 : 30
    let interval = Double(min(600, base << attempt))
    return min(check.at, now) + interval
}
private func summary(
    _ items: [String: IndexEntry], _ known: [String: CloudCheck], _ scope: String, _ now: Double
) -> Object {
    var latest = 0.0, earliest = Double.infinity, checked = 0.0, next = Double.infinity
    var confirmed = 0, unknown = 0, waiting = 0, queued = 0, errors = 0
    var issues = [[String]]()
    for (key, item) in items {
        guard let check = known[key], matchesReceipt(check, scope, item) else {
            queued += 1
            next = min(next, now)
            continue
        }
        checked = max(checked, check.at)
        if check.status == "uploaded" {
            confirmed += 1
            earliest = min(earliest, check.at)
            latest = max(latest, check.at)
            continue
        }
        switch check.status {
        case "error":
            errors += 1
            if issues.count < 80 {
                issues.append([item.name, "Check sharing, trash, exclusions or Drive conflicts."])
            }
        case "waiting": waiting += 1
        default: unknown += 1
        }
        next = min(next, retryTime(check, now: now))
    }
    var result: Object = [
        "cloudConfirmed": confirmed, "cloudPending": items.count - confirmed, "cloudErrors": errors,
        "cloudUnknown": unknown, "cloudWaiting": waiting, "cloudQueued": queued, "cloudIssues": issues,
        "receiptDue": next.isFinite ? next : 0,
    ]
    if checked > 0 { result["receiptCheckedAt"] = checked }
    if latest > 0 { result["receiptAt"] = latest; result["oldestReceiptAt"] = earliest }
    return result
}

// A normal comparison never waits for per-file provider calls. Stale receipts
// remain historical evidence only. The coordinator schedules a separate bounded pass.
func cloudReport(_ root: String, _ dir: String, _ items: [String: IndexEntry], _ verify: Bool) throws -> Object {
    guard under(root, cloud) else { return [:] }
    let pair = try readPair(leaf(dir))
    guard pair.dir == dir, pair.right == root else { throw Problem("Drive location changed. Check this pair again.") }
    let path = dir + "/cloud.json"
    let base = try baseChecks(path)
    let prior = try mergedChecks(base, path)
    let scope = receiptScope(pair)
    var known = prior
    for (key, saved) in prior {
        guard let item = items[key] else {
            known.removeValue(forKey: key)
            continue
        }
        if saved.scope == nil, matchesReceipt(saved, scope, item) {
            var migrated = saved
            migrated.name = item.name
            migrated.local = item.stat[0]
            migrated.scope = scope
            known[key] = migrated
        }
    }
    if known != base { try save(known, path) }
    var report = summary(items, known, scope, Date().timeIntervalSince1970)
    if known.count >= 128, let pending = report["cloudPending"] as? Int,
       pending > 0, pending <= ReceiptWindow.capacity {
        let queued = items.filter { key, item in
            guard let check = known[key] else { return true }
            return check.status != "uploaded" || !matchesReceipt(check, scope, item)
        }
        let batch = try ReceiptWindow(scope: scope, index: regular(dir + "/index.json"), base: regular(path),
            items: queued, checks: known.filter { queued[$0.key] != nil }, confirmed: items.count - pending,
            earliest: report["oldestReceiptAt"] as? Double ?? 0, latest: report["receiptAt"] as? Double ?? 0)
        report["receiptWindow"] = try jsonValue(batch)
    }
    return report
}

private func currentVersions(_ pair: Pair, _ item: IndexEntry) -> Bool {
    guard item.stat.count == 2, validRelative(item.name),
        let left = try? metadata(join(pair.left, item.name)), left.kind == 1,
        !left.dataless, left.sig == item.stat[0],
        let right = try? metadata(join(pair.right, item.name)), right.kind == 1, !right.dataless,
        right.sig == item.stat[1] else { return false }
    return true
}

private final class ReceiptResults: @unchecked Sendable {
    private let lock = NSLock()
    private var results = [String: (Flags, Double)]()
    func put(_ key: String, _ flags: Flags) {
        lock.lock()
        results[key] = (flags, Date().timeIntervalSince1970)
        lock.unlock()
    }
    func get(_ key: String) -> (Flags, Double)? {
        lock.lock()
        defer { lock.unlock() }
        return results[key]
    }
}

// Runs under the same per-pair lock as sync. Only local status files may be written.
// Recheck both sides and the pair generation after the provider responds, including
// the time spent waiting for other lanes. Late answers cannot bless a new version.
func refreshReceipts(_ pair: Pair) throws -> Object {
    honorSharing(pair)
    let dir = pair.dir
    let reportPath = dir + "/report.json", indexPath = dir + "/index.json", path = dir + "/cloud.json"
    var report = try object(reportPath)
    guard pair.enabled, !pair.paused, report["id"] as? String == pair.id else {
        throw Problem("Check this folder pair before refreshing Drive status.")
    }
    guard under(pair.right, cloud) else { return report }
    let scope = receiptScope(pair)
    let indexStat = try regular(indexPath)
    let pairStat = try regular(dir + "/pair.json")
    func validate() throws {
        try pair.validateRoots()
        guard try metadata(dir + "/stop") == nil, try regular(indexPath) == indexStat,
            try regular(dir + "/pair.json") == pairStat, try receiptScope(readPair(pair.id)) == scope else {
            throw Problem("Folder settings changed. Discarded the Drive response.")
        }
    }
    try validate()
    var batch = try window(report, path)
    let items: [String: IndexEntry]
    let old: [String: CloudCheck]
    if let current = batch, current.scope == scope, current.index == indexStat {
        items = current.items
        old = current.checks
    } else {
        batch = nil
        let snapshot = try decoder.decode(Snapshot.self, from: safeRead(indexPath))
        guard snapshot.roots == pair.roots else { throw Problem("Check the original paired folders.") }
        items = snapshot.items.filter { key, _ in
            snapshot.pending[key] == nil && snapshot.unresolved?.contains(key) != true
        }
        old = try cachedChecks(path)
    }
    var known = old
    var candidates = [ReceiptCandidate]()
    let start = Date().timeIntervalSince1970
    for (key, item) in items {
        var due = 0.0
        if let prev = old[key], matchesReceipt(prev, scope, item) {
            if prev.status == "uploaded" { continue }
            due = retryTime(prev, now: start)
            if due > start { continue }
        }
        guard validRelative(item.name), folded(item.name) == key, item.stat.count == 2 else {
            throw Problem("Invalid saved file record. Check this pair again.")
        }
        candidates.append(ReceiptCandidate(key: key, item: item, due: due))
    }
    // A crash can occur between the atomic cloud.json and report.json writes.
    // Rebuild a stale summary on that first retry instead of polling forever.
    if candidates.isEmpty {
        let current = summary(items, known, scope, start)
        let oldPending = report["cloudPending"] as? Int
        let due = report["receiptDue"] as? Double ?? 0
        if oldPending == current["cloudPending"] as? Int,
           oldPending == 0 || due > start { return report }
    }
    candidates.sort { $0.due == $1.due ? $0.key < $1.key : $0.due < $1.due }
    let slice = Array(candidates.prefix(receiptLimit))
    let answers = ReceiptResults()
    let lanes = min(3, slice.count)
    let budget = DispatchTime.now() + 2.5
    if lanes > 0, report["providerWarning"] as? Bool == true {
        let flags = providerFlags(pair.right, timeout: 2)
        guard privateDestination(flags) else {
            throw Problem("Drive status is unavailable. Waiting to retry.")
        }
        report["providerWarning"] = !providerReady(flags)
    }
    DispatchQueue.concurrentPerform(iterations: lanes) { lane in
        for i in stride(from: lane, to: slice.count, by: lanes) {
            let remaining = Double(budget.uptimeNanoseconds) - Double(DispatchTime.now().uptimeNanoseconds)
            if remaining < 100_000_000 { break }
            let entry = slice[i]
            guard currentVersions(pair, entry.item) else {
                answers.put(entry.key, [:])
                continue
            }
            let result = providerFlags(join(pair.right, entry.item.name), timeout: min(2, remaining / 1e9))
            answers.put(entry.key, currentVersions(pair, entry.item) ? result : [:])
        }
    }
    var queried = 0
    for entry in slice {
        let key = entry.key, item = entry.item
        guard let (flags, at) = answers.get(key) else { continue }
        queried += 1
        let status = currentVersions(pair, item) ? try providerStatus(flags) : "unknown"
        let prior = old[key].flatMap { check -> CloudCheck? in
            if check.scope == nil, check.name == nil, check.local == nil { return check }
            return check.scope == scope && check.name == item.name ? check : nil
        }
        let attempts = prior.flatMap { matchesReceipt($0, scope, item) ? $0.attempts : nil } ?? 0
        let latest = prior?.status == "uploaded" ? prior?.at : prior?.priorUpload
        let sha = prior?.status == "uploaded" ? prior?.sha : prior?.priorSHA
        known[key] = CloudCheck(sha: item.sha, stat: item.stat[1], at: at, status: status,
            scope: scope, name: item.name, local: item.stat[0],
            attempts: status == "uploaded" ? 0 : min(5, max(0, attempts)) + 1,
            priorUpload: latest, priorSHA: sha)
    }
    try validate()
    let end = Date().timeIntervalSince1970
    var status = summary(items, known, scope, end)
    if var current = batch {
        guard try regular(path) == current.base else { throw Problem("Drive evidence changed. Check again.") }
        current.checks = known
        status["receiptWindow"] = try jsonValue(current)
        status["cloudConfirmed"] = current.confirmed + (status["cloudConfirmed"] as? Int ?? 0)
        if current.confirmed > 0 {
            status["receiptAt"] = max(current.latest, status["receiptAt"] as? Double ?? 0)
            status["oldestReceiptAt"] = min(current.earliest, status["oldestReceiptAt"] as? Double ?? .infinity)
            status["receiptCheckedAt"] = max(current.latest, status["receiptCheckedAt"] as? Double ?? 0)
        }
    } else {
        report.removeValue(forKey: "receiptWindow")
    }
    // Do not spin on a large queue if all lanes stalled or returned incomplete flags.
    if let due = status["receiptDue"] as? Double, due > 0, due <= end {
        let stalled = queried < slice.count || slice.allSatisfy { known[$0.key]?.status == "unknown" }
        status["receiptDue"] = end + (stalled ? 30 : 1)
    }
    let formerCloudErrors = report["cloudErrors"] as? Int ?? 0
    let syncErrors = report["syncErrors"] as? Int ?? max(0, (report["errors"] as? Int ?? 0) - formerCloudErrors)
    let syncIssues = report["syncIssues"] as? [[String]]
        ?? Array((report["issues"] as? [[String]] ?? []).prefix(syncErrors))
    for field in ["receiptAt", "oldestReceiptAt", "receiptCheckedAt"] { report.removeValue(forKey: field) }
    report.merge(status) { _, value in value }
    report["errors"] = syncErrors + (status["cloudErrors"] as? Int ?? 0)
    report["issues"] = Array((syncIssues + (status["cloudIssues"] as? [[String]] ?? [])).prefix(80))
    // Leave the comparison timestamps, duration, local counts and review state untouched.
    if batch == nil, old != known { try save(known, path) }
    try saveObject(report, reportPath)
    return report
}
