import AVFoundation
import Darwin
import Foundation
import IOKit.ps
import ImageIO
import UniformTypeIdentifiers

/// A shortage on this Mac, not a fault in one item. Callers stop and resume later.
struct Pause: LocalizedError {
    let text: String
    init(_ message: String) { text = message }
    var errorDescription: String? { text }
}
/// This item can't be imported safely, however often it is tried.
struct Unsupported: LocalizedError {
    let text: String
    init(_ message: String) { text = message }
    var errorDescription: String? { text }
}
/// A movie can name other files to read its frames from. Agents can write to the
/// workspace, so never follow such a reference: it could copy a private file.
func movie(_ url: URL) -> AVURLAsset {
    AVURLAsset(url: url, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
}
/// The restriction alone doesn't stop every export, so check each track as well.
func containsItsFrames(_ asset: AVURLAsset) async throws -> Bool {
    let tracks = try await asset.load(.tracks)
    for track in tracks where !(try await track.load(.isSelfContained)) { return false }
    return !tracks.isEmpty
}

/// Resource checks between items. Work is always one file at a time.
enum Room {
    static let reserve: Int64 = 10_000_000_000
    private static func pressure() -> Int32 {
        #if TESTING
        if let raw = ProcessInfo.processInfo.environment["BLOOD_DRIVE_TEST_PRESSURE"], let n = Int32(raw) { return n }
        #endif
        var level: Int32 = 1
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 ? level : 1
    }
    private static func lowBattery() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
            let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return false }
        for source in list {
            guard let row = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? Object,
                row[kIOPSPowerSourceStateKey] as? String == kIOPSBatteryPowerValue,
                let now = row[kIOPSCurrentCapacityKey] as? Int, let most = row[kIOPSMaxCapacityKey] as? Int, most > 0
            else { continue }
            if now * 100 / most < 20 { return true }
        }
        return false
    }
    private static func free() -> Int64 {
        #if TESTING
        if let raw = ProcessInfo.processInfo.environment["BLOOD_DRIVE_TEST_FREE"], let n = Int64(raw) { return n }
        #endif
        var info = statfs()
        return statfs(home, &info) == 0 ? Int64(info.f_bavail) * Int64(info.f_bsize) : 0
    }
    /// The language model takes a few GB while it runs, so start it only when the
    /// Mac has room to spare. A pass is short, and the memory goes back after it.
    static func calm() -> Bool {
        let heat = ProcessInfo.processInfo.thermalState
        return pressure() <= 1 && heat != .serious && heat != .critical && !ProcessInfo.processInfo.isLowPowerModeEnabled && shortage() == nil
    }
    /// macOS reports 1 normal, 2 warning, 4 critical. A busy Mac can sit at 2
    /// all day, so only critical pressure stops this small, serial workload.
    static func shortage(_ bytes: Int64 = 0) -> String? {
        if pressure() >= 4 { return "Paused because memory is very low. Close some apps, then try again." }
        if free() < reserve + bytes { return "Paused to keep 10 GB of disk space free." }
        if lowBattery() { return "Paused because the battery is below 20%." }
        return nil
    }
    static func require(_ bytes: Int64) throws {
        var tries = 0
        while pressure() >= 4 && tries < 6 {
            #if TESTING
            tries = 6
            #else
            if tries == 0 { event("status", ["text": "Waiting for memory to free up…"]) }
            sleep(5)
            tries += 1
            #endif
        }
        if let reason = shortage(bytes) { throw Pause(reason) }
    }
}

/// Run one asynchronous system call from the worker's serial command loop.
private final class Box<T>: @unchecked Sendable { var value: Result<T, Error>? }
func waiting<T>(seconds: Double? = nil, _ work: @escaping @Sendable () async throws -> T) throws -> T {
    let box = Box<T>()
    let done = DispatchSemaphore(value: 0)
    let task = Task.detached {
        do { box.value = .success(try await work()) } catch { box.value = .failure(error) }
        done.signal()
    }
    if let seconds = seconds {
        guard done.wait(timeout: .now() + seconds) == .success else {
            task.cancel()
            throw Problem("The operation took too long.")
        }
    } else { done.wait() }
    guard let value = box.value else { throw Problem("The operation stopped.") }
    return try value.get()
}

struct MediaFacts: Sendable {
    var width, height: Int?
    var seconds: Double?
    var captured: String?
}
/// Google clears the date inside converted videos, which then reads as the start of 1970 or 1904.
func blankDate(_ date: Date) -> Bool { [0, -2_082_844_800].contains(date.timeIntervalSince1970) }
/// Cameras without a clock write zeros. Accept only a day that exists.
func realDate(_ text: String) -> Bool {
    let n = text.prefix(19).split(whereSeparator: { "-T:".contains($0) }).map { Int($0) ?? -1 }
    guard text.utf8.count >= 19, n.count == 6, (1900...9999).contains(n[0]), (1...12).contains(n[1]), n[2] >= 1, (0..<24).contains(n[3]),
        (0..<60).contains(n[4]), (0...60).contains(n[5]) else { return false }
    let leap = n[0] % 4 == 0 && (n[0] % 100 != 0 || n[0] % 400 == 0)
    return n[2] <= [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][n[1] - 1]
}
func mediaFacts(_ path: String, video: Bool) -> MediaFacts {
    let url = URL(fileURLWithPath: path)
    var facts = MediaFacts()
    if video {
        return (try? waiting {
            let asset = movie(url)
            var facts = MediaFacts()
            // A damaged movie can claim an endless length or an impossible size.
            let length = try await asset.load(.duration).seconds
            if length.isFinite, length >= 0, length < 1e9 { facts.seconds = (length * 100).rounded() / 100 }
            if let track = try await asset.loadTracks(withMediaType: .video).first {
                let (size, turn) = try await track.load(.naturalSize, .preferredTransform)
                let shown = size.applying(turn)
                let width = abs(shown.width), height = abs(shown.height)
                if width.isFinite, height.isFinite, width < 1e6, height < 1e6 {
                    facts.width = Int(width)
                    facts.height = Int(height)
                }
            }
            if let date = try await asset.load(.creationDate), let value = try await date.load(.dateValue),
                !blankDate(value) {
                facts.captured = ISO8601DateFormatter().string(from: value)
            }
            return facts
        }) ?? facts
    }
    guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
        let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return facts }
    let width = info[kCGImagePropertyPixelWidth] as? Int, height = info[kCGImagePropertyPixelHeight] as? Int
    let sideways = (info[kCGImagePropertyOrientation] as? Int ?? 1) >= 5
    facts.width = sideways ? height : width
    facts.height = sideways ? width : height
    if let exif = info[kCGImagePropertyExifDictionary] as? [CFString: Any],
        let raw = exif[kCGImagePropertyExifDateTimeOriginal] as? String, raw.utf8.count >= 19 {
        let parts = raw.prefix(19).split(separator: " ")
        if parts.count == 2 {
            let date = parts[0].replacingOccurrences(of: ":", with: "-") + "T" + parts[1]
            if realDate(date) { facts.captured = date }
        }
    }
    return facts
}

/// `unusable` can never work for this file. `failed` may be a passing fault.
enum PreviewResult { case made, unusable, failed }

/// Previews carry pixels only. No camera, date or location metadata is copied.
func makePreview(_ source: String, _ target: String, video: Bool) -> PreviewResult {
    #if TESTING
    if ProcessInfo.processInfo.environment["BLOOD_DRIVE_TEST_PREVIEW"] == "fail" { return .failed }
    #endif
    let input = URL(fileURLWithPath: source), output = URL(fileURLWithPath: target)
    func write(_ image: CGImage) -> PreviewResult {
        guard let sink = CGImageDestinationCreateWithURL(output as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { return .failed }
        CGImageDestinationAddImage(sink, image, [kCGImageDestinationLossyCompressionQuality: 0.78] as CFDictionary)
        return CGImageDestinationFinalize(sink) ? .made : .failed
    }
    if !video {
        // ImageIO decodes at the reduced size, so a 48 MP photo never fully expands.
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1600, kCGImageSourceShouldCache: false,
        ] as [CFString: Any] as CFDictionary
        return autoreleasepool {
            guard let file = CGImageSourceCreateWithURL(input as CFURL, nil),
                let image = CGImageSourceCreateThumbnailAtIndex(file, 0, options) else { return .unusable }
            return write(image)
        }
    }
    guard (try? waiting { try await containsItsFrames(movie(input)) }) == true else { return .unusable }
    if target.hasSuffix(".jpg") {
        guard let image = try? waiting({ () -> CGImage in
            let maker = AVAssetImageGenerator(asset: movie(input))
            maker.appliesPreferredTrackTransform = true
            maker.maximumSize = CGSize(width: 1280, height: 1280)
            return try await maker.image(at: .zero).image
        }) else { return .failed }
        return write(image)
    }
    return (try? waiting {
        guard let job = AVAssetExportSession(asset: movie(input), presetName: AVAssetExportPreset960x540) else { return .unusable }
        job.metadataItemFilter = .forSharing()
        job.shouldOptimizeForNetworkUse = true
        try await job.export(to: output, as: .mp4)
        return .made
    }) ?? .failed
}

/// Apple Photos originals can hold coordinates and place names. Remove both
/// without re-encoding pixels. If that is impossible, leave the item out.
func removeLocation(_ path: String) throws -> String {
    let url = URL(fileURLWithPath: path)
    if let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0,
        let type = CGImageSourceGetType(source) {
        guard hasLocation(source) else { return path }
        let refused = Unsupported("Couldn’t remove the location from this photo. It was left out.")
        let clean = path + "-clean", erased = path + "-erased"
        unlink(clean)
        unlink(erased)
        var input = source
        // ImageIO can report success on HEIC and still keep the coordinates.
        // Erasing them in place also keeps every image and HDR byte as it was.
        if [UTType.heic.identifier, UTType.heif.identifier].contains(type as String), hasCoordinates(source) {
            var data = try Data(contentsOf: url)
            guard eraseGPS(&data) else { throw refused }
            try data.write(to: URL(fileURLWithPath: erased))
            guard let next = CGImageSourceCreateWithURL(URL(fileURLWithPath: erased) as CFURL, nil),
                CGImageSourceGetCount(next) == CGImageSourceGetCount(source), !hasCoordinates(next) else {
                unlink(erased)
                throw refused
            }
            if !hasLocation(next) { return erased }
            input = next
        }
        defer { unlink(erased) }
        guard let sink = CGImageDestinationCreateWithURL(URL(fileURLWithPath: clean) as CFURL, type, 1, nil) else {
            throw Unsupported("Couldn’t remove the location from this photo format. It was left out.")
        }
        var options: [CFString: Any] = [kCGImageMetadataShouldExcludeGPS: true]
        if let tags = CGImageSourceCopyMetadataAtIndex(input, 0, nil), let kept = CGImageMetadataCreateMutableCopy(tags) {
            for tag in placeTags { CGImageMetadataRemoveTagWithPath(kept, nil, tag as CFString) }
            options[kCGImageDestinationMetadata] = kept
            options[kCGImageDestinationMergeMetadata] = false
        }
        var failure: Unmanaged<CFError>?
        let copied = CGImageDestinationCopyImageSource(sink, input, options as CFDictionary, &failure)
        failure?.release()
        guard copied, let check = CGImageSourceCreateWithURL(URL(fileURLWithPath: clean) as CFURL, nil),
            CGImageSourceGetCount(check) == CGImageSourceGetCount(source), !hasLocation(check) else {
            unlink(clean)
            throw refused
        }
        return clean
    }
    // AVFoundation identifies a movie by its extension, and staged files have none.
    let input = path + "-in.mov", clean = path + "-clean.mov"
    unlink(input)
    unlink(clean)
    guard link(path, input) == 0 else { throw Problem("Couldn’t prepare this video.") }
    defer { unlink(input) }
    do {
        try waiting {
            let asset = movie(URL(fileURLWithPath: input))
            guard try await containsItsFrames(asset), try await asset.load(.isPlayable),
                let job = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
                throw Unsupported("This file isn’t a supported photo or video.")
            }
            job.metadataItemFilter = .forSharing()
            try await job.export(to: URL(fileURLWithPath: clean), as: .mov)
            if try await tracksLocation(movie(URL(fileURLWithPath: clean))) {
                throw Unsupported("Couldn’t remove the location from this video. It was left out.")
            }
        }
    } catch {
        unlink(clean)
        throw error
    }
    return clean
}
/// Location can sit in the movie, in one track, or in a timed metadata track.
private func tracksLocation(_ asset: AVURLAsset) async throws -> Bool {
    func located(_ items: [AVMetadataItem]) -> Bool {
        items.contains { $0.identifier?.rawValue.lowercased().contains("location") == true }
    }
    if located(try await asset.load(.metadata)) { return true }
    for track in try await asset.load(.tracks) {
        if located(try await track.load(.metadata)) { return true }
        // Some drones and dashcams write their position as captions.
        if [.text, .subtitle, .closedCaption].contains(track.mediaType) { return true }
        guard track.mediaType == .metadata else { continue }
        for format in try await track.load(.formatDescriptions) {
            let names = CMMetadataFormatDescriptionGetIdentifiers(format) as? [String] ?? []
            if names.isEmpty || names.contains(where: { $0.lowercased().contains("location") }) { return true }
        }
    }
    return false
}
/// Drop the GPS directory from an embedded Exif block. The file keeps its
/// length and every image byte, so pixels, HDR data and dates are unchanged.
private func eraseGPS(_ data: inout Data) -> Bool {
    var bytes = [UInt8](data)
    let marker = Array("Exif\0\0".utf8)
    var found = false
    var at = 0
    while let hit = Data(bytes[at...]).range(of: Data(marker)) {
        let base = at + hit.upperBound
        at = base
        guard base + 8 <= bytes.count else { break }
        let little = bytes[base] == 0x49 && bytes[base + 1] == 0x49
        guard little || (bytes[base] == 0x4d && bytes[base + 1] == 0x4d) else { continue }
        func number(_ offset: Int, _ size: Int) -> Int? {
            guard offset >= base, offset + size <= bytes.count else { return nil }
            let part = bytes[offset..<offset + size]
            return (little ? Array(part.reversed()) : Array(part)).reduce(0) { $0 << 8 | Int($1) }
        }
        guard number(base + 2, 2) == 42, let start = number(base + 4, 4), let count = number(base + start, 2),
            count < 1000 else { continue }
        let table = base + start + 2
        let end = table + count * 12 + 4
        guard end <= bytes.count, let row = (0..<count).first(where: { number(table + $0 * 12, 2) == 0x8825 }),
            let offset = number(table + row * 12 + 8, 4), let entries = number(base + offset, 2), entries < 100 else { continue }
        let gps = base + offset
        guard gps + 2 + entries * 12 + 4 <= bytes.count else { continue }
        let sizes = [0, 1, 1, 2, 4, 8, 1, 1, 2, 4, 8, 4, 8]
        for i in 0..<entries {
            let entry = gps + 2 + i * 12
            guard let kind = number(entry + 2, 2), kind < sizes.count, let n = number(entry + 4, 4), n < 65_536 else { return false }
            let length = sizes[kind] * n
            if length > 4 {
                guard let value = number(entry + 8, 4), base + value + length <= bytes.count else { return false }
                for j in base + value..<base + value + length { bytes[j] = 0 }
            }
        }
        for j in gps..<gps + 2 + entries * 12 + 4 { bytes[j] = 0 }
        let from = table + (row + 1) * 12
        bytes.replaceSubrange(from - 12..<end - 12, with: Array(bytes[from..<end]))
        for j in end - 12..<end { bytes[j] = 0 }
        bytes[base + start + (little ? 0 : 1)] = UInt8((count - 1) & 255)
        bytes[base + start + (little ? 1 : 0)] = UInt8((count - 1) >> 8)
        found = true
    }
    data = Data(bytes)
    return found
}
private let placeTags = [
    "exif:GPSLatitude", "exif:GPSLongitude", "photoshop:City", "photoshop:State", "photoshop:Country", "Iptc4xmpCore:Location",
    "Iptc4xmpCore:CountryCode", "Iptc4xmpExt:LocationCreated", "Iptc4xmpExt:LocationShown",
]
private func hasCoordinates(_ source: CGImageSource) -> Bool {
    if let tags = CGImageSourceCopyMetadataAtIndex(source, 0, nil),
        CGImageMetadataCopyTagWithPath(tags, nil, "exif:GPSLatitude" as CFString) != nil { return true }
    let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    return !((info?[kCGImagePropertyGPSDictionary] as? Object)?.isEmpty ?? true)
}
/// Coordinates, or a place name typed or filled in by a photo app.
private func hasLocation(_ source: CGImageSource) -> Bool {
    if hasCoordinates(source) { return true }
    if let tags = CGImageSourceCopyMetadataAtIndex(source, 0, nil),
        placeTags.contains(where: { CGImageMetadataCopyTagWithPath(tags, nil, $0 as CFString) != nil }) { return true }
    let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    let iptc = info?[kCGImagePropertyIPTCDictionary] as? [CFString: Any] ?? [:]
    return [kCGImagePropertyIPTCCity, kCGImagePropertyIPTCSubLocation, kCGImagePropertyIPTCProvinceState,
        kCGImagePropertyIPTCCountryPrimaryLocationName, kCGImagePropertyIPTCCountryPrimaryLocationCode,
        kCGImagePropertyIPTCContentLocationCode, kCGImagePropertyIPTCContentLocationName].contains { iptc[$0] != nil }
}
