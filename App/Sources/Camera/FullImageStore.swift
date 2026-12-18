import Foundation
import GRKit
import ImageIO
import Photos
import UIKit

/// Full-size photos for the viewer, fetched only when a photo is opened.
///
/// A shot this app already imported comes from Photos (no camera needed). Otherwise the camera's
/// JPEG is downloaded into Caches (the last few are kept, so swiping back doesn't fetch again).
/// Either way it's decoded off the main thread to the screen's size, never at full resolution.
actor FullImageStore {
    private let client: CameraClient
    private let directory: URL
    private var inflight: [String: Task<URL, Error>] = [:]
    /// Separate from the grid previews' gate: two full-size downloads at once.
    private let gate = RequestGate(limit: 2)
    private let keepFiles = 16

    init(client: CameraClient) {
        self.client = client
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        directory = caches.appendingPathComponent("full", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// A local copy of the camera's JPEG, downloading it if needed. Cancelling the caller cancels the download.
    func file(for f: CameraFile) async throws -> URL {
        let key = f.id.replacingOccurrences(of: "/", with: "_")
        let url = directory.appendingPathComponent(key)
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            return url
        }
        let task: Task<URL, Error>
        if let t = inflight[key], !t.isCancelled {
            // A cancelled one (its page was swiped far away) isn't reused when the page comes back.
            task = t
        } else {
            let request = URLRequest(url: client.fileURL(f), timeoutInterval: 30)
            task = Task.detached(priority: .userInitiated) { [client, gate] in
                await gate.acquire()
                let fetched: (URL, URLResponse)
                do {
                    try Task.checkCancellation()
                    fetched = try await client.session.download(for: request)
                } catch {
                    await gate.release()
                    throw error
                }
                await gate.release()
                let (tmp, response) = fetched
                guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                    try? FileManager.default.removeItem(at: tmp)
                    throw CameraError.http(status: (response as? HTTPURLResponse)?.statusCode ?? 0, body: "")
                }
                try? FileManager.default.removeItem(at: url)
                try FileManager.default.moveItem(at: tmp, to: url)
                return url
            }
            inflight[key] = task
        }
        do {
            let result = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            if inflight[key] == task { inflight[key] = nil }
            prune()
            return result
        } catch {
            if inflight[key] == task { inflight[key] = nil }
            throw error
        }
    }

    /// Keeps the most recently used few files.
    private func prune() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey]),
              files.count > keepFiles else { return }
        let dated = files.map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
        for (u, _) in dated.sorted(by: { $0.1 > $1.1 }).dropFirst(keepFiles) {
            try? fm.removeItem(at: u)
        }
    }

    /// Drops the downloaded files (another camera has the same file names).
    func clear() {
        for t in inflight.values { t.cancel() }
        inflight = [:]
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
}

extension ImageTools {
    /// Decodes a full-size JPEG on disk to at most `maxPixel` on its long edge, with its EXIF
    /// orientation applied. ImageIO reads a reduced-size JPEG directly, so the full 26 MP bitmap
    /// is never in memory.
    static func downsample(_ url: URL, maxPixel: Int) -> DecodedPreview? {
        let srcOpts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithURL(url as CFURL, srcOpts) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let embedded = (props?[kCGImagePropertyOrientation] as? NSNumber)?.intValue
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return DecodedPreview(image: cg, embeddedOrientation: embedded)
    }

    /// A photo this app saved to Photos, at most `maxPixel` on its long edge, already upright.
    /// Runs synchronously: call it off the main thread. Nil without read access or if the asset is gone.
    static func libraryImage(assetID: String, maxPixel: Int) -> UIImage? {
        let auth = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard auth == .authorized || auth == .limited,
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject
        else { return nil }
        let opts = PHImageRequestOptions()
        opts.isSynchronous = true
        opts.deliveryMode = .highQualityFormat
        opts.resizeMode = .fast
        opts.isNetworkAccessAllowed = true
        let side = CGFloat(maxPixel)
        let w = CGFloat(asset.pixelWidth), h = CGFloat(asset.pixelHeight)
        let target = w >= h ? CGSize(width: side, height: side * h / max(w, 1)) : CGSize(width: side * w / max(h, 1), height: side)
        // Synchronous: the handler has run once, on this thread, before requestImage returns.
        final class Box: @unchecked Sendable { var image: UIImage? }
        let box = Box()
        PHImageManager.default().requestImage(for: asset, targetSize: target, contentMode: .aspectFit, options: opts) { image, _ in
            box.image = image
        }
        guard let out = box.image else { return nil }
        return out.preparingForDisplay() ?? out
    }

    /// UIKit's orientation for an EXIF orientation value.
    static func uiOrientation(_ exif: Int) -> UIImage.Orientation {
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

    /// An upright UIImage for a decoded camera image, drawn into a display-ready bitmap.
    /// Call off the main thread: it's the step that would otherwise stall the first frame.
    static func displayImage(_ d: DecodedPreview, orientation info: Int?) -> UIImage {
        let image = UIImage(cgImage: d.image, scale: 1, orientation: uiOrientation(d.pendingOrientation(info: info)))
        return image.preparingForDisplay() ?? image
    }
}
