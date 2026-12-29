import Darwin
import Foundation

struct Pair: Codable {
    var id: String
    var left: String
    var right: String
    var roots: [UInt64]
    var profile: String
    var enabled: Bool
    var paused: Bool
    var created: Double
    var removalPolicy: String? = nil
    // Older workers must not resume a held item just because its batch got smaller.
    // Keep the active settings in the same atomic record as their disabled legacy view.
    var protectedEnabled: Bool? = nil
    var protectedPaused: Bool? = nil
    var devices: [Int32]? = nil
    // Set only after an explicit choice. Older workers ignore these fields and
    // keep refusing shared destinations. `sharedParent` covers the folder that
    // holds all synced folders, for an agent that may read everything.
    var allowShared: Bool? = nil
    var sharedParent: Bool? = nil
    var policy: String { removalPolicy ?? "timed" }
    var guarded: Bool { protectedEnabled != nil }

    var dir: String { state + "/Pairs/" + id }
    var sources: [String] { [left, right] }
    var kind: Profile { profile == "project" ? .project : .personal }
    func validateRoots() throws {
        guard try [identity(left), identity(right)] == roots else {
            throw Problem("A sync folder moved or was replaced. Reconnect the original location.")
        }
        if let devices = devices, try sources.compactMap({ try metadata($0)?.dev }) != devices {
            throw Problem("A volume changed. Reconnect the original sync folder.")
        }
    }
}
func validID(_ tag: String) -> Bool {
    tag.utf8.count == 20 && tag.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
}
func readPair(_ tag: String) throws -> Pair {
    guard validID(tag) else { throw Problem("Invalid pair identifier.") }
    var p = try decoder.decode(Pair.self, from: safeRead(state + "/Pairs/" + tag + "/pair.json"))
    guard p.id == tag, p.roots.count == 2, ["personal", "project"].contains(p.profile),
        ["timed", "review"].contains(p.policy), p.devices == nil || p.devices?.count == 2 else {
        throw Problem("Invalid pair settings.")
    }
    if p.protectedEnabled != nil || p.protectedPaused != nil || p.policy == "review" {
        guard !p.enabled, p.paused, let enabled = p.protectedEnabled, let paused = p.protectedPaused else {
            throw Problem("The removal safety settings are incomplete. Leave this pair paused.")
        }
        p.enabled = enabled
        p.paused = paused
    }
    return p
}

func savePair(_ pair: Pair, protect: Bool? = nil) throws {
    var p = pair
    if p.policy == "review" || (protect ?? p.guarded) {
        p.protectedEnabled = p.enabled
        p.protectedPaused = p.paused
        p.paused = true
        p.enabled = false
    } else {
        p.protectedEnabled = nil
        p.protectedPaused = nil
    }
    try save(p, p.dir + "/pair.json")
}
func pairs(includeDisabled: Bool = false) throws -> [Pair] {
    let dir = state + "/Pairs"
    if try metadata(dir) == nil { return [] }
    _ = try identity(dir)
    var list = [Pair]()
    for name in try fm.contentsOfDirectory(atPath: dir).sorted() where validID(name) {
        if try metadata(dir + "/" + name + "/pair.json") == nil { continue }
        let p = try readPair(name)
        if p.enabled || includeDisabled { list.append(p) }
    }
    return list
}
func anchor(_ path: String) throws -> UInt64 {
    try requireAbsolute(path)
    let normalized = folded(path)
    guard !under(folded(home), normalized), normalized != folded(home + "/Library") else {
        throw Problem("Choose a specific user folder.")
    }
    for protected in [
        state, home + "/Library/Keychains", home + "/.ssh", home + "/.config", home + "/Applications", "/Applications",
        "/System", "/private/etc",
    ] {
        if overlap(normalized, folded(protected)) { throw Problem("System folders and app settings cannot be synced.") }
    }
    return try identity(path)
}
func checkParts(_ path: String, _ profile: Profile) throws {
    for part in path.split(separator: "/") {
        var key = folded(String(part))
        let pass = key.withUTF8 { relay_root_name($0.baseAddress, $0.count, profile.rawValue) }
        guard pass == 1, profile == .backup || !matches(privateName, key) else {
            throw Problem("This folder is protected or excluded.")
        }
    }
}
func validatedRoots(_ l: String, _ r: String, _ profile: String) throws -> [UInt64] {
    guard profile == "personal" || profile == "project", !overlap(folded(l), folded(r)) else {
        throw Problem("Choose two separate folders.")
    }
    guard !under(folded(l), folded(home + "/Library")) else { throw Problem("Choose a local folder outside Library.") }
    try checkParts(l, .personal)
    if under(folded(r), folded(cloud)) {
        let location = try DriveLocation(r)
        guard let top = location.parts.first, !["blood drive backups", "relay backups"].contains(folded(top)) else {
            throw Problem("Choose a My Drive location outside the direct backup folders.")
        }
    }
    guard !standard.contains(where: { folded(r) == folded(home + "/" + $0) }) else {
        throw Problem("Choose a dedicated second folder.")
    }
    let roots = try [anchor(l), anchor(r)]
    if roots[0] == roots[1], try metadata(l)?.dev == metadata(r)?.dev {
        throw Problem("Both sides point to the same directory.")
    }
    return roots
}
func makePair(_ l: String, _ r: String, _ profile: String = "personal") throws -> Pair {
    let roots = try validatedRoots(l, r, profile)
    let devices = try [l, r].compactMap { try metadata($0)?.dev }
    guard devices.count == 2 else { throw Problem("A folder disappeared during setup.") }
    return Pair(
        id: String(token().prefix(20)), left: l, right: r, roots: roots, profile: profile, enabled: true, paused: false,
        created: Date().timeIntervalSince1970, devices: devices)
}
func linkPair(_ l: String, _ r: String, _ profile: String = "personal", removalPolicy: String? = nil) throws -> Pair {
    var p = try makePair(l, r, profile)
    p.removalPolicy = removalPolicy ?? (under(r, cloud) ? "review" : "timed")
    guard ["review", "timed"].contains(p.policy) else { throw Problem("Invalid removal policy.") }
    return try exclusive(state + "/settings.lock") {
        for other in try pairs() {
            if other.left == l && other.right == r { return other }
            if other.sources.contains(where: { overlap(folded(l), folded($0)) || overlap(folded(r), folded($0)) }) {
                throw Problem("This selection overlaps a linked folder.")
            }
        }
        if let library = libraryFolder(), overlap(folded(r), folded(library)) || overlap(folded(l), folded(library)) {
            throw Problem("Blood Drive keeps your photo library in that folder. Choose another one.")
        }
        if try joinShared(r) {
            p.allowShared = true
            p.sharedParent = true
        }
        try checkPublication(r, "")
        try p.validateRoots()
        try savePair(p)
        return p
    }
}
func setup(_ drive: String, _ device: String, _ folders: [String]) throws -> [Pair] {
    guard parent(parent(drive)) == cloud, leaf(parent(drive)).hasPrefix("GoogleDrive-"), leaf(drive) == "My Drive"
    else { throw Problem("Select My Drive in a signed-in Google Drive account.") }
    guard !folders.isEmpty, Set(folders).count == folders.count, folders.allSatisfy({ standard.contains($0) }) else {
        throw Problem("Select at least one standard Mac folder.")
    }
    _ = try identity(drive)
    let clean = device.replacingOccurrences(of: #"[^\w .()_-]"#, with: " ", options: .regularExpression)
        .trimmingCharacters(in: CharacterSet(charactersIn: " ."))
    let name = clean.isEmpty ? "My Mac" : String(clean.prefix(64))
    let top = drive + "/Relay"
    if try metadata(top) == nil { try confirmPrivate(drive) }
    try makeFolder(top)
    try confirmPrivate(top)
    let current = try pairs()
    let roots = folders.map { home + "/" + $0 }.filter { p in !current.contains(where: { $0.left == p }) }
    if roots.isEmpty { return current }
    for p in roots {
        _ = try anchor(p)
        close(try openFolder(p))
    }
    var group = top + "/" + name
    var i = 2
    while try metadata(group) != nil {
        group = top + "/" + name + " " + String(i)
        i += 1
        if i > 1002 { throw Problem("Choose a different device name.") }
    }
    if mkdir(group, 0o700) != 0 { try check(errno, "Create a new device folder") }
    _ = try identity(group)
    try confirmPrivate(group)
    for p in roots {
        let dir = join(group, leaf(p))
        if mkdir(dir, 0o700) != 0 { try check(errno, "Create paired folder") }
        _ = try linkPair(p, dir, removalPolicy: "review")
    }
    return try pairs()
}
