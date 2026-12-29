import AppKit
import SwiftUI
import CoreServices
import Network

enum RelayPaths {
    static var worker: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/relay-worker") }
    static var data: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/RelayBackups") }
    static var home: URL { FileManager.default.homeDirectoryForCurrentUser }
    static var apps: URL { home.appendingPathComponent("Applications") }
    static var plist: URL { home.appendingPathComponent("Library/LaunchAgents/app.relayfiles.sync.plist") }
    static var installed: Bool {
        let location=Bundle.main.bundleURL.deletingLastPathComponent().standardizedFileURL.path
        return location == "/Applications" || location == apps.path
    }
    static let label="app.relayfiles.sync"
    static func agent(_ exe: String) -> [String:Any] {
        ["Label":label,"ProgramArguments":[exe,"--background"],"RunAtLoad":true,"KeepAlive":["SuccessfulExit":false],
         "ThrottleInterval":30,"ProcessType":"Interactive","LimitLoadToSessionType":"Aqua","AssociatedBundleIdentifiers":["app.relayfiles.desktop"]]
    }
    static func login(_ on:Bool) throws {
        let fm=FileManager.default
        if fm.fileExists(atPath:plist.path) {
            let data=try Data(contentsOf:plist)
            let object=try PropertyListSerialization.propertyList(from:data,format:nil) as? [String:Any]
            guard object?["Label"] as? String == label else {throw UserProblem("A different login item already uses this name.")}
        }
        if on {
            guard installed, let exe=Bundle.main.executableURL?.path else {throw UserProblem("Move Blood Drive to Applications before enabling login.")}
            try fm.createDirectory(at:plist.deletingLastPathComponent(),withIntermediateDirectories:true)
            let bytes=try PropertyListSerialization.data(fromPropertyList:agent(exe),format:.xml,options:0)
            try bytes.write(to:plist,options:.atomic)
            try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:plist.path)
        } else if fm.fileExists(atPath:plist.path) { try fm.removeItem(at:plist) }
    }
}
struct UserProblem: LocalizedError {
    let message:String
    init(_ message:String) { self.message=message }
    var errorDescription:String? { message }
}
struct FolderPair: Codable,Identifiable {
    var id:String
    var left:String
    var right:String
    var paused:Bool
    var enabled:Bool
    var removalPolicy:String?
    var profile:String?
    var protectedEnabled:Bool?
    var protectedPaused:Bool?
    var allowShared:Bool?
    var sharedParent:Bool?
    var usesProvider:Bool { right.hasPrefix(RelayPaths.home.path+"/Library/CloudStorage/") }
    var title:String { name(left) }
    var displayDrive:String {
        if let range=right.range(of:"/My Drive/") {return "My Drive / "+right[range.upperBound...].replacingOccurrences(of:"/",with:" / ")}
        return (right as NSString).abbreviatingWithTildeInPath
    }
    var icon:String {
        switch title {
        case "Desktop":return "desktopcomputer"
        case "Documents":return "doc.on.doc"
        case "Downloads":return "arrow.down.circle"
        case "Pictures":return "photo"
        case "Movies":return "film"
        case "Music":return "music.note"
        default:return "folder"
        }
    }
}
struct Removal: Codable, Identifiable {
    var id,name,action,missing,survivor:String
    var held:Bool
    var since,deadline:Double
    var batch:String
    var bytes:Int64
}
struct PairReport: Decodable {
    var id:String
    var at:Double
    var count:Int
    var matched:Int?
    var waiting:Int
    var review:Bool
    var errors:Int
    var up:Int
    var down:Int
    var conflicts:Int
    var skipped:Int
    var batch:String
    var recent:[[String]]
    var skips:[[String]]
    var missing:[[String]]
    var issues:[[String]]
    var recovery:String
    var providerWarning:Bool
    var provider:Bool
    var pendingCloud:Int
    var lastChange:Double
    var cloudConfirmed:Int?
    var cloudPending:Int?
    var cloudErrors:Int?
    var elapsedMS:Int?
    var removals:[Removal]?
    var held:Int?
    var timed:Int?
    var deadline:Double?
    var removalPolicy:String?
    var completedAt:Double?
    var syncErrors:Int?
    var receiptAt:Double?
    var oldestReceiptAt:Double?
    var receiptCheckedAt:Double?
    var receiptDue:Double?
    var cloudUnknown:Int?
    var cloudWaiting:Int?
    var cloudQueued:Int?
    var comparisonErrors:Int { syncErrors ?? max(0, errors - (cloudErrors ?? 0)) }
    /// Set on this pass only. The activity history can be stale or truncated.
    var receivedResult: Bool?
    var summaryTime:String {
        guard let elapsedMS=elapsedMS else {return prettyTime}
        let duration=elapsedMS<1000 ? "\(elapsedMS) ms":String(format:"%.1f s",Double(elapsedMS)/1000)
        return prettyTime+"  ·  "+duration
    }
    var prettyTime:String { Date(timeIntervalSince1970:completedAt ?? at).formatted(date:.abbreviated,time:.shortened) }
}

/// Own and invalidate the stream on its own serial queue. No main-thread
/// registration, and no callbacks to a released controller during a reload.
final class ChangeMonitor {
    private let queue = DispatchQueue(label: "app.relayfiles.events", qos: .utility)
    private var stream: FSEventStreamRef?
    private var started = false
    private var lastID: FSEventStreamEventId = 0
    private let changed: ([String], Set<String>, Bool) -> Void
    init(changed: @escaping ([String], Set<String>, Bool) -> Void) { self.changed = changed }

    // Match only this exact pair of flags. New flags, owner and attribute
    // changes, and structural events take the prompt path by default.
    static let directoryMetadata = FSEventStreamEventFlags(
        kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemInodeMetaMod
    )

    static let lossMask = FSEventStreamEventFlags(
        kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped |
        kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagEventIdsWrapped |
        kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount
    )
    func consume(_ paths: [String], _ flags: UnsafePointer<FSEventStreamEventFlags>,
                 _ ids: UnsafePointer<FSEventStreamEventId>, _ count: Int) {
        var loss = paths.count != count
        var unique = Set<String>()
        var metadataOnly = Set<String>()
        var highest: FSEventStreamEventId = 0
        for i in 0..<count {
            if flags[i] & Self.lossMask != 0 { loss = true }
            highest = max(highest, ids[i])
            if !loss, flags[i] & FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone) == 0 {
                let path = paths[i]
                let first = unique.insert(path).inserted
                if flags[i] == Self.directoryMetadata {
                    if first { metadataOnly.insert(path) }
                } else if !first {
                    // A stronger event wins regardless of its position in the batch.
                    metadataOnly.remove(path)
                }
            }
        }
        // File events for ordinary exchanges can arrive out of order within a
        // batch. An older ID in a progressing batch is not evidence of a gap.
        // Keep explicit loss flags authoritative, even when the maximum rises.
        if count > 0 && highest < lastID { loss = true }
        if loss { lastID = 0 }
        else if count > 0 { lastID = highest }
        if loss { changed([], [], true) }
        else if !unique.isEmpty { changed(Array(unique), metadataOnly, false) }
    }

    func start(_ paths: [String], ready: @escaping (Bool) -> Void) {
        queue.async {
            #if TESTING
            if let delay = ProcessInfo.processInfo.environment["BLOOD_DRIVE_TEST_WATCH_DELAY"].flatMap(Double.init) {
                Thread.sleep(forTimeInterval: delay)
            }
            if ProcessInfo.processInfo.environment["BLOOD_DRIVE_TEST_WATCH_FAIL"] != nil {
                ready(false)
                return
            }
            #endif
            var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                            retain: nil, release: nil, copyDescription: nil)
            let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes |
                kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot)
            let callback: FSEventStreamCallback = { _, info, count, raw, bits, ids in
                guard let info = info else { return }
                let owner = Unmanaged<ChangeMonitor>.fromOpaque(info).takeUnretainedValue()
                let paths = Unmanaged<CFArray>.fromOpaque(raw).takeUnretainedValue() as NSArray
                owner.consume(paths as? [String] ?? [], bits, ids, count)
            }
            if let s = FSEventStreamCreate(nil, callback, &ctx, paths as CFArray,
                    FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.4, flags) {
                self.stream = s
                FSEventStreamSetDispatchQueue(s, self.queue)
                self.started = FSEventStreamStart(s)
            }
            ready(self.started)
        }
    }

    func invalidate() {
        queue.async {
            guard let s = self.stream else { return }
            if self.started { FSEventStreamStop(s) }
            FSEventStreamInvalidate(s)
            FSEventStreamRelease(s)
            self.stream = nil
        }
    }
}

private struct SavedPairs {
    var pairs = [FolderPair]()
    var reports = [String: PairReport]()
    var error = ""
    static func load(_ root: URL) -> SavedPairs {
        var storage = SavedPairs()
        let fm = FileManager.default
        let decoder = JSONDecoder()
        guard fm.fileExists(atPath: root.path) else { return storage }
        do {
            for url in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
                let id = url.lastPathComponent
                guard id.count == 20, id.allSatisfy({ $0.isHexDigit }) else { continue }
                let settings = url.appendingPathComponent("pair.json")
                guard fm.fileExists(atPath: settings.path) else { continue }
                guard let data = try? Data(contentsOf: settings),
                      var pair = try? decoder.decode(FolderPair.self, from: data), pair.id == id else {
                    storage.error = "Some folder settings couldn’t be read. Those pairs are stopped."
                    continue
                }
                if pair.protectedEnabled != nil || pair.protectedPaused != nil || pair.removalPolicy == "review" {
                    guard !pair.enabled, pair.paused, let enabled = pair.protectedEnabled,
                          let paused = pair.protectedPaused else {
                        storage.error = "Check the saved removal policy. The affected pair is stopped."
                        continue
                    }
                    pair.enabled = enabled
                    pair.paused = paused
                }
                guard pair.enabled else { continue }
                pair.removalPolicy = pair.removalPolicy ?? "timed"
                storage.pairs.append(pair)
                if let data = try? Data(contentsOf: url.appendingPathComponent("report.json")),
                    let r = try? decoder.decode(PairReport.self, from: data), r.id == id {
                    storage.reports[id] = r
                }
            }
        } catch {
            storage.error = "Couldn’t read the saved folder list. Check access to Blood Drive settings."
        }
        storage.pairs.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        return storage
    }
}

// Decode the result once on the worker's queue. The foreground UI does not
// re-open the same report, and a status-only reply cannot advance a scan date.
private struct WorkerResponse: Decodable {
    let kind: String
    let text: String?
    let report: PairReport?
    private enum CodingKeys: String, CodingKey { case kind, text, data }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        kind = try values.decode(String.self, forKey: .kind)
        text = try values.decodeIfPresent(String.self, forKey: .text)
        report = try? values.decode(PairReport.self, forKey: .data)
    }
}

private func startWorker(_ args: [String], status: @escaping (String) -> Void,
                         done: @escaping (String?, PairReport?) -> Void) -> Process {
    let proc = Process(), pipe = Pipe()
    proc.executableURL = RelayPaths.worker
    proc.arguments = ["sync"] + args
    proc.qualityOfService = .utility
    proc.standardOutput = pipe
    proc.standardError = FileHandle.nullDevice
    DispatchQueue.global(qos: .utility).async {
        do { try proc.run() } catch {
            let message = error.localizedDescription
            DispatchQueue.main.async { done(message, nil) }
            return
        }
        let handle = pipe.fileHandleForReading, decoder = JSONDecoder()
        var bytes = Data(), failure: String?, received = false, report: PairReport?
        while true {
            let block = handle.availableData
            if block.isEmpty { break }
            bytes.append(block)
            while let i = bytes.firstIndex(of: 10) {
                if let reply = try? decoder.decode(WorkerResponse.self, from: bytes.prefix(upTo: i)) {
                    if reply.kind == "result" { received = true; report = reply.report }
                    if let text = reply.text {
                        if reply.kind == "error" { failure = text }
                        else { DispatchQueue.main.async { status(text) } }
                    }
                }
                bytes.removeSubrange(...i)
            }
        }
        proc.waitUntilExit()
        let error = (received && proc.terminationStatus == 0) ? nil :
            (failure ?? "Sync stopped. Check folder access in System Settings → Privacy & Security → Files and Folders.")
        let result = report
        DispatchQueue.main.async { done(error, result) }
    }
    return proc
}

final class SyncCoordinator: ObservableObject {
    static let folders = ["Desktop","Documents","Downloads","Pictures","Music","Movies"]
    static let healthyInterval: TimeInterval = 20 * 60
    static let fallbackInterval: TimeInterval = 4 * 60
    @Published var pairs = [FolderPair]()
    @Published var reports = [String:PairReport]()
    @Published var problems = [String:String]()
    @Published var selected: String?
    @Published var drives = [String]()
    @Published var drive = ""
    @Published var autostart = FileManager.default.fileExists(atPath: RelayPaths.plist.path)
    @Published var paused = prefs.bool(forKey: "syncPaused") { didSet { prefs.set(paused, forKey: "syncPaused") } }
    @Published var running: String?
    @Published var progress = ""
    @Published var message = ""
    @Published var loading = true
    @Published var watcherHealthy = false
    @Published var watcherConnecting = false
    @Published var offline = false
    @Published var receiptProblems = [String:String]()
    @Published private(set) var holding = Set<String>()
    // Keep interactive edits responsive and coalesce longer imports. A burst
    // can move only its own deadline, never a manual or safety check.
    struct EventBurst {
        let first: Date
        var ceiling: Date
        var due: Date
        var count = 0
        var bulk: Bool { count >= 12 }

        mutating func receive(_ paths: Int, at now: Date, lastStart: Date) {
            count += paths
            let settled = now.addingTimeInterval(bulk ? 0.75 : 0.6)
            let limit = first.addingTimeInterval(bulk ? 4.5 : 1.5)
            let earliest = lastStart.addingTimeInterval(bulk ? 3.2 : 2)
            due = min(ceiling, max(earliest, min(settled, limit)))
        }
    }
    private var events = [String: EventBurst]()
    var lastStart = [String:Date]()
    var retry = [String:Int]()
    var next = [String:Date]()
    var monitor: ChangeMonitor?
    var timer: Timer?
    var job: Process?
    var receiptJob: Process?
    var backupWindow: (() -> Void)?
    var refreshed: (() -> Void)?
    var compared: ((FolderPair, PairReport) -> Void)?
    private var receiptID: String?
    private var receiptRetry = [String:Int]()
    private var receiptNext = [String:Date]()
    private var pendingAction: (() -> Void)?
    private var holdJobs = [String: Process]()
    private var queuedHolds = [String: (FolderPair, [String])]()
    private var reportVersion = [String: Int]()
    private var loadGeneration = 0
    private var watcherGeneration = 0
    private var watchPaths = [String]()
    private var watchRetry: Date?
    private var wakeToken: NSObjectProtocol?
    private var pathMonitor: NWPathMonitor?
    private var networkKnown = false
    private var didLoad = false
    private var loadError = ""
    private var quitting = false
    var current: FolderPair? { pairs.first { $0.id == selected } }
    var hasError: Bool {
        !loadError.isEmpty || !problems.isEmpty ||
            pairs.contains { (reports[$0.id]?.errors ?? 0) > 0 || (reports[$0.id]?.review ?? false) }
    }
    var total: Int { pairs.reduce(0) { $0 + (reports[$1.id]?.matched ?? reports[$1.id]?.count ?? 0) } }
    var busy: Bool { running != nil }
    var shortStatus: String {
        if loading { return "Loading saved status…" }
        if hasError { return paused ? "Paused · Needs attention" : "Needs attention" }
        if pairs.isEmpty { return "Set up Blood Drive" }
        if paused || pairs.allSatisfy({ $0.paused }) { return "Two-way sync paused" }
        if reports.values.contains(where: { $0.waiting > 0 }) { return "Removals pending" }
        if offline && pairs.contains(where: { $0.usesProvider && !$0.paused }) { return "Offline · Waiting for Drive" }
        if watcherConnecting { return "Connecting…" }
        if let id = running, let pair = pairs.first(where: { $0.id == id }) { return "Checking " + pair.title }
        if !watcherHealthy { return "Periodic checks only" }
        if !receiptProblems.isEmpty || reports.values.contains(where: { ($0.cloudUnknown ?? 0) > 0 }) {
            return "Couldn’t confirm Drive status"
        }
        if reports.values.contains(where: { ($0.cloudPending ?? 0) > 0 || $0.providerWarning }) {
            return "Waiting for Drive"
        }
        let active = pairs.filter { !$0.paused }
        let completions = active.compactMap { reports[$0.id]?.completedAt }.filter { $0 > 0 }
        guard completions.count == active.count, let earliest = completions.min() else { return "Checking folders…" }
        let when = Date(timeIntervalSince1970: earliest).formatted(date: .abbreviated, time: .shortened)
        return "Folders compared · " + when
    }

    deinit {
        timer?.invalidate()
        monitor?.invalidate()
        pathMonitor?.cancel()
        if let token = wakeToken { NSWorkspace.shared.notificationCenter.removeObserver(token) }
    }

    func load() {
        guard !didLoad else { return }
        didLoad = true
        // Local reports can render while Drive discovery and watcher startup are still in progress.
        reload { [weak self] in self?.scheduleAll() }
        findDrives()
        wakeToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.wake() }
        #if TESTING
        networkKnown = true
        #else
        let path = NWPathMonitor()
        pathMonitor = path
        path.pathUpdateHandler = { [weak self] path in
            let reachable = path.status == .satisfied
            DispatchQueue.main.async { [weak self] in self?.networkChanged(reachable: reachable) }
        }
        path.start(queue: DispatchQueue(label: "app.relayfiles.network", qos: .utility))
        #endif
    }

    func findDrives() {
        let cloud = RelayPaths.home.appendingPathComponent("Library/CloudStorage")
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let fm = FileManager.default
            let roots = (try? fm.contentsOfDirectory(at: cloud, includingPropertiesForKeys: nil)) ?? []
            let found = roots.filter { $0.lastPathComponent.hasPrefix("GoogleDrive-") }
                .map { $0.appendingPathComponent("My Drive").path }
                .filter { fm.fileExists(atPath: $0) }.sorted()
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.drives = found
                if !found.contains(self.drive) { self.drive = found.count == 1 ? found[0] : "" }
            }
        }
    }

    func reload(completion: @escaping () -> Void = {}) {
        guard !quitting else { return }
        loading = true
        loadGeneration += 1
        let generation = loadGeneration
        let originalVersions = reportVersion
        let root = RelayPaths.data.appendingPathComponent("Pairs")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let saved = SavedPairs.load(root)
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.loadGeneration == generation else { return }
                self.loadError = saved.error
                if !saved.error.isEmpty { self.message = saved.error }
                self.pairs = saved.pairs
                // A receipt or hold may have committed during this background
                // read. Do not regress the visible report to its old version.
                var freshReports = saved.reports
                for pair in saved.pairs where self.reportVersion[pair.id] != originalVersions[pair.id] {
                    freshReports[pair.id] = self.reports[pair.id]
                }
                self.reports = freshReports
                let ids = Set(saved.pairs.map { $0.id })
                let active = saved.pairs.filter { !$0.paused }
                self.problems = self.problems.filter { ids.contains($0.key) }
                self.receiptProblems = self.receiptProblems.filter { ids.contains($0.key) }
                self.next = self.next.filter { ids.contains($0.key) }
                self.events = self.events.filter { ids.contains($0.key) }
                self.receiptNext = self.receiptNext.filter { ids.contains($0.key) }
                if self.current == nil { self.selected = saved.pairs.first?.id }
                let paths = active.flatMap { [$0.left, $0.right] }.sorted()
                if !self.quitting && paths != self.watchPaths { self.watch(paths) }
                self.loading = false
                self.restoreShares()
                if !self.quitting { completion() }
                self.refreshed?()
                self.tick()
            }
        }
    }

    func wake() {
        guard !quitting else { return }
        if !watcherHealthy && !watcherConnecting { watch(watchPaths) }
        scheduleAll()
    }

    func networkChanged(reachable: Bool) {
        let wasOffline = offline
        networkKnown = true
        offline = !reachable
        if reachable && wasOffline {
            for p in pairs where p.usesProvider && !p.paused { next[p.id] = Date() }
        }
        refreshed?()
        tick()
    }

    private func watch(_ paths: [String]) {
        watcherGeneration += 1
        let generation = watcherGeneration
        // Keep the previous stream delivering changes for unchanged pairs until
        // its replacement has started. Adding a pair must not open a blind spot.
        let previous = monitor
        monitor = nil
        watchPaths = paths
        watchRetry = nil
        watcherHealthy = false
        watcherConnecting = !paths.isEmpty
        guard watcherConnecting else { previous?.invalidate(); return }
        let registration = ChangeMonitor { [weak self] changes, metadataOnly, loss in
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.watcherGeneration == generation ||
                    (self.watcherConnecting && self.watcherGeneration == generation + 1) else { return }
                if loss { self.eventGap() }
                else { self.changed(changes, metadataOnly: metadataOnly) }
            }
        }
        monitor = registration
        registration.start(paths) { [weak self] started in
            previous?.invalidate()
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.watcherGeneration == generation else { return }
                let late = !self.watcherConnecting
                self.watcherConnecting = false
                self.watcherHealthy = started
                if !started { self.beginFallback() }
                else { self.watchRetry = nil }
                // Close the gap if the fallback already compared while registration stalled.
                if late && started { self.scheduleAll() }
                else { self.tick() }
                self.refreshed?()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self = self, self.watcherGeneration == generation, self.watcherConnecting else { return }
            previous?.invalidate()
            self.watcherConnecting = false
            self.beginFallback()
            self.tick()
            self.refreshed?()
        }
    }

    private func scheduleBy(_ date: Date, for id: String) {
        // Never slide past a timed removal, retry, or fallback that was
        // scheduled while an earlier event was already pending.
        if var batch = events[id], batch.due == next[id] {
            batch.ceiling = min(batch.ceiling, date)
            events[id] = batch
        }
        next[id] = min(next[id] ?? .distantFuture, date)
    }

    private func beginFallback() {
        watcherHealthy = false
        let retryDate = Date().addingTimeInterval(Self.fallbackInterval)
        watchRetry = retryDate
        // Include pairs whose previous healthy deadlines were twenty minutes out.
        for p in pairs where !p.paused { scheduleBy(retryDate, for: p.id) }
    }

    func eventGap() {
        beginFallback()
        // Keep the existing stream until the next registration. Reconcile now and
        // fall back to four-minute checks until we have a fresh working stream.
        scheduleAll()
        refreshed?()
    }

    private static let excludedRoots: Set<String> = [
        "Codex", "GitHub", "Developer", "Projects", "Photos Library.photoslibrary"
    ]

    func changed(_ changes: [String], metadataOnly: Set<String> = []) {
        guard !paused, !quitting else { return }
        let now = Date()
        var moved = false
        for p in pairs where !p.paused {
            func relevant(_ path: String) -> Bool {
                guard let root = [p.left, p.right].first(where: { path.hasPrefix($0 + "/") || path == $0 })
                else { return false }
                if root == path { return true }
                let parts = path.dropFirst(root.count + 1).split(separator: "/")
                guard let leaf = parts.last else { return true }
                if leaf == ".DS_Store" || leaf.hasPrefix(".relay-tmp-") { return false }
                if parts.dropLast().contains("node_modules") { return false }
                if p.profile != "project", parts.count > 1,
                   Self.excludedRoots.contains(String(parts[0])) {
                    return false
                }
                // Parent marker changes, including node_modules itself and
                // .gitignore/.relayignore, can affect all siblings. Never skip them.
                return true
            }
            // Changes inside an excluded subtree can update just the directory
            // metadata at its top and sometimes the local root too. Group those
            // signals. A lone root, Drive changes, project pairs and new flags
            // all take the prompt path. An eligible sibling wins the batch.
            var ancestryOnly = p.profile == "personal" && !metadataOnly.isEmpty
            var excludedChild = false
            var count = 0
            for path in changes where relevant(path) {
                if ancestryOnly {
                    if !metadataOnly.contains(path) { ancestryOnly = false }
                    else if path != p.left {
                        ancestryOnly = path.hasPrefix(p.left + "/") &&
                            Self.excludedRoots.contains(String(path.dropFirst(p.left.count + 1)))
                        if ancestryOnly { excludedChild = true }
                    }
                }
                count += 1
                if count >= 12 && !ancestryOnly { break }
            }
            guard count > 0 else { continue }
            let before = next[p.id] ?? .distantFuture
            if ancestryOnly && excludedChild {
                // Use the first deadline. Further noise cannot push it back,
                // extend a removal timer or postpone an interactive change.
                let bound = now.addingTimeInterval(Self.fallbackInterval)
                scheduleBy(bound, for: p.id)
                if bound < before { moved = true }
                continue
            }
            var burst = EventBurst(first: now, ceiling: before, due: before)
            if let pending = events[p.id], pending.due == before { burst = pending }
            burst.receive(count, at: now, lastStart: lastStart[p.id] ?? .distantPast)
            events[p.id] = burst
            if burst.due != before { next[p.id] = burst.due }
            // If a deadline moved later, the existing timer will recheck it.
            // Avoid cancelling and rebuilding a timer for every event batch.
            if burst.due < before { moved = true }
        }
        if moved { armTimer() }
    }

    private func eligible(_ p: FolderPair) -> Bool {
        !p.paused && !holding.contains(p.id) && (!p.usesProvider || (networkKnown && !offline))
    }

    // One non-repeating timer for both queues. A slow provider check can hold
    // its own pair lock briefly but must not block comparisons for other pairs.
    func armTimer() {
        timer?.invalidate()
        timer = nil
        guard !quitting, !paused, !loading, !watcherConnecting else { return }
        var due = watchRetry ?? .distantFuture
        for p in pairs where eligible(p) {
            if !busy && receiptID != p.id, let d = next[p.id] { due = min(due, d) }
            if receiptJob == nil, running != p.id, let d = receiptNext[p.id] { due = min(due, d) }
        }
        guard due != .distantFuture else { return }
        let delay = max(0.05, due.timeIntervalSinceNow)
        let t = Timer(timeInterval: delay, repeats: false) { [weak self] _ in self?.tick() }
        t.tolerance = min(2, delay * 0.05)
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func scheduleAll() {
        guard !quitting else { return }
        let now = Date()
        for p in pairs where !p.paused { next[p.id] = now }
        tick()
    }

    func schedule(id: String) {
        guard !quitting, pairs.contains(where: { $0.id == id && !$0.paused }) else { return }
        next[id] = Date()
        tick()
    }

    func pickFolder(_ label: String, _ prompt: String, _ initial: URL? = nil) -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = label
        panel.prompt = prompt
        panel.directoryURL = initial
        return panel.runModal() == .OK ? panel.url?.path : nil
    }

    func togglePause() {
        paused.toggle()
        // Pausing stops both queues. Let the current write reach a verified,
        // durable boundary rather than interrupting a replacement or Recovery.
        if paused { timer?.invalidate(); timer = nil }
        else { scheduleAll() }
        refreshed?()
    }

    /// Quit is transient. Never rewrite the user's pause preference, kill an
    /// exchange mid-write, or drop an already requested hold on shutdown.
    func setQuitting(_ flag: Bool) {
        guard quitting != flag else { return }
        quitting = flag
        timer?.invalidate()
        timer = nil
        if flag {
            tick()
        } else {
            // Quit was cancelled. Re-read settings and close any event gap.
            reload { [weak self] in self?.scheduleAll() }
        }
    }

    func tick() {
        if !queuedHolds.isEmpty && !loading { launchHolds() }
        if !busy, !loading, !quitting, let at = shareQueue.firstIndex(where: { ($0.after ?? .distantPast) <= Date() }) {
            let change = shareQueue.remove(at: at)
            if let p = pairs.first(where: { $0.id == change.id }) {
                sharing = change
                run("share", p, extra: [change.mode])
                // It couldn't start, such as during a hold.
                if running != p.id { shared(false) }
            } else if change.less, !loadError.isEmpty {
                // Its settings couldn't be read just now. That is no reason to forget this.
                sharing = change
                shared(false)
            } else { remember() }
        }
        guard !quitting, !paused, !loading, !watcherConnecting else { armTimer(); return }
        let now = Date()
        if let retry = watchRetry, retry <= now, !watchPaths.isEmpty {
            watch(watchPaths)
            armTimer()
            return
        }
        let candidates = pairs.filter { eligible($0) }
        if !busy, let p = candidates.filter({ $0.id != receiptID && (next[$0.id] ?? .distantFuture) <= now })
            .min(by: { (next[$0.id] ?? .distantFuture) < (next[$1.id] ?? .distantFuture) }) {
            run("run", p)
        }
        if receiptJob == nil, let p = candidates.filter({
            $0.id != running && (receiptNext[$0.id] ?? .distantFuture) <= now
        }).min(by: { (receiptNext[$0.id] ?? .distantFuture) < (receiptNext[$1.id] ?? .distantFuture) }) {
            startReceipts(p)
        }
        armTimer()
    }

    /// Allow or stop sharing for several folders, one after another.
    struct ShareChange: Codable { var id, mode: String; var less: Bool; var after: Date? }
    @Published private(set) var shareQueue = [ShareChange]()
    // The change that runs right now.
    @Published private var sharing: ShareChange?
    /// One that failed is tried again on its own. Until then, the switches work.
    var sharingBusy: Bool { sharing != nil || shareQueue.contains { $0.after == nil } }
    private var shareRestored = false
    func share(_ changes: [(id: String, mode: String)], less: Bool = false) {
        restoreShares()
        // What was taken back earlier still has to happen for the folders not named here.
        shareQueue = shareQueue.filter { old in old.less && !changes.contains { $0.id == old.id } }
            + changes.map { ShareChange(id: $0.id, mode: $0.mode, less: less || $0.mode == "off") }
        remember()
        tick()
    }
    /// Taking sharing back must survive quitting. Allowing it doesn't have to.
    private func remember() {
        let open = ((sharing.map { [$0] } ?? []) + shareQueue).filter(\.less)
        if open.isEmpty { prefs.removeObject(forKey: "sharingTakenBack") }
        else if let data = try? JSONEncoder().encode(open) { prefs.set(data, forKey: "sharingTakenBack") }
    }
    private func restoreShares() {
        guard !shareRestored else { return }
        shareRestored = true
        guard let data = prefs.data(forKey: "sharingTakenBack"), let open = try? JSONDecoder().decode([ShareChange].self, from: data) else { return }
        shareQueue += open.filter { old in !shareQueue.contains { $0.id == old.id } }.map { ShareChange(id: $0.id, mode: $0.mode, less: true) }
    }
    private func shared(_ done: Bool) {
        guard let change = sharing else { return }
        sharing = nil
        if !done, change.less, !shareQueue.contains(where: { $0.id == change.id }) {
            // Behind the others, so one folder in trouble doesn't keep them shared.
            shareQueue.append(ShareChange(id: change.id, mode: change.mode, less: true, after: Date().addingTimeInterval(shareRetry)))
            DispatchQueue.main.asyncAfter(deadline: .now() + shareRetry + 0.1) { [weak self] in self?.tick() }
        }
        remember()
    }
    var shareRetry = 60.0

    /// Only the agent workspace may stay shared.
    func limitSharing(to id: String) {
        // Go by the last thing the person asked for, also if it is still waiting or running.
        // What they already took back is never allowed again here.
        share(pairs.compactMap { p in
            let saved = p.allowShared != true ? "off" : p.sharedParent == true ? "all" : "on"
            let last = shareQueue.last { $0.id == p.id }?.mode ?? (sharing?.id == p.id ? sharing!.mode : saved)
            let mode = p.id == id && last != "off" ? "on" : "off"
            return mode == saved && last == saved ? nil : (p.id, mode)
        }, less: true)
    }

    func setLogin(_ flag: Bool) {
        do { try RelayPaths.login(flag); autostart = flag; message = "" }
        catch { message = error.localizedDescription }
        refreshed?()
    }

    private func scheduleReceipts(_ report: PairReport) {
        let id = report.id
        if report.provider, (report.cloudPending ?? 0) > 0 {
            let epoch = report.receiptDue ?? 0
            let earliest = Date().addingTimeInterval(0.3)
            receiptNext[id] = epoch > 0 ? max(earliest, Date(timeIntervalSince1970: epoch)) : earliest
        } else {
            receiptNext[id] = nil
            receiptProblems[id] = nil
            receiptRetry[id] = nil
        }
    }

    private func display(_ report: PairReport) {
        reportVersion[report.id, default: 0] += 1
        reports[report.id] = report
    }

    // Holds write decision metadata only. They can proceed while paused, offline
    // or while a different pair is running. For the same pair, first consume
    // any already-running worker's result. Then let the hold worker revalidate
    // the exact batch, side and IDs against its locked snapshot.
    func hold(_ pair: FolderPair, extra: [String]) {
        guard !quitting else { return }
        guard extra.first == "hold", extra.count >= 4 else {
            message = "Select the removal to hold."
            return
        }
        let id = pair.id
        guard !holding.contains(id) else { return }
        holding.insert(id)
        queuedHolds[id] = (pair, extra)
        tick()
        refreshed?()
    }

    private func launchHolds() {
        for (id, request) in queuedHolds where running != id && receiptID != id {
            queuedHolds[id] = nil
            let (pair, extra) = request
            guard let p = pairs.first(where: { $0.id == id }), p.left == pair.left, p.right == pair.right else {
                holding.remove(id)
                message = "The folder changed. Check whether the removal is still pending."
                continue
            }
            holdJobs[id] = startWorker(["review", id] + extra, status: { _ in }) { [weak self] error, report in
                guard let self = self else { return }
                self.holdJobs[id] = nil
                if error == nil, let r = report, r.id == id {
                    self.display(r)
                    let due = Self.nextComparison(r, healthy: self.watcherHealthy, now: Date())
                    self.scheduleBy(due, for: id)
                } else {
                    let failure = error ?? "Couldn’t confirm this hold. Check Review and Recovery."
                    self.problems[id] = failure
                    self.message = failure
                }
                self.holding.remove(id)
                self.refreshed?()
                self.tick()
            }
        }
    }

    private func startReceipts(_ pair: FolderPair) {
        let id = pair.id
        receiptNext[id] = nil
        receiptID = id
        receiptJob = startWorker(["receipts", id], status: { _ in }) { [weak self] error, report in
            guard let self = self else { return }
            self.receiptID = nil
            self.receiptJob = nil
            if let p = self.pairs.first(where: { $0.id == id }), p.left == pair.left, p.right == pair.right, !p.paused {
                if error == nil, let r = report, r.id == id {
                    self.display(r)
                    self.receiptRetry[id] = nil
                    self.receiptProblems[id] = nil
                    self.scheduleReceipts(r)
                } else {
                    self.receiptProblems[id] = error ?? "Couldn’t read the latest Drive status."
                    let tries = min(5, (self.receiptRetry[id] ?? 0) + 1)
                    self.receiptRetry[id] = tries
                    self.receiptNext[id] = Date().addingTimeInterval(Double(15 << tries))
                }
            }
            if let resume = self.pendingAction, self.running == id {
                self.pendingAction = nil
                self.running = nil
                self.progress = ""
                resume()
            }
            self.refreshed?()
            self.tick()
        }
    }

    // Ordinary scheduling is based on successful comparisons, not receipt age.
    // An outstanding timed removal gets its own deadline. A held item never polls.
    static func nextComparison(_ r: PairReport, healthy: Bool, now: Date) -> Date {
        let interval = healthy && !r.providerWarning ? healthyInterval : fallbackInterval
        var due = now.addingTimeInterval(interval)
        if r.comparisonErrors > 0 { due = min(due, now.addingTimeInterval(45)) }
        if let deadline = r.deadline, deadline > 0 {
            let target = Date(timeIntervalSince1970: deadline)
            // Once overdue, back off if a provider or scan error blocked it.
            due = min(due, target > now ? target : now.addingTimeInterval(45))
        } else if r.deadline == nil, r.waiting > 0, !r.review {
            due = min(due, now.addingTimeInterval(45))
        }
        return due
    }

    func run(_ mode: String, _ p: FolderPair) {
        run(mode, p, extra: [])
    }

    func run(_ mode: String, _ p: FolderPair, extra: [String]) {
        guard !quitting else { return }
        if mode == "review", extra.first == "hold" {
            hold(p, extra: extra)
            return
        }
        guard !busy, !loading else { return }
        let id = p.id
        guard !holding.contains(id) else {
            message = "Wait until the hold is confirmed before changing this pair."
            return
        }
        guard let current = pairs.first(where: { $0.id == id }), current.left == p.left, current.right == p.right else {
            message = "This folder changed. Open it again before continuing."
            return
        }
        let management = ["unlink", "pause", "resume", "policy", "share"].contains(mode)
        guard management || (!paused && eligible(current)) else {
            message = "The pair is paused or offline. Resume checking when Drive is available."
            return
        }
        if receiptID == id {
            running = id
            progress = "Finishing the Drive status check…"
            pendingAction = { [weak self] in
                guard let self else { return }
                self.run(mode, p, extra: extra)
                if mode == "share", self.running != id { self.shared(false) }
            }
            return
        }
        if mode == "run" {
            events[id] = nil
            lastStart[id] = Date()
            next[id] = nil
            receiptNext[id] = nil
        }
        running = id
        progress = mode == "run" ? "Reading folders…" : "Checking your selection…"
        job = startWorker([mode, id] + extra, status: { [weak self] text in
            self?.progress = text
        }) { [weak self] error, report in
            guard let self = self else { return }
            self.job = nil
            self.running = nil
            self.progress = ""
            if mode == "share" { self.shared(error == nil) }
            if let message = error {
                self.problems[id] = message
                if mode == "run" {
                    let n = min(5, (self.retry[id] ?? 0) + 1)
                    self.retry[id] = n
                    let retryDate = Date().addingTimeInterval(min(Self.fallbackInterval, Double(10 << n)))
                    self.scheduleBy(retryDate, for: id)
                } else { self.message = message }
            } else if management {
                self.problems[id] = nil
                self.reload { [weak self] in
                    guard let self = self else { return }
                    if mode == "resume" || mode == "share" { self.next[id] = Date() }
                    if mode == "policy", let status = self.reports[id] {
                        let due = Self.nextComparison(status, healthy: self.watcherHealthy, now: Date())
                        self.scheduleBy(due, for: id)
                    }
                }
                return
            } else if let r = report, r.id == id {
                self.problems[id] = nil
                self.retry[id] = nil
                self.display(r)
                // Bulk writes can finish just before their final event batch.
                // Give it time to join the existing follow-up comparison.
                if mode == "run", r.up + r.down > 0, let batch = self.events[id],
                   batch.bulk, batch.due == self.next[id] {
                    self.next[id] = min(batch.ceiling, max(batch.due, Date().addingTimeInterval(0.55)))
                }
                let due = Self.nextComparison(r, healthy: self.watcherHealthy, now: Date())
                self.scheduleBy(due, for: id)
                self.scheduleReceipts(r)
                if mode == "run" { self.compared?(current, r) }
            } else {
                self.problems[id] = "Couldn’t read this folder’s status. Check permissions."
                if mode == "run" { self.next[id] = Date().addingTimeInterval(45) }
            }
            self.refreshed?()
            self.tick()
        }
        refreshed?()
        armTimer()
    }
}
