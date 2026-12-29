import AppKit
import Photos
import PhotosUI
import SwiftUI

struct WorkspaceInfo: Decodable {
    var path = ""
    var lost: String?
    var pending: Int?
    var files: Int?
    var photos, videos, deferred: Int?
    var bytes, today, limit: Int64?
    var issues, results: [[String]]?
    // Latest handoff per project. Path, modification time and content version.
    var handoffs: [[String]]?
    var greetings: [String]?
    var session: String?
    var client: Bool?
    var connected: Bool?
    var canSend: Bool?
    // The version of every file in Results. The rows above stop at 200.
    var ids: [String]?
    // Each request is its text and the version of the file it came from.
    var requests: [[String]]?
    // Requests that name photos from the library: the version, then each photo's ID.
    var wanted: [[String]]?
    // The version of every request file that isn't answered yet.
    var open: [String]?
    var hasWorkspace: Bool { !path.isEmpty && lost == nil }
    var unfinishedImport: Bool { !(session ?? "").isEmpty }
}
private struct WorkspaceReply: Decodable {
    var kind: String
    var text, url: String?
    var done, total: Int?
}
private struct ReplyData<T: Decodable>: Decodable { var data: T }
struct ImportSummary: Decodable {
    var selected, added, already, protected, left: Int
    var stopped: String
    var issues: [[String]]
    var text: String {
        var parts = [plural(added, "new item") + " added"]
        if already > 0 { parts.append("\(already.formatted()) already here") }
        if protected > 0 { parts.append("\(protected.formatted()) protected") }
        if !issues.isEmpty { parts.append("\(issues.count.formatted()) couldn’t be imported") }
        if left > 0 { parts.append("\(left.formatted()) left") }
        return parts.joined(separator: "  ·  ")
    }
}
struct Nothing: Decodable {}
/// What the buttons depend on. Quick to read while longer work is running.
private struct ImportState: Decodable {
    var session: String
    var client, connected, canSend: Bool
}

/// Photos the person picked by hand and that aren't settled yet, by the agent request
/// they answer. Each one is settled alone, so a slow one never holds back the rest,
/// and a copy deleted later doesn't return because another is still waiting.
struct Picks: Codable, Equatable {
    var waiting = [String: Set<String>]()
    // Requests for which something really arrived.
    var arrived = Set<String>()
    // Requests an agent made by path, which nobody has to approve one by one.
    var auto: Set<String>?
    static var saved: Picks {
        get { prefs.data(forKey: "workspacePicks").flatMap { try? JSONDecoder().decode(Picks.self, from: $0) } ?? Picks() }
        set {
            if newValue == Picks() { prefs.removeObject(forKey: "workspacePicks") }
            else if let data = try? JSONEncoder().encode(newValue) { prefs.set(data, forKey: "workspacePicks") }
        }
    }
    var ids: Set<String> { waiting.values.reduce(into: []) { $0.formUnion($1) } }
    /// Requests with nothing left to wait for.
    var ready: [String] { waiting.filter { $0.value.isEmpty }.keys.sorted() }
    /// Chosen by hand. That also brings back a copy that was deleted earlier.
    var byHand: Set<String> { waiting.filter { auto?.contains($0.key) != true }.values.reduce(into: []) { $0.formUnion($1) } }
    mutating func add(_ ids: [String], for request: String?) { waiting[request ?? "", default: []].formUnion(ids) }
    mutating func answer(_ request: String, _ ids: [String]) {
        guard waiting[request] == nil else { return }
        waiting[request] = Set(ids)
        auto = (auto ?? []).union([request])
    }
    mutating func settle(_ id: String, here: Bool) {
        for (request, left) in waiting where left.contains(id) {
            waiting[request] = left.subtracting([id])
            if here { arrived.insert(request) }
        }
        if waiting[""]?.isEmpty == true { close("") }
    }
    func answering(_ request: String) -> Bool { auto?.contains(request) == true && waiting[request]?.isEmpty == false }
    /// The request file was deleted or rewritten, so nobody asks for the rest any more.
    mutating func keepAsked(_ open: Set<String>) {
        for request in auto ?? [] where !open.contains(request) && waiting[request]?.isEmpty == false {
            waiting[request] = nil
            arrived.remove(request)
            auto?.remove(request)
        }
        if auto?.isEmpty == true { auto = nil }
    }
    /// Agents may no longer ask by path. What a person chose stays.
    mutating func dropAsked() {
        for request in auto ?? [] {
            waiting[request] = nil
            arrived.remove(request)
        }
        auto = nil
    }
    mutating func close(_ request: String) {
        // More may have been picked for it since.
        if waiting[request]?.isEmpty == true {
            waiting[request] = nil
            auto?.remove(request)
            if auto?.isEmpty == true { auto = nil }
        }
        arrived.remove(request)
    }
}

/// Runs workspace jobs in the worker, one at a time per lane. The app never holds media bytes.
@MainActor final class WorkspaceModel: NSObject, ObservableObject {
    @Published var info = WorkspaceInfo()
    @Published var loaded = false
    @Published var activity = ""
    @Published var progress: Double?
    @Published var notice = ""
    @Published var problem = ""
    @Published var refreshProblem = ""
    @Published var albumProblem = ""
    @Published var details: [[String]] = []
    @Published var albums: [(id: String, title: String)] = []
    @Published var albumID = prefs.string(forKey: "workspaceAlbum") ?? "" {
        didSet { prefs.set(albumID, forKey: "workspaceAlbum") }
    }
    @Published var albumTitle = prefs.string(forKey: "workspaceAlbumTitle") ?? "" {
        didSet { prefs.set(albumTitle, forKey: "workspaceAlbumTitle") }
    }
    @Published var albumStatus = ""
    @Published var busy = false
    // The system photo picker.
    @Published var picking = false
    @Published var picked: [PhotosPickerItem] = []
    // Results nobody has looked at yet, by content.
    @Published var fresh = Set(prefs.stringArray(forKey: "resultsNew") ?? []) {
        didSet { prefs.set(fresh.sorted(), forKey: "resultsNew") }
    }
    @Published var alerts = prefs.bool(forKey: "agentAlerts") { didSet { prefs.set(alerts, forKey: "agentAlerts") } }
    // Independent connection checks can run in both cloud apps at once.
    @Published var trials: [AgentTrial] = []
    @Published var draftFeedback = ""
    var draftID = UUID()
    #if TESTING
        var captureDraft: ((DraftTarget, String) -> Void)?
    #endif
    var news: Int { fresh.count + asks.count }
    /// Requests for a person. One the app is still answering by itself isn't shown.
    var asks: [[String]] {
        guard let requests = info.requests, !requests.isEmpty else { return [] }
        let picks = Picks.saved
        return requests.filter { !picks.answering($0.last ?? "") }
    }
    var opened: () -> Void = {}
    var warn: (String) -> Void = { _ in }
    var allowed: () -> Bool = { true }
    private var pickingFor: String?
    private var job: Process?
    private var running = [ObjectIdentifier: Process]()
    // A pass of previews and descriptions. It gives way to anything the person asks for.
    private var pass: Process?
    private var previewControl: Pipe?
    private var finishNextPass = false
    private var startupComparisons = Set<String>()
    private var next: (() -> Void)?
    private var firstChange: Date?
    // Items that failed, such as an iCloud download. Other changes don't retry them early.
    private var resting = [String: Date]()
    // Picked while a scan was running. What that scan knows about them may be old.
    private var repicked = Set<String>()
    private var refreshing = false
    private var again = false
    private var yielded = false
    private var importing = false
    private var importAgain = false
    private var observing = false
    private var settle: DispatchWorkItem?
    private var later: DispatchWorkItem?
    private var quitting = false
    /// What agents are told to read: everything that syncs, or only Agent Workspace.
    @Published var everything = !prefs.bool(forKey: "agentOneFolder") { didSet { prefs.set(!everything, forKey: "agentOneFolder") } }
    private(set) lazy var library: PhotoLibrary = {
        let made = PhotoLibrary(source) { [weak self] args, _ in
            guard let self else { throw UserProblem("Blood Drive is quitting.") }
            return try await self.reply(args, library: true)
        }
        made.allowed = { [weak self] in self?.allowed() ?? false }
        made.changed = { [weak self] in self?.refresh() }
        made.leaving = { if Picks.saved.auto != nil { Picks.saved.dropAsked() } }
        made.halt = { [weak self] in if let job = self?.libraryJob, job.isRunning { job.terminate() } }
        return made
    }()
    var source: PhotoSource = ApplePhotos()
    private var libraryJob: Process?
    private var guided = Date.distantPast

    func start() {
        #if !TESTING
            refresh()
            if !albumID.isEmpty { watchAlbum() } else if Picks.saved != Picks() { scanSoon(4) }
            library.start()
        #endif
    }
    func stop() {
        quitting = true
        library.stop()
        settle?.cancel()
        later?.cancel()
        next = nil
        // Every job resumes from saved state, so stop them all before the app goes.
        for process in running.values where process.isRunning { process.terminate() }
    }
    func resumeAfterCancelledQuit() {
        quitting = false
        refresh()
        scanSoon(1)
        library.resume()
    }
    func compared(_ pair: FolderPair, receivedResult: Bool = false) {
        guard !quitting else { return }
        // At launch sync can finish before the first listing tells us which
        // folder is the workspace. Recheck only if that listing raced its pair.
        if !loaded && refreshing { startupComparisons.insert(pair.left); return }
        guard pair.left == info.path || pair.left == info.lost else { return }
        if receivedResult, let control = previewControl {
            // A 45-second media pass can be in progress. EOF asks it to finish
            // the current item and checkpoint normally. A burst of arrivals
            // must let the following pass finish before it can yield again.
            try? control.fileHandleForWriting.close()
            previewControl = nil
            finishNextPass = true
        }
        refresh()
    }

    func refresh() {
        guard !quitting else { return }
        if refreshing { again = true; return }
        refreshing = true
        Task {
            do {
                let before = [info.photos, info.videos]
                info = try await request(["status"])
                refreshProblem = ""
                // An original that was deleted here is no longer what its line in the library says.
                if loaded, before != [info.photos, info.videos] { library.soon() }
                prefs.set(!info.path.isEmpty, forKey: "usesAgents")
                if !loaded {
                    if startupComparisons.contains(info.path) || info.lost.map(startupComparisons.contains) == true { again = true }
                    loaded = true
                    if !info.path.isEmpty { opened() }
                }
                noticeNews()
                answerByPath()
                // Previews and descriptions can take minutes. Make them after the page
                // is ready, in short passes that leave room for imports and memory.
                var stalled = 0
                if info.pending == 0 { finishNextPass = false }
                while let waiting = info.pending, waiting > 0, !quitting, !busy, !again, allowed(), stalled < 3 {
                    let protected = finishNextPass
                    info = try await request(["previews"], pass: true)
                    if protected || info.pending == 0 { finishNextPass = false }
                    guard let left = info.pending, left > 0 else { break }
                    stalled = left < waiting ? 0 : stalled + 1
                    for _ in 0..<15 where !again && !busy && !quitting { try? await Task.sleep(nanoseconds: 1_000_000_000) }
                }
                if stalled >= 3 { retryLater() }
            } catch { if !quitting && !yielded { refreshProblem = error.localizedDescription } }
            startupComparisons.removeAll()
            yielded = false
            loaded = true
            refreshing = false
            if again { again = false; refresh() }
        }
    }
    /// This Mac was too busy. Nothing is lost, so look again in a while.
    private func retryLater() {
        later?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refresh() }
        later = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 900, execute: work)
    }
    private func request<T: Decodable>(_ args: [String], visible: Bool = false, pass background: Bool = false) async throws -> T {
        try JSONDecoder().decode(ReplyData<T>.self, from: try await reply(args, visible: visible, pass: background)).data
    }
    func readHandoff(_ project: CloudProject) async throws -> String {
        struct Note: Decodable { let text: String }
        let root = info.path
        let stale = UserProblem("This project changed. Reopen it to see the latest handoff.")
        guard info.includes(project) else { throw stale }
        let note: Note = try await request(["read-handoff", project.path, project.version])
        guard info.path == root, info.includes(project) else { throw stale }
        return note.text
    }
    private func reply(_ args: [String], visible: Bool = false, pass background: Bool = false, library: Bool = false) async throws -> Data {
        let process = Process(), pipe = Pipe()
        process.executableURL = RelayPaths.worker
        process.arguments = ["workspace"] + args
        process.qualityOfService = .utility
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = pipe
        guard !quitting else { throw UserProblem("Blood Drive is quitting.") }
        if visible { job = process }
        if background {
            pass = process
            if !finishNextPass {
                let control = Pipe()
                previewControl = control
                process.arguments?.append("background")
                process.standardInput = control
            }
        }
        if library { libraryJob = process }
        running[ObjectIdentifier(process)] = process
        defer {
            running[ObjectIdentifier(process)] = nil
            if visible { job = nil }
            if background { pass = nil; previewControl = nil }
            if library { libraryJob = nil }
        }
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do {
                    try process.run()
                    // Quit may have looked for jobs just before this one started.
                    DispatchQueue.main.async { if self.quitting, process.isRunning { process.terminate() } }
                    var buffer = Data(), last = Data()
                    while true {
                        let block = pipe.fileHandleForReading.availableData
                        if block.isEmpty { break }
                        buffer.append(block)
                        while let end = buffer.firstIndex(of: 10) {
                            last = Data(buffer.prefix(upTo: end))
                            buffer.removeSubrange(...end)
                            if visible, let row = try? JSONDecoder().decode(WorkspaceReply.self, from: last) {
                                DispatchQueue.main.async { self.show(row) }
                            }
                        }
                    }
                    process.waitUntilExit()
                    if let row = try? JSONDecoder().decode(WorkspaceReply.self, from: last), row.kind == "error" {
                        throw UserProblem(row.text ?? "The request failed. Try again.")
                    }
                    guard process.terminationStatus == 0 else { throw UserProblem("Stopped before it finished.") }
                    continuation.resume(returning: last)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
    private func show(_ row: WorkspaceReply) {
        if let text = row.text, row.kind != "error" { activity = text }
        if row.kind == "progress", let done = row.done, let total = row.total, total > 0 {
            progress = Double(done) / Double(total)
        }
        // Open only Google's own sign-in and picker pages.
        if row.kind == "open", let url = row.url.flatMap(URL.init(string:)), url.scheme == "https",
            ["accounts.google.com", "photos.google.com"].contains(url.host ?? "") {
            NSWorkspace.shared.open(url)
        }
    }
    private func perform<T: Decodable>(_ label: String, _ args: [String], done: @escaping (T) -> Void) {
        guard !busy, !quitting else { return }
        busy = true
        activity = label
        progress = nil
        problem = ""
        notice = ""
        details = []
        // Passes save as they go, so stop this one instead of making the person wait.
        if let pass, pass.isRunning { yielded = true; pass.terminate() }
        Task {
            do { done(try await request(args, visible: true)) } catch { problem = error.localizedDescription }
            // Show the right buttons at once, whatever else is still running.
            if let state: ImportState = try? await request(["state"]) {
                info.session = state.session
                info.client = state.client
                info.connected = state.connected
                info.canSend = state.canSend
            }
            busy = false
            activity = ""
            progress = nil
            let follow = next
            next = nil
            if problem.isEmpty, let follow { follow() } else { refresh() }
        }
    }
    func cancel() { if let job, job.isRunning { job.terminate() } }

    func create(again: Bool = false, _ then: @escaping () -> Void) {
        let path = again ? info.lost ?? "" : RelayPaths.home.appendingPathComponent("Agent Workspace").path
        if again && !confirm("Create “\(name(path))” again?",
            "This makes a new, empty workspace. If you moved the original, put it back instead. Copies in Google Drive stay as they are, and the old connection has to be unlinked before you connect the new folder.",
            action: "Create again") { return }
        perform("Creating the workspace…", ["init", path] + (again ? ["again"] : [])) { (value: WorkspaceInfo) in
            self.info = value
            // Everything saved from now on is news.
            if prefs.stringArray(forKey: "resultsSeen") == nil { prefs.set([String](), forKey: "resultsSeen") }
            then()
        }
    }
    func chooseClient(for request: String? = nil) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.json]
        panel.prompt = "Use file"
        panel.message = "One-time setup: choose the JSON file for your Google Cloud “Desktop app” client."
        guard panel.runModal() == .OK, let path = panel.url?.path else { return }
        perform("Saving…", ["google-client", path]) { (_: Nothing) in self.next = { self.pick(for: request) } }
    }
    /// Choose full-size originals by hand.
    func addPhotos(for request: String? = nil) {
        guard !info.path.isEmpty else { return }
        pickingFor = request
        picking = true
    }
    /// An agent named photos it found in the library. Send the originals.
    func answerByPath() {
        guard library.on else { return }
        var picks = Picks.saved
        if let open = info.open, !info.path.isEmpty { picks.keepAsked(Set(open)) }
        for row in info.wanted ?? [] where row.count > 1 { picks.answer(row[0], Array(row.dropFirst())) }
        guard picks != Picks.saved else { return }
        Picks.saved = picks
        scanSoon(1)
    }
    /// Google's own picker, for photos that are not in Apple Photos.
    func addFromGoogle(for request: String? = nil) {
        guard !busy, !info.path.isEmpty else { return }
        if info.client != true { chooseClient(for: request) } else { pick(resume: !(info.session ?? "").isEmpty, for: request) }
    }
    func answer(_ request: String) {
        perform("Saving…", ["answer", request]) { (value: WorkspaceInfo) in self.info = value }
    }
    func connect(sending: Bool = false, then: (() -> Void)? = nil) {
        perform("Opening Google sign-in…", ["google-connect"] + (sending ? ["send"] : [])) { (_: Nothing) in
            self.notice = "Google Photos connected."
            self.next = then
        }
    }
    func disconnect() {
        perform("Disconnecting…", ["google-disconnect"]) { (_: Nothing) in self.notice = "Google Photos disconnected." }
    }
    func pick(resume: Bool = false, for request: String? = nil) {
        perform("Opening Google Photos…", [resume ? "google-resume" : "google-pick"] + (resume ? [] : request.map { [$0] } ?? [])) { (value: ImportSummary) in
            self.notice = value.text
            self.problem = value.stopped
            self.details = value.issues
        }
    }
    func discard() {
        guard confirm("Discard the unfinished import?", "Photos already saved stay in the workspace. Choose the rest again later.",
            action: "Discard") else { return }
        perform("Discarding…", ["google-discard"]) { (_: Nothing) in }
    }
    func send(_ rel: String, _ sha: String) {
        guard confirm("Send “\(name(rel))” to Google Photos?",
            "It will be added to your Google Photos library and count toward your Google storage.", action: "Send") else { return }
        if info.canSend != true {
            connect(sending: true) { self.upload(rel, sha) }
        } else { upload(rel, sha) }
    }
    private func upload(_ rel: String, _ sha: String) {
        perform("Sending \(name(rel))…", ["google-send", rel, sha]) { (_: Nothing) in self.notice = "Sent to Google Photos." }
    }
    func setLimit(_ value: Int64) { perform("Saving…", ["limit", String(value)]) { (_: Nothing) in self.scanSoon(1) } }

    // MARK: Apple Photos originals

    private func photosAccess() async -> Bool {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        let ok = status == .authorized || status == .limited
        albumProblem = ok ? "" : "Allow Photos access for Blood Drive in System Settings → Privacy & Security → Photos."
        return ok
    }
    /// The usual scan copies what was chosen.
    func addPicked() {
        guard !picked.isEmpty else { return }
        let ids = picked.compactMap(\.itemIdentifier), request = pickingFor
        picked = []
        pickingFor = nil
        problem = ""
        Task {
            guard await photosAccess() else { return }
            let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
            guard assets.count > 0 else {
                problem = "Photos didn’t share the chosen items. Allow full access in System Settings → Privacy & Security → Photos."
                return
            }
            let chosen = (0..<assets.count).map { assets.object(at: $0).localIdentifier }
            Picks.saved.add(chosen, for: request)
            repicked.formUnion(chosen)
            for id in chosen { resting["apple:" + id] = nil }
            notice = "Adding \(plural(assets.count, "original"))"
            scanSoon(1)
        }
    }
    /// Everything, or one folder. Going back to one folder takes the library out of Drive.
    func read(everything wide: Bool, shared: Bool = false, _ then: @escaping () -> Void = {}) {
        guard wide != everything, !library.turning, !library.removing else { return }
        if wide {
            guard confirm("Include all synced folders in agent instructions?",
                "The setup prompt will point to the folder that holds all your synced folders. Agents still save only in \(name(info.path)). Photos start only when you click Start.",
                action: "Include folders") else { return }
            everything = true
            return
        }
        let photos = library.on || library.info.on
        guard confirm("Limit agents to “\(name(info.path))”?",
            (photos ? "The small photo copies are removed from Google Drive. Google keeps removed files in Drive’s Trash for 30 days. Originals already sent stay in \(name(info.path)). " : "")
                + (shared ? "Also open Share in Google Drive and remove the agent from the folder that holds everything. Until you do, it can still read what is there, and Blood Drive won’t sync the folders in it. "
                    : "Your other folders keep syncing. ")
                + "Send the updated setup prompt to your agent afterwards. If an agent signs in with your own Google account, only its instructions limit it.",
            action: photos ? "Remove copies and limit" : "Limit") else { return }
        // The new limit holds from now on, even if the removal needs another try.
        everything = false
        prefs.removeObject(forKey: "agentGuideFor")
        then()
        Task { await library.turnOff(limit: true) }
    }
    func removeLibrary() {
        guard confirm("Remove the small photo copies from Google Drive?",
            "Agents can no longer search your photos. Originals already in the agent workspace stay, and nothing in Photos changes. Google keeps removed files in Drive’s Trash for 30 days.",
            action: "Remove copies", danger: true) else { return }
        Task { await library.turnOff() }
    }
    /// The page beside the synced folders lists them, so it follows when they change.
    func folders(_ places: [String]) {
        guard everything, !quitting, let before = prefs.string(forKey: "agentGuideFor") else { return }
        let now = places.sorted().joined(separator: "\n")
        // Now and then also without a change. Agents follow that page, so it has to stay ours.
        guard now != before || Date().timeIntervalSince(guided) > 3600 else { return }
        guided = Date()
        Task { if !(await topGuide()).isEmpty { prefs.set(now, forKey: "agentGuideFor") } }
    }
    /// Put the START HERE page beside the synced folders. Empty if another page has that name.
    func topGuide() async -> String {
        struct Guide: Decodable { var path: String }
        let made: Guide? = try? await request(["library-guide"])
        return made?.path ?? ""
    }
    func loadAlbums() {
        Task {
            guard await photosAccess() else { return }
            var found = [(id: String, title: String)]()
            PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil).enumerateObjects { a, _, _ in
                found.append((a.localIdentifier, a.localizedTitle ?? "Untitled album"))
            }
            albums = found.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            albumProblem = found.isEmpty ? "You don’t have an album in Photos yet." : ""
        }
    }
    func useAlbum(_ id: String, _ title: String) {
        guard confirm("Keep originals from “\(title)” in the agent workspace?",
            "Current and future photos and videos in this album will sync to Google Drive, where your agents can read them. Location data is removed from the copies. Removing a photo from the album later won’t delete its copy.",
            action: "Use album") else { return }
        albumProblem = ""
        albumID = id
        albumTitle = title
        watchAlbum()
    }
    func forgetAlbum() {
        albumID = ""
        albumTitle = ""
        albumStatus = ""
        if observing { PHPhotoLibrary.shared().unregisterChangeObserver(self); observing = false }
        // Photos chosen or asked for one by one don't depend on the album.
        scanSoon(1)
    }
    private func watchAlbum() {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else {
            albumStatus = "Photos access is off. Choose the album again."
            return
        }
        if !observing { PHPhotoLibrary.shared().register(self); observing = true }
        scanSoon(1)
    }
    func scanSoon(_ delay: Double = 8) {
        guard !quitting, !albumID.isEmpty || Picks.saved != Picks() else { return }
        // A long retry must not postpone a scan for a change that just arrived.
        if delay > 60, firstChange != nil { return }
        settle?.cancel()
        // Wait for changes to settle, but never longer than a minute.
        var delay = delay
        if delay <= 60 {
            let first = firstChange ?? Date()
            firstChange = first
            delay = max(0, min(delay, 60 - Date().timeIntervalSince(first)))
        }
        let work = DispatchWorkItem { [weak self] in self?.scanAlbum() }
        settle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
    private struct Known: Decodable { var sources, skipped: [String]; var removed: [String]? }
    private struct Stage: Decodable { var path: String }
    private struct Outcome: Decodable { var outcome: String }
    /// The person may stop, or take a photo out of the album, during a slow export.
    private func wanted(_ id: String, _ album: String) -> Bool {
        guard !quitting else { return false }
        let picks = Picks.saved
        if picks.byHand.contains(id) || library.on && picks.ids.contains(id) { return true }
        return !album.isEmpty && albumID == album && source.holds(id, album: album)
    }
    private func scanAlbum() {
        firstChange = nil
        guard !quitting, !albumID.isEmpty || Picks.saved != Picks() else { return }
        guard allowed() else { albumStatus = "Paused"; scanSoon(300); return }
        guard loaded, !info.path.isEmpty else { if loaded { refresh() }; albumStatus = "Waiting for the workspace"; scanSoon(loaded ? 300 : 10); return }
        if importing { importAgain = true; return }
        importing = true
        let id = albumID
        Task {
            var settled = false
            var added = 0, failed = 0, skipped = 0, large = 0
            var finished = true
            do {
                // Without access every photo looks deleted. That must not settle anything.
                guard source.access() != .none else { throw UserProblem("Photos access is off. Allow it in System Settings → Privacy & Security → Photos.") }
                // Picking a photo again brings back a copy that was deleted here. An agent can't do that.
                let picks = Picks.saved.ids, byHand = Picks.saved.byHand
                repicked = []
                let known: Known = try await request(["known"])
                let seen = Set(known.sources), refused = Set(known.skipped), gone = Set(known.removed ?? [])
                // Settle what is here already, before a full disk or used-up limit can stop the pass.
                for id in picks.subtracting(repicked) where seen.contains("apple:" + id) && !gone.contains("apple:" + id) {
                    Picks.saved.settle(id, here: true)
                }
                var open = Set<String>()
                // First what was asked for, then the album.
                let asked = source.items(picks), rest = id.isEmpty ? [] : source.items(album: id)
                let items = asked + (rest ?? []).filter { !picks.contains($0.id) }
                for (i, item) in items.enumerated() {
                    guard !quitting, albumID == id, allowed() else { finished = false; break }
                    let place = "apple:" + item.id, chosen = picks.contains(item.id)
                    if seen.contains(place), !byHand.contains(item.id) || !gone.contains(place) { continue }
                    if refused.contains(place + "@" + item.version) { skipped += 1; continue }
                    // Picks stay open until their own copy is here or can't be made.
                    func wait() { if chosen { open.insert(item.id) } }
                    if let until = resting[place], until > Date() { failed += 1; wait(); continue }
                    guard wanted(item.id, id) else { continue }
                    albumStatus = "Copying \(i + 1) of \(items.count)"
                    // A full disk, low memory or a used-up daily limit stops the whole pass.
                    let stage: Stage = try await request(["stage", place])
                    if stage.path.isEmpty { large += 1; wait(); continue }
                    do {
                        let file = try await source.export(item.id, to: stage.path)
                        // It may have been hidden or deleted during a long download.
                        guard wanted(item.id, id), byHand.contains(item.id) || !source.items([item.id]).isEmpty else {
                            try? FileManager.default.removeItem(atPath: stage.path)
                            continue
                        }
                        let spec: [String: Any] = ["source": place, "file": stage.path, "name": file, "version": item.version,
                            "created": (item.created ?? Date()).timeIntervalSince1970, "explicit": byHand.contains(item.id),
                            "asked": chosen && !byHand.contains(item.id)]
                        let json = String(decoding: try JSONSerialization.data(withJSONObject: spec), as: UTF8.self)
                        let result: Outcome = try await request(["add", json])
                        switch result.outcome {
                        case "added", "already":
                            if result.outcome == "added" { added += 1 }
                            if chosen { Picks.saved.settle(item.id, here: true); settled = true }
                        case "limit": large += 1; wait()
                        case "protected", "unsupported": skipped += 1
                        default: break
                        }
                    } catch {
                        failed += 1
                        if !(error is NoOriginal) { wait() }
                        if !quitting { resting[place] = Date().addingTimeInterval(3000) }
                        try? FileManager.default.removeItem(atPath: stage.path)
                    }
                }
                // An export can finish while the app is quitting. The next launch takes over.
                if quitting { finished = false }
                if albumID == id {
                    if finished {
                        // The rest were left out, or taken out of the album before they were copied.
                        for id in picks.subtracting(open).subtracting(repicked) { Picks.saved.settle(id, here: false) }
                        // More may have been picked while this scan was running.
                        if !Picks.saved.ids.subtracting(picks).isEmpty { importAgain = true }
                        albumStatus = [
                            rest == nil ? "The album is no longer in Photos" : nil,
                            failed > 0 ? "\(failed) couldn’t be copied. Trying again later" : nil,
                            large > 0 ? "\(large) waiting for tomorrow’s limit" : nil,
                            skipped > 0 ? "\(skipped) left out" : nil,
                        ].compactMap { $0 }.joined(separator: "  ·  ")
                        if albumStatus.isEmpty { albumStatus = id.isEmpty ? "" : "Up to date" }
                        if failed > 0 || large > 0 { scanSoon(3600) }
                    } else if !quitting {
                        albumStatus = "Paused"
                        scanSoon(300)
                    }
                }
            } catch {
                if albumID == id, !quitting {
                    albumStatus = error.localizedDescription
                    scanSoon(3600)
                }
            }
            if !quitting, albumID == id { await answerReady() }
            importing = false
            if added > 0 { refresh() }
            // The photo's line in the library then says where its original is.
            if added > 0 || settled { library.soon(2) }
            if importAgain { importAgain = false; scanSoon(1) }
        }
    }
    /// Mark a request as answered only when everything picked for it is settled and something came.
    private func answerReady() async {
        for request in Picks.saved.ready {
            let asked = Picks.saved.auto?.contains(request) == true, arrived = Picks.saved.arrived.contains(request)
            // Nothing could be sent. Close it anyway, or it would be tried forever, and say so.
            if asked, !arrived { problem = "An agent asked for photos that couldn’t be sent. They may have been deleted, hidden or left out." }
            if arrived || asked {
                // If this fails, the next scan tries again.
                guard let next: WorkspaceInfo = try? await self.request(["answer", request]) else { scanSoon(300); continue }
                info = next
            }
            Picks.saved.close(request)
        }
    }
}
extension WorkspaceModel: PHPhotoLibraryChangeObserver {
    nonisolated func photoLibraryDidChange(_ change: PHChange) { DispatchQueue.main.async { self.scanSoon() } }
}

/// The sync rules leave out a folder that holds a code project. In Results that hides an agent's work.
func blockedResults(_ skips: [[String]]) -> String? {
    skips.first { $0.count > 1 && $0[1] == "Development project" && ($0[0] == "Results" || $0[0].hasPrefix("Results/")) }?[0]
}

struct WorkspacePage: View {
    @EnvironmentObject var c: SyncCoordinator
    @EnvironmentObject var n: Navigation
    @EnvironmentObject var w: WorkspaceModel
    @LocalState private var showAllResults = false
    var pair: FolderPair? { c.pairs.first { $0.left == w.info.path } }
    var connected: Bool { w.projectPair(c.pairs) != nil }
    var body: some View {
        let projects = connected ? w.info.projects : []
        Page("Projects", actions: {
            if w.loaded && w.info.hasWorkspace {
                Button("Open folder") { reveal(w.info.path, folder: true) }.help("Open Agent Workspace in Finder")
                Button("Add photos…") { w.addPhotos() }.disabled(w.busy || w.picking)
                if !projects.isEmpty { NewProjectMenu() }
            }
        }) {
            if !w.loaded {
                EmptyState("square.stack", "Loading projects…", "")
            } else if let lost = w.info.lost {
                EmptyState("exclamationmark.triangle", "Workspace folder not found",
                    "Expected the original folder at \(shortPath(lost)). If you moved or renamed it, put it back. Nothing was changed in Google Drive.") {
                    Button("Create again…") {
                        w.create(again: true) {
                            // The old connection still points at the old folder.
                            if let pair { n.go(.detail(pair.id), sub: true) } else { n.add(w.info.path) }
                        }
                    }.disabled(w.busy)
                    Button("Try again") { w.refresh() }.buttonStyle(Press(.primary)).disabled(w.busy)
                }
                WorkspaceActivity().padding(21)
            } else if w.info.path.isEmpty && !w.refreshProblem.isEmpty {
                EmptyState("exclamationmark.triangle", "Couldn’t read the workspace", w.refreshProblem) {
                    Button("Try again") { w.refresh() }.buttonStyle(Press(.primary))
                }
            } else if w.info.path.isEmpty {
                EmptyState("square.stack", "Work with Claude and Codex",
                    "Create a folder for projects and results, then sync it with Google Drive.") {
                    Button("Create folder") { w.create { n.add(w.info.path) } }.buttonStyle(Press(.primary)).disabled(w.busy)
                }
                WorkspaceActivity().padding(21)
            } else {
                Scroller {
                    if c.reviewCount > 0 { Well { ReviewNotice() } }
                    WorkspaceActivity()
                    connection
                    if connected { CloudProjects(projects: projects) }
                    requests
                    attention
                    results
                    ProjectPhotos(library: w.library)
                }
            }
        }
        .photosPicker(isPresented: $w.picking, selection: $w.picked, matching: .any(of: [.images, .videos]), photoLibrary: .shared())
        .onChange(of: w.picked) { w.addPicked() }
        .onAppear { if w.loaded && w.info.path.isEmpty { w.refresh() } }
        .onDisappear { if w.loaded && !w.info.path.isEmpty { w.looked() } }
    }
    @ViewBuilder var connection: some View {
        if let pair {
            if !connected {
                Well {
                    Setting("exclamationmark.circle", "Connect this folder to Google Drive",
                        "Claude and Codex need a synced folder in My Drive.") {
                        Button("View folder") { n.go(.detail(pair.id), sub: true) }.buttonStyle(Press(small: true))
                    }
                }
            } else if c.problem(pair) == nil {
                if c.paused || pair.paused {
                    Hint("pause.circle", "Sync paused", "Agents can still use files already in Drive.")
                } else if c.offline {
                    Hint("wifi.slash", "Offline", "Changes will sync when you reconnect.")
                } else if let report = c.reports[pair.id] {
                    if (report.cloudUnknown ?? 0) > 0 {
                        Hint("exclamationmark.circle", "Waiting for Drive to confirm uploads", "", Ink.caution)
                    } else if let waiting = report.cloudPending, waiting > 0 {
                        Hint("icloud.and.arrow.up", "\(plural(waiting, "file")) still uploading to Drive")
                    }
                }
            }
        } else if !c.loading {
            Well {
                Setting("externaldrive", "Sync your workspace", "Connect Google Drive to start a project.") {
                    Button("Connect to Drive…") { n.add(w.info.path) }.buttonStyle(Press(.primary, small: true))
                }
                if c.pairs.contains(where: { $0.allowShared == true }) {
                    Line(inset: 48)
                    SharedRow(pairs: c.pairs.filter { $0.allowShared == true })
                }
            }
        }
    }
    @ViewBuilder var requests: some View {
        let rows = w.asks.filter { $0.count == 2 }
        if !rows.isEmpty {
            Block(rows.count == 1 ? "An agent asked for photos" : "Agents asked for photos") {
                ForEach(rows.indices, id: \.self) { i in
                    if i > 0 { Line(inset: 48) }
                    Setting("text.bubble", "“\(rows[i][0])”", "Only what you choose is added.") {
                        Button("Dismiss") { w.answer(rows[i][1]) }.buttonStyle(Press(.flat, small: true)).disabled(w.busy)
                        Button("Add photos…") { w.addPhotos(for: rows[i][1]) }.buttonStyle(Press(small: true))
                    }
                }
            }
        }
    }
    /// Names that hide a file, and pictures that seem to show a password.
    @ViewBuilder var attention: some View {
        let rows = (w.info.issues ?? []).filter { $0.count == 2 }
        if let pair, let stuck = blockedResults(c.reports[pair.id]?.skips ?? []) {
            Block("Results aren’t coming back") {
                Setting("exclamationmark.circle", "“\(name(stuck))” looks like a code project",
                    "A file such as requirements.txt or package.json is in it, so the whole folder is left out. Rename or move that file in Google Drive.") {
                    Button("Show") { reveal(pair.right + "/" + stuck, folder: true) }.buttonStyle(Press(.flat, small: true))
                }
            }
        }
        if !rows.isEmpty {
            Block("Worth a look") {
                ForEach(rows.prefix(5).indices, id: \.self) { i in
                    if i > 0 { Line(inset: 48) }
                    Setting("exclamationmark.circle", name(rows[i][0]), rows[i][1]) {
                        Button("Show") { reveal(w.info.path + "/" + rows[i][0]) }.buttonStyle(Press(.flat, small: true))
                    }
                }
                if rows.count > 5 { Line(inset: 48); Text("\(rows.count - 5) more").note().padding(.leading, 48).padding(.vertical, 10) }
            }
        }
    }
    @ViewBuilder var results: some View {
        let files = w.info.resultFiles(showProjects: connected)
        let rows = showAllResults ? files : Array(files.prefix(5))
        if !files.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Heading("Results") {
                    if files.count > 5 {
                        Button(showAllResults ? "Show less" : "Show more") { showAllResults.toggle() }
                            .buttonStyle(Press(.flat, small: true))
                    }
                }
                Well {
                    ForEach(rows.indices, id: \.self) { i in
                        let row = rows[i]
                        if i > 0 { Line(inset: 48) }
                        HStack(spacing: 8) {
                            Button { reveal(w.info.path + "/" + row[0]) } label: {
                                HStack(spacing: 13) {
                                    Symbol(row[1] == "video" ? "film" : row[1] == "photo" ? "photo" : "doc", 15, Ink.soft)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(verbatim: name(row[0])).font(Ink.label).lineLimit(1).truncationMode(.middle)
                                        Text([String((row[0] as NSString).deletingLastPathComponent.dropFirst("Results/".count)),
                                              bytes(Int64(row[2]) ?? 0)].filter { !$0.isEmpty }.joined(separator: "  ·  "))
                                            .note().lineLimit(1).truncationMode(.middle)
                                    }
                                    Spacer(minLength: 2)
                                    if w.fresh.contains(row[4]) { Text("New").font(Ink.foot.weight(.medium)).foregroundStyle(Ink.accent) }
                                }.padding(.vertical, 11).padding(.horizontal, 7)
                            }.buttonStyle(RowPress(radius: 7)).help("Show \(name(row[0])) in Finder")
                                .accessibilityLabel("Show \(name(row[0])) in Finder")
                            if row[1] == "video" || row[1] == "photo" {
                                if row[3] == "sent" { Text("In Google Photos").note() }
                                else if w.info.client == true {
                                    Button("Send to Google Photos…") { w.send(row[0], row[4]) }.buttonStyle(Press(.flat, small: true)).disabled(w.busy)
                                }
                            }
                        }.padding(.leading, 10).padding(.trailing, 17)
                    }
                }
            }
        }
    }
}

/// Keep pending imports and their cancellation controls available on both pages.
struct WorkspaceActivity: View {
    @EnvironmentObject var w: WorkspaceModel

    var body: some View {
        if w.busy {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    ProgressView().controlSize(.mini)
                    Text(w.activity.isEmpty ? "Working…" : w.activity).note()
                    Spacer()
                    Button("Stop") { w.cancel() }.buttonStyle(Press(small: true))
                }
                if let value = w.progress { ProgressView(value: value).progressViewStyle(.linear) }
            }
        } else {
            ForEach([w.problem, w.refreshProblem, w.albumProblem].filter { !$0.isEmpty }, id: \.self) {
                Hint("exclamationmark.circle", $0, "", Ink.caution)
            }
            if !w.notice.isEmpty { Hint("checkmark.circle", w.notice, "", Ink.good) }
            if !w.details.isEmpty { FileRows(rows: w.details, icon: "photo") }
            if w.info.hasWorkspace && w.info.unfinishedImport {
                Well {
                    Setting("arrow.clockwise", "Unfinished Google Photos import", "Already saved items stay in place.") {
                        Button("Discard…") { w.discard() }.buttonStyle(Press(.flat, small: true))
                        Button("Continue") { w.addFromGoogle() }.buttonStyle(Press(small: true))
                    }
                }
            }
        }
        if !w.albumStatus.isEmpty && w.albumStatus != "Up to date" { Hint("photo", w.albumStatus) }
        if let deferred = w.info.deferred, deferred > 0 {
            Hint("clock", "\(plural(deferred, "preview")) waiting for more memory, disk space or power.")
        }
    }
}

/// Keep photo progress and recovery actions visible without bringing setup into Projects.
struct ProjectPhotos: View {
    @ObservedObject var library: PhotoLibrary

    var body: some View {
        if library.needsAttention {
            Well { LibraryRow(library: library, shared: nil) }
        }
        if library.on && !library.needsAttention {
            HStack(spacing: 7) {
                Symbol("photo.on.rectangle", 13, Ink.soft)
                Text(library.progress == nil ? "Photo previews on" : library.detail).note()
            }.padding(.horizontal, 2)
        }
    }
}
