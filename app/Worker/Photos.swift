import CryptoKit
import Darwin
import Foundation

// Google Photos access for the agent workspace. Existing photos arrive only
// through Google's own picker. Uploads need a separate permission and a choice.
private let clientFile = workspaceState + "/google-client.json"
private let tokenFile = workspaceState + "/google-token.json"
private let sessionFile = workspaceState + "/google-session.json"
private let pickScope = "https://www.googleapis.com/auth/photospicker.mediaitems.readonly"
private let sendScope = "https://www.googleapis.com/auth/photoslibrary.appendonly"

private struct GoogleClient: Codable { var id, secret: String }
private struct GoogleToken: Codable {
    var refresh, access: String
    var expires: Double
    var scopes: [String]
}
private struct ClientDownload: Decodable {
    struct Installed: Decodable { var client_id: String; var client_secret: String? }
    var installed: Installed?
}
private struct TokenReply: Decodable {
    var access_token: String
    var expires_in: Double
    var refresh_token, scope: String?
}
private struct PickSession: Decodable {
    struct Polling: Decodable { var pollInterval, timeoutIn: String? }
    var id: String
    var pickerUri: String?
    var pollingConfig: Polling?
    var mediaItemsSet: Bool?
}
private struct Picked: Decodable {
    struct File: Decodable {
        struct Facts: Decodable {
            struct Video: Decodable { var processingStatus: String? }
            var videoMetadata: Video?
        }
        var baseUrl: String
        var mimeType, filename: String?
        var mediaFileMetadata: Facts?
    }
    var id: String
    var createTime, type: String?
    var mediaFile: File
}
private struct PickedPage: Decodable { var mediaItems: [Picked]?; var nextPageToken: String? }

/// Photos already chosen in Google's picker, and the agent request they are for.
struct UnfinishedImport: Codable { var id: String; var request: String? }
func unfinishedImport() throws -> UnfinishedImport? {
    if try metadata(sessionFile) != nil { return try decoder.decode(UnfinishedImport.self, from: safeRead(sessionFile)) }
    // Version 0.5.0 kept it with the settings.
    return try workspaceConfig().session.map { UnfinishedImport(id: $0) }
}
func googleReady() throws -> Bool { try metadata(clientFile) != nil }
func googleConnected() throws -> Bool { try metadata(tokenFile) != nil }
func googleCanSend() throws -> Bool {
    try googleConnected() && decoder.decode(GoogleToken.self, from: safeRead(tokenFile)).scopes.contains(sendScope)
}

private enum Service: String { case accounts, oauth, picker, library }
private func endpoint(_ service: Service, _ path: String) -> URL {
    #if TESTING
    // A test build must never reach Google, even when the stub is missing.
    let base = ProcessInfo.processInfo.environment["BLOOD_DRIVE_TEST_GOOGLE"] ?? "http://127.0.0.1:9"
    return URL(string: base + "/" + service.rawValue + path)!
    #else
    let hosts: [Service: String] = [
        .accounts: "https://accounts.google.com", .oauth: "https://oauth2.googleapis.com",
        .picker: "https://photospicker.googleapis.com", .library: "https://photoslibrary.googleapis.com",
    ]
    return URL(string: hosts[service]! + path)!
    #endif
}
/// The bearer token goes only to Google's media host, including after redirects.
private func mediaHost(_ url: URL?) -> Bool {
    #if TESTING
    return url?.host == "127.0.0.1"
    #else
    guard let url = url, url.scheme == "https", let host = url.host?.lowercased() else { return false }
    return host.hasSuffix(".googleusercontent.com")
    #endif
}
private final class Redirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(mediaHost(task.originalRequest?.url) && mediaHost(request.url) ? request : nil)
    }
}
private let web: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 60
    config.timeoutIntervalForResource = 6 * 3600
    config.httpMaximumConnectionsPerHost = 1
    config.urlCache = nil
    return URLSession(configuration: config, delegate: Redirects(), delegateQueue: nil)
}()

private struct HTTPProblem: LocalizedError {
    let code: Int
    var errorDescription: String? {
        switch code {
        case 401: return "Google sign-in expired. Try again to sign in."
        case 403: return "Google Photos denied this request. Check that the Photos APIs are enabled for your Google project."
        case 404: return "This Google Photos selection has expired. Choose the photos again."
        case 429: return "Google Photos is limiting requests. Try again later."
        default: return "Google Photos returned an error (\(code)). Try again later."
        }
    }
}
/// Retry only throttling and server faults, with a bounded wait.
private func attempt<T>(_ work: () throws -> (T, HTTPURLResponse)) throws -> T {
    var wait = 1.0
    for round in 0..<4 {
        let (value, reply) = try work()
        if (200..<300).contains(reply.statusCode) { return value }
        guard reply.statusCode == 429 || reply.statusCode >= 500, round < 3 else { throw HTTPProblem(code: reply.statusCode) }
        let asked = reply.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? wait
        #if TESTING
        Thread.sleep(forTimeInterval: 0.02)
        #else
        Thread.sleep(forTimeInterval: min(60, max(wait, asked)))
        #endif
        wait *= 2
    }
    throw HTTPProblem(code: 503)
}
private func http(_ reply: URLResponse) throws -> HTTPURLResponse {
    guard let value = reply as? HTTPURLResponse else { throw Problem("Google Photos sent an unexpected reply.") }
    return value
}
private func send(_ request: URLRequest) throws -> Data {
    try attempt {
        try waiting {
            let (data, reply) = try await web.data(for: request)
            return (data, try http(reply))
        }
    }
}

// MARK: Sign-in

private func form(_ values: [String: String]) -> Data {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~")
    return Data(values.map { $0.key + "=" + ($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "") }
        .sorted().joined(separator: "&").utf8)
}
private func client() throws -> GoogleClient {
    guard try googleReady() else { throw Problem("Add your Google sign-in file first.") }
    return try decoder.decode(GoogleClient.self, from: safeRead(clientFile))
}
private func exchange(_ values: [String: String]) throws -> TokenReply {
    var request = URLRequest(url: endpoint(.oauth, "/token"))
    request.httpMethod = "POST"
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    let app = try client()
    request.httpBody = form(values.merging(["client_id": app.id, "client_secret": app.secret]) { a, _ in a })
    return try decoder.decode(TokenReply.self, from: send(request))
}
private func bearer(force: Bool = false) throws -> String {
    guard try googleConnected() else { throw Problem("Connect Google Photos first.") }
    var token = try decoder.decode(GoogleToken.self, from: safeRead(tokenFile))
    if !force && token.expires > Date().timeIntervalSince1970 + 120 { return token.access }
    let reply: TokenReply
    do { reply = try exchange(["grant_type": "refresh_token", "refresh_token": token.refresh]) }
    catch let error as HTTPProblem where error.code == 400 || error.code == 401 { throw HTTPProblem(code: 401) }
    token.access = reply.access_token
    token.expires = Date().timeIntervalSince1970 + reply.expires_in
    try save(token, tokenFile)
    return token.access
}
private func urlSafe(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}
private func randomText() -> String {
    var generator = SystemRandomNumberGenerator()
    return urlSafe(Data((0..<48).map { _ in UInt8.random(in: 0...255, using: &generator) }))
}

/// Receive one browser redirect on this Mac only, then close the listener.
private final class Loopback {
    let fd: Int32
    let port: UInt16
    init() throws {
        let file = socket(AF_INET, SOCK_STREAM, 0)
        fd = file
        guard file >= 0 else { throw Problem("Couldn’t start Google sign-in.") }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(file, $0, size) == 0 && listen(file, 4) == 0 && getsockname(file, $0, &size) == 0
            }
        }
        port = UInt16(bigEndian: address.sin_port)
        // Every property is set, so deinit closes the socket on this path.
        guard bound else { throw Problem("Couldn’t start Google sign-in.") }
    }
    deinit { close(fd) }
    func code(state: String, seconds: Double) throws -> String {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            var ready = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&ready, 1, 500) > 0 else { continue }
            let peer = accept(fd, nil, nil)
            guard peer >= 0 else { continue }
            defer { close(peer) }
            var limit = timeval(tv_sec: 3, tv_usec: 0)
            setsockopt(peer, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
            var on: Int32 = 1
            setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            var buffer = [UInt8](repeating: 0, count: 8192)
            let count = recv(peer, &buffer, buffer.count, 0)
            guard count > 0, let line = String(decoding: buffer.prefix(count), as: UTF8.self).split(separator: "\r\n").first
            else { continue }
            let words = line.split(separator: " ")
            guard words.count == 3, words[0] == "GET", let parts = URLComponents(string: String(words[1])),
                parts.path == "/" else { continue }
            func value(_ name: String) -> String? { parts.queryItems?.first { $0.name == name }?.value }
            // Another local page cannot complete or cancel this sign-in.
            guard value("state") == state else { continue }
            let code = value("code")
            let text = code == nil ? "Sign-in was cancelled. You can close this window." : "Connected. Return to Blood Drive."
            let body = "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nConnection: close\r\nContent-Length: \(text.utf8.count)\r\n\r\n" + text
            _ = Array(body.utf8).withUnsafeBytes { Darwin.send(peer, $0.baseAddress, $0.count, 0) }
            guard let code = code else { throw Problem("Google sign-in was cancelled.") }
            return code
        }
        throw Problem("Google sign-in timed out. Try again.")
    }
}

private func connect(sending: Bool) throws -> Object {
    let app = try client()
    let listener = try Loopback()
    let verifier = randomText(), state = randomText()
    let redirect = "http://127.0.0.1:\(listener.port)"
    var parts = URLComponents(url: endpoint(.accounts, "/o/oauth2/v2/auth"), resolvingAgainstBaseURL: false)!
    parts.queryItems = [
        "client_id": app.id, "redirect_uri": redirect, "response_type": "code", "state": state,
        "scope": sending ? pickScope + " " + sendScope : pickScope,
        "code_challenge": urlSafe(Data(SHA256.hash(data: Data(verifier.utf8)))), "code_challenge_method": "S256",
        "access_type": "offline", "prompt": "consent", "include_granted_scopes": "true",
    ].sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
    event("open", ["url": parts.url!.absoluteString, "text": "Finish signing in with your browser."])
    let code = try listener.code(state: state, seconds: 300)
    let reply: TokenReply
    do { reply = try exchange(["grant_type": "authorization_code", "code": code, "code_verifier": verifier, "redirect_uri": redirect]) }
    catch let error as HTTPProblem where error.code == 400 || error.code == 401 {
        throw Problem("Google didn’t accept this sign-in. Try again or change the sign-in file in Settings → Google Photos.")
    }
    let scopes = (reply.scope ?? "").split(separator: " ").map(String.init)
    guard let refresh = reply.refresh_token, scopes.contains(pickScope), !sending || scopes.contains(sendScope) else {
        throw Problem("Google didn’t grant the requested access. Try again and leave the Photos permission checked.")
    }
    try save(GoogleToken(refresh: refresh, access: reply.access_token,
        expires: Date().timeIntervalSince1970 + reply.expires_in, scopes: scopes), tokenFile)
    return ["connected": true, "canSend": scopes.contains(sendScope)]
}

// MARK: Picking

private func api(_ service: Service, _ method: String, _ path: String, _ query: [String: String] = [:], body: Data? = nil) throws -> Data {
    func call(_ force: Bool) throws -> Data {
        var parts = URLComponents(url: endpoint(service, path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { parts.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) } }
        var request = URLRequest(url: parts.url!)
        request.httpMethod = method
        request.setValue("Bearer " + (try bearer(force: force)), forHTTPHeaderField: "Authorization")
        if let body = body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return try send(request)
    }
    do { return try call(false) } catch let error as HTTPProblem where error.code == 401 { return try call(true) }
}
private func seconds(_ text: String?, _ fallback: Double) -> Double {
    guard let text = text, text.hasSuffix("s"), let value = Double(text.dropLast()), value.isFinite else { return fallback }
    return value
}
private func sessionPath(_ id: String) throws -> String {
    guard !id.isEmpty, id.utf8.count < 400, id.utf8.allSatisfy({
        (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
    }) else { throw Problem("Google Photos sent an unexpected reply.") }
    return "/v1/sessions/" + id
}
private func locked<T>(_ work: () throws -> T) throws -> T { try exclusive(workspaceState + "/lock", waiting: true, work) }
/// Saved on its own, so a choice is safe at once even while the workspace is busy.
private func remember(_ session: UnfinishedImport?) throws {
    if let session = session { return try save(session, sessionFile) }
    if try workspaceConfig().session != nil {
        try locked {
            var config = try readyWorkspace()
            config.session = nil
            try saveWorkspace(config)
        }
    }
    if unlink(sessionFile) != 0 && errno != ENOENT { try check(errno, "Finish the import") }
}
/// Waiting for a person can outlast a sleep or a dropped connection.
private func passing(_ error: Error) -> Bool {
    if error is URLError { return true }
    guard let code = (error as? HTTPProblem)?.code else { return false }
    return code == 429 || code >= 500
}
/// Sign in only when needed, so choosing photos is always one step. Google can
/// also end a sign-in before its saved access runs out, so try the work twice.
private func signedIn<T>(sending: Bool = false, _ work: () throws -> T) throws -> T {
    func again() throws { _ = try connect(sending: sending || googleCanSend()) }
    if try googleConnected() {
        do { _ = try bearer() } catch let error as HTTPProblem where error.code == 401 { try again() }
    } else { try again() }
    do { return try work() } catch let error as HTTPProblem where error.code == 401 {
        do { _ = try bearer(force: true) } catch let error as HTTPProblem where error.code == 401 { try again() }
        return try work()
    }
}
private func pick(for request: String?) throws -> Object {
    guard try unfinishedImport() == nil else {
        throw Problem("Finish or discard the unfinished Google Photos import first.")
    }
    let session = try signedIn {
        try decoder.decode(PickSession.self, from: api(.picker, "POST", "/v1/sessions", body: Data("{}".utf8)))
    }
    let path = try sessionPath(session.id)
    guard let link = session.pickerUri else { throw Problem("Google Photos sent an unexpected reply.") }
    event("open", ["url": link + "/autoclose", "text": "Choose photos in your browser."])
    var chosen = false
    defer { if !chosen { _ = try? api(.picker, "DELETE", path) } }
    var polling = session.pollingConfig
    let end = Date().addingTimeInterval(min(3600, seconds(polling?.timeoutIn, 1800)))
    while Date() < end {
        #if TESTING
        Thread.sleep(forTimeInterval: 0.02)
        #else
        Thread.sleep(forTimeInterval: min(30, max(2, seconds(polling?.pollInterval, 5))))
        #endif
        let current: PickSession
        do { current = try decoder.decode(PickSession.self, from: api(.picker, "GET", path)) }
        catch where passing(error) { continue }
        polling = current.pollingConfig ?? polling
        if current.mediaItemsSet == true { chosen = true; break }
    }
    guard chosen else { throw Problem("No photos were chosen in time. Try again when you’re ready.") }
    let kept = UnfinishedImport(id: session.id, request: request)
    try remember(kept)
    event("status", ["text": "Getting your photos…"])
    return try receive(kept)
}
private func listed(_ id: String) throws -> [Picked] {
    _ = try sessionPath(id)
    var all = [Picked]()
    var page: String?
    repeat {
        var query = ["sessionId": id, "pageSize": "100"]
        query["pageToken"] = page
        let reply = try decoder.decode(PickedPage.self, from: api(.picker, "GET", "/v1/mediaItems", query))
        all += reply.mediaItems ?? []
        page = reply.nextPageToken.flatMap { $0.isEmpty ? nil : $0 }
        guard all.count <= 5000 else { throw Problem("Choose fewer photos at once.") }
    } while page != nil
    return all
}
/// Receives one download straight into our own file, a block at a time.
private final class Receiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let fd: Int32
    let done = DispatchSemaphore(value: 0)
    // Written on the session's serial queue, and read after `done`.
    var reply: HTTPURLResponse?
    var problem: Error?
    var size: Int64 = 0
    init(_ path: String) throws {
        fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        super.init()
        guard fd >= 0 else { throw Problem("Couldn’t prepare the download.") }
    }
    deinit { if fd >= 0 { close(fd) } }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        reply = response as? HTTPURLResponse
        completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard problem == nil else { return }
        data.withUnsafeBytes { raw in
            var at = 0
            while at < raw.count {
                let n = write(fd, raw.baseAddress! + at, raw.count - at)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else {
                    problem = errno == ENOSPC ? Pause("Paused because the disk is full.") : Problem("Couldn’t save the download.")
                    dataTask.cancel()
                    return
                }
                at += n
            }
        }
        size += Int64(data.count)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if problem == nil { problem = error }
        done.signal()
    }
}
/// Write a download to disk as it arrives, and stop as soon as it can't fit.
private func fetch(_ request: URLRequest, to path: String, allowance: Int64) throws -> (String, HTTPURLResponse) {
    let part = path + ".part"
    unlink(part)
    let file = try Receiver(part)
    defer { unlink(part) }
    let task = web.dataTask(with: request)
    task.delegate = file
    task.resume()
    var stop: Pause?
    while file.done.wait(timeout: .now() + 0.25) == .timedOut {
        guard stop == nil else { continue }
        let got = task.countOfBytesReceived, size = max(got, task.countOfBytesExpectedToReceive)
        if size > allowance {
            stop = Pause("The next item is larger than what’s left of today’s limit. Continue tomorrow, or raise the limit.")
        } else if let reason = Room.shortage(size - got) { stop = Pause(reason) }
        if stop != nil { task.cancel() }
    }
    if let stop = stop { throw stop }
    if let problem = file.problem { throw problem }
    guard let reply = file.reply else { throw URLError(.badServerResponse) }
    guard reply.statusCode == 200 else { return ("", reply) }
    let type = reply.mimeType?.lowercased() ?? ""
    guard type.hasPrefix("image/") || type.hasPrefix("video/") else { throw Problem("Google Photos didn’t return a photo or video.") }
    guard reply.expectedContentLength < 0 || reply.expectedContentLength == file.size else {
        throw Problem("The download was incomplete.")
    }
    if rename(part, path) != 0 { try check(errno, "Save the download") }
    return (type, reply)
}
private func download(_ item: Picked, to path: String, allowance: Int64) throws -> String {
    let video = item.type == "VIDEO"
    guard let url = URL(string: item.mediaFile.baseUrl + (video ? "=dv" : "=d")), mediaHost(url) else {
        throw Problem("Google Photos sent an unexpected download address.")
    }
    var request = URLRequest(url: url)
    request.setValue("Bearer " + (try bearer()), forHTTPHeaderField: "Authorization")
    return try attempt { try fetch(request, to: path, allowance: allowance) }
}
/// Google may convert the file. Keep the name honest about what arrived.
private func matchingName(_ name: String, _ type: String) -> String {
    let wanted = ["image/jpeg": ["jpg", "jpeg"], "image/png": ["png"], "image/heic": ["heic"], "image/heif": ["heif", "heic"],
        "image/webp": ["webp"], "image/gif": ["gif"], "video/mp4": ["mp4", "m4v"], "video/quicktime": ["mov"]][type]
    guard let wanted = wanted, !wanted.contains((name as NSString).pathExtension.lowercased()) else { return name }
    let base = (name as NSString).deletingPathExtension
    return (base.isEmpty ? "Photo" : base) + "." + wanted[0]
}
private func receive(_ unfinished: UnfinishedImport) throws -> Object {
    let session = unfinished.id
    // A stopped import can leave one unfinished download. Only one runs at a time.
    try clearPartialDownloads()
    var items = try listed(session)
    var fetched = Date()
    var counts = [String: Int]()
    var issues = [[String]]()
    var stopped = ""
    let total = items.count
    var i = 0
    var renewed = false, signed = false
    while i < items.count {
        let item = items[i]
        let name = item.mediaFile.filename ?? "Photo"
        event("progress", ["done": i, "total": total, "text": "Importing \(i + 1) of \(total)"])
        do {
            let source = "google:" + item.id
            let taken = item.createTime.flatMap { text -> Date? in
                ISO8601DateFormatter().date(from: text.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression))
            }
            if let prior = try locked({ try priorImport(source, readyWorkspace(), explicit: true, created: taken) }) {
                counts[prior.rawValue, default: 0] += 1
                i += 1
                continue
            }
            try Room.require(0)
            let (left, whole) = try locked { () -> (Int64, Int64) in
                let config = try readyWorkspace()
                return (try budgetLeft(config), config.dailyLimit)
            }
            guard left > 0 else {
                stopped = "Daily import limit reached. Continue tomorrow, or raise the limit."
                break
            }
            if let state = item.mediaFile.mediaFileMetadata?.videoMetadata?.processingStatus, state != "READY" {
                throw Problem(state == "FAILED" ? "Google couldn’t process this video." : "Google is still processing this video.")
            }
            // Addresses expire after an hour. Renew them early in a long import.
            if Date().timeIntervalSince(fetched) > 45 * 60 { throw HTTPProblem(code: 403) }
            let staged = try stagePath(source, "")
            let type = try download(item, to: staged, allowance: left == whole ? .max : left)
            let outcome = try locked {
                try importMedia(staged, source: source, name: matchingName(name, type), created: taken ?? Date(),
                    config: readyWorkspace(), explicit: true)
            }
            if outcome == .limit {
                stopped = "Daily import limit reached. Continue tomorrow, or raise the limit."
                break
            }
            counts[outcome.rawValue, default: 0] += 1
            renewed = false
        } catch let error as HTTPProblem where error.code == 403 && !renewed {
            renewed = true
            let latest = Dictionary(try listed(session).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            items = items.map { latest[$0.id] ?? $0 }
            fetched = Date()
            continue
        } catch let error as HTTPProblem where error.code == 401 && !signed {
            // Renew the sign-in once. The page opens only if Google asks for it.
            signed = true
            try signedIn { _ = try bearer(force: true) }
            continue
        } catch let error as HTTPProblem where error.code == 401 || error.code == 429 {
            stopped = error.localizedDescription
            break
        } catch let error as Pause {
            stopped = error.localizedDescription
            break
        } catch let error as URLError {
            stopped = "The connection was interrupted. " + error.localizedDescription
            break
        } catch { issues.append([name, error.localizedDescription]); renewed = false }
        i += 1
    }
    let left = total - i
    // The agent's request is met once something arrived for it.
    if left == 0, let request = unfinished.request, (counts["added"] ?? 0) + (counts["already"] ?? 0) > 0 {
        try locked { try markAnswered(request) }
    }
    if left == 0 && issues.isEmpty {
        try remember(nil)
        _ = try? api(.picker, "DELETE", sessionPath(session))
    }
    return ["selected": total, "added": counts["added"] ?? 0, "already": counts["already"] ?? 0,
        "protected": counts["protected"] ?? 0, "left": left, "stopped": stopped, "issues": Array(issues.prefix(40))]
}

// MARK: Sending results back

private struct Created: Decodable {
    struct Row: Decodable {
        struct Status: Decodable { var code: Int?; var message: String? }
        struct Media: Decodable { var id: String }
        var status: Status?
        var mediaItem: Media?
    }
    var newMediaItemResults: [Row]?
}
private func upload(_ rel: String, approved: String) throws -> Object {
    let config = try readyWorkspace()
    guard validRelative(rel), under(rel, "Results"), rel != "Results" else { throw Problem("Choose a file from Results.") }
    guard try googleCanSend() else { throw Problem("Allow sending to Google Photos first.") }
    let path = join(config.path, rel)
    let sig = try regular(path)
    let types = ["mp4": "video/mp4", "m4v": "video/x-m4v", "mov": "video/quicktime", "jpg": "image/jpeg", "jpeg": "image/jpeg",
        "png": "image/png", "heic": "image/heic", "webp": "image/webp", "gif": "image/gif"]
    guard let type = types[(rel as NSString).pathExtension.lowercased()] else {
        throw Problem("Google Photos accepts photos and videos only.")
    }
    guard sig.size > 0, sig.size <= (type.hasPrefix("video/") ? 20_000_000_000 : 200_000_000) else {
        throw Problem("This file is too large for Google Photos.")
    }
    guard let sha = try fingerprint(path, sig) else { throw Problem("This file may contain a credential.") }
    // The person approved one version. An agent may have replaced it since.
    guard sha == approved else { throw Problem("This file changed after you chose it. Check it, then send it again.") }
    if try locked({ try ledger().sent[sha] }) != nil { return ["sent": true, "already": true] }
    event("status", ["text": "Sending " + leaf(rel)])
    var request = URLRequest(url: endpoint(.library, "/v1/uploads"))
    request.httpMethod = "POST"
    request.setValue("Bearer " + (try bearer()), forHTTPHeaderField: "Authorization")
    request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
    request.setValue(type, forHTTPHeaderField: "X-Goog-Upload-Content-Type")
    request.setValue("raw", forHTTPHeaderField: "X-Goog-Upload-Protocol")
    let ready = request
    let token: Data = try attempt {
        try waiting {
            let (data, reply) = try await web.upload(for: ready, fromFile: URL(fileURLWithPath: path))
            return (data, try http(reply))
        }
    }
    guard try regular(path) == sig else { throw Problem("The file changed while sending. Nothing was added. Try again.") }
    let item: Object = ["simpleMediaItem": ["fileName": leaf(rel), "uploadToken": String(decoding: token, as: UTF8.self)]]
    let body = try JSONSerialization.data(withJSONObject: ["newMediaItems": [item]])
    let reply = try decoder.decode(Created.self, from: api(.library, "POST", "/v1/mediaItems:batchCreate", body: body))
    guard let row = reply.newMediaItemResults?.first, row.mediaItem != nil, row.status?.code ?? 0 == 0 else {
        throw Problem("Google Photos couldn’t add this file. " + (reply.newMediaItemResults?.first?.status?.message ?? ""))
    }
    try locked {
        var log = try ledger()
        log.sent[sha] = Date().timeIntervalSince1970
        try saveLedger(log)
    }
    return ["sent": true, "already": false]
}

func googleCommand(_ args: [String]) throws -> Object {
    try exclusive(workspaceState + "/google.lock") {
        switch (args.first ?? "", args.count) {
        case ("google-client", 2):
            let data = try safeRead(args[1], limit: 65_536)
            guard let file = try? decoder.decode(ClientDownload.self, from: data), let app = file.installed,
                app.client_id.hasSuffix(".apps.googleusercontent.com") else {
                throw Problem("Choose the JSON file for a Desktop app client from Google Cloud.")
            }
            try save(GoogleClient(id: app.client_id, secret: app.client_secret ?? ""), clientFile)
            return ["client": true]
        case ("google-connect", 1): return try connect(sending: false)
        case ("google-connect", 2) where args[1] == "send": return try connect(sending: true)
        case ("google-disconnect", 1):
            guard try googleConnected() else { return ["connected": false] }
            let token = try decoder.decode(GoogleToken.self, from: safeRead(tokenFile))
            var request = URLRequest(url: endpoint(.oauth, "/revoke"))
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = form(["token": token.refresh])
            let revoked = (try? send(request)) != nil
            if unlink(tokenFile) != 0 { try check(errno, "Remove Google sign-in") }
            return ["connected": false, "revoked": revoked]
        case ("google-pick", 1), ("google-pick", 2): _ = try readyWorkspace(); return try pick(for: args.count == 2 ? args[1] : nil)
        case ("google-resume", 1):
            _ = try readyWorkspace()
            guard let session = try unfinishedImport() else { throw Problem("There’s no unfinished import.") }
            do { return try signedIn { try receive(session) } } catch let error as HTTPProblem where error.code == 404 {
                try remember(nil)
                throw error
            }
        case ("google-discard", 1):
            if let session = try unfinishedImport() {
                _ = try? api(.picker, "DELETE", sessionPath(session.id))
                try remember(nil)
            }
            return ["discarded": true]
        case ("google-send", 3):
            guard try googleCanSend() else { throw Problem("Allow sending to Google Photos first.") }
            return try signedIn(sending: true) { try upload(args[1], approved: args[2]) }
        default: throw Problem("Unrecognized workspace operation.")
        }
    }
}
