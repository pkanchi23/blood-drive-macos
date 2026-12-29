import AppKit
import Foundation

/// A pretend photo library. Nothing here touches Photos or asks for permission.
final class FakePhotos: PhotoSource, @unchecked Sendable {
    struct Shot { var version = "1", seed = 0, created = 1_780_000_000.0 }
    private let lock = NSLock()
    private var shots = [String: Shot]()
    private var level = PhotoAccess.full
    private var broken = Set<String>()
    private var made = 0, active = 0, most = 0, sent = [String](), wait: UInt64 = 4_000_000
    private var midway: ((String) -> Void)?
    func during(_ body: ((String) -> Void)?) { lock.withLock { midway = body } }
    func slow(_ ms: UInt64) { lock.withLock { wait = ms * 1_000_000 } }
    func set(_ change: (inout [String: Shot], inout PhotoAccess, inout Set<String>) -> Void) { lock.withLock { change(&shots, &level, &broken) } }
    var renders: Int { lock.withLock { made } }
    var peak: Int { lock.withLock { most } }
    var exports: [String] { lock.withLock { sent } }
    private var visible: [String: Shot] { lock.withLock { level == .none ? [:] : shots } }
    func access() -> PhotoAccess { lock.withLock { level } }
    func ask() async -> PhotoAccess { access() }
    func count() -> Int { visible.count }
    func plan(_ known: [String: String]) -> PhotoPlan {
        let all = visible.sorted { $0.value.created > $1.value.created }
        return PhotoPlan(total: all.count, missing: all.filter { known[$0.key] != $0.value.version }.map(\.key), gone: known.keys.filter { visible[$0] == nil })
    }
    func absent(_ ids: [String]) -> [String] { let now = visible; return ids.filter { now[$0] == nil } }
    static func draw(_ seed: Int, _ width: Int, _ height: Int) -> CGImage {
        let page = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        for i in 0..<12 {
            page.setFillColor(CGColor(srgbRed: Double((i * 37 + seed * 11) % 255) / 255, green: Double((i * 71 + seed * 5) % 255) / 255, blue: 0.4, alpha: 1))
            page.fill(CGRect(x: i * width / 12, y: 0, width: width / 12 + 1, height: height))
        }
        return page.makeImage()!
    }
    func render(_ id: String, to folder: String) async throws -> PhotoCopy? {
        let bad = lock.withLock { () -> Bool in made += 1; active += 1; most = max(most, active); return broken.contains(id) }
        defer { lock.withLock { active -= 1 } }
        try await Task.sleep(nanoseconds: lock.withLock { wait })
        if bad { throw UserProblem("iCloud is not available") }
        guard let shot = visible[id] else { return nil }
        let file = folder + "/library-" + UUID().uuidString + ".jpg"
        try ApplePhotos.write(Self.draw(shot.seed, 1600, 1200), to: file)
        return PhotoCopy(id: id, version: shot.version, file: file, name: id + ".HEIC", kind: "photo", created: shot.created,
            width: 4000, height: 3000, seconds: nil, favorite: false, screenshot: false)
    }
    func watch(_ change: @escaping @Sendable () -> Void) {}
    func items(_ ids: Set<String>) -> [PhotoItem] {
        visible.filter { ids.contains($0.key) }.map { PhotoItem(id: $0.key, version: $0.value.version, created: Date(timeIntervalSince1970: $0.value.created)) }
    }
    func items(album: String) -> [PhotoItem]? { nil }
    func holds(_ id: String, album: String) -> Bool { false }
    func export(_ id: String, to path: String) async throws -> String {
        guard let shot = visible[id] else { throw NoOriginal() }
        lock.withLock { sent.append(id); return midway }?(id)
        let image = NSBitmapImageRep(cgImage: Self.draw(shot.seed, 2400, 1800)).representation(using: .jpeg, properties: [:])!
        try image.write(to: URL(fileURLWithPath: path))
        return id + ".jpg"
    }
}

extension InterfaceTest {
    static func library() throws {
        let home = RelayPaths.home.path, drive = home + "/Library/CloudStorage/GoogleDrive-a@example.com/My Drive/Relay/Mac"
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let d = DriveDelegate(), c = d.c, w = d.workspace, photos = FakePhotos()
        w.source = photos
        let l = w.library
        l.pause = 0.01
        c.load()
        until("load") { !c.loading && c.pairs.count == 2 }
        w.refresh()
        until("workspace") { w.loaded && !w.info.path.isEmpty }
        let pair = c.pairs.first { $0.left == w.info.path }!, other = c.pairs.first { $0.id != pair.id }!
        photos.set { shots, _, _ in for i in 0..<70 { shots["P\(i)"] = .init(seed: i, created: 1_780_000_000 + Double(i) * 60_000) } }
        require(w.everything && !l.on && !l.info.on, "everything is the default, and photos wait for a click")
        l.start()
        l.soon(0)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        require(photos.renders == 0, "nothing is read before Start")
        require(PhotoLibrary.promise(70, .full).contains("all 70 photos") && PhotoLibrary.promise(3, .some).contains("3 items you allowed"), "the question names what leaves")
        l.batch = 16
        photos.set { _, _, broken in broken = ["P9"] }
        Task { await l.begin() }
        until("start") { l.on }
        until("copies") { !l.running && l.info.count == 69 && l.info.pages == 0 && l.info.undescribed == 0 && l.left == 0 }
        require(photos.renders == 70 && photos.peak <= 4, "each photo is read once, at most four together: \(photos.renders) \(photos.peak)")
        require(l.missed == 1 && l.needsAttention && l.title == "Photo library previews" && l.detail.contains("1 couldn’t be copied"), "a photo that failed is mentioned: \(l.title) \(l.detail)")
        func files(_ rel: String) -> [String] { ((try? FileManager.default.subpathsOfDirectory(atPath: drive + "/Photo Library/" + rel)) ?? []).filter { $0.hasSuffix(".jpg") } }
        require(files("").filter { !$0.hasPrefix("Sheets") }.count == 69, "copies in Drive")
        let stage = home + "/Library/Application Support/RelayBackups/Workspace/Stage"
        require(((try? FileManager.default.contentsOfDirectory(atPath: stage)) ?? []).isEmpty, "nothing is left behind while staging")
        func settled(_ message: String, _ ok: @escaping () -> Bool) {
            l.soon(0)
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            until(message + ": \(l.waiting) \(l.info)") { !l.running && ok() }
        }
        // One new, one edited, one deleted. The broken one rests and is not read again.
        photos.set { shots, _, _ in shots["New"] = .init(seed: 90, created: 1_790_000_000); shots["P1"]!.version = "2"; shots["P1"]!.seed = 91; shots["P2"] = nil }
        settled("changes") { photos.renders == 72 && l.info.count == 69 && l.info.pages == 0 }
        require(!files("").contains { $0.hasSuffix("/P2.jpg") } && files("").contains { $0.hasSuffix("/New.jpg") }, "a deleted photo leaves, a new one arrives")
        // Trouble reading Photos never removes anything.
        photos.set { _, level, _ in level = .none }
        settled("no access") { l.waiting.contains("access is off") }
        require(l.info.count == 69, "lost access must not remove copies")
        var kept = [String: FakePhotos.Shot]()
        photos.set { shots, level, _ in level = .full; kept = shots; shots = [:] }
        settled("an empty library") { l.gone.count == 69 }
        photos.set { shots, _, _ in shots = kept }
        settled("the library is back") { l.gone.isEmpty && l.waiting.isEmpty }
        photos.set { shots, level, _ in level = .some; shots = kept.filter { $0.key.hasPrefix("P1") } }
        settled("limited access") { l.gone.count == 58 }
        require(l.title == "Previews of selected photos", "limited access is named: \(l.title)")
        require(files("").filter { !$0.hasPrefix("Sheets") }.count == 69, "limited access must not remove copies")
        photos.set { shots, level, _ in level = .full; shots = kept; shots["P3"] = nil }
        settled("full access again") { l.gone.isEmpty && l.info.count == 68 && l.info.pages == 0 }
        // Paused means nothing moves.
        var on = false
        w.allowed = { on }
        photos.set { shots, _, _ in shots["Late"] = .init(seed: 95, created: 1_790_100_000) }
        settled("pause") { l.waiting == "Paused" }
        require(l.info.count == 68, "pause")
        on = true
        settled("resume") { l.info.count == 69 && l.info.pages == 0 }
        // Low disk space stops new copies. A deleted photo still leaves.
        setenv("BLOOD_DRIVE_TEST_FREE", "1000", 1)
        photos.set { shots, _, _ in shots["P8"] = nil; shots["Later"] = .init(seed: 96, created: 1_790_200_000) }
        settled("low space") { l.info.count == 68 && !l.waiting.isEmpty }
        require(!files("").contains { $0.hasSuffix("/P8.jpg") || $0.hasSuffix("/Later.jpg") }, "low space")
        setenv("BLOOD_DRIVE_TEST_FREE", "1000000000000", 1)
        settled("space again") { l.info.count == 69 && l.waiting.isEmpty && l.info.pages == 0 }
        // An agent names two photos. One exists. No click is needed, and it isn't news for the person.
        let path = files("").first { $0.hasSuffix("/P5.jpg") }!, ask = w.info.path + "/Results/Photo request.md"
        try "- Photo Library/\(path)\n- Photo Library/2020-01/Nope.jpg".write(toFile: ask, atomically: true, encoding: .utf8)
        w.refresh()
        until("original sent: \(w.albumStatus) \(w.problem)") { photos.exports == ["P5"] && Picks.saved == Picks() && w.info.wanted?.isEmpty == true }
        require((w.info.requests ?? []).isEmpty && w.fresh.isEmpty && w.problem.isEmpty, "answered without the person \(w.fresh) \(w.problem)")
        let media = try FileManager.default.subpathsOfDirectory(atPath: w.info.path + "/Media")
        require(media.contains { $0.hasSuffix("/P5.jpg") }, "original in Media")
        // The person deleted that original. An agent can't bring it back by asking again.
        try FileManager.default.removeItem(atPath: w.info.path + "/Media/" + media.first { $0.hasSuffix("/P5.jpg") }!)
        w.refresh()
        until("deletion seen") { (w.info.photos ?? 0) == 0 }
        try "Again: Photo Library/\(path)".write(toFile: ask, atomically: true, encoding: .utf8)
        w.refresh()
        until("closed with a word to the person") { w.problem.contains("couldn’t be sent") && Picks.saved == Picks() && w.info.wanted?.isEmpty == true }
        require(photos.exports == ["P5"], "a deleted original stays deleted")
        w.problem = ""
        // The agent's request is deleted before anything was sent. Nothing is sent later.
        on = false
        try "Photo Library/\(files("").first { $0.hasSuffix("/P12.jpg") }!)".write(toFile: ask, atomically: true, encoding: .utf8)
        w.refresh()
        until("asked") { Picks.saved.ids == ["P12"] }
        try FileManager.default.removeItem(atPath: ask)
        w.refresh()
        until("request withdrawn") { Picks.saved == Picks() }
        on = true
        w.compared(pair)
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        require(photos.exports == ["P5"], "a withdrawn request sends nothing \(photos.exports)")
        // A photo is hidden while its original is still being read.
        photos.during { id in if id == "P13" { photos.set { shots, _, _ in shots["P13"] = nil } } }
        try "Photo Library/\(files("").first { $0.hasSuffix("/P13.jpg") }!)".write(toFile: ask, atomically: true, encoding: .utf8)
        w.refresh()
        until("hidden while reading: \(w.albumStatus)") { photos.exports == ["P5", "P13"] && Picks.saved == Picks() && !w.problem.isEmpty }
        require(!(try FileManager.default.subpathsOfDirectory(atPath: w.info.path)).contains { $0.hasSuffix("/P13.jpg") }, "a photo hidden meanwhile isn't sent")
        w.problem = ""
        photos.during(nil)
        photos.set { shots, _, _ in shots["P13"] = kept["P13"] }
        try FileManager.default.removeItem(atPath: ask)
        // A photo chosen by hand still arrives when the album is given up.
        Picks.saved.add(["P7"], for: nil)
        w.forgetAlbum()
        until("chosen photo \(w.albumStatus)") { photos.exports == ["P5", "P13", "P7"] && Picks.saved == Picks() }
        // Changing your mind while folders are still being shared leaves nothing shared.
        c.share([(pair.id, "all"), (other.id, "all")])
        c.limitSharing(to: pair.id)
        until("limit at once: \(c.message)") { c.shareQueue.isEmpty && !c.loading && !c.busy }
        require(c.pairs.allSatisfy { $0.sharedParent != true }, "no change that was waiting may win")
        // One question shares every folder, and going back leaves only the workspace shared.
        c.share([(pair.id, "all"), (other.id, "all")])
        until("share all: \(c.message)") { c.shareQueue.isEmpty && !c.loading && !c.busy && c.pairs.allSatisfy { $0.sharedParent == true } }
        c.limitSharing(to: pair.id)
        until("limit: \(c.message)") { c.shareQueue.isEmpty && !c.loading && !c.busy && c.pairs.allSatisfy { $0.sharedParent != true } }
        require(c.pairs.first { $0.id == pair.id }?.allowShared == true && c.pairs.first { $0.id == other.id }?.allowShared != true, "only the workspace stays shared")
        // The person takes that back too. Limiting again must not allow it once more.
        c.share([(pair.id, "off")])
        until("stop: \(c.message)") { c.shareQueue.isEmpty && !c.loading && !c.busy && c.pairs.allSatisfy { $0.allowShared != true } }
        c.limitSharing(to: pair.id)
        until("limit after stop") { c.shareQueue.isEmpty && !c.loading && !c.busy }
        require(c.pairs.allSatisfy { $0.allowShared != true }, "taken back stays taken back")
        // One folder's settings can't be written. The others are limited all the same.
        let saved = home + "/Library/Application Support/RelayBackups/Pairs/"
        c.share([(pair.id, "all"), (other.id, "all")])
        until("share all for trouble: \(c.message)") { c.shareQueue.isEmpty && !c.loading && !c.busy && c.pairs.allSatisfy { $0.sharedParent == true } }
        c.shareRetry = 2
        chmod(saved + other.id, 0o500)
        c.share([(other.id, "off"), (pair.id, "off")])
        until("the healthy one goes on: \(c.message)") { c.pairs.first { $0.id == pair.id }?.allowShared != true && !c.sharingBusy }
        require(c.pairs.first { $0.id == other.id }?.allowShared == true && c.shareQueue.map(\.id) == [other.id] && prefs.data(forKey: "sharingTakenBack") != nil, "the one in trouble stays on the list")
        chmod(saved + other.id, 0o700)
        until("and is done later: \(c.message)") { c.shareQueue.isEmpty && !c.loading && !c.busy && c.pairs.allSatisfy { $0.allowShared != true } }
        // Quitting right after limiting. The next launch finishes it.
        c.share([(pair.id, "all"), (other.id, "all")])
        until("share all again: \(c.message)") { c.shareQueue.isEmpty && !c.loading && !c.busy && c.pairs.allSatisfy { $0.sharedParent == true } }
        c.setQuitting(true)
        c.limitSharing(to: pair.id)
        require(c.shareQueue.count == 2 && prefs.data(forKey: "sharingTakenBack") != nil, "nothing runs while quitting, and it is written down")
        until("first is idle") { !c.busy && c.receiptJob == nil }
        let second = SyncCoordinator()
        second.shareRetry = 1
        chmod(saved + other.id + "/pair.json", 0)
        second.load()
        until("limits what it can read: \(second.message)") { second.pairs.first { $0.id == pair.id }.map { $0.sharedParent != true } == true && !second.busy && !second.loading }
        require(!second.message.isEmpty && second.shareQueue.map(\.id) == [other.id], "the unreadable one isn't forgotten \(second.message)")
        chmod(saved + other.id + "/pair.json", 0o600)
        second.reload()
        until("next launch limits: \(second.message)") { second.shareQueue.isEmpty && !second.loading && !second.busy && second.pairs.count == 2 && second.pairs.allSatisfy { $0.sharedParent != true } }
        require(prefs.data(forKey: "sharingTakenBack") == nil, "done")
        second.setQuitting(true)
        until("second is done") { !second.busy && second.receiptJob == nil }
        c.setQuitting(false)
        until("back: \(c.message)") { c.shareQueue.isEmpty && !c.loading && !c.busy && c.pairs.allSatisfy { $0.sharedParent != true } }
        // Words an agent gets.
        let wide = agentInstructions("My Drive/Relay/Mac", nil, shared: false, inside: "Agent Workspace", also: ["My Drive/Else"])
        require(wide.contains("“My Drive/Relay/Mac”") && wide.contains("“Agent Workspace/Results”") && wide.contains("“My Drive/Else”"), "wide instructions")
        require(agentInstructions("a/b", nil, shared: false, inside: "W", guide: false).contains("“W/START HERE.md”"), "another guide")
        // A photo hidden during a long pass leaves before the pass is done.
        photos.slow(60)
        l.replan = 0
        photos.set { shots, _, _ in for i in 100..<220 { shots["P\(i)"] = .init(seed: i, created: 1_770_000_000) } }
        var start = photos.renders
        l.soon(0)
        until("long pass") { photos.renders > start + 20 }
        photos.set { shots, _, _ in shots["P10"] = nil }
        l.soon(0)
        until("hidden photo is out") { !files("").contains { $0.hasSuffix("/P10.jpg") } }
        require(l.running && photos.renders < start + 119, "it must not wait for the others: \(photos.renders - start)")
        // The same for copies the person said to remove. Their answer isn't lost.
        l.replan = 600
        photos.set { shots, level, _ in level = .some; shots["P11"] = nil }
        until("asks") { l.soon(0); return l.gone == ["P11"] || !l.running && photos.renders >= start + 120 }
        if l.gone.isEmpty { settled("asks after the pass") { l.gone == ["P11"] } }
        l.approve(l.gone)
        until("approved copy is out") { !files("").contains { $0.hasSuffix("/P11.jpg") } }
        photos.slow(4)
        settled("rest of the pass") { l.left == 0 && l.info.pages == 0 && l.gone.isEmpty }
        // Drive refuses to let go of an approved copy. The answer is kept, and it goes later without a new one.
        photos.set { shots, _, _ in shots["P14"] = nil }
        settled("asks again") { l.gone == ["P14"] }
        let held = drive + "/Photo Library/" + (files("").first { $0.hasSuffix("/P14.jpg") }! as NSString).deletingLastPathComponent
        chmod(held, 0o500)
        l.approve(l.gone)
        until("stuck: \(l.waiting)") { !l.running && l.waiting.contains("couldn’t be removed") }
        require(prefs.stringArray(forKey: "photoCopiesToRemove") == ["P14"] && l.gone.isEmpty, "the answer is kept")
        chmod(held, 0o700)
        settled("goes later") { l.waiting.isEmpty && !files("").contains { $0.hasSuffix("/P14.jpg") } }
        require((prefs.stringArray(forKey: "photoCopiesToRemove") ?? []).isEmpty, "done with it")
        // What an agent asked for is dropped when photos are taken back. The person's own choice is not.
        var picks = Picks()
        picks.answer("Asked.md", ["A"])
        picks.add(["B"], for: "Mine.md")
        picks.dropAsked()
        require(picks.ids == ["B"] && picks.auto == nil, "only what agents asked for is dropped")
        // Turning it off in the middle of a pass, while Drive refuses to let go of a file.
        photos.slow(60)
        photos.set { shots, _, _ in for i in 300..<340 { shots["P\(i)"] = .init(seed: i, created: 1_770_000_000) } }
        start = photos.renders
        l.soon(0)
        until("pass under way") { photos.renders > start + 8 }
        let stuck = drive + "/Photo Library/" + (path as NSString).deletingLastPathComponent
        chmod(stuck, 0o500)
        var off: Bool?
        Task { off = await l.turnOff(limit: true) }
        until("turn off") { off != nil }
        require(off == false && l.removing && !l.on && l.info.on && !l.problem.isEmpty, "a removal that failed stays on the list")
        require(prefs.string(forKey: "photoLibraryRemoving") == "limit", "also after a relaunch")
        let still = photos.renders
        l.soon(0)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        require(photos.renders == still, "nothing is copied while it is being removed")
        l.stop()
        // The next launch goes on by itself, first without luck and then on its own timer.
        let next = WorkspaceModel()
        next.source = photos
        next.library.patience = 0.5
        require(next.library.removing && !next.library.on, "the next launch knows")
        next.library.start()
        until("tries again") { !next.library.turning && !next.library.problem.isEmpty }
        chmod(stuck, 0o700)
        until("removed: \(next.library.problem)") { !next.library.removing && !next.library.turning }
        require(prefs.string(forKey: "photoLibraryRemoving") == "" && !next.library.info.on && !next.library.on, "done \(next.library.problem)")
        l.resume()
        until("the first window agrees") { !l.removing && !l.turning }
        require(!FileManager.default.fileExists(atPath: drive + "/Photo Library") && !FileManager.default.fileExists(atPath: drive + "/START HERE.md"), "nothing left in Drive")
        let before = photos.renders
        l.soon(0)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        require(photos.renders == before, "off means off")
        // The person deletes the folder in Drive. That is said, and never mistaken for deleted photos.
        photos.slow(4)
        photos.set { shots, level, _ in level = .full; shots = shots.filter { $0.key.hasPrefix("P1") } }
        Task { await l.begin() }
        until("start again") { l.on && !l.running && l.left == 0 && (l.info.count ?? 0) > 100 }
        try FileManager.default.removeItem(atPath: drive + "/Photo Library")
        settled("folder gone") { l.info.lost == true }
        require(l.on && !l.fine && !FileManager.default.fileExists(atPath: drive + "/Photo Library"), "a deleted folder isn't made again unasked")
        Task { await l.begin(again: true) }
        until("a new folder: \(l.problem) \(l.waiting) \(l.info) \(l.left) \(l.running)") { l.info.lost != true && !l.running && l.left == 0 && (l.info.count ?? 0) > 100 }
        try FileManager.default.removeItem(atPath: drive + "/Photo Library")
        off = nil
        Task { off = await l.turnOff() }
        until("can't find it") { off != nil }
        require(off == false && l.removing && l.info.lost == true && l.problem.contains("can’t find"), "lost while removing: \(l.problem)")
        off = nil
        Task { off = await l.turnOff(forget: true) }
        until("forgotten") { off != nil }
        require(off == true && !l.removing && !l.info.on, "forgotten \(l.problem)")
        c.setQuitting(true)
        until("drain") { !d.outstanding }
        print("Photo library passed: start, changes, lost access, pause, low space, originals by path, sharing, a removal that needs several tries, and a deleted folder")
    }
}
