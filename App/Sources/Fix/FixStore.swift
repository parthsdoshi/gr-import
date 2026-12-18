import Foundation
import GRKit
import Photos
import UIKit

/// The auto-fix review list: GRKit's `FixQueue` saved as JSON, the DNGs it develops (kept in
/// Application Support/GRImport/fixes until the shot leaves the list), and saving to Photos.
@MainActor
final class FixStore: ObservableObject {
    @Published private(set) var queue: FixQueue
    /// "Saving 2 of 6" while accepted fixes are written to Photos.
    @Published private(set) var saving: (done: Int, total: Int)?
    @Published var errorMessage: String?

    private let saver: PhotoSaver

    nonisolated static var directory: URL {
        let dir = Store.directory.appendingPathComponent("fixes", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    init(saver: PhotoSaver) {
        self.saver = saver
        var q = Store.load(FixQueue.self, "fixes.json") ?? FixQueue()
        // A DNG that's gone (storage cleaned up) can't be developed any more.
        let fm = FileManager.default
        q.remove { !$0.isSaved && !fm.fileExists(atPath: Self.directory.appendingPathComponent($0.dngFile).path) }
        queue = q
        removeOrphanedDNGs()
    }

    func dngURL(_ item: FixItem) -> URL { Self.directory.appendingPathComponent(item.dngFile) }

    var openCount: Int { queue.openCount }

    // MARK: Changes

    func add(_ item: FixItem) {
        let old = queue[item.id]
        guard queue.add(item) else {
            try? FileManager.default.removeItem(at: Self.directory.appendingPathComponent(item.dngFile))
            return
        }
        if let old, old.dngFile != item.dngFile {
            try? FileManager.default.removeItem(at: dngURL(old))
        }
        persist()
    }

    func setRecipe(_ id: String, _ recipe: FixRecipe) {
        queue.setRecipe(id, recipe)
        persist()
    }

    func accept(_ id: String) { queue.accept(id); persist() }

    func acceptAll() { queue.acceptAll(); persist() }

    /// Keeps the camera JPEG. A fix already in Photos is reverted there too.
    func revert(_ id: String) async {
        guard let item = queue[id] else { return }
        if case .saved(let assetID, let destination) = item.state {
            do {
                try await saver.undoFix(assetID: assetID, destination: destination)
            } catch {
                errorMessage = "Couldn't revert \(item.name): \(error.localizedDescription)"
                return
            }
        }
        queue.revert(id)
        persist()
    }

    /// Takes saved and reverted shots out of the list and deletes their DNGs.
    func clearDone() {
        let doneIDs = Set(queue.done.map(\.id))
        let gone = queue.remove { doneIDs.contains($0.id) }
        for item in gone { try? FileManager.default.removeItem(at: dngURL(item)) }
        persist()
    }

    /// Develops every accepted fix at full size and writes it to Photos, one at a time.
    func saveAccepted(_ output: FixOutput) async {
        guard saving == nil else { return }
        let items = queue.accepted
        guard !items.isEmpty else { return }
        saving = (0, items.count)
        defer { saving = nil }
        var failures: [String] = []
        for (i, item) in items.enumerated() {
            do {
                let data = try await RawDeveloper.shared.render(dngURL(item), item.recipe, format: output.format)
                let stem = (item.name as NSString).deletingPathExtension
                let asset = try await saver.saveFix(data, format: output.format, destination: output.destination,
                                                    assetID: item.assetID, recipe: item.recipe,
                                                    name: "\(stem).\(output.format.fileExtension.uppercased())")
                queue.markSaved(item.id, assetID: asset, destination: output.destination)
                persist()
            } catch {
                failures.append("\(item.name): \(error.localizedDescription)")
            }
            saving = (i + 1, items.count)
        }
        if !failures.isEmpty {
            errorMessage = "Couldn't save \(failures.count == 1 ? "a fix" : "\(failures.count) fixes"). " + failures.joined(separator: "\n")
        }
    }

    // MARK: Storage

    private func persist() { Store.save(queue, "fixes.json") }

    /// DNGs no list item refers to: the app stopped between keeping a DNG and listing the shot.
    private func removeOrphanedDNGs() {
        let keep = Set(queue.items.map(\.dngFile))
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: Self.directory.path)) ?? [] where !keep.contains(name) {
            try? fm.removeItem(at: Self.directory.appendingPathComponent(name))
        }
    }

    /// Keeps a DNG the import is about to save, for developing later. A hard link (same volume)
    /// costs no space or time; a copy if linking fails.
    nonisolated static func keepDNG(_ url: URL, shotID: String) -> String? {
        let fm = FileManager.default
        let safe = shotID.replacingOccurrences(of: "/", with: "_")
        let name = "\(safe)-\(UUID().uuidString.prefix(8)).DNG"
        let dest = directory.appendingPathComponent(name)
        do {
            try fm.linkItem(at: url, to: dest)
        } catch {
            do { try fm.copyItem(at: url, to: dest) } catch { return nil }
        }
        return name
    }

    nonisolated static func discardDNG(_ name: String) {
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
    }
}

/// What auto-fix needs to know about a shot being imported.
struct FixCandidate: Sendable {
    var report: ExposureReport
    var name: String
    var captured: Date?
}

/// Wraps the Photos saver during an import: for a flagged shot whose JPEG and DNG arrive together,
/// it keeps the DNG before the engine deletes its download, and lists the shot for review once
/// it's in Photos.
final class AutoFixSink: PhotoLibrarySink, @unchecked Sendable {
    private let inner: PhotoLibrarySink
    private let candidates: [String: FixCandidate]
    private let onFix: @Sendable (FixItem) -> Void

    init(inner: PhotoLibrarySink, candidates: [String: FixCandidate], onFix: @escaping @Sendable (FixItem) -> Void) {
        self.inner = inner
        self.candidates = candidates
        self.onFix = onFix
    }

    func save(_ shot: ShotFiles) async throws -> String {
        var kept: String?
        if candidates[shot.shotID] != nil, let raw = shot.raw, shot.jpeg != nil {
            kept = FixStore.keepDNG(raw, shotID: shot.shotID)
        }
        do {
            let asset = try await inner.save(shot)
            if let kept, let c = candidates[shot.shotID] {
                onFix(FixItem(id: shot.shotID, name: c.name, assetID: asset, dngFile: kept,
                              report: c.report, captured: c.captured))
            }
            return asset
        } catch {
            if let kept { FixStore.discardDNG(kept) }
            throw error
        }
    }
}

/// Before and after images for the review list, cached by shot and recipe.
@MainActor
final class FixPreviews {
    static let shared = FixPreviews()
    private let cache = NSCache<NSString, CGImageBox>()

    init() { cache.totalCostLimit = 120 * 1024 * 1024 }

    final class CGImageBox {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    func cachedAfter(_ item: FixItem, _ recipe: FixRecipe, maxPixel: CGFloat) -> CGImage? {
        cache.object(forKey: key("a", item, recipe, maxPixel))?.image
    }

    func after(_ item: FixItem, url: URL, _ recipe: FixRecipe, maxPixel: CGFloat, draft: Bool = false) async -> CGImage? {
        let k = key(draft ? "d" : "a", item, recipe, maxPixel)
        if let hit = cache.object(forKey: k) { return hit.image }
        guard let img = try? await RawDeveloper.shared.preview(url, recipe, maxPixel: maxPixel, draft: draft) else { return nil }
        cache.setObject(CGImageBox(img), forKey: k, cost: img.bytesPerRow * img.height)
        return img
    }

    /// The camera JPEG as it is in Photos (unedited). Falls back to the DNG as shot.
    func before(_ item: FixItem, url: URL, maxPixel: CGFloat) async -> CGImage? {
        let k = key("b", item, FixRecipe(), maxPixel)
        if let hit = cache.object(forKey: k) { return hit.image }
        var img = await Self.photo(item.assetID, maxPixel: maxPixel)
        if img == nil {
            img = try? await RawDeveloper.shared.preview(url, FixRecipe(auto: false), maxPixel: maxPixel)
        }
        if let img { cache.setObject(CGImageBox(img), forKey: k, cost: img.bytesPerRow * img.height) }
        return img
    }

    private func key(_ kind: String, _ item: FixItem, _ r: FixRecipe, _ maxPixel: CGFloat) -> NSString {
        "\(kind)|\(item.id)|\(item.dngFile)|\(Int(maxPixel))|\(r.exposure)|\(r.highlights)|\(r.shadows)|\(r.warmth)|\(r.tint)|\(r.noise)|\(r.auto)" as NSString
    }

    private static func photo(_ assetID: String, maxPixel: CGFloat) async -> CGImage? {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized
                || PHPhotoLibrary.authorizationStatus(for: .readWrite) == .limited,
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject else { return nil }
        let o = PHImageRequestOptions()
        o.version = .unadjusted          // the camera JPEG, even once a fix is saved over it
        o.deliveryMode = .highQualityFormat
        o.resizeMode = .fast
        o.isNetworkAccessAllowed = true
        return await withCheckedContinuation { cont in
            PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: maxPixel, height: maxPixel),
                                                  contentMode: .aspectFit, options: o) { image, _ in
                cont.resume(returning: image?.cgImageUpright)
            }
        }
    }
}

private extension UIImage {
    /// The bitmap with the image's orientation applied.
    var cgImageUpright: CGImage? {
        if imageOrientation == .up { return cgImage }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let r = UIGraphicsImageRenderer(size: size, format: format)
        return r.image { _ in self.draw(in: CGRect(origin: .zero, size: self.size)) }.cgImage
    }
}
