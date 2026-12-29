import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import AppKit

// Synthetic media for test_workspace.py. Coordinates are invented.
@main enum Fixtures {
    static func picture(_ width: Int, _ height: Int, _ seed: Int) -> CGImage {
        let c = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        for i in 0..<24 {
            c.setFillColor(CGColor(srgbRed: CGFloat((i * 37 + seed * 11) % 255) / 255, green: CGFloat((i * 71 + seed) % 255) / 255, blue: 0.4, alpha: 1))
            c.fill(CGRect(x: i * width / 24, y: 0, width: width / 24 + 1, height: height))
        }
        return c.makeImage()!
    }
    static func jpeg(_ path: String, _ width: Int, _ height: Int, gps: Bool, seed: Int = 0, type: UTType = .jpeg, place: Bool = false) {
        let d = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, type.identifier as CFString, 1, nil)!
        var info: [CFString: Any] = [kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:05:04 10:11:12"]]
        if gps {
            info[kCGImagePropertyGPSDictionary] = [kCGImagePropertyGPSLatitude: 12.5, kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 45.25, kCGImagePropertyGPSLongitudeRef: "E"]
        }
        if place { info[kCGImagePropertyIPTCDictionary] = [kCGImagePropertyIPTCCity: "Exampleville", kCGImagePropertyIPTCSubLocation: "12 Example Street"] }
        CGImageDestinationAddImage(d, picture(width, height, seed), info as CFDictionary)
        precondition(CGImageDestinationFinalize(d))
    }
    /// A picture with readable words, like a screenshot of a note.
    static func note(_ path: String, _ words: String, _ size: NSSize = NSSize(width: 1000, height: 400), _ font: CGFloat = 40) {
        let image = NSImage(size: size, flipped: true) { box in
            NSColor.white.setFill()
            box.fill()
            (words as NSString).draw(at: NSPoint(x: 40, y: 40), withAttributes: [.font: NSFont.systemFont(ofSize: font), .foregroundColor: NSColor.black])
            return true
        }
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        let data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.9])!
        try! data.write(to: URL(fileURLWithPath: path))
    }
    static func main() async throws {
        let dir = CommandLine.arguments[1]
        if CommandLine.arguments.count == 4, dir == "refer" {
            // A movie with no frames of its own. It points at another local file.
            let from = AVURLAsset(url: URL(fileURLWithPath: CommandLine.arguments[2]))
            let movie = AVMutableMovie()
            let track = try await from.loadTracks(withMediaType: .video)[0]
            let copy = movie.addMutableTrack(withMediaType: .video, copySettingsFrom: track)!
            try copy.insertTimeRange(CMTimeRange(start: .zero, duration: try await from.load(.duration)), of: track, at: .zero, copySampleData: false)
            try movie.writeHeader(to: URL(fileURLWithPath: CommandLine.arguments[3]), fileType: .mov, options: .addMovieHeaderToDestination)
            return
        }
        if CommandLine.arguments.count == 4, dir == "facts" {
            // Report location evidence for the test, independently of the worker.
            let url = URL(fileURLWithPath: CommandLine.arguments[2])
            if CommandLine.arguments[3] == "photo" {
                let s = CGImageSourceCreateWithURL(url as CFURL, nil)!
                let p = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as! [CFString: Any]
                let iptc = p[kCGImagePropertyIPTCDictionary] as? [CFString: Any]
                print(p[kCGImagePropertyGPSDictionary] == nil && iptc?[kCGImagePropertyIPTCCity] == nil && iptc?[kCGImagePropertyIPTCSubLocation] == nil ? "clean" : "located", p[kCGImagePropertyPixelWidth]!, p[kCGImagePropertyPixelHeight]!)
            } else {
                let a = AVURLAsset(url: url)
                let all = try await a.load(.metadata)
                let size = try await a.loadTracks(withMediaType: .video)[0].load(.naturalSize)
                print(all.contains { ($0.identifier?.rawValue ?? "").lowercased().contains("location") } ? "located" : "clean", Int(size.width), Int(size.height))
            }
            return
        }
        jpeg(dir + "/located.jpg", 3000, 2000, gps: true)
        jpeg(dir + "/plain.jpg", 2400, 1600, gps: false, seed: 5)
        note(dir + "/secret.jpg", "password: \"hunter2hunter2xyz\"")
        let filler = "The lake was quiet this morning and the boats stayed in the harbor."
        note(dir + "/long.jpg", ([String](repeating: filler, count: 9) + ["password: hunter2hunter2xyz"]).joined(separator: "\n"), NSSize(width: 1000, height: 600), 26)
        note(dir + "/card.jpg", "example.com\nUser Name\nsam\nPassword\nsunflower-7421-Rain", NSSize(width: 800, height: 500), 40)
        note(dir + "/signs.jpg", "Router settings\nPassword\nXk9@vLq2Tz!m", NSSize(width: 800, height: 400), 40)
        note(dir + "/slash.jpg", "Router settings\nPassword\nXk9/vLq2Tzm4", NSSize(width: 800, height: 400), 40)
        note(dir + "/login.jpg", "Reset password\nSent to sam.lee24@example.com\nSee example.com/help2 before 12/08/2026", NSSize(width: 1000, height: 400), 40)
        note(dir + "/social.jpg", "Pin to profile\n@janedoe99\nDrop a pin\n@cafe_roma", NSSize(width: 800, height: 400), 40)
        note(dir + "/plainnote.jpg", "Forgot your password?\nReset it on Monday 2026-08-14.\nPins and needles, 24 postcards", NSSize(width: 1000, height: 400), 40)
        // Readable at full size only. The second one stands in for the copy agents see.
        let small = [String](repeating: filler, count: 6).joined(separator: "\n") + "\npassword: hunter2hunter2xyz"
        note(dir + "/fine.jpg", small, NSSize(width: 4000, height: 3000), 22)
        jpeg(dir + "/place.jpg", 900, 600, gps: false, seed: 3, place: true)
        jpeg(dir + "/place.heic", 900, 600, gps: false, seed: 4, type: .heic, place: true)
        jpeg(dir + "/both.heic", 900, 600, gps: true, seed: 6, type: .heic, place: true)
        jpeg(dir + "/located.heic", 2000, 1500, gps: true, seed: 9, type: .heic)
        let url = URL(fileURLWithPath: dir + "/clip.mov")
        let w = try AVAssetWriter(outputURL: url, fileType: .mov)
        let place = AVMutableMetadataItem()
        place.identifier = .quickTimeMetadataLocationISO6709
        place.dataType = kCMMetadataDataType_QuickTimeMetadataLocation_ISO6709 as String
        place.value = "+12.5000+045.2500/" as NSString
        w.metadata = [place]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 1920, AVVideoHeightKey: 1080])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: 1920, kCVPixelBufferHeightKey as String: 1080])
        w.add(input)
        precondition(w.startWriting())
        w.startSession(atSourceTime: .zero)
        for i in 0..<30 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 2_000_000) }
            var b: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &b)
            CVPixelBufferLockBaseAddress(b!, [])
            memset(CVPixelBufferGetBaseAddress(b!)!, Int32(i * 8), CVPixelBufferGetDataSize(b!))
            CVPixelBufferUnlockBaseAddress(b!, [])
            adaptor.append(b!, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: 30))
        }
        input.markAsFinished()
        await w.finishWriting()
        precondition(w.status == .completed)
    }
}
