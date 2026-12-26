import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A photo or video added to a message. The app keeps its own copy, so moving the original doesn't break the chat.
public struct Attachment: Codable, Identifiable, Hashable {
    public var id = UUID()
    public var name: String
    /// The app's copy of the original file.
    public var path: String
    /// Smaller JPEGs the agents look at: one for a photo, several moments for a video.
    public var frames: [String]
    /// When each frame happens, in seconds. Empty for a photo.
    public var times: [Double] = []
    public var duration: Double?

    public var isVideo: Bool { duration != nil }

    public static func canRead(_ url: URL) -> Bool {
        guard let t = UTType(filenameExtension: url.pathExtension) else { return false }
        return t.conforms(to: .image) || t.conforms(to: .movie)
    }

    /// Copies the file into `dir` and prepares what the agents will see.
    public static func make(from url: URL, in dir: URL) async throws -> Attachment {
        let id = UUID(), home = dir.appendingPathComponent(id.uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            let copy = home.appendingPathComponent(url.lastPathComponent)
            try await copyWithoutLocation(url, copy)
            var a = Attachment(id: id, name: url.lastPathComponent, path: copy.path, frames: [])
            if UTType(filenameExtension: url.pathExtension)?.conforms(to: .movie) == true {
                try await a.sample(copy, home)
            } else {
                guard let src = CGImageSourceCreateWithURL(copy as CFURL, nil),
                      let img = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: 1568] as CFDictionary) else { throw TurnError.failed("\(url.lastPathComponent) couldn't be read as a photo.") }
                a.frames = [try save(img, home.appendingPathComponent("view.jpg"))]
            }
            return a
        } catch {
            try? FileManager.default.removeItem(at: home)
            throw error
        }
    }

    /// Agents may build the file into something public, so where it was taken doesn't come along.
    private static func copyWithoutLocation(_ from: URL, _ to: URL) async throws {
        if let src = CGImageSourceCreateWithURL(from as CFURL, nil), let type = CGImageSourceGetType(src),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any], props[kCGImagePropertyGPSDictionary] != nil {
            // Lossless where the format allows it, otherwise written again at full size.
            if let d = CGImageDestinationCreateWithURL(to as CFURL, type, CGImageSourceGetCount(src), nil),
               CGImageDestinationCopyImageSource(d, src, [kCGImageMetadataShouldExcludeGPS: true] as CFDictionary, nil), !hasLocation(to) { return }
            try? FileManager.default.removeItem(at: to)
            guard let d = CGImageDestinationCreateWithURL(to as CFURL, type, 1, nil) else { throw TurnError.failed("Couldn't remove the location from \(from.lastPathComponent), so it wasn't added.") }
            CGImageDestinationAddImageFromSource(d, src, 0, [kCGImagePropertyGPSDictionary: kCFNull!, kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
            guard CGImageDestinationFinalize(d), !hasLocation(to) else { throw TurnError.failed("Couldn't remove the location from \(from.lastPathComponent), so it wasn't added.") }
            return
        }
        if UTType(filenameExtension: from.pathExtension)?.conforms(to: .movie) == true, try await movieHasLocation(from) {
            let type: AVFileType = from.pathExtension.lowercased() == "mov" ? .mov : .mp4
            guard let e = AVAssetExportSession(asset: AVURLAsset(url: from), presetName: AVAssetExportPresetPassthrough) else { throw TurnError.failed("Couldn't remove the location from \(from.lastPathComponent), so it wasn't added.") }
            e.metadataItemFilter = .forSharing(); e.outputURL = to; e.outputFileType = type
            await e.export()
            let clean = e.status == .completed ? try await !movieHasLocation(to) : false
            guard clean else { throw TurnError.failed("Couldn't remove the location from \(from.lastPathComponent), so it wasn't added.") }
            return
        }
        try FileManager.default.copyItem(at: from, to: to)
    }

    public static func locationRemoved(_ a: Attachment) async -> Bool {
        let u = URL(fileURLWithPath: a.path)
        return a.isVideo ? ((try? await movieHasLocation(u)) == false) : !hasLocation(u)
    }

    static func hasLocation(_ url: URL) -> Bool {
        guard let s = CGImageSourceCreateWithURL(url as CFURL, nil), let p = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any] else { return false }
        return p[kCGImagePropertyGPSDictionary] != nil
    }

    static func movieHasLocation(_ url: URL) async throws -> Bool {
        let asset = AVURLAsset(url: url)
        var items = try await asset.load(.metadata)
        for f in try await asset.load(.availableMetadataFormats) { items += try await asset.loadMetadata(for: f) }
        return items.contains { ($0.identifier?.rawValue ?? "").lowercased().contains("location") || ($0.identifier?.rawValue ?? "").contains("%A9xyz") || $0.commonKey == .commonKeyLocation }
    }

    private mutating func sample(_ url: URL, _ home: URL) async throws {
        let asset = AVURLAsset(url: url)
        let length = try await asset.load(.duration).seconds
        guard length.isFinite, length > 0, try await !asset.loadTracks(withMediaType: .video).isEmpty else {
            throw TurnError.failed("\(name) has no picture to show the agents.")
        }
        duration = length
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 1024, height: 1024)
        let slack = CMTime(seconds: 0.25, preferredTimescale: 600)
        gen.requestedTimeToleranceBefore = slack; gen.requestedTimeToleranceAfter = slack
        let count = min(12, max(4, Int(length / 2)))
        for i in 0..<count {
            let t = length * (Double(i) + 0.5) / Double(count)
            guard let shot = try? await gen.image(at: CMTime(seconds: t, preferredTimescale: 600)) else { continue }
            frames.append(try Self.save(shot.image, home.appendingPathComponent("frame\(i + 1).jpg")))
            times.append(t)
        }
        if frames.isEmpty { throw TurnError.failed("\(name) couldn't be read as a video.") }
    }

    private static func save(_ image: CGImage, _ url: URL) throws -> String {
        guard let d = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(d, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(d) else { throw CocoaError(.fileWriteUnknown) }
        return url.path
    }

    public static func clock(_ s: Double) -> String { String(format: "%d:%02d", Int(s.rounded()) / 60, Int(s.rounded()) % 60) }

    /// How the agents read about it, next to the pictures themselves.
    var note: String {
        guard let duration else { return "[Photo \"\(name)\", original at \(path)]" }
        return "[Video \"\(name)\", \(Self.clock(duration)) long, original at \(path). You see still frames from it, not motion, and can't hear its sound.]"
    }

    /// Content blocks for the Claude API.
    var blocks: [[String: Any]] {
        var out: [[String: Any]] = [["type": "text", "text": note]]
        for (i, f) in frames.enumerated() {
            guard let d = FileManager.default.contents(atPath: f) else { continue }
            if i < times.count { out.append(["type": "text", "text": "Frame at \(Self.clock(times[i])):"]) }
            out.append(["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": d.base64EncodedString()]])
        }
        return out
    }
}
