import Foundation
import GRKit
import Photos

/// Saves imported shots into Photos.
///
/// A JPEG with its DNG becomes one asset, JPEG as the main photo and the DNG as its RAW
/// alternate, the way an SD card import in Photos does. A DNG on its own (a RAW-only shot, or a
/// RAW fetched later for a JPEG imported earlier) becomes its own asset.
final class PhotoSaver: PhotoLibrarySink, @unchecked Sendable {
    struct Options: Equatable {
        var albumName: String?
        var pairRAWWithJPEG = true
    }

    enum SaveError: LocalizedError {
        case notAllowed, nothingToSave
        var errorDescription: String? {
            switch self {
            case .notAllowed: return "GR Import isn't allowed to add photos. Turn it on in Settings → Privacy → Photos."
            case .nothingToSave: return "Nothing to save."
            }
        }
    }

    private let lock = NSLock()
    private var _options = Options()
    private var albumID: String?

    var options: Options {
        get { lock.lock(); defer { lock.unlock() }; return _options }
        set { lock.lock(); _options = newValue; albumID = nil; lock.unlock() }
    }

    /// Asks for access. An album needs read-write access (finding it); without one, add-only is enough.
    static func requestAccess(needsAlbum: Bool) async -> Bool {
        let level: PHAccessLevel = needsAlbum ? .readWrite : .addOnly
        let current = PHPhotoLibrary.authorizationStatus(for: level)
        switch current {
        case .authorized, .limited: return true
        case .notDetermined:
            let s = await PHPhotoLibrary.requestAuthorization(for: level)
            return s == .authorized || s == .limited
        default:
            if needsAlbum { return await requestAccess(needsAlbum: false) }
            return false
        }
    }

    func save(_ shot: ShotFiles) async throws -> String {
        let opts = options
        let wantsAlbum = opts.albumName?.isEmpty == false
        let canReadWrite = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        let useAlbum = wantsAlbum && (canReadWrite == .authorized || canReadWrite == .limited)
        if !useAlbum {
            let add = PHPhotoLibrary.authorizationStatus(for: .addOnly)
            if add != .authorized && add != .limited {
                guard await Self.requestAccess(needsAlbum: false) else { throw SaveError.notAllowed }
            }
        }
        var collection: PHAssetCollection?
        if useAlbum, let name = opts.albumName { collection = try await album(named: name) }

        let resources = Self.resources(for: shot, pair: opts.pairRAWWithJPEG)
        guard !resources.isEmpty else { throw SaveError.nothingToSave }
        let box = IDBox()
        let target = collection  // a let, so the change block captures no var
        try await PHPhotoLibrary.shared().performChanges {
            var placeholders: [PHObjectPlaceholder] = []
            for asset in resources {
                let request = PHAssetCreationRequest.forAsset()
                for (type, url) in asset {
                    let o = PHAssetResourceCreationOptions()
                    o.shouldMoveFile = false
                    o.originalFilename = url.lastPathComponent.components(separatedBy: "_").last
                    request.addResource(with: type, fileURL: url, options: o)
                }
                if let p = request.placeholderForCreatedAsset { placeholders.append(p) }
            }
            box.set(placeholders.first?.localIdentifier)
            if let target, let change = PHAssetCollectionChangeRequest(for: target) {
                change.addAssets(placeholders as NSArray)
            }
        }
        guard let id = box.get() else { throw SaveError.nothingToSave }
        return id
    }

    /// One entry per asset to create: its resources in order.
    static func resources(for shot: ShotFiles, pair: Bool) -> [[(PHAssetResourceType, URL)]] {
        var out: [[(PHAssetResourceType, URL)]] = []
        if let j = shot.jpeg {
            if let r = shot.raw, pair {
                out.append([(.photo, j), (.alternatePhoto, r)])
            } else {
                out.append([(.photo, j)])
                if let r = shot.raw { out.append([(.photo, r)]) }
            }
        } else if let r = shot.raw {
            out.append([(.photo, r)])
        }
        if let m = shot.movie { out.append([(.video, m)]) }
        return out
    }

    private func album(named name: String) async throws -> PHAssetCollection? {
        if let id = lockedAlbumID(),
           let c = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject {
            return c
        }
        let fetch = PHFetchOptions()
        fetch.predicate = NSPredicate(format: "localizedTitle == %@", name)
        if let c = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: fetch).firstObject {
            setAlbumID(c.localIdentifier)
            return c
        }
        let box = IDBox()
        try await PHPhotoLibrary.shared().performChanges {
            let req = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: name)
            box.set(req.placeholderForCreatedAssetCollection.localIdentifier)
        }
        guard let id = box.get() else { return nil }
        setAlbumID(id)
        return PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject
    }

    private func lockedAlbumID() -> String? { lock.lock(); defer { lock.unlock() }; return albumID }
    private func setAlbumID(_ id: String) { lock.lock(); albumID = id; lock.unlock() }
}

/// Carries an identifier out of a Photos change block (which may run on another thread).
private final class IDBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    func set(_ v: String?) { lock.lock(); value = v; lock.unlock() }
    func get() -> String? { lock.lock(); defer { lock.unlock() }; return value }
}
