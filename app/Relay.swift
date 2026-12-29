import AppKit
import SwiftUI

let bytes: (Int64) -> String = { $0 == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
let prefs = UserDefaults.standard
let support = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
    "Library/Application Support/RelayBackups")
func name(_ path: String) -> String { (path as NSString).lastPathComponent }

struct Entry: Identifiable {
    var path: String
    var state: String
    var size: Int64
    var id: String { path }
    var ignored: Bool { !["Queued", "Unchanged", "Verified", "Checking"].contains(state) }
}
struct Plan {
    var entries = [Entry]()
    var folder = ""
    var last = ""
    var included = 0
    var skipped = 0
    var pending = 0
    var size: Int64 = 0
    var status = "Scan this folder to preview the backup."
    var error = false
    var progress: Double?
    var speed = ""
    var ready = false
    var success = false
    var restored = ""
}

final class RelayModel: ObservableObject {
    @Published var search = ""
    @Published var tab = 0
    @Published var paths = prefs.stringArray(forKey: "folders") ?? [] {
        didSet { prefs.set(paths, forKey: "folders") }
    }
    @Published var selected: String?
    @Published var plans = [String: Plan]()
    @Published var job: Process?
    @Published var connected = ["google.conf", "account.json"].allSatisfy {
        FileManager.default.fileExists(atPath: support.appendingPathComponent($0).path)
    }
    @Published var accountMessage = ""
    @Published var quiet = prefs.object(forKey: "quiet") as? Bool ?? true {
        didSet { prefs.set(quiet, forKey: "quiet") }
    }
    @Published var automatic = prefs.stringArray(forKey: "automatic") ?? [] {
        didSet {
            prefs.set(automatic, forKey: "automatic")
            refreshTimer()
        }
    }
    var busy: Bool { job != nil }
    var plan: Plan { plans[selected ?? ""] ?? Plan() }
    var next = [String: Date]()
    var timer: Timer?
    var cancelled = false
    var activity: NSObjectProtocol?
    @Published var busyPath = ""
    var isConnecting: Bool { busy && busyPath.isEmpty }
    init() {
        selected = paths.first
        for p in automatic { next[p] = Date().addingTimeInterval(900) }
        refreshTimer()
    }
    func refreshTimer() {
        timer?.invalidate()
        timer = nil
        guard connected, !busy else { return }
        let planned = automatic.filter { paths.contains($0) }
        guard let path = planned.min(by: { (next[$0] ?? Date.distantFuture) < (next[$1] ?? Date.distantFuture) }),
            let due = next[path]
        else { return }
        timer = Timer.scheduledTimer(withTimeInterval: max(0.2, due.timeIntervalSinceNow), repeats: false) {
            [weak self] _ in
            guard let model = self, !model.busy, model.connected, model.automatic.contains(path),
                model.paths.contains(path)
            else { return }
            model.start("backup", path)
        }
        timer?.tolerance = 12
    }
    func add() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Preview folder"
        panel.message = "Choose a local folder. Previewing won't send any files."
        if panel.runModal() == .OK, let path = panel.url?.resolvingSymlinksInPath().path {
            if !paths.contains(path) { paths.append(path) }
            selected = path
            start("preview", path)
        }
    }
    func remove(_ path: String) {
        automatic.removeAll { $0 == path }
        paths.removeAll { $0 == path }
        plans[path] = nil
        selected = paths.first
    }
    func stop() {
        cancelled = true
        if let p = job, p.isRunning { p.terminate() }
    }
    func setAuto(_ path: String, _ on: Bool) {
        automatic.removeAll { $0 == path }
        if on {
            next[path] = Date().addingTimeInterval(900)
            automatic.append(path)
        } else {
            next[path] = nil
        }
    }
    func restore(_ path: String) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Restore a copy"
        panel.message = "Download Current to a new folder here. Original files stay in place."
        if panel.runModal() == .OK, let dir = panel.url?.path { start("restore", path, dir) }
    }
    func start(_ mode: String, _ path: String = "", _ destination: String = "") {
        guard !busy else { return }
        let proc = Process()
        let pipe = Pipe()
        proc.executableURL = RelayPaths.worker
        proc.arguments =
            ["backup", mode, path] + (mode == "restore" ? [destination] : []) + (quiet ? ["--quiet"] : [])
        var env = ProcessInfo.processInfo.environment
        if let json = try? JSONEncoder().encode(automatic) {
            env["BLOOD_DRIVE_BACKUP_ROOTS"] = String(decoding: json, as: UTF8.self)
        }
        proc.environment = env
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        cancelled = false
        busyPath = path
        if mode == "connect" {
            accountMessage = "Opening Google sign-in…"
        } else {
            var a = plans[path] ?? Plan()
            a.restored = ""
            a.status = "Scanning…"
            a.error = false
            a.progress = nil
            a.speed = ""
            a.success = false
            if mode != "restore" { a.ready = false }
            plans[path] = a
        }
        timer?.invalidate()
        timer = nil
        do { try proc.run() } catch {
            fail(path, error.localizedDescription)
            if mode == "backup" { next[path] = Date().addingTimeInterval(900) }
            busyPath = ""
            refreshTimer()
            return
        }
        job = proc
        activity = ProcessInfo.processInfo.beginActivity(options: [.background], reason: "Blood Drive backup")
        DispatchQueue.global(qos: .utility).async {
            let handle = pipe.fileHandleForReading
            var data = Data()
            while true {
                let block = handle.availableData
                if block.isEmpty { break }
                data.append(block)
                while let end = data.firstIndex(of: 10) {
                    let line = data.prefix(upTo: end)
                    if let d = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
                        DispatchQueue.main.async { self.update(d, path, mode) }
                    }
                    data.removeSubrange(...end)
                }
            }
            proc.waitUntilExit()
            DispatchQueue.main.async {
                if self.cancelled {
                    self.fail(path, "Stopped. Scan again to check what remains.")
                } else if mode == "connect" && !self.connected && self.accountMessage.hasPrefix("Opening") {
                    self.fail(path, "Sign-in failed. Try again.")
                } else if proc.terminationStatus != 0 && !(self.plans[path]?.error ?? false) && !path.isEmpty {
                    self.fail(path, "Blood Drive stopped unexpectedly. Rescan and retry.")
                }
                if let a = self.activity {
                    ProcessInfo.processInfo.endActivity(a)
                    self.activity = nil
                }
                if mode == "backup" { self.next[path] = Date().addingTimeInterval(900) }
                self.job = nil
                self.busyPath = ""
                self.refreshTimer()
                if mode == "connect" && self.connected, let p = self.selected { self.start("preview", p) }
            }
        }
    }
    func fail(_ path: String, _ text: String) {
        if path.isEmpty {
            accountMessage = text
            return
        }
        var a = plans[path] ?? Plan()
        a.error = true
        a.status = text
        a.progress = nil
        a.speed = ""
        a.success = false
        plans[path] = a
    }
    func update(_ d: [String: Any], _ path: String, _ mode: String) {
        let kind = d["kind"] as? String ?? ""
        let text = d["text"] as? String ?? ""
        if kind == "error" {
            fail(path, text)
            return
        }
        if path.isEmpty {
            if kind == "connected" {
                connected = true
                accountMessage = ""
                plans.removeAll()
            } else {
                accountMessage = text
            }
            return
        }
        var a = plans[path] ?? Plan()
        switch kind {
        case "status":
            a.status = text
            a.progress = nil
            a.speed = ""
        case "plan":
            a.included = d["included"] as? Int ?? 0
            a.skipped = d["skipped"] as? Int ?? 0
            a.pending = d["pending"] as? Int ?? 0
            a.size = d["size"] as? Int64 ?? 0
            a.folder = d["folder"] as? String ?? ""
            a.last = d["last"] as? String ?? ""
            a.entries = (d["rows"] as? [[Any]] ?? []).compactMap { row in
                guard row.count >= 3, let file = row[0] as? String, let state = row[1] as? String,
                    let size = row[2] as? Int64
                else { return nil }
                return Entry(path: file, state: state, size: size)
            }
            a.ready = true
            if mode == "preview" {
                a.status =
                    a.pending == 0
                    ? (a.included == 0 ? "No eligible files." : "No local changes since the last backup.")
                    : "Preview only. Nothing has been sent."
            }
        case "progress":
            let total = d["total"] as? Double ?? 0
            if total > 0 {
                a.progress = min(1, (d["done"] as? Double ?? 0) / total)
                a.speed = bytes(Int64(d["rate"] as? Double ?? 0)) + "/s"
            }
        case "restored":
            a.restored = d["path"] as? String ?? ""
            a.status = text
            a.progress = nil
            a.speed = ""
            a.success = true
        case "complete":
            a.status = text
            a.progress = nil
            a.speed = ""
            a.success = true
            if let last = d["last"] as? String {
                a.last = last
                a.pending = 0
                a.size = 0
                a.entries = a.entries.map {
                    var x = $0
                    if x.state == "Queued" { x.state = "Verified" }
                    return x
                }
            }
        default: break
        }
        plans[path] = a
    }
}
