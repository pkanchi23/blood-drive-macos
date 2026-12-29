import Darwin
import Foundation

enum Profile: UInt32 {
    case personal = 0
    case project = 1
    case backup = 2
}
struct Entry {
    let rel: String
    let sig: Signature
    let placeholder: Bool
}
struct Folder {
    let path: String
    let rel: String
    let id: UInt64
    let inherited: [RuleGroup]
}

private let reasons = [
    "", "Development project", "Private or system", "Temporary", "App, cloud or temporary", "Hidden", "Generated",
    "Developer folder", "Developer file", "Developer archive", "Local ignore rules", "Symbolic link", "Special file",
    "Cloud-only on this Mac", "Unsupported name", "Linked file",
]

/// The Swift adapter owns memory for one native directory at a time. Blood schedules the
/// walk, collects markers, classifies entries and decides which child tokens to visit.
final class Inventory {
    let root: String
    let profile: Profile
    let side: Int
    let device: Int32
    // A file inspection still needs sibling *names* for the Blood marker
    // rules. Only the selected path's ancestors may be descended into.
    let focus: String?
    let inspecting: Bool
    var explanations = [String: String]()
    var unavailable = [String: Int64]()
    var inspectedFolders = [String: Signature]()
    var files = [String: Entry]()
    var directories = Set<String>()
    var blocked = Set<String>()
    var skips = [String: String]()
    var rules = [String: [RuleGroup]]()
    var cloudWait = 0
    var sensitive = [String: Exclusion]()
    var priorSkips = [String: Exclusion]()
    var error: Error?
    private var queue = [UInt64: Folder]()
    private var counter: UInt64 = 1
    private var folder: Folder
    private var groups = [RuleGroup]()
    private var listing = RLListing()
    private var names = [(raw: String, key: String)]()
    private var selectedIndex: Int?

    init(_ path: String, _ side: Int, _ profile: Profile, focus: String? = nil, inspecting: Bool = false) throws {
        root = path
        self.side = side
        self.profile = profile
        self.focus = focus
        self.inspecting = inspecting || focus != nil
        guard let v = try metadata(path), v.kind == 2 else { throw Problem("Folder unavailable.") }
        if self.inspecting && v.dataless { throw Problem("This folder is online-only. Make it available in Finder first.") }
        device = v.dev
        folder = Folder(path: path, rel: "", id: v.ino, inherited: [])
        queue[0] = folder
    }
    deinit { rl_free(&listing) }
    func scan() throws {
        guard active == nil else { throw Problem("A scan is already running.") }
        active = self
        defer {
            active = nil
            rl_free(&listing)
            names.removeAll()
            groups.removeAll()
        }
        let result = relay_scan(profile.rawValue)
        if let error = error { throw error }
        if result == 2 { throw Problem("The folder tree is too deep. Exclude the nested folder.") }
        guard result == 1, queue.isEmpty, blood_last_trap_code() == 0 else {
            throw Problem("The scan did not finish. No changes made.")
        }
    }
    func loadDir(_ token: UInt64) throws -> Int64 {
        guard let next = queue.removeValue(forKey: token) else { throw Problem("Unexpected directory token.") }
        folder = next
        rl_free(&listing)
        if inspecting {
            guard let info = try metadata(folder.path), info.kind == 2, info.ino == folder.id, !info.dataless,
                info.dev == device else { throw Problem("A folder moved, changed volume or is unavailable.") }
            inspectedFolders[folder.rel] = info.sig
        }
        var rc = rl_list(folder.path, &listing, folder.id)
#if TESTING
        if side == 1, ProcessInfo.processInfo.environment["BLOOD_DRIVE_TEST_DATALESS"] == folder.path { rc = EDEADLK }
#endif
        // A folder made elsewhere can arrive without its contents. Asking for them
        // updates the folder itself, so the first complete listing may be the second.
        if rc == EDEADLK, side == 1, !inspecting {
            for _ in 0..<3 {
                rl_free(&listing)
                rc = try fetching { rl_list(folder.path, &listing, folder.id) }
                if rc != ESTALE { break }
            }
        }
        try check(rc, "Read " + leaf(folder.path))
#if TESTING
        if let file = ProcessInfo.processInfo.environment["BLOOD_DRIVE_TEST_DATALESS"] {
            for i in 0..<listing.count where join(folder.path, String(cString: listing.items[i].name)) == file {
                listing.items[i].flags |= 0x4000_0000
            }
        }
#endif
        names.removeAll(keepingCapacity: true)
        names.reserveCapacity(listing.count)
        selectedIndex = nil
        let selectedName = focus.flatMap { path -> String? in
            let prefix = folder.rel.isEmpty ? 0 : folded(folder.rel).count + 1
            return path.dropFirst(prefix).split(separator: "/", maxSplits: 1).first.map(String.init)
        }
        var seen = Set<String>(minimumCapacity: listing.count)
        for i in 0..<listing.count {
            guard let n = String(validatingCString: listing.items[i].name), n != ".", n != "..", !n.contains("/") else {
                throw Problem("A filename cannot be represented safely.")
            }
            let key = folded(n)
            guard seen.insert(key).inserted else {
                throw Problem("Ambiguous names in " + leaf(folder.path) + ". Rename one of the files.")
            }
            if key == selectedName { selectedIndex = i }
            names.append((n, key))
        }
        return Int64(listing.count)
    }
    func entry(_ i: Int, _ buffer: UnsafeMutablePointer<UInt8>, _ size: Int) -> UInt64 {
        guard i < names.count else { return 0 }
        let item = listing.items[i]
        var n = names[i].key
        var flags: UInt64
        switch item.kind {
        case 1: flags = 0
        case 2: flags = 1
        case 5: flags = 2
        default: flags = 4
        }
        if side == 0 && item.dataless { flags |= 8 }
        if n.utf8.contains(10) || n.utf8.contains(13) { flags |= 16 }
        if item.kind == 1 && item.links > 1 && item.dev != device { flags |= 32 }
        // Blood needs all sibling names for project markers, but only the
        // selected entry needs the platform's sensitive-name regex checks.
        if profile != .backup && (focus == nil || i == selectedIndex) {
            if isPrivateName(n) || (item.kind == 1 && isKeyNote(n)) { flags |= 64 }
            if n.hasSuffix(".zip") && matches(developerZip, n) { flags |= 128 }
        }
        return n.withUTF8 { bytes in
            guard bytes.count <= size, let p = bytes.baseAddress else { return 0 }
            buffer.update(from: p, count: bytes.count)
            return flags << 16 | UInt64(bytes.count)
        }
    }
    func hide(_ rel: String, _ why: String) {
        blocked.insert(folded(rel))
        skips[rel] = why
    }
    func prepare(_ project: Bool) throws -> UInt32 {
        if project {
            if !folder.rel.isEmpty || (focus != nil && !standard.contains(leaf(root))) {
                hide(folder.rel, reasons[1])
                if inspecting {
                    for name in names.sorted(by: { $0.key < $1.key }) {
                        var key = name.key
                        if key.withUTF8({ relay_project_marker($0.baseAddress, $0.count) }) == 2 {
                            explanations[folder.rel] = join(folder.rel, name.raw)
                            break
                        }
                    }
                }
                return 2
            }
            if !standard.contains(leaf(root)) {
                throw Problem("This looks like a software project. Personal sync excludes repositories.")
            }
        }
        groups = folder.inherited
        if side == 0 {
            for file in [".gitignore", ".relayignore"] {
                if let i = names.firstIndex(where: { $0.key == file }) {
                    let name = names[i]
                    guard !listing.items[i].dataless else {
                        throw Problem("Download " + name.raw + " in Finder before checking this folder.")
                    }
                    let rule = try RuleGroup(folder.path, name.raw, folder.rel)
                    groups.append(rule)
                    rules[folded(folder.rel), default: []].append(rule)
                }
            }
        }
        return 1
    }
    func accept(_ i: Int, _ code: Int) throws -> UInt64 {
        guard i < names.count, code < reasons.count else { throw Problem("Malformed inventory.") }
        if focus != nil && i != selectedIndex { return 1 }
        let item = listing.items[i]
        let (name, k) = names[i]
        let rel = join(folder.rel, name)
        let isDir = item.kind == 2
        let key = folder.rel.isEmpty ? k : folded(rel)
        if let focus = focus, !under(focus, key) { return 1 }
        if code == 14 && profile == .backup { throw Problem("Remove line breaks from file names before backing up.") }
        var reason: String? = code == 0 ? nil : reasons[code]
        if inspecting && isDir && item.dataless { reason = reasons[13] }
        if reason == nil && !groups.isEmpty {
            let label = rel + (isDir ? "/" : "")
            for group in groups {
                if let rule = group.apply(label, to: &reason), inspecting {
                    explanations[rel] = rule.ignore ? group.source + " · " + rule.pattern : nil
                }
            }
        }
        if let reason = reason {
            if code == 13 { cloudWait += 1 }
            if inspecting && reason == reasons[13] { unavailable[rel] = max(0, item.size) }
            hide(rel, reason)
            return 1
        }
        if isDir {
            directories.insert(key)
            if focus == key { return 1 }
            counter += 1
            queue[counter] = Folder(path: join(folder.path, name), rel: rel, id: item.ino, inherited: groups)
            return counter
        }
        guard item.kind == 1, item.size >= 0, item.mt != Int64.min, item.ct != Int64.min else {
            throw Problem("Invalid file information for " + name)
        }
        files[key] = Entry(rel: rel, sig: item.sig, placeholder: item.dataless)
        return 1
    }
    /// Never infer deletion from a blocked parent, including one on the opposite side.
    func ignored(_ rel: String, _ key: String) -> Bool {
        if !blocked.isEmpty {
            var p = key[...]
            while true {
                if blocked.contains(String(p)) { return true }
                guard let slash = p.lastIndex(of: "/") else { break }
                p = p[..<slash]
            }
        }
        if rules.isEmpty { return false }
        // accept() already ran the inherited rules against this exact spelling
        // in this inventory. Missing and peer-only paths still need evaluation.
        // Retain the full rule path for Unicode. A leading combining mark
        // can share a grapheme with a separator during ancestor splitting.
        if rel.utf8.allSatisfy({ $0 < 128 }), let file = files[key], file.rel.utf8.elementsEqual(rel.utf8) {
            return false
        }
        var reason: String?
        var base = ""
        let parts = rel.split(separator: "/")
        for part in parts {
            if let set = rules[folded(base)] { for r in set { r.apply(rel, to: &reason) } }
            base = join(base, String(part))
        }
        return reason != nil
    }
}

private var active: Inventory?
@_cdecl("rl_load") func hostLoad(_ token: UInt64) -> Int64 {
    guard let x = active else { return -1 }
    do { return try x.loadDir(token) } catch {
        x.error = error
        return -1
    }
}
@_cdecl("rl_entry") func hostEntry(_ i: UInt64, _ dst: UnsafeMutablePointer<UInt8>, _ count: Int) -> UInt64 {
    active?.entry(Int(i), dst, count) ?? 0
}
@_cdecl("rl_prepare") func hostPrepare(_ skip: UInt32) -> UInt32 {
    guard let x = active else { return 0 }
    do { return try x.prepare(skip != 0) } catch {
        x.error = error
        return 0
    }
}
@_cdecl("rl_accept") func hostAccept(_ i: UInt64, _ reason: UInt32) -> UInt64 {
    guard let x = active else { return 0 }
    do { return try x.accept(Int(i), Int(reason)) } catch {
        x.error = error
        return 0
    }
}
struct Exclusion: Codable, Equatable {
    let stat: Signature
    let reason: String
}
