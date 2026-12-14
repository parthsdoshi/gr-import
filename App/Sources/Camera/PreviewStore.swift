import Foundation
import GRKit
import ImageIO
import UIKit

/// Fetches and caches the camera's preview JPEGs.
///
/// The grid and the exposure check both use `size=view` (720×480 on a GR IV). `thumb` has black
/// bars above and below the picture (jeph/gr-photo research/protocol/http-api.md §2.3), which
/// would read as crushed shadows in a histogram and look wrong cropped into a cell.
/// The camera's HTTP server is small, so at most three requests run at once.
actor PreviewStore {
    private let client: CameraClient
    private let directory: URL
    private var inflight: [String: Task<Data, Error>] = [:]
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private let limit = 3

    init(client: CameraClient) {
        self.client = client
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        directory = caches.appendingPathComponent("previews", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func data(for file: CameraFile, size: PreviewSize = .view) async throws -> Data {
        let key = (file.id + "-" + size.rawValue).replacingOccurrences(of: "/", with: "_")
        let url = directory.appendingPathComponent(key)
        if let d = try? Data(contentsOf: url), !d.isEmpty { return d }
        if let t = inflight[key] { return try await t.value }
        let t = Task<Data, Error> { try await self.fetch(file, size: size, to: url) }
        inflight[key] = t
        defer { inflight[key] = nil }
        return try await t.value
    }

    /// Drops every cached preview (another camera has the same file names).
    func clear() {
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func fetch(_ file: CameraFile, size: PreviewSize, to url: URL) async throws -> Data {
        await acquire()
        defer { release() }
        let d = try await client.preview(file, size: size)
        try? d.write(to: url, options: .atomic)
        return d
    }

    private func acquire() async {
        if running < limit { running += 1; return }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in waiters.append(c) }
    }

    private func release() {
        if waiters.isEmpty { running -= 1 } else { waiters.removeFirst().resume() }
    }
}

enum ImageTools {
    /// Decodes a JPEG into a small, correctly rotated image for display.
    static func thumbnail(_ data: Data, maxPixel: CGFloat) -> UIImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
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
