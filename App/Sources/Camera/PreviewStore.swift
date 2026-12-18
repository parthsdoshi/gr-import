import Foundation
import GRKit
import ImageIO
import SwiftUI
import UIKit

/// Fetches and caches the camera's preview JPEGs.
///
/// The grid and the exposure check both use `size=view` (720×480 on a GR IV). `thumb` has black
/// bars above and below the picture (jeph/gr-photo research/protocol/http-api.md §2.3), which
/// would read as crushed shadows in a histogram and look wrong cropped into a cell.
/// The camera's HTTP server is small, so at most three requests run at once, newest first, so
/// the cells on screen load before the ones a fast scroll flew past.
actor PreviewStore {
    private let client: CameraClient
    private let directory: URL
    private var inflight: [String: Task<Data, Error>] = [:]
    private let gate = RequestGate(limit: 3)

    init(client: CameraClient) {
        self.client = client
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        directory = caches.appendingPathComponent("previews", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func data(for file: CameraFile, size: PreviewSize = .view) async throws -> Data {
        let key = (file.id + "-" + size.rawValue).replacingOccurrences(of: "/", with: "_")
        if let t = inflight[key] { return try await t.value }
        let url = directory.appendingPathComponent(key)
        // Disk read and network both run in the task, off this actor, so one slow read
        // doesn't hold up every other cell's lookup.
        let t = Task<Data, Error>.detached(priority: .userInitiated) { [client, gate] in
            if let d = try? Data(contentsOf: url), !d.isEmpty { return d }
            await gate.acquire()
            do {
                let d = try await client.preview(file, size: size)
                await gate.release()
                try? d.write(to: url, options: .atomic)
                return d
            } catch {
                await gate.release()
                throw error
            }
        }
        inflight[key] = t
        defer { inflight[key] = nil }
        return try await t.value
    }

    /// Drops every cached preview (another camera has the same file names).
    func clear() {
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        DecodedPreviews.shared.removeAll()
    }
}

/// A decoded preview, before the photo's own orientation is applied.
final class DecodedPreview: @unchecked Sendable {
    let image: CGImage
    /// The preview's own EXIF Orientation tag, already applied to `image`.
    let embeddedOrientation: Int?

    init(image: CGImage, embeddedOrientation: Int?) {
        self.image = image
        self.embeddedOrientation = embeddedOrientation
    }

    /// The orientation still to apply, given the photo's orientation from `/info`.
    func pendingOrientation(info: Int?) -> Int {
        PreviewOrientation.pending(info: info, embedded: embeddedOrientation, width: image.width, height: image.height)
    }

    /// True when the upright picture is taller than wide.
    func isPortrait(info: Int?) -> Bool {
        let quarter = PreviewOrientation.isQuarterTurn(pendingOrientation(info: info))
        return quarter ? image.width > image.height : image.height > image.width
    }
}

/// Decoded previews in memory, so scrolling back up shows cells at once instead of decoding again.
final class DecodedPreviews: @unchecked Sendable {
    static let shared = DecodedPreviews()
    private let cache: NSCache<NSString, DecodedPreview> = {
        let c = NSCache<NSString, DecodedPreview>()
        c.totalCostLimit = 96 * 1024 * 1024   // bytes of decoded pixels
        return c
    }()

    static func key(_ file: CameraFile, maxPixel: CGFloat) -> NSString { "\(file.id)|\(Int(maxPixel))" as NSString }

    func get(_ file: CameraFile, maxPixel: CGFloat) -> DecodedPreview? {
        cache.object(forKey: Self.key(file, maxPixel: maxPixel))
    }

    func set(_ p: DecodedPreview, _ file: CameraFile, maxPixel: CGFloat) {
        cache.setObject(p, forKey: Self.key(file, maxPixel: maxPixel), cost: p.image.bytesPerRow * p.image.height)
    }

    func removeAll() { cache.removeAllObjects() }
}

enum ImageTools {
    /// Decodes a JPEG into a small image for display, with its own EXIF orientation applied.
    static func thumbnail(_ data: Data, maxPixel: CGFloat) -> DecodedPreview? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let embedded = (props?[kCGImagePropertyOrientation] as? NSNumber)?.intValue
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,   // decode here, off the main thread, not at first draw
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return DecodedPreview(image: cg, embeddedOrientation: embedded)
    }

    /// SwiftUI's orientation for an EXIF orientation value.
    static func orientation(_ exif: Int) -> Image.Orientation {
        switch exif {
        case 2: return .upMirrored
        case 3: return .down
        case 4: return .downMirrored
        case 5: return .leftMirrored
        case 6: return .right
        case 7: return .rightMirrored
        case 8: return .left
        default: return .up
        }
    }

    /// Luminance histogram of a preview JPEG, from a ≤400 px copy.
    static func histogram(_ data: Data) -> Histogram? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 400,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let w = cg.width, h = cg.height
        guard w > 0, h > 0 else { return nil }
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return drawn ? Histogram(rgba: pixels) : nil
    }
}
