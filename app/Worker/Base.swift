import CryptoKit
import Darwin
import Foundation

struct Problem: LocalizedError {
    let text: String
    init(_ message: String) { text = message }
    var errorDescription: String? { text }
}
typealias Object = [String: Any]
let fm = FileManager.default
let home = ProcessInfo.processInfo.environment["HOME"] ?? fm.homeDirectoryForCurrentUser.path
let state = home + "/Library/Application Support/RelayBackups"
let cloud = home + "/Library/CloudStorage"
let standard = ["Desktop", "Documents", "Downloads", "Music", "Pictures", "Movies"]
let encoder = JSONEncoder()
let decoder = JSONDecoder()
let token = { UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "") }
func under(_ path: String, _ parent: String) -> Bool { path == parent || path.hasPrefix(parent + "/") }
func overlap(_ a: String, _ b: String) -> Bool { under(a, b) || under(b, a) }
func leaf(_ path: String) -> String { String(path.split(separator: "/").last ?? "") }
func parent(_ path: String) -> String {
    guard let i = path.lastIndex(of: "/") else { return "" }
    return i == path.startIndex ? "/" : String(path[..<i])
}
func join(_ a: String, _ b: String) -> String { a.isEmpty ? b : a + "/" + b }
func validRelative(_ path: String) -> Bool {
    !path.isEmpty && !path.hasPrefix("/") && !path.contains("\0")
        && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && $0 != "." && $0 != ".."
        }
}
func requireAbsolute(_ path: String) throws {
    guard path.hasPrefix("/"), validRelative(String(path.dropFirst())) else {
        throw Problem("Choose an absolute folder without links or relative components.")
    }
}
func folded(_ value: String) -> String {
    if value.utf8.allSatisfy({ $0 < 128 }) { return value.lowercased() }
    return value.precomposedStringWithCanonicalMapping.folding(
        options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
}
func stamp(_ format: String, utc: Bool = false) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    if utc { f.timeZone = TimeZone(secondsFromGMT: 0) }
    f.dateFormat = format
    return f.string(from: Date())
}
func hex<S: Sequence>(_ data: S) -> String where S.Element == UInt8 {
    let table = Array("0123456789abcdef".utf8)
    var bytes = [UInt8]()
    bytes.reserveCapacity(64)
    for x in data {
        bytes.append(table[Int(x >> 4)])
        bytes.append(table[Int(x & 15)])
    }
    return String(decoding: bytes, as: UTF8.self)
}
func digest(_ data: Data) -> String { hex(SHA256.hash(data: data)) }
func check(_ rc: Int32, _ context: String) throws {
    if rc != 0 { throw Problem(context + " — " + String(cString: strerror(rc))) }
}
func core(_ result: UInt32) throws -> UInt32 {
    guard result != 0 else {
        throw Problem("The sync engine rejected an invalid operation. No further changes were made.")
    }
    return result
}
func event(_ kind: String, _ values: Object = [:]) {
    var obj = values
    obj["kind"] = kind
    guard var data = try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes]) else {
        return
    }
    data.append(10)
    FileHandle.standardOutput.write(data)
}
func jsonValue<T: Encodable>(_ value: T) throws -> Any { try JSONSerialization.jsonObject(with: encoder.encode(value)) }

struct Signature: Codable, Equatable {
    let size, mtime, ctime: Int64
    let inode: UInt64
    init(_ info: RLInfo) {
        size = info.size
        mtime = info.mt
        ctime = info.ct
        inode = info.ino
    }
    init(from decoder: Decoder) throws {
        var a = try decoder.unkeyedContainer()
        size = try a.decode(Int64.self)
        mtime = try a.decode(Int64.self)
        ctime = try a.decode(Int64.self)
        inode = try a.decode(UInt64.self)
        guard size >= 0, a.isAtEnd else { throw Problem("Invalid file signature.") }
    }
    func encode(to encoder: Encoder) throws {
        var a = encoder.unkeyedContainer()
        try a.encode(size)
        try a.encode(mtime)
        try a.encode(ctime)
        try a.encode(inode)
    }
    func samePlaceholder(as b: Signature) -> Bool { size == b.size && mtime == b.mtime && inode == b.inode }
}
extension RLInfo {
    var dataless: Bool { flags & 0x4000_0000 != 0 }
    var sig: Signature { Signature(self) }
}
func metadata(_ path: String) throws -> RLInfo? {
    var v = RLInfo()
    let rc = rl_stat(path, &v)
    if rc == ENOENT { return nil }
    try check(rc, "Check " + leaf(path))
    return v
}
func infoFD(_ fd: Int32) throws -> RLInfo {
    var v = RLInfo()
    try check(rl_fstat(fd, &v), "Check open file")
    return v
}
func regular(_ path: String) throws -> Signature {
    guard let v = try metadata(path), v.kind == 1 else { throw Problem("Expected a regular file at " + leaf(path)) }
    return v.sig
}
func identity(_ path: String) throws -> UInt64 {
    try requireAbsolute(path)
    guard let v = try metadata(path), v.kind == 2 else {
        throw Problem("Folder missing or replaced by a link. Reconnect " + leaf(path))
    }
    return v.ino
}
func openRead(_ path: String) throws -> Int32 {
    let fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
    if fd < 0 { throw Problem("Cannot read " + leaf(path) + " — " + String(cString: strerror(errno))) }
    do {
        guard try infoFD(fd).kind == 1 else { throw Problem("Expected a regular file.") }
        return fd
    } catch {
        close(fd)
        throw error
    }
}
func openFolder(_ path: String) throws -> Int32 {
    let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
    guard fd >= 0 else { throw Problem("Cannot open folder " + leaf(path) + " — " + String(cString: strerror(errno))) }
    return fd
}
func makeFolder(_ path: String) throws {
    try requireAbsolute(path)
    if let v = try metadata(path) {
        if v.kind != 2 { throw Problem("A path component is no longer a directory.") }
        return
    }
    let base = parent(path)
    if base != "/" { try makeFolder(base) }
    let handle = try openFolder(base)
    defer { close(handle) }
    if mkdirat(handle, leaf(path), 0o700) != 0 && errno != EEXIST { try check(errno, "Create folder " + leaf(path)) }
    _ = try identity(path)
}
func privateState() throws {
    try requireAbsolute(home)
    try makeFolder(state)
    let fd = try openFolder(state)
    defer { close(fd) }
    var st = stat()
    guard fstat(fd, &st) == 0, st.st_uid == getuid(), fchmod(fd, 0o700) == 0 else {
        throw Problem("Check access to the private Blood Drive settings folder.")
    }
}
func exclusive<T>(_ path: String, waiting: Bool = false, _ work: () throws -> T) throws -> T {
    let file = open(path, O_WRONLY | O_CREAT | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK, 0o600)
    guard file >= 0 else { throw Problem("Could not open the job lock.") }
    defer { close(file) }
    guard try infoFD(file).kind == 1, flock(file, waiting ? LOCK_EX : LOCK_EX | LOCK_NB) == 0 else {
        throw Problem("Another operation is running. Try again shortly.")
    }
    return try work()
}
func safeRead(_ path: String, limit: Int64 = 512 * 1024 * 1024) throws -> Data {
    if try metadata(path)?.dataless == true { throw Problem("Unavailable settings file " + leaf(path)) }
    let fd = try openRead(path)
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    let v = try infoFD(fd)
    guard v.size <= limit, !v.dataless else { throw Problem("Unavailable or oversized settings file " + leaf(path)) }
    let data = try handle.readToEnd() ?? Data()
    guard try infoFD(fd).sig == v.sig, data.count == v.size else {
        throw Problem("File changed while reading " + leaf(path))
    }
    return data
}
func load<T: Decodable>(_ path: String, _ empty: @autoclosure () -> T) throws -> T {
    if try metadata(path) == nil { return empty() }
    do { return try decoder.decode(T.self, from: safeRead(path)) } catch {
        throw Problem("Could not read " + leaf(path) + ". Stored data was left in place. " + error.localizedDescription)
    }
}
func saveData(_ data: Data, _ path: String) throws {
    let dir = parent(path)
    try makeFolder(dir)
    let d = try openFolder(dir)
    defer { close(d) }
    let temp = ".relay-" + token() + ".tmp"
    let fd = openat(d, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw Problem("Cannot stage settings.") }
    defer {
        close(fd)
        unlinkat(d, temp, 0)
    }
    try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: data)
    if fsync(fd) != 0 { throw Problem("Could not flush " + leaf(path)) }
    if renameat(d, temp, d, leaf(path)) != 0 { try check(errno, "Publish " + leaf(path)) }
    if fsync(d) != 0 { try check(errno, "Save " + leaf(path)) }
}
func save<T: Encodable>(_ value: T, _ path: String) throws { try saveData(encoder.encode(value), path) }
func saveObject(_ value: Object, _ path: String) throws {
    try saveData(JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes]), path)
}
func object(_ path: String) throws -> Object {
    guard try metadata(path) != nil else { return [:] }
    guard let obj = try JSONSerialization.jsonObject(with: safeRead(path)) as? Object else {
        throw Problem("Invalid state file " + leaf(path))
    }
    return obj
}
