import Foundation

/// Original filename and text checks, run by the platform regex engine.
func matches(_ re: NSRegularExpression, _ text: String) -> Bool {
    re.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) != nil
}
/// Keep the first literal of each branch in one place. The scanner uses
/// those same literals to reject impossible matches before calling ICU.
/// Word boundaries, optional separators and Unicode remain ICU decisions.
private enum PrivateNames {
    typealias Branch = (literal: String, suffix: String)
    static let anywhere: [Branch] = [
        ("password", ""), ("passphrase", ""), ("passkey", ""),
        ("browser", #"[ _-]?(?:migration|profile|backup)"#), ("credential", #"s?[._-]"#),
        ("1password", ""), ("lastpass", ""), ("bitwarden", ""), ("authy", ""), ("google.conf", ""),
        (".1pux", "$"), (".1pif", "$"), (".opvault", "$"), (".asc", "$"), (".jwk", "$"), (".ovpn", "$"),
    ]
    static let words: [Branch] = [
        ("backup", #"[ _-]?codes?"#), ("recovery", #"[ _-]?(?:codes?|key|phrase)"#),
        ("security", #"[ _-]?codes?"#), ("authenticator", ""), ("auth", #"[ _-]?tokens?"#),
        ("private", #"[ _-]?keys?"#), ("api", #"[ _-]?keys?"#), ("access", #"[ _-]?tokens?"#),
        ("seed", #"[ _-]?phrase"#), ("login data", ""), ("cookie", "s?"), ("credential", "s?"),
        ("2fa", ""), ("mfa", ""), ("secret", #"[ _-]?keys?"#), ("keychain", "s?"),
    ]
    static func pattern(_ branches: [Branch]) -> String {
        branches.map {
            NSRegularExpression.escapedPattern(for: $0.literal) + "(?:" + $0.suffix + ")"
        }.joined(separator: "|")
    }
    static let starts: [UInt32]? = {
        // Match a possible three-byte prefix. Low-bit collisions are fine
        // because every candidate is still checked against the complete regex.
        var table = [UInt32](repeating: 0, count: 1024)
        for entry in anywhere + words {
            let bytes = Array(entry.literal.utf8)
            guard bytes.count >= 3, bytes.allSatisfy({ $0 < 128 }) else { return nil }
            let key = Int(bytes[0] & 31) * 32 + Int(bytes[1] & 31)
            table[key] |= UInt32(1) << (bytes[2] & 31)
        }
        return table
    }()
    static func possible(_ name: String) -> Bool {
        guard let table = starts else { return true }
        var key = 0
        for byte in name.utf8 {
            if byte >= 128 || table[key] & (UInt32(1) << (byte & 31)) != 0 { return true }
            key = (key & 31) * 32 + Int(byte & 31)
        }
        return false
    }
}
let privateName = try! NSRegularExpression(
    pattern: PrivateNames.pattern(PrivateNames.anywhere) + #"|\b(?:"# + PrivateNames.pattern(PrivateNames.words) + #")\b"#,
    options: .caseInsensitive)
func isPrivateName(_ name: String) -> Bool {
    PrivateNames.possible(name) && matches(privateName, name)
}
/// A short text file named for a key ("personal_key.txt") usually holds one.
/// Limit this to plain text formats, and let ordinary phrases such as
/// "answer key" and Keynote's .key extension through. Contents still pass the credential scan.
/// Each number needs its own separator, so a long run of digits is read only once.
private let keyNote = try! NSRegularExpression(
    pattern: #"^(?:.*?(?<![\p{L}\p{N}])([\p{L}\p{N}]++)[ _-]+)?keys?\d*+(?:[ ._-]+\(?\d++\)?|\(\d++\)|[ ._-]+copy)*(?:\.(?:txt|text|md|rtf|json|ya?ml|ini|cfg|conf|csv|env))?$"#,
    options: .caseInsensitive)
private let ordinaryKeys: Set<String> = [
    "answer", "answers", "solution", "solutions", "marking", "grading", "scoring", "quiz", "exam", "worksheet", "homework",
    "map", "legend", "color", "colour", "symbol", "chart", "piano", "music", "musical", "song", "chord", "minor", "major",
    "low", "high", "turn", "turning", "primary", "foreign", "sort", "hot", "shortcut", "keyboard", "arrow", "house", "car",
    "florida", "dichotomous", "the", "off", "on",
]
func isKeyNote(_ name: String) -> Bool {
    guard name.range(of: "key", options: .caseInsensitive) != nil,
        let m = keyNote.firstMatch(in: name, range: NSRange(location: 0, length: name.utf16.count)) else { return false }
    guard let word = Range(m.range(at: 1), in: name) else { return true }
    return !ordinaryKeys.contains(name[word].lowercased())
}
let credential = try! NSRegularExpression(
    pattern:
        #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----|\bAKIA[A-Z0-9]{16}\b|\b(?:gh[pousr]_[a-zA-Z0-9]{32,}|github_pat_[a-zA-Z0-9_]{30,}|xox[bpars]-[a-zA-Z0-9-]{18,}|sk-(?:proj-)?[a-zA-Z0-9_-]{32,})\b|(?:client_secret|access_token|refresh_token|api_key|private_key|password)["\x27]?\s*[:=]\s*["\x27]?[^\s<]{10,}"#,
    options: .caseInsensitive)
let developerZip = try! NSRegularExpression(
    pattern:
        #"(?:developer|node_modules|\.git\b|github|source[ _-]?code|[ _-]repo|python-standalone|relay(?:[- _]mac)?(?: \(\d+\))?\.zip$)"#,
    options: .caseInsensitive)

struct IgnoreRule {
    let regex: NSRegularExpression
    let ignore: Bool
    let label: String
    let pattern: String
    init?(_ line: String, _ label: String) throws {
        var chars = Array(line)
        while chars.last == " " && (chars.count < 2 || chars[chars.count - 2] != "\\") { chars.removeLast() }
        if chars.isEmpty || chars.first == "#" { return nil }
        ignore = chars.first != "!"
        if !ignore { chars.removeFirst() }
        let directory = chars.last == "/"
        if directory { chars.removeLast() }
        let anchored = chars.contains("/")
        if chars.first == "/" { chars.removeFirst() }
        if chars.isEmpty { return nil }
        var re = anchored ? "^" : "(?:^|/)"
        var i = 0
        while i < chars.count {
            let c = chars[i]
            switch c {
            case "\\":
                i += 1
                guard i < chars.count else { throw Problem("Incomplete escape in " + label) }
                re += NSRegularExpression.escapedPattern(for: String(chars[i]))
            case "*":
                if i + 1 < chars.count && chars[i + 1] == "*" && (i == 0 || chars[i - 1] == "/")
                    && (i + 2 == chars.count || chars[i + 2] == "/")
                {
                    i += 1
                    if i + 1 < chars.count {
                        re += "(?:[^/]+/)*"
                        i += 1
                    } else {
                        re += ".*"
                    }
                } else {
                    while i + 1 < chars.count && chars[i + 1] == "*" { i += 1 }
                    re += "[^/]*"
                }
            case "?": re += "[^/]"
            case "[":
                var j = i + 1
                if j < chars.count && chars[j] == "!" { j += 1 }
                if j < chars.count && chars[j] == "]" { j += 1 }
                while j < chars.count && chars[j] != "]" { j += 1 }
                if j == chars.count {
                    re += "\\["
                } else {
                    var group = String(chars[(i + 1)..<j])
                    if group.hasPrefix("!") {
                        group = "^" + group.dropFirst()
                    } else if group.hasPrefix("^") {
                        group = "\\" + group
                    }
                    re += "(?!/)[" + group + "]"
                    i = j
                }
            default: re += NSRegularExpression.escapedPattern(for: String(c))
            }
            i += 1
        }
        re += directory ? "/" : "(?:/|$)"
        self.label = label
        self.pattern = line
        do { regex = try NSRegularExpression(pattern: re) } catch {
            throw Problem("Cannot safely interpret an ignore pattern in " + label)
        }
    }
}

struct RuleGroup {
    let prefix: String
    let rules: [IgnoreRule]
    let source: String
    let signature: Signature
    init(_ dir: String, _ label: String, _ relative: String) throws {
        let path = join(dir, label)
        guard let info = try metadata(path), info.kind == 1, !info.dataless else {
            throw Problem("A local ignore file is unavailable. Download it in Finder before checking this folder.")
        }
        let data = try safeRead(path, limit: 1_048_576)
        guard try regular(path) == info.sig else { throw Problem("Ignore rules changed during comparison.") }
        source = join(relative, label)
        signature = info.sig
        guard var raw = String(data: data, encoding: .utf8) else { throw Problem("Use UTF-8 in " + label) }
        if raw.first == "\u{feff}" { raw.removeFirst() }
        prefix = relative
        rules = try raw.split(whereSeparator: { $0.isNewline }).compactMap { try IgnoreRule(String($0), label) }
    }
    @discardableResult func apply(_ rel: String, to result: inout String?) -> IgnoreRule? {
        // Remove the matched number of directory components even on case-folding volumes.
        var part = rel[...]
        if !prefix.isEmpty {
            for _ in prefix.split(separator: "/") {
                guard let end = part.firstIndex(of: "/") else { return nil }
                part = part[part.index(after: end)...]
            }
        }
        let name = String(part)
        var match: IgnoreRule?
        for rule in rules where matches(rule.regex, name) {
            result = rule.ignore ? rule.label : nil
            match = rule
        }
        return match
    }
}

/// Keep only a small overlap when checking chunk boundaries. Most files have no trigger word.
/// Pictures of passwords rarely look like source code. A password app shows a
/// label, then the value beside or below it. This may leave out a harmless
/// picture, which is the better mistake.
private let secretLabel = try! NSRegularExpression(
    pattern: #"(?<![\p{L}\p{N}])(pass ?words?|pass ?codes?|pass ?phrases?|pwd|passwort|kennwort|mot de passe|contraseña|senha|wi-?fi key|network key|(?:access|api|secret|private|recovery|security|encryption|licen[sc]e) (?:key|token)|(?:auth|bearer) token|pin(?: ?code| number)?|cvv2?|cvc2?|(?:security|verification|recovery|backup|one[- ]time|login) codes?|(?:recovery|seed|secret|backup) phrase)(?![\p{L}\p{N}])"#,
    options: .caseInsensitive)
private let accountName = try! NSRegularExpression(pattern: #"^@[\w.]+$"#)
private let harmlessWord = try! NSRegularExpression(
    pattern: #"^(?:[^@\s/]+@[a-z0-9-]+(?:\.[a-z0-9-]+)*\.[a-z]{2,}|(?:https?:|www\.).*|[a-z0-9-]+(?:\.[a-z0-9-]+)*\.[a-z]{2,}/.*|~?/[\w.-]+/.*|\d{1,4}/\d{1,2}/\d{1,4}|\p{L}+(?:/\p{L}+)+)$"#, options: .caseInsensitive)
func showsPassword(_ lines: [String]) -> Bool {
    if hasCredential(Data(lines.joined(separator: " ").utf8)) || lines.contains(where: { hasCredential(Data($0.utf8)) }) { return true }
    func words(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?()[]{}\"'“”‘’=•*…")) }.filter { !$0.isEmpty }
    }
    /// Letters mixed with digits or signs, or a long number. Not a date, an address or a plain word.
    func looksSecret(_ word: String) -> Bool {
        // Passwords contain "@" and "/" too, so only whole addresses, links, paths and dates are left alone.
        guard word.count >= 6, word.count <= 200, !matches(harmlessWord, word) else { return false }
        let digits = word.filter(\.isNumber).count, letters = word.filter(\.isLetter).count
        if letters == 0 { return digits == word.count }
        if digits > 0 { return true }
        let signs = word.filter { "!@#$%&*+?^_~|<>=".contains($0) }.count
        return signs > 0
    }
    for (i, line) in lines.enumerated() {
        for match in secretLabel.matches(in: line, range: NSRange(line.startIndex..., in: line)) {
            guard let at = Range(match.range(at: 1), in: line) else { continue }
            let label = line[at].lowercased()
            // The words of a phrase are ordinary, so the label has to do.
            if label.hasSuffix("phrase") && !label.hasPrefix("pass") || label.hasPrefix("recovery") || label.hasPrefix("backup") { return true }
            let near = words(String(line[at.upperBound...])) + lines[(i + 1)..<min(i + 3, lines.count)].flatMap(words)
            let short = label.hasPrefix("pin") || label.hasPrefix("cv") || label.contains("code")
            // "Pin" is also a button beside a post, a comment or a place, and those show names.
            if near.prefix(12).contains(where: { !(label.hasPrefix("pin") && matches(accountName, $0)) && looksSecret($0) || short && $0.count >= 3 && $0.count <= 10 && $0.allSatisfy(\.isNumber) }) { return true }
        }
    }
    return false
}
func hasCredential(_ data: Data) -> Bool {
    let status = data.withUnsafeBytes { relay_trigger($0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
    if status == 1 { return false }
    if status != 2 { return true }
    return matches(credential, String(decoding: data, as: UTF8.self))
}
func archiveIssue(_ path: String, _ expected: Signature) throws -> String? {
    let keynote = path.lowercased().hasSuffix(".key")
    let fd = try openRead(path)
    defer { close(fd) }
    let opened = try infoFD(fd)
    guard !opened.dataless, opened.sig == expected else { throw Problem("Archive changed or became unavailable.") }
    guard let reader = archive_read_new() else { throw Problem("Could not open the archive reader.") }
    defer { archive_read_free(reader) }
    guard archive_read_support_format_zip_seekable(reader) == 0, archive_read_open_fd(reader, fd, 65536) == 0 else {
        return "Unreadable archive"
    }
    var valid = false
    var seen = 0
    while true {
        var item: OpaquePointer?
        let rc = archive_read_next_header(reader, &item)
        if rc == 1 { break }
        guard rc == 0, let item = item, let ptr = archive_entry_pathname(item),
            let name = String(validatingCString: ptr), seen < 200000
        else { return "Unreadable archive" }
        seen += 1
        if keynote {
            if name.hasPrefix("Index/") || name.hasPrefix("Metadata/") || name.hasPrefix("index.apxl") { valid = true }
        }
        // A folder called "Keys" is ordinary. Only a file can be a key note.
        let file = !name.hasSuffix("/") && !name.hasSuffix("\\")
        let parts = name.split(whereSeparator: { $0 == "/" || $0 == "\\" })
        for (at, raw) in parts.enumerated() {
            var n = folded(String(raw))
            if matches(privateName, n) || (file && at == parts.count - 1 && isKeyNote(n)) { return "Protected archive" }
            let result = n.withUTF8 { relay_archive_name($0.baseAddress, $0.count) }
            if result != 1 { return result == 3 ? "Developer archive" : "Developer or protected archive" }
        }
    }
    return keynote && !valid ? "Key material" : nil
}
