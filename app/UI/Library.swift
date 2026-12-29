import AppKit
import ImageIO
import Photos
import SwiftUI
import UniformTypeIdentifiers

// The whole photo library as small copies agents can search. The app reads Photos
// and renders. The worker describes each copy and puts it in Google Drive.

struct LibraryInfo: Decodable, Equatable {
    var on = false
    var lost: Bool?
    var count, leftOut, undescribed, pages, described, again: Int?
    var bytes: Int64?
}
enum PhotoAccess { case none, some, full }
/// What a pass has to do. Only identifiers, so a big library stays light.
struct PhotoPlan: Sendable {
    var total = 0
    // Newest first.
    var missing = [String]()
    // Copies whose photo Blood Drive can no longer see.
    var gone = [String]()
}
/// One rendered picture, in the form the worker reads.
struct PhotoCopy: Encodable, Sendable {
    var id, version, file, name, kind: String
    var created: Double?
    var width, height: Int
    var seconds: Double?
    var favorite, screenshot: Bool
}
protocol PhotoSource: Sendable {
    func access() -> PhotoAccess
    func ask() async -> PhotoAccess
    func count() -> Int
    func plan(_ known: [String: String]) -> PhotoPlan
    /// Check again, one by one, that these are really gone.
    func absent(_ ids: [String]) -> [String]
    /// Nil if the photo is gone by now.
    func render(_ id: String, to folder: String) async throws -> PhotoCopy?
    func watch(_ change: @escaping @Sendable () -> Void)
    // Full-size originals: the ones asked for, or an album's. Nil if the album is gone.
    func items(_ ids: Set<String>) -> [PhotoItem]
    func items(album: String) -> [PhotoItem]?
    func holds(_ id: String, album: String) -> Bool
    func export(_ id: String, to path: String) async throws -> String
}
struct PhotoItem {
    var id, version: String
    var created: Date?
}
struct NoOriginal: Error {}

/// Apple Photos, without hidden items, shared albums or anything a computer synced in.
final class ApplePhotos: NSObject, PhotoSource, PHPhotoLibraryChangeObserver, @unchecked Sendable {
    static let edge = 1024
    private var change: (@Sendable () -> Void)?
    private func access(_ status: PHAuthorizationStatus) -> PhotoAccess { status == .authorized ? .full : status == .limited ? .some : .none }
    func access() -> PhotoAccess { access(PHPhotoLibrary.authorizationStatus(for: .readWrite)) }
    func ask() async -> PhotoAccess { access(await PHPhotoLibrary.requestAuthorization(for: .readWrite)) }
    private var options: PHFetchOptions {
        let options = PHFetchOptions()
        options.includeHiddenAssets = false
        options.includeAssetSourceTypes = .typeUserLibrary
        options.predicate = NSPredicate(format: "mediaType == %d || mediaType == %d", PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        return options
    }
    static func version(_ asset: PHAsset) -> String {
        String(Int((asset.modificationDate ?? asset.creationDate ?? .distantPast).timeIntervalSince1970))
    }
    func count() -> Int { PHAsset.fetchAssets(with: options).count }
    func plan(_ known: [String: String]) -> PhotoPlan {
        let assets = PHAsset.fetchAssets(with: options)
        var plan = PhotoPlan(total: assets.count), left = known
        // Photos hands out its objects in groups. Let each group go before the next.
        for start in stride(from: 0, to: assets.count, by: 500) {
            autoreleasepool {
                for i in start..<min(start + 500, assets.count) {
                    let asset = assets.object(at: i), id = asset.localIdentifier
                    if left.removeValue(forKey: id) != Self.version(asset) { plan.missing.append(id) }
                }
            }
        }
        plan.gone = Array(left.keys)
        return plan
    }
    func absent(_ ids: [String]) -> [String] {
        var left = Set(ids)
        for start in stride(from: 0, to: ids.count, by: 500) {
            PHAsset.fetchAssets(withLocalIdentifiers: Array(ids[start..<min(start + 500, ids.count)]), options: options).enumerateObjects { asset, _, _ in
                left.remove(asset.localIdentifier)
            }
        }
        return Array(left)
    }
    func render(_ id: String, to folder: String) async throws -> PhotoCopy? {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: options).firstObject else { return nil }
        let long = max(asset.pixelWidth, asset.pixelHeight, 1), scale = min(1, Double(Self.edge) / Double(long))
        let size = CGSize(width: max(1, (Double(asset.pixelWidth) * scale).rounded()), height: max(1, (Double(asset.pixelHeight) * scale).rounded()))
        let file = folder + "/library-" + UUID().uuidString + ".jpg"
        guard let image = try await picture(asset, size) else { throw UserProblem("Photos couldn’t make a picture.") }
        try Self.write(image, to: file)
        let name = PHAssetResource.assetResources(for: asset).first { $0.type == .photo || $0.type == .video }?.originalFilename ?? "Photo"
        return PhotoCopy(id: id, version: Self.version(asset), file: file, name: name, kind: asset.mediaType == .video ? "video" : "photo",
            created: asset.creationDate?.timeIntervalSince1970, width: asset.pixelWidth, height: asset.pixelHeight,
            seconds: asset.mediaType == .video ? asset.duration : nil, favorite: asset.isFavorite, screenshot: asset.mediaSubtypes.contains(.photoScreenshot))
    }
    /// Fetches a small version from iCloud when only that is needed. Never waits forever.
    private func picture(_ asset: PHAsset, _ size: CGSize) async throws -> CGImage? {
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .exact
        options.version = .current
        options.isNetworkAccessAllowed = true
        let once = Once()
        let made = try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Picture, Error>) in
            let request = PHImageManager.default().requestImage(for: asset, targetSize: size, contentMode: .aspectFit, options: options) { image, info in
                if (info?[PHImageResultIsDegradedKey] as? Bool) == true { return }
                guard once.first() else { return }
                if let image { reply.resume(returning: Picture(image: image)) }
                else { reply.resume(throwing: (info?[PHImageErrorKey] as? Error) ?? UserProblem("Photos couldn’t make a picture.")) }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 90) {
                guard once.first() else { return }
                PHImageManager.default().cancelImageRequest(request)
                reply.resume(throwing: UserProblem("Photos took too long."))
            }
        }
        // Photos may answer on the main thread. Decode here instead.
        return made.image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }
    /// Redrawn in plain sRGB, so nothing but the picture itself is saved.
    static func write(_ image: CGImage, to file: String) throws {
        let long = max(image.width, image.height, 1), scale = min(1, Double(edge) / Double(long))
        let width = max(1, Int((Double(image.width) * scale).rounded())), height = max(1, Int((Double(image.height) * scale).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let page = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw UserProblem("Couldn’t draw a picture.") }
        let area = CGRect(x: 0, y: 0, width: width, height: height)
        page.setFillColor(CGColor(gray: 1, alpha: 1))
        page.fill(area)
        page.interpolationQuality = .high
        page.draw(image, in: area)
        guard let flat = page.makeImage(),
            let out = CGImageDestinationCreateWithURL(URL(fileURLWithPath: file) as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw UserProblem("Couldn’t save a picture.")
        }
        CGImageDestinationAddImage(out, flat, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
        guard CGImageDestinationFinalize(out) else { throw UserProblem("Couldn’t save a picture.") }
    }
    func watch(_ change: @escaping @Sendable () -> Void) {
        guard self.change == nil else { return }
        self.change = change
        PHPhotoLibrary.shared().register(self)
    }
    func photoLibraryDidChange(_ change: PHChange) { self.change?() }

    private func list(_ assets: PHFetchResult<PHAsset>) -> [PhotoItem] {
        var items = [PhotoItem]()
        assets.enumerateObjects { asset, _, _ in
            guard asset.mediaType == .image || asset.mediaType == .video else { return }
            items.append(PhotoItem(id: asset.localIdentifier, version: Self.version(asset), created: asset.creationDate))
        }
        return items
    }
    private func album(_ id: String) -> PHAssetCollection? {
        PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject
    }
    func items(_ ids: Set<String>) -> [PhotoItem] {
        ids.isEmpty ? [] : list(PHAsset.fetchAssets(withLocalIdentifiers: Array(ids), options: nil))
    }
    func items(album id: String) -> [PhotoItem]? { album(id).map { list(PHAsset.fetchAssets(in: $0, options: nil)) } }
    func holds(_ id: String, album: String) -> Bool {
        guard let album = self.album(album) else { return false }
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "localIdentifier == %@", id)
        return PHAsset.fetchAssets(in: album, options: options).count > 0
    }
    /// Photos streams the original to disk, fetching it from iCloud when needed.
    func export(_ id: String, to path: String) async throws -> String {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else { throw NoOriginal() }
        let all = PHAssetResource.assetResources(for: asset)
        let order: [PHAssetResourceType] = asset.mediaType == .video ? [.fullSizeVideo, .video] : [.fullSizePhoto, .photo]
        guard let resource = order.lazy.compactMap({ type in all.first { $0.type == type } }).first else {
            throw NoOriginal()
        }
        try? FileManager.default.removeItem(atPath: path)
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        try await PHAssetResourceManager.default().writeData(for: resource, toFile: URL(fileURLWithPath: path), options: options)
        // Edited versions are named "FullSizeRender". Keep the name people know.
        let known = all.first { $0.type == .photo || $0.type == .video }?.originalFilename ?? resource.originalFilename
        let ext = asset.mediaType == .video ? "mov" : (resource.originalFilename as NSString).pathExtension
        return (known as NSString).deletingPathExtension + (ext.isEmpty ? "" : "." + ext)
    }
}
private struct Picture: @unchecked Sendable { let image: NSImage }
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false
    func first() -> Bool { lock.withLock { defer { used = true }; return !used } }
}

/// Keeps the copies in step with Photos. One pass at a time, in small batches.
@MainActor final class PhotoLibrary: ObservableObject {
    /// The person's choice. Nothing leaves Photos before it is on.
    @Published private(set) var on = prefs.bool(forKey: "photoLibrary") { didSet { prefs.set(on, forKey: "photoLibrary") } }
    @Published var info = LibraryInfo()
    @Published var total = 0
    @Published var left = 0
    // What it is waiting for, in words. Empty while all is well.
    @Published var waiting = ""
    @Published var problem = ""
    @Published var turning = false
    // False until the first answer after launch.
    @Published private(set) var loaded = false
    // Photos that couldn't be copied in this pass. They are tried again later.
    @Published private(set) var missed = 0
    @Published private(set) var limited = false
    /// A removal that isn't finished: "off", or "limit" when agents were also limited to one
    /// folder. Saved first, so quitting can't leave copies behind unnoticed.
    @Published private(set) var removal = prefs.string(forKey: "photoLibraryRemoving") ?? "" { didSet { prefs.set(removal, forKey: "photoLibraryRemoving") } }
    var removing: Bool { !removal.isEmpty }
    // Copies of photos Blood Drive can't see any more, when there are too many to remove unasked.
    @Published var gone = [String]()
    // An agent may have asked for originals while the library was off.
    var changed: () -> Void = {}
    var allowed: () -> Bool = { true }
    /// Called before copies are taken back, so nothing an agent asked for is sent after that.
    var leaving: () -> Void = {}
    // Every step is saved as it goes, so a running one can be cut short.
    var halt: () -> Void = {}
    let source: PhotoSource
    private let ask: ([String], Bool) async throws -> Data
    private(set) var running = false
    private var again = false
    private var stopping = false
    private var quitting = false
    private var timer: DispatchWorkItem?
    private var due = Date.distantFuture
    private var quietPass = Date.distantPast
    // Photos that failed, such as an iCloud download. Tried again later.
    private var resting = [String: Date]()
    var batch = 32
    var replan = 60.0
    private var tidied = Date()
    var pause: Double = 1

    init(_ source: PhotoSource, _ ask: @escaping ([String], Bool) async throws -> Data) {
        self.source = source
        self.ask = ask
    }
    private struct Known: Decodable { var stage: String; var known: [String: String]; var shortage: String? }
    private struct Removed: Decodable { var removed: Int; var stuck: Int? }
    private struct Added: Decodable { var added, leftOut: Int }
    private struct Reply<T: Decodable>: Decodable { var data: T }
    private func request<T: Decodable>(_ args: [String]) async throws -> T {
        try JSONDecoder().decode(Reply<T>.self, from: try await ask(args, true)).data
    }

    func start() {
        if removing { Task { await turnOff() }; return }
        // Also when it is off. Copies that are still in Drive must never be out of sight.
        Task {
            if let now: LibraryInfo = try? await request(["library-status"]) { info = now; loaded = true }
        }
        guard on else { return }
        source.watch { [weak self] in DispatchQueue.main.async { self?.soon() } }
        soon(4)
    }
    func stop() { quitting = true; timer?.cancel() }
    func resume() {
        quitting = false
        if removing { Task { await turnOff() } } else if on { soon(2) }
    }

    /// The one question before anything leaves Photos.
    func turnOn(shared: String? = nil) {
        guard !turning, !on, !removing else { return }
        turning = true
        problem = ""
        Task {
            defer { turning = false }
            let access = await source.ask()
            guard access != .none else {
                problem = "Allow Photos access for Blood Drive in System Settings → Privacy & Security → Photos."
                return
            }
            let source = source, count = await Task.detached { source.count() }.value
            guard await Self.ask("Let agents see your photos?", Self.promise(count, access, shared: shared), action: "Start", danger: shared != nil) else { return }
            await begin()
        }
    }
    /// A question opened inside a task holds up the main queue, and with it all syncing,
    /// for as long as it is open. Opened from the run loop, it doesn't.
    static func ask(_ title: String, _ detail: String, action: String, danger: Bool) async -> Bool {
        await withCheckedContinuation { answer in
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated { answer.resume(returning: confirm(title, detail, action: action, danger: danger)) }
            }
        }
    }
    static func promise(_ count: Int, _ access: PhotoAccess, shared: String? = nil) -> String {
        (shared.map { "“\($0)” may be shared. Everyone you share it with will see these photos too.\n\n" } ?? "")
            + "Blood Drive puts a small copy of \(access == .some ? "the \(plural(count, "item")) you allowed" : "all \(count.formatted()) photos and videos") in Google Drive, about \(bytes(Int64(count) * 200_000)), with descriptions so agents can search them. Videos become one still picture.\n\n"
            + "When an agent asks for a full-size original, it’s sent by itself, within your daily limit.\n\n"
            + "Location is removed. Hidden photos stay out, and so do pictures that seem to show a password, as far as this Mac can tell. Nothing in Photos changes. You can remove the small copies at any time. Originals that were sent stay in Agent Workspace until you delete them."
    }
    func begin(again: Bool = false) async {
        do {
            info = try await request(["library-on"] + (again ? ["again"] : []))
            loaded = true
            on = true
            changed()
            start()
            soon(0)
        } catch { problem = error.localizedDescription }
    }
    /// Take every copy back out of Google Drive. True when that worked. `limit` also takes
    /// the page beside the synced folders. `forget` is for a folder the person deleted.
    @discardableResult func turnOff(limit: Bool = false, forget: Bool = false) async -> Bool {
        guard !turning else { return false }
        turning = true
        stopping = true
        problem = ""
        defer { turning = false; stopping = false }
        if limit || !removing { removal = limit ? "limit" : "off" }
        on = false
        leaving()
        timer?.cancel()
        timer = nil
        due = .distantFuture
        // Let the pass end, so nothing arrives after the removal.
        halt()
        while running { try? await Task.sleep(nanoseconds: 100_000_000) }
        do {
            let _: Removed = try await request(["library-off"] + (removal == "limit" ? ["limit"] : []) + (forget ? ["forget"] : []))
            removal = ""
            info = LibraryInfo()
            total = 0
            left = 0
            missed = 0
            waiting = ""
            gone = []
            resting = [:]
            changed()
            return true
        } catch {
            // It stays unfinished, also after a relaunch, until every copy is out.
            tryRemovalLater()
            guard !quitting else { return false }
            problem = error.localizedDescription
            info = (try? await request(["library-status"])) ?? info
            return false
        }
    }
    func retryRemoval() { Task { await turnOff() } }
    /// Drive may be offline. What the person took back has to go without another click.
    private func tryRemovalLater() {
        timer?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, removing, !quitting else { return }
            Task { await self.turnOff() }
        }
        timer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + patience, execute: work)
    }
    var patience = 600.0
    func forget() {
        guard confirm("Is the Photo Library folder deleted?",
            "Blood Drive can’t find it, so it can’t remove the copies. If you moved it, choose Cancel and delete that folder in Google Drive first. After this, Blood Drive no longer keeps track of those copies.",
            action: "It’s deleted", danger: true) else { return }
        Task { await turnOff(forget: true) }
    }
    /// The folder in Drive was moved or removed. Begin with a new one.
    func startOver() {
        guard !turning, confirm("Start the photo copies again?",
            "If the old Photo Library folder is still there, Blood Drive goes on with it. Otherwise it makes a new one and copies everything again. If you moved the old folder somewhere else, its copies stay there until you delete them in Google Drive.",
            action: "Start again") else { return }
        turning = true
        problem = ""
        Task { await begin(again: true); turning = false }
    }
    func removeGone() {
        let ids = gone
        guard !ids.isEmpty, confirm("Remove \(plural(ids.count, "copy")) from Google Drive?",
            "Blood Drive can’t find these photos in Photos any more. They may be deleted, hidden, or outside the photos you allowed. Nothing in Photos changes.",
            action: "Remove copies", danger: true) else { return }
        approve(ids)
    }
    func approve(_ ids: [String]) {
        gone = []
        approved.formUnion(ids)
        soon(0)
    }
    // Kept until it is done, so nobody has to answer twice.
    private var approved = Set(prefs.stringArray(forKey: "photoCopiesToRemove") ?? []) {
        didSet { if approved != oldValue { prefs.set(approved.sorted(), forKey: "photoCopiesToRemove") } }
    }

    func soon(_ delay: Double = 20) {
        guard on, !quitting else { return }
        // Photos reports changes all day. After a pass that found nothing, look less often.
        let wait = delay == 20 ? max(delay, 180 + quietPass.timeIntervalSinceNow) : delay
        let at = Date().addingTimeInterval(wait)
        guard at < due || timer == nil else { return }
        timer?.cancel()
        due = at
        let work = DispatchWorkItem { [weak self] in self?.pass() }
        timer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
    }
    private var going: Bool { on && !quitting && !stopping }
    private func pass() {
        timer = nil
        due = .distantFuture
        guard going else { return }
        if running { again = true; return }
        running = true
        again = false
        Task {
            var retry = 0.0
            do { retry = try await copy() } catch {
                if going { waiting = error.localizedDescription; retry = 900 }
                if let now: LibraryInfo = try? await request(["library-status"]) { info = now; loaded = true }
            }
            if info.on { loaded = true }
            running = false
            if retry > 0 { soon(retry) }
            if again { again = false; soon(retry > 0 ? retry : 2) }
        }
    }
    /// Returns how long to wait before trying again, or 0 when there is nothing left to do.
    private func copy() async throws -> Double {
        guard allowed() else { waiting = "Paused"; return 300 }
        let source = source
        guard source.access() != .none else {
            waiting = "Photos access is off. Allow it in System Settings → Privacy & Security → Photos."
            return 3600
        }
        let known: Known = try await request(["library-known"])
        guard going else { return 0 }
        let planned = Date()
        let plan = await Task.detached(priority: .utility) { source.plan(known.known) }.value
        total = plan.total
        limited = source.access() == .some
        // Copies found missing along the way are not in this plan.
        var more = false
        let out = try await forget(plan, known.known.count, known.stage), stuck = out.stuck ?? 0
        if out.removed > 0 {
            // Their pages and contact sheets change now, not when everything else is done.
            info = try await request(["library-work", "20", plan.missing.isEmpty ? "whole" : "partial"])
            more = (info.again ?? 0) > 0
        }
        if let shortage = known.shortage, !shortage.isEmpty { waiting = shortage; return 900 }
        let now = Date()
        resting = resting.filter { $0.value > now }
        let todo = plan.missing.filter { resting[$0] == nil }
        left = todo.count
        waiting = ""
        if todo.isEmpty { quietPass = now }
        missed = plan.missing.count - todo.count
        for start in stride(from: 0, to: todo.count, by: batch) {
            guard going else { return 0 }
            guard allowed() else { waiting = "Paused"; return 300 }
            // Something changed in Photos. A photo hidden just now must not wait for thousands of others.
            if again, !approved.isEmpty || Date().timeIntervalSince(planned) > replan { return 1 }
            let ids = Array(todo[start..<min(start + batch, todo.count)])
            let made = await render(ids, known.stage)
            for id in made.failed { resting[id] = Date().addingTimeInterval(3000) }
            missed += made.failed.count
            defer { for copy in made.copies { unlink(copy.file) } }
            guard going else { return 0 }
            if !made.copies.isEmpty {
                let file = known.stage + "/library-" + UUID().uuidString + ".json"
                try JSONEncoder().encode(made.copies).write(to: URL(fileURLWithPath: file))
                defer { unlink(file) }
                let _: Added = try await request(["library-add", file])
            }
            left = max(0, todo.count - start - ids.count)
            // Pages follow along, so agents can start with the newest months.
            if Date().timeIntervalSince(tidied) > 150 {
                guard going else { return 0 }
                info = try await request(["library-work", "15", "partial"])
                if (info.again ?? 0) > 0 { more = true }
                tidied = Date()
            } else { info = try await request(["library-status"]) }
        }
        if more, going { return 5 }
        let rest = try await finish()
        // Look again a few times a day even if Photos stays quiet, and check what is in Drive.
        if stuck > 0, going { waiting = "\(plural(stuck, "copy")) couldn’t be removed from Google Drive yet. Trying again soon."; return 900 }
        return rest > 0 ? rest : going && !again ? (missed > 0 ? 3600 : 21_600) : 0
    }
    /// Pages first, then descriptions, for as long as this Mac has room for it.
    private func finish() async throws -> Double {
        var idle = 0
        while going, !again {
            guard allowed() else { waiting = "Paused"; return 300 }
            info = try await request(["library-work", "45", missed > 0 ? "partial" : "whole"])
            if (info.again ?? 0) > 0 { return 5 }
            if (info.pages ?? 0) == 0, (info.undescribed ?? 0) == 0 { return 0 }
            if (info.described ?? 0) == 0 {
                idle += 1
                // Pages wait until a month settles. After that, this Mac is simply busy.
                if idle > 3 { return 900 }
                try? await Task.sleep(nanoseconds: UInt64(40 * pause * 1_000_000_000))
            } else {
                idle = 0
                try? await Task.sleep(nanoseconds: UInt64(4 * pause * 1_000_000_000))
            }
        }
        return 0
    }
    /// Remove copies of deleted or hidden photos, but never because Photos was hard to read.
    private func forget(_ plan: PhotoPlan, _ known: Int, _ stage: String) async throws -> Removed {
        let none = Removed(removed: 0)
        guard !plan.gone.isEmpty else { gone = []; approved = []; return none }
        let source = source, ids = plan.gone
        let absent = await Task.detached(priority: .utility) { source.absent(ids) }.value
        guard !absent.isEmpty else { gone = []; approved = []; return none }
        let few = plan.total > 0 && source.access() == .full && absent.count <= max(100, known / 10)
        let now = few ? absent : absent.filter(approved.contains)
        approved.formIntersection(absent)
        gone = few ? [] : absent.filter { !now.contains($0) }
        guard !now.isEmpty, going else { return none }
        let file = stage + "/library-" + UUID().uuidString + ".json"
        try JSONEncoder().encode(now).write(to: URL(fileURLWithPath: file))
        defer { unlink(file) }
        let done: Removed = try await request(["library-drop", file])
        if done.stuck ?? 0 == 0 { approved.subtract(now) }
        return done
    }
    /// Four at once. Each picture is written to disk and let go before the next one.
    /// Plain tasks: an optimized build of a task group crashed here (Swift 6.4.2).
    private func render(_ ids: [String], _ folder: String) async -> (copies: [PhotoCopy], failed: [String]) {
        let source = source, turn = Turn(ids)
        let tasks = (0..<4).map { _ in
            Task.detached(priority: .utility) { () -> ([PhotoCopy], [String]) in
                var copies = [PhotoCopy](), failed = [String]()
                while let id = turn.next() {
                    do { if let copy = try await source.render(id, to: folder) { copies.append(copy) } } catch { failed.append(id) }
                }
                return (copies, failed)
            }
        }
        var copies = [PhotoCopy](), failed = [String]()
        for task in tasks {
            let part = await task.value
            copies += part.0
            failed += part.1
        }
        return (copies, failed)
    }
    private final class Turn: @unchecked Sendable {
        private let lock = NSLock()
        private var rest: ArraySlice<String>
        init(_ ids: [String]) { rest = ids[...] }
        func next() -> String? { lock.withLock { rest.popFirst() } }
    }

    #if TESTING
    /// Invented numbers for screenshots.
    func sample(_ info: LibraryInfo, total: Int, left: Int, on: Bool = true, missed: Int = 0, removal: String = "") { self.missed = missed; self.removal = removal; loaded = true; self.on = on; self.info = info; self.total = total; self.left = left }
    #endif

    // MARK: Words for the page

    var title: String {
        if removing || !on && info.on { return "Photo previews in Drive" }
        if !on { return "Photo library" }
        if left > 0 { return "Copying photo previews" }
        return limited ? "Previews of selected photos" : "Photo library previews"
    }
    var detail: String {
        if removing { return problem.isEmpty ? "Removing them. If you quit, this goes on the next time Blood Drive opens." : info.lost == true ? "Blood Drive can’t find the Photo Library folder." : "Not all of them could be removed yet. Blood Drive keeps trying." }
        if !on, info.on { return "\(plural(info.count ?? 0, "copy")) are still there, but photos are off." }
        if !on { return "Share searchable previews. Requested originals are sent automatically." }
        if !loaded { return "Checking…" }
        if info.lost == true { return "The Photo Library folder in Google Drive was moved or removed." }
        if !info.on { return "The copies didn’t start. Nothing is being sent." }
        if !waiting.isEmpty { return waiting }
        let count = info.count ?? 0
        if left > 0 { return "\(count.formatted()) of \(total.formatted()) copied to Drive." }
        var parts = [plural(count, "item"), bytes(info.bytes ?? 0)]
        if missed > 0 { parts.append("\(missed.formatted()) couldn’t be copied. Trying again later") }
        if let more = info.undescribed, more > 0 { parts.append("Describing \(more.formatted()) more in the background") }
        else if (info.pages ?? 0) > 0 { parts.append("Updating the index") }
        if let out = info.leftOut, out > 0 { parts.append("\(out.formatted()) left out") }
        return parts.joined(separator: "  ·  ")
    }
    /// Its folder is missing, or a start was cut short.
    var needsStart: Bool { on && (info.lost == true || loaded && !info.on) }
    var fine: Bool { waiting.isEmpty && !needsStart && !removing && (on || !info.on) }
    var needsAttention: Bool { !fine || !problem.isEmpty || !gone.isEmpty || missed > 0 }
    var progress: Double? { on && left > 0 && total > 0 && waiting.isEmpty ? min(1, Double(info.count ?? 0) / Double(total)) : nil }
}

struct LibraryRow: View {
    @ObservedObject var library: PhotoLibrary
    @EnvironmentObject var w: WorkspaceModel
    // The name of the folder around everything, if it may be shared.
    var shared: String?
    var inSettings = false
    var body: some View {
        Setting(library.fine ? "photo.on.rectangle.angled" : "exclamationmark.circle", library.title, library.detail) {
            if library.turning { ProgressView().controlSize(.mini) }
            else if library.removing {
                if library.info.lost == true { Button("It’s deleted…") { library.forget() }.buttonStyle(Press(.flat, small: true)) }
                Button("Try again") { library.retryRemoval() }.buttonStyle(Press(small: true))
            } else if !library.on, library.info.on { Button("Remove…") { if confirm("Remove the small photo copies from Google Drive?", "Nothing in Photos changes.", action: "Remove copies", danger: true) { library.retryRemoval() } }.buttonStyle(Press(small: true)) }
            else if !library.on && inSettings { Button("Start…") { library.turnOn(shared: shared) }.buttonStyle(Press(.primary, small: true)) }
            else {
                if library.on && inSettings {
                    Button("Remove previews…") { w.removeLibrary() }.buttonStyle(Press(.flat, small: true))
                }
                if library.needsStart { Button("Start again") { library.startOver() }.buttonStyle(Press(small: true)) }
            }
        }
        if let value = library.progress {
            ProgressView(value: value).progressViewStyle(.linear).padding(.leading, 48).padding(.trailing, 17).padding(.bottom, 14)
                .accessibilityLabel("Photos copied")
        }
        if !library.problem.isEmpty { Line(inset: 48); Hint("exclamationmark.circle", library.problem, "", Ink.caution).padding(.horizontal, 17).padding(.vertical, 12) }
        if !library.gone.isEmpty {
            Line(inset: 48)
            Setting("questionmark.circle", "\(plural(library.gone.count, "copy")) without a photo",
                "Blood Drive can no longer find these in Photos. They stay in Google Drive until you decide.") {
                Button("Remove copies…") { library.removeGone() }.buttonStyle(Press(small: true))
            }
        }
    }
}
