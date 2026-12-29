import Darwin
import Foundation

/// The first comparison has no common baseline. New, unmatched entries are
/// copies, never removals. A missing destination is virtual until activation.
private struct FolderIdentity: Codable, Equatable {
    let path: String
    let device: Int32
    let inode: UInt64
    init(_ path: String) throws {
        guard let info = try metadata(path), info.kind == 2, !info.dataless else {
            throw Problem("A selected folder is unavailable. Make it available in Finder and check again.")
        }
        self.path = path
        device = info.dev
        inode = info.ino
    }
    func validate() throws {
        guard try FolderIdentity(path) == self else { throw Problem("A selected folder changed. Preview it again.") }
    }
    func openValidated() throws -> Int32 {
        let fd = try openFolder(path)
        do {
            let actual = try infoFD(fd)
            guard actual.ino == inode, actual.dev == device else { throw Problem("A selected folder moved.") }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }
}

private func noPairOverlap(_ left: String, _ right: String) throws {
    let a = folded(left), b = folded(right)
    guard !overlap(a, b), !under(a, folded(home + "/Library")), !under(a, folded(cloud)) else {
        throw Problem("Choose a separate Mac folder outside Library and cloud storage.")
    }
    if let library = libraryFolder(), overlap(b, folded(library)) {
        throw Problem("That Google Drive folder holds your photo library. Choose another one.")
    }
    for linked in try pairs() {
        guard !linked.sources.contains(where: { overlap(a, folded($0)) || overlap(b, folded($0)) }) else {
            throw Problem("This selection overlaps a linked folder. Review the existing pair in Folders.")
        }
    }
}

private struct Selection {
    let mac: FolderIdentity
    let account: DriveLocation
    let destination: String
    let existing: [FolderIdentity]
    let missing: [String]

    init(_ left: String, _ right: String) throws {
        try requireAbsolute(left)
        let location = try DriveLocation(right)
        let top = location.parts[0]
        let managed = ["blood drive", "relay"].contains(folded(top))
        guard !["relay backups", "blood drive backups"].contains(folded(top)),
              !managed || location.parts.count >= 3,
              !location.parts.contains(where: { $0.contains("\n") || $0.contains("\r") }) else {
            throw Problem("Choose a specific destination outside backup and device folders.")
        }
        try noPairOverlap(left, right)
        try checkParts(left, .personal)
        try checkParts(location.parts.joined(separator: "/"), .personal)
        _ = try anchor(left)
        let local = try FolderIdentity(left)
        let drive = try FolderIdentity(location.drive)
        var found = [drive]
        var needed = [String]()
        var path = location.drive
        for part in location.parts {
            path = join(path, part)
            if needed.isEmpty, try metadata(path) != nil {
                found.append(try FolderIdentity(path))
            } else {
                needed.append(path)
            }
        }
        if needed.isEmpty {
            _ = try validatedRoots(left, right, "personal")
        } else {
            guard ["Blood Drive", "Relay"].contains(top), location.parts.count == 3 else {
                throw Problem("Choose an existing folder or a new folder under My Drive/Blood Drive/<Mac>.")
            }
        }
        mac = local
        account = location
        destination = right
        existing = found
        missing = needed
    }

    // A provider may take a moment to learn about a new folder. Leave that
    // empty folder in place and let a fresh preview retry the privacy check.
    static func privacy(_ directory: FolderIdentity) throws {
        try directory.validate()
        let flags = providerFlags(directory.path)
        try directory.validate()
        guard privateDestination(flags) else {
            if providerBad(flags) {
                throw Problem("Drive reports sharing, Trash, exclusion or a conflict. Choose a private folder. No files have been sent.")
            }
            throw Problem("Couldn’t check who can access this folder. No files have been sent. Open Google Drive and check again.")
        }
    }

    func checkPrivacy() throws {
        if existing.count == 1 {
            try Self.privacy(existing[0])
        } else {
            for item in existing.dropFirst() { try Self.privacy(item) }
        }
    }

    func create() throws -> FolderIdentity {
        var base = existing[existing.count - 1]
        for path in missing {
            let fd = try base.openValidated()
            defer { close(fd) }
            guard mkdirat(fd, leaf(path), 0o700) == 0 else {
                if errno == EEXIST { throw Problem("A destination folder appeared. Review the updated preview.") }
                try check(errno, "Create an empty Drive folder")
                throw Problem("Couldn’t create the Drive folder.")
            }
            try base.validate()
            base = try FolderIdentity(path)
            try Self.privacy(base)
        }
        return base
    }
}

private func byteSum(_ values: Int64...) throws -> Int64 {
    var total: Int64 = 0
    for value in values {
        guard value >= 0, total <= Int64.max - value else { throw Problem("The folder is too large to estimate.") }
        total += value
    }
    return total
}

private struct PlanEvidence: Encodable {
    let roots: [FolderIdentity]
    let missing: [String]
    let backups: [String]
    let driveMirror: Bool
    var signatures = [String: Signature]()
    var hashes = [String: String]()
    var rows = [[String]]()
    // Others can already read the folder around it.
    var shared = false

    mutating func record(_ view: Inventory) {
        let side = String(view.side)
        for (name, info) in view.inspectedFolders { signatures[side + "/d/" + name] = info }
        for group in view.rules.values.flatMap({ $0 }) { signatures[side + "/r/" + group.source] = group.signature }
        for item in view.files.values { signatures[side + "/f/" + item.rel] = item.sig }
    }

    func id() throws -> String {
        let stable = JSONEncoder()
        stable.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return digest(try stable.encode(self))
    }
}

private final class FirstPlan {
    let selection: Selection
    let local: Inventory
    let remote: Inventory?
    var evidence: PlanEvidence
    var up: Int = 0, down: Int = 0, same: Int = 0, conflicts: Int = 0, skipped: Int = 0, downloads: Int = 0, unknown: Int = 0
    var upBytes: Int64 = 0, downBytes: Int64 = 0, downloadBytes: Int64 = 0, extraBytes: Int64 = 0
    var needsDownload = false
    var blocked = ""
    var token = ""

    init(_ left: String, _ right: String) throws {
        let scope = try Selection(left, right)
        selection = scope
        let mac = try Inventory(left, 0, .personal, inspecting: true)
        let drive = scope.missing.isEmpty ? try Inventory(right, 1, .personal, inspecting: true) : nil
        local = mac
        remote = drive
        evidence = PlanEvidence(roots: [scope.mac] + scope.existing, missing: scope.missing,
                                backups: inspectionBackups(left, folder: true), driveMirror: mirroredByDrive(left, folder: true))
        do {
            try mac.scan()
            try drive?.scan()
            try compare()
            evidence.record(mac)
            if let drive = drive { evidence.record(drive) }
            try validate()
            if needsDownload {
                blocked = "Make the online-only Drive items available in Finder, then preview again. Nothing was downloaded."
            } else if unknown > 0 {
                blocked = "Some items couldn’t be compared. Resolve them and preview again."
            }
            // Preserve the useful comparison when Google is offline or
            // sharing metadata is incomplete. Never issue a commit token.
            evidence.shared = try joinShared(right)
            try scope.checkPrivacy()
            try checkNestedDestinations()
            try validate()
            if blocked.isEmpty { token = try evidence.id() }
        } catch {
            blocked = error.localizedDescription
        }
    }

    func validate() throws {
        try selection.mac.validate()
        for dir in selection.existing { try dir.validate() }
        try local.checkInspection()
        try remote?.checkInspection()
        let target = selection.existing[selection.existing.count - 1]
        let macFD = try selection.mac.openValidated()
        defer { close(macFD) }
        let driveFD = try target.openValidated()
        defer { close(driveFD) }
        let incoming = try byteSum(downBytes, extraBytes)
        let needed = selection.mac.device == target.device ? try byteSum(incoming, upBytes) : incoming
        try check(rl_space(macFD, needed), "Not enough local space for the planned changes")
        try check(rl_space(driveFD, upBytes), "Not enough space for the Drive folder")
    }

    private func row(_ name: String, _ action: String, _ detail: String) {
        evidence.rows.append([name, action, detail])
    }

    private func download(_ name: String, _ bytes: Int64, drive: Bool) throws {
        downloadBytes = try byteSum(downloadBytes, bytes)
        downloads += 1
        if drive { needsDownload = true }
        row(name, "download", drive ? "Online-only in Drive. Make available before pairing." :
                "Online-only on this Mac. Skipped until downloaded in Finder.")
    }

    // An existing subfolder can have broader sharing than the pair root.
    // Inspect only the distinct, existing targets of proposed writes. The
    // sync worker repeats the checks immediately before publishing bytes.
    private func checkNestedDestinations() throws {
        guard let remote = remote, up > 0 || conflicts > 0 else { return }
        var paths = Set<String>()
        for row in evidence.rows where row[1] == "up" || row[1] == "conflict" {
            if row[1] == "conflict" { paths.insert(join(remote.root, row[0])) }
            var folder = parent(row[0])
            while !folder.isEmpty {
                if remote.inspectedFolders[folder] != nil, !paths.insert(join(remote.root, folder)).inserted { break }
                folder = parent(folder)
            }
        }
        for path in paths.sorted() { try confirmPrivate(path) }
    }

    private func compare() throws {
        if let remote = remote {
            var leftNames = [String: String]()
            for name in local.inspectedFolders.keys { leftNames[folded(name)] = name }
            for name in remote.inspectedFolders.keys.sorted() {
                if let other = leftNames[folded(name)], name != other {
                    unknown += 1
                    row(name, "unknown", "The Mac folder is spelled “" + other + "”. Make the names match before linking.")
                }
            }
        }
        let keys = Set(local.files.keys).union(remote?.files.keys.map { $0 } ?? [])
        var conflictPaths = Set<String>()
        for key in keys.sorted() {
            let a = local.files[key]
            let b = remote?.files[key]
            let name = a?.rel ?? b?.rel ?? key
            if local.ignored(name, key) || remote?.ignored(name, key) == true {
                if let reason = local.matchingRule(name), a == nil { local.hide(name, reason) }
                continue
            }
            if local.directories.contains(key) || remote?.directories.contains(key) == true ||
                (a != nil && b != nil && a?.rel != b?.rel) {
                unknown += 1
                row(name, "unknown", "A file and folder or differently spelled names collide.")
                continue
            }
            if let b = b, b.placeholder {
                try download(name, b.sig.size, drive: true)
                continue
            }
            do {
                let left = try local.item(key, nil, false, true)
                if local.blocked.contains(key) { continue }
                let right = try remote?.item(key, nil, false, true)
                if remote?.blocked.contains(key) == true { continue }
                if let left = left { evidence.hashes["0/" + key] = left.sha }
                if let right = right { evidence.hashes["1/" + key] = right.sha }
                switch try action(left, right, nil) {
                case "up":
                    guard let source = left else { throw Problem("The Mac file changed.") }
                    upBytes = try byteSum(upBytes, source.stat.size)
                    up += 1
                    row(name, "up", "Copy to the Drive folder")
                case "down":
                    guard let source = right else { throw Problem("The Drive file changed.") }
                    downBytes = try byteSum(downBytes, source.stat.size)
                    down += 1
                    row(name, "down", "Copy to this Mac")
                case "same":
                    same += 1
                    row(name, "same", "Contents already match")
                case "conflict":
                    guard let a = left, let b = right else { throw Problem("A conflict changed.") }
                    let alt = conflictName(b)
                    let altKey = folded(alt)
                    guard !keys.contains(altKey), !local.directories.contains(altKey),
                        remote?.directories.contains(altKey) != true, !local.ignored(alt, altKey),
                        remote?.ignored(alt, altKey) != true, conflictPaths.insert(altKey).inserted else {
                        throw Problem("The name for the second copy is occupied or excluded. Rename one version.")
                    }
                    // Preserve Drive's version under a separate name on both
                    // sides and in Recovery before publishing the Mac original.
                    upBytes = try byteSum(upBytes, a.stat.size, b.stat.size)
                    downBytes = try byteSum(downBytes, b.stat.size)
                    extraBytes = try byteSum(extraBytes, b.stat.size)
                    conflicts += 1
                    row(name, "conflict", "Keep both. Drive’s version becomes " + alt)
                default:
                    throw Problem("Couldn’t determine a safe first copy.")
                }
            } catch {
                unknown += 1
                row(name, "unknown", error.localizedDescription)
            }
        }
        var seen = Set<String>()
        for view in [local, remote].compactMap({ $0 }) {
            for path in view.skips.keys.sorted() where seen.insert(folded(path)).inserted {
                if let bytes = view.unavailable[path] {
                    try download(path, bytes, drive: view.side == 1)
                } else {
                    skipped += 1
                    var reason = view.skips[path] ?? "Left out"
                    if let explanation = view.explanations[path] { reason += " · " + explanation }
                    row(path, "skip", reason)
                }
            }
        }
    }

    func report(changed: Bool = false, linked: String = "") -> Object {
        [
            "left": selection.mac.path, "right": selection.destination, "account": selection.account.account,
            "ready": blocked.isEmpty && !token.isEmpty && linked.isEmpty, "blocked": blocked, "token": token,
            "existing": selection.missing.isEmpty, "changed": changed, "activated": !linked.isEmpty, "id": linked,
            "up": up, "down": down, "upBytes": upBytes, "downBytes": downBytes, "same": same,
            "conflicts": conflicts, "removals": 0, "skipped": skipped, "unknown": unknown, "downloads": downloads,
            "downloadBytes": downloadBytes, "rows": evidence.rows, "backups": evidence.backups, "shared": evidence.shared,
            "driveMirror": evidence.driveMirror,
        ]
    }
}

func pairPreview(_ left: String, _ right: String) throws -> Object {
    try FirstPlan(left, right).report()
}

func pairActivate(_ left: String, _ right: String, _ approved: String) throws -> Object {
    guard !approved.isEmpty else { throw Problem("Preview this pair and resolve any warnings first.") }
    let plan = try FirstPlan(left, right)
    guard !plan.token.isEmpty, approved == plan.token else { return plan.report(changed: true) }
    try privateState()
    return try exclusive(state + "/settings.lock") {
        try noPairOverlap(left, right)
        do {
            try plan.validate()
            if let first = plan.selection.missing.first, try metadata(first) != nil {
                return try FirstPlan(left, right).report(changed: true)
            }
            // Only empty setup directories may be created in this command.
            // The ordinary, separately scheduled worker performs any copies.
            let destination = try plan.selection.create()
            try Selection.privacy(destination)
            try plan.validate()
            try destination.validate()
            if !plan.selection.missing.isEmpty {
                var contents = RLListing()
                defer { rl_free(&contents) }
                try check(try fetching { rl_list(right, &contents, destination.inode) }, "Check new Drive folder")
                guard contents.count == 0 else { return try FirstPlan(left, right).report(changed: true) }
            }
            var pair = try makePair(left, right, "personal")
            guard pair.roots == [plan.selection.mac.inode, destination.inode],
                  pair.devices == [plan.selection.mac.device, destination.device] else {
                return try FirstPlan(left, right).report(changed: true)
            }
            pair.removalPolicy = "review"
            if plan.evidence.shared {
                pair.allowShared = true
                pair.sharedParent = true
            }
            try savePair(pair)
            return plan.report(linked: pair.id)
        } catch {
            let revised = try FirstPlan(left, right)
            if revised.token == plan.token || revised.blocked.isEmpty {
                revised.blocked = error.localizedDescription
                revised.token = ""
            }
            return revised.report(changed: true)
        }
    }
}
