import Darwin
import Foundation
import SQLite3

// Google Drive for desktop can mirror a Mac folder independently of the
// My Drive pair. This optional diagnostic never participates in sync decisions.
// Drive's private schema can change. Missing evidence must never imply an empty queue.
private let driveState = home + "/Library/Application Support/Google/DriveFS"
private let unavailable = Problem("Google Drive’s separate upload queue is unavailable. Check Google Drive for desktop.")

private final class DriveDatabase {
    private var db: OpaquePointer?
    private let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000

    init(_ path: String) throws {
        // Only use an existing live WAL database. Don't create files or follow links.
        for suffix in ["", "-wal", "-shm"] {
            guard let info = try metadata(path + suffix), info.kind == 1, !info.dataless else { throw unavailable }
        }
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW | SQLITE_OPEN_PRIVATECACHE
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK, sqlite3_db_readonly(db, "main") == 1 else {
            throw unavailable
        }
        sqlite3_busy_timeout(db, 60)
        sqlite3_progress_handler(db, 10_000, { raw in
            let timer = Unmanaged<DriveDatabase>.fromOpaque(raw!).takeUnretainedValue()
            return DispatchTime.now().uptimeNanoseconds > timer.deadline ? 1 : 0
        }, Unmanaged.passUnretained(self).toOpaque())
        guard sqlite3_exec(db, "PRAGMA query_only=ON; PRAGMA trusted_schema=OFF; PRAGMA temp_store=MEMORY; BEGIN", nil, nil, nil) == SQLITE_OK else {
            throw unavailable
        }
    }
    deinit { sqlite3_close_v2(db) }

    func read(_ sql: String, _ row: (OpaquePointer) throws -> Void) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw unavailable }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_stmt_readonly(statement) == 1 else { throw unavailable }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return
            case SQLITE_ROW: try row(statement)
            default: throw unavailable
            }
        }
    }
}

private func text(_ row: OpaquePointer, _ column: Int32) -> String? {
    guard sqlite3_column_type(row, column) == SQLITE_TEXT, let value = sqlite3_column_text(row, column) else { return nil }
    let count = Int(sqlite3_column_bytes(row, column))
    guard count <= 4096, let s = String(bytes: UnsafeBufferPointer(start: value, count: count), encoding: .utf8),
          !s.contains("\0") else { return nil }
    return s
}

private struct Mirror {
    let path, account: String
    let id: Int64
}
private func mirrors() throws -> [Mirror] {
    let store = try DriveDatabase(driveState + "/root_preference_sqlite.db")
    var roots = [Mirror]()
    try store.read("""
        SELECT root_id, last_seen_absolute_path, account_token FROM roots
        WHERE state=2 AND sync_type=1 AND destination=1 AND one_shot=0 AND is_my_drive=0
        """) { row in
        guard let path = text(row, 1), path.hasPrefix("/"), validRelative(String(path.dropFirst())),
              let account = text(row, 2), (1...64).contains(account.utf8.count),
              account.utf8.allSatisfy({ (48...57).contains($0) }) else { return }
        roots.append(Mirror(path: path, account: account, id: sqlite3_column_int64(row, 0)))
    }
    return roots
}

func mirroredByDrive(_ path: String, folder: Bool = false) -> Bool {
    let local = folded(path)
    return (try? mirrors())?.contains { folder ? overlap(local, folded($0.path)) : under(local, folded($0.path)) } == true
}

private struct Queue {
    var count: Int64 = 0
    var bytes: Int64 = 0
    var groups = [String: Int64]()
}

// Group files by parent first. Walk only those parents, never the filesystem,
// file contents, temporary upload directory or a list of every item in Drive.
private func uploads(_ account: String, _ roots: [Mirror]) throws -> [Int64: Queue] {
    let db = try DriveDatabase(driveState + "/" + account + "/mirror_sqlite.db")
    var summaries = [Int64: Queue]()
    try db.read("""
        SELECT r.root_id, m.inode FROM root_config r JOIN mirror_item m USING(local_stable_id)
        WHERE r.root_state=1 AND r.is_my_drive=0 AND m.is_root=1
        """) { row in
        let id = sqlite3_column_int64(row, 0)
        guard let root = roots.first(where: { $0.id == id }),
              let inode = try? identity(root.path), inode == UInt64(bitPattern: sqlite3_column_int64(row, 1)) else { return }
        summaries[id] = Queue()
    }
    var remaining: Int64 = 0
    try db.read("SELECT count(*) FROM queued_uploads") { remaining = sqlite3_column_int64($0, 0) }
    guard remaining > 0 else { return summaries }
    try db.read("""
        WITH RECURSIVE batches(dir, n, bytes) AS (
            SELECT m.parent_local_stable_id, count(*), sum(q.size)
            FROM queued_uploads q JOIN mirror_item m ON m.local_stable_id=q.local_stable_id
            WHERE typeof(q.size)='integer' AND q.size>=0 GROUP BY m.parent_local_stable_id
        ), walk(dir, child, n, bytes, hops) AS (
            SELECT dir, NULL, n, bytes, 0 FROM batches
            UNION ALL
            SELECT f.parent_local_stable_id, f.local_stable_id, w.n, w.bytes, w.hops+1
            FROM walk w JOIN mirror_item f ON f.local_stable_id=w.dir
            WHERE f.is_root=0 AND w.hops<128
        )
        SELECT r.root_id, c.local_filename, sum(w.n), sum(w.bytes)
        FROM walk w JOIN root_config r ON r.local_stable_id=w.dir
        LEFT JOIN mirror_item c ON c.local_stable_id=w.child
        GROUP BY r.root_id, c.local_filename
        """) { row in
        let id = sqlite3_column_int64(row, 0), n = sqlite3_column_int64(row, 2), size = sqlite3_column_int64(row, 3)
        guard n > 0, remaining >= n else { throw unavailable }
        remaining -= n
        guard let total = summaries[id]?.bytes else { return }
        guard size >= 0, total <= Int64.max - size else { throw unavailable }
        summaries[id]?.count += n
        summaries[id]?.bytes += size
        if let name = text(row, 1) { summaries[id]?.groups[name] = n }
    }
    guard remaining == 0 else { throw unavailable }
    return summaries
}

func driveActivity(queue: Bool) throws -> [Object] {
    let active = try pairs()
    let roots = try mirrors().filter { root in active.contains { overlap(folded($0.left), folded(root.path)) } }
    var result = [Object]()
    for (account, selected) in Dictionary(grouping: roots, by: \.account) {
        let counts = queue ? try? uploads(account, selected) : nil
        for root in selected {
            var item: Object = ["path": root.path]
            if let summary = counts?[root.id] {
                item["count"] = summary.count
                item["bytes"] = summary.bytes
                // Only name a folder that already appears in this pair's exclusions.
                if let pair = active.first(where: { $0.left == root.path }),
                    let report = try? object(pair.dir + "/report.json"), let skips = report["skips"] as? [[String]] {
                    let skipped = Set(skips.compactMap(\.first))
                    if let top = summary.groups.filter({ skipped.contains($0.key) }).max(by: { $0.value < $1.value }) {
                        item["excluded"] = top.key
                        item["excludedCount"] = top.value
                    }
                }
            }
            result.append(item)
        }
    }
    return result.sorted { ($0["path"] as? String ?? "") < ($1["path"] as? String ?? "") }
}
