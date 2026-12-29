import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct FileCheck: Decodable {
    var state, title, detail, path, left, right, account, id, relative, profile, rule, excludedBy: String
    var paused, matched, confirmed: Bool
    var checkedAt, uploadedAt, previousAt: Double
    var observedAt: Double?
    var projectExclusion: Bool?
    var driveMirror: Bool?
    var bytes: Int64
    var backups: [String]
}
struct FileHit: Decodable {
    var path, relative, account, id, source: String
    var recoveryPath: String?
}
struct Hits: Decodable {
    var rows: [FileHit]
    var more: Bool
    var incomplete: Bool?
}
struct PairPlan: Decodable {
    var left, right, account, token, id, blocked: String
    var ready, activated, changed, existing: Bool
    var up, down, same, conflicts, removals, skipped, unknown, downloads: Int
    var upBytes, downBytes, downloadBytes: Int64
    var rows: [[String]]
    var backups: [String]
    // The folder around the destination may be shared, so this one would be too.
    var shared: Bool?
    var driveMirror: Bool?
}
struct SavedFile: Decodable, Identifiable {
    var id, name, side, path: String
    var at: Double
    var bytes: Int64
}
struct ArchiveListing: Decodable {
    var items: [SavedFile]
    var bytes: Int64
}
struct Restored: Decodable {
    var path: String
    var bytes: Int64
}

// Keep stdout drained even when a large preview or index is returned. A read
// cancelled by a newer request is never allowed to replace the newer result.
private struct Envelope<Value: Decodable>: Decodable {
    var kind: String
    var data: Value?
    var text: String?
}
final class RequestHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false
    func run(_ process: Process) throws {
        lock.lock()
        defer { lock.unlock() }
        if cancelled { throw CancellationError() }
        try process.run()
        self.process = process
    }
    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
        if let p = process, p.isRunning { p.terminate() }
    }
}
enum Bridge {
    static func request<T: Decodable>(_ args: [String], as type: T.Type = T.self) async throws -> T {
        let handle = RequestHandle()
        let backups = prefs.stringArray(forKey: "automatic") ?? []
        let value: T = try await withTaskCancellationHandler(
            operation: {
                try await withCheckedThrowingContinuation { continuation in
                    DispatchQueue.global(qos: .userInitiated).async {
                        do {
                            let p = Process()
                            let pipe = Pipe()
                            p.executableURL = RelayPaths.worker
                            p.arguments = ["sync"] + args
                            var env = ProcessInfo.processInfo.environment
                            env["BLOOD_DRIVE_BACKUP_ROOTS"] = String(
                                decoding: try JSONEncoder().encode(backups), as: UTF8.self)
                            p.environment = env
                            p.standardInput = FileHandle.nullDevice
                            p.standardError = FileHandle.nullDevice
                            p.standardOutput = pipe
                            try handle.run(p)
                            let body = pipe.fileHandleForReading.readDataToEndOfFile()
                            p.waitUntilExit()
                            let decoder = JSONDecoder()
                            guard let last = body.split(separator: 10).last else {
                                throw UserProblem("The check stopped before it finished. Try again.")
                            }
                            let reply = try decoder.decode(Envelope<T>.self, from: last)
                            guard reply.kind == "result", p.terminationStatus == 0, let result = reply.data else {
                                throw UserProblem(
                                    reply.text
                                        ?? "Couldn’t complete the request. Check folder access and try again.")
                            }
                            continuation.resume(returning: result)
                        } catch { continuation.resume(throwing: error) }
                    }
                }
            }, onCancel: { handle.cancel() })
        try Task.checkCancellation()
        return value
    }
}

enum Route: Hashable {
    case folders
    case detail(String)
    case review, recovery, inspect, add, settings, backups, activity, help, workspace, connect
    /// The sidebar page this belongs to.
    var section: Route {
        switch self {
        case .detail, .add, .activity, .review, .recovery, .backups, .inspect: return .folders
        case .connect, .help: return .settings
        default: return self
        }
    }
}
@MainActor final class Navigation: ObservableObject {
    #if TESTING
        var sampleArchive: [Version]?
        var sampleSearch: Hits?
        var samplePlan: PairPlan?
        var sampleMirrors: [DriveMirror]?
    #endif
    weak var noticeCoordinator: SyncCoordinator?
    weak var pauseCoordinator: SyncCoordinator?
    var pauseTimer: Timer?
    @Published var resumeTime: Double?
    @Published var notifications = prefs.bool(forKey: "reviewAlerts") {
        didSet { prefs.set(notifications, forKey: "reviewAlerts") }
    }
    @Published var page: Route = .folders
    @Published var history: [Route] = []
    @Published var working = false
    @Published var find = ""
    @Published var queryID = UUID()
    @Published var priorReport: Double?
    @Published var checked: FileCheck?
    @Published var checking = false
    @Published var checkError = ""
    @Published var lastPath = ""
    @Published var activityTab = 0
    @Published var archiveSearch = ""
    @Published var archivePair = ""
    @Published var archiveFile = ""
    @Published var reviewPair = ""
    @Published var reviewID = ""
    @Published var newFolder = ""
    @Published var appearance = prefs.string(forKey: "appearance") ?? "System" {
        didSet {
            prefs.set(appearance, forKey: "appearance")
            applyAppearance()
        }
    }
    var show: (() -> Void)?
    var statusVisibilityChanged: ((Bool) -> Void)?
    @Published var showStatusItem = prefs.object(forKey: "showStatusItem") as? Bool ?? true {
        didSet {
            prefs.set(showStatusItem, forKey: "showStatusItem")
            statusVisibilityChanged?(showStatusItem)
        }
    }
    private var inspection: Task<Void, Never>?
    private var pendingDrop: UUID?
    func applyAppearance() {
        switch appearance {
        case "Light": NSApp.appearance = NSAppearance(named: .aqua)
        case "Dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: NSApp.appearance = nil
        }
    }
    func go(_ route: Route, sub: Bool = false) {
        guard !working else { return }
        pendingDrop = nil
        if sub && page != route { history.append(page) } else if !sub {
            // Opened from a menu or a notification. Back still leads somewhere.
            history = route.section == route ? [] : [route.section]
        }
        page = route
    }
    var backAction: (() -> Void)? {
        if history.isEmpty { return nil }
        return { self.back() }
    }
    func back() {
        guard !working else { return }
        pendingDrop = nil
        if page == .inspect && !lastPath.isEmpty && (history.isEmpty || !find.isEmpty) {
            clearCheck()
            return
        }
        page = history.popLast() ?? .folders
    }
    func open(_ route: Route) {
        go(route)
        show?()
    }
    func archive(pair: String = "", query: String = "", file: String = "", sub: Bool = false) {
        guard !working else { return }
        archivePair = pair
        archiveSearch = query
        archiveFile = file
        go(.recovery, sub: sub)
    }
    func review(pair: String = "", id: String = "", sub: Bool = false) {
        guard !working else { return }
        reviewPair = pair
        reviewID = id
        go(.review, sub: sub)
    }
    func add(_ path: String = "") {
        guard !working else { return }
        newFolder = path
        go(.add, sub: true)
    }
    func clearCheck() {
        pendingDrop = nil
        inspection?.cancel()
        inspection = nil
        checkError = ""
        checked = nil
        checking = false
        lastPath = ""
        priorReport = nil
    }
    func search() {
        guard !working else { return }
        clearCheck()
        find = ""
        queryID = UUID()
        go(.inspect)
    }
    func pickFile() {
        guard !working else { return }
        let p = NSOpenPanel()
        p.canChooseDirectories = false
        p.canChooseFiles = true
        p.resolvesAliases = false
        p.allowsMultipleSelection = false
        p.prompt = "Check file"
        p.message = "Choose a file to check both locations and Drive’s last upload report. Nothing will be sent."
        if p.runModal() == .OK, let url = p.url { check(url.path) }
    }
    func check(_ path: String, recheck: Bool = false) {
        guard !working else { return }
        let previous = checked?.path == path ? checked : nil
        clearCheck()
        if let previous {
            priorReport = max(previous.uploadedAt, previous.previousAt)
        }
        if page != .inspect {
            find = ""
            go(.inspect, sub: true)
        }
        checking = true
        lastPath = path
        inspection = Task {
            do {
                let result: FileCheck = try await Bridge.request(
                    ["check-file", path] + (recheck ? ["recheck"] : []))
                try Task.checkCancellation()
                checked = result
            } catch {
                guard !Task.isCancelled else { return }
                checkError = error.localizedDescription
            }
            checking = false
        }
    }
    func drop(_ items: [NSItemProvider], revealWindow: Bool = false) -> Bool {
        guard !working, items.count == 1, let item = items.first,
            item.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        else { return false }
        // A provider can deliver its URL after a later drop, selection or navigation.
        let request = UUID()
        pendingDrop = request
        item.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { [weak self] data, _ in
            DispatchQueue.main.async {
                guard let self, self.pendingDrop == request, !self.working else { return }
                self.pendingDrop = nil
                if revealWindow { self.show?() }
                guard let data, let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL,
                    url.host == nil || url.host == "" || url.host == "localhost", url.path.hasPrefix("/")
                else {
                    self.search()
                    self.checkError = "Drop one local file from Finder, or choose it with ⌘O."
                    return
                }
                self.check(url.path)
            }
        }
        return true
    }
}
struct Decision: Identifiable {
    let pair: FolderPair
    let row: Removal
    let batch: String
    var id: String { pair.id + "-" + row.id }
    var timed: Bool { !row.held && row.deadline > 0 }
    var side: String { sideName(row.survivor) }
    var time: String {
        stamp(row.deadline, concise: Calendar.current.isDateInToday(Date(timeIntervalSince1970: row.deadline)))
    }
    func act(_ choice: String, with c: SyncCoordinator) {
        let side = choice == "recover" ? row.missing : row.survivor
        c.run("review", pair, extra: [choice, side, batch, row.id])
    }
}
func sideName(_ side: String) -> String { side.lowercased() == "mac" ? "Mac" : "Drive" }
extension SyncCoordinator {
    var canSyncNow: Bool {
        !loading && !busy && !paused && pairs.contains { !$0.paused && (!offline || !$0.usesProvider) }
    }
    var decisions: [Decision] {
        pairs.flatMap { p -> [Decision] in
            guard let r = reports[p.id] else { return [] }
            return (r.removals ?? []).map { Decision(pair: p, row: $0, batch: r.batch) }
        }.sorted { a, b in
            if a.timed != b.timed { return a.timed }
            if a.timed && a.row.deadline != b.row.deadline { return a.row.deadline < b.row.deadline }
            return a.row.since < b.row.since
        }
    }
    var pendingCount: Int { pairs.reduce(0) { $0 + (reports[$1.id]?.waiting ?? 0) } }
    func problem(_ p: FolderPair) -> String? {
        if let text = problems[p.id] ?? receiptProblems[p.id] { return text }
        guard let r = reports[p.id] else { return nil }
        if r.errors > 0 { return r.issues.first?.last ?? "Open this folder to review its file issues." }
        if r.providerWarning { return "Drive couldn’t confirm access. Check the account and sharing settings." }
        if r.waiting > 0 && (r.removals?.isEmpty ?? true) {
            return "Check this folder again to see the pending decisions."
        }
        return nil
    }
    var problemPairs: [FolderPair] { pairs.filter { problem($0) != nil } }
    var reviewCount: Int { pendingCount + problemPairs.filter { (reports[$0.id]?.waiting ?? 0) == 0 }.count }
    var oldestComparison: Double? {
        let active = pairs.filter { !$0.paused }
        let dates = active.compactMap { reports[$0.id]?.completedAt }.filter { $0 > 0 }
        return dates.count == active.count ? dates.min() : nil
    }
    var shortLine: String {
        if loading { return "Loading folders…" }
        if decisions.first?.timed == true { return "Removal pending" }
        if reviewCount > 0 || hasError { return "Needs review" }
        if pairs.isEmpty { return "No folders paired" }
        if paused || pairs.allSatisfy({ $0.paused }) { return "Sync paused" }
        if offline && pairs.contains(where: { $0.usesProvider }) { return "Offline" }
        if let running, let p = pairs.first(where: { $0.id == running }) { return "Checking " + p.title }
        if watcherConnecting { return "Connecting…" }
        if !watcherHealthy { return "Checking periodically" }
        if reports.values.contains(where: { ($0.cloudUnknown ?? 0) > 0 }) { return "Drive status unknown" }
        if reports.values.contains(where: { ($0.cloudPending ?? 0) > 0 }) { return "Waiting for Drive" }
        return "Watching for changes"
    }
    var tint: Color {
        if reviewCount > 0 || hasError { return Ink.caution }
        if paused || offline || loading || pairs.isEmpty || !watcherHealthy || pairs.allSatisfy({ $0.paused }) {
            return Ink.soft
        }
        if busy || reports.values.contains(where: { ($0.cloudPending ?? 0) > 0 }) { return Ink.accent }
        return Ink.good
    }
}
