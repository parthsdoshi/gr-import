import Foundation
import GRKit
import Photos
import UniformTypeIdentifiers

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

    // MARK: Auto-fix

    enum FixSaveError: LocalizedError {
        case photoGone, noEditingInput, notAllowed
        var errorDescription: String? {
            switch self {
            case .photoGone: return "The photo is no longer in Photos."
            case .noEditingInput: return "Photos wouldn't let GR Import edit this photo."
            case .notAllowed: return "Saving a fix needs full Photos access. Turn it on in Settings → Privacy → Photos → GR Import."
            }
        }
    }

    /// Identifies GR Import's fixes in an asset's adjustment data.
    static let fixFormat = "com.parthsdoshi.grimport.autofix"

    /// Saves a developed fix: as an edit of `assetID` (Photos' Revert brings the camera JPEG back)
    /// or as a new photo next to it. Returns the asset that holds the fix.
    func saveFix(_ data: Data, format: FixOutput.Format, destination: FixOutput.Destination,
                 assetID: String, recipe: FixRecipe, name: String) async throws -> String {
        guard await Self.requestFullAccess() else { throw FixSaveError.notAllowed }
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject else {
            throw FixSaveError.photoGone
        }
        switch destination {
        case .editOriginal:
            try await edit(asset, data: data, format: format, recipe: recipe)
            return assetID
        case .newPhoto:
            return try await addFixedCopy(of: asset, data: data, format: format, name: name)
        }
    }

    /// Undoes a saved fix: reverts the edit, or deletes the new photo (Photos asks first).
    func undoFix(assetID: String, destination: FixOutput.Destination) async throws {
        guard await Self.requestFullAccess() else { throw FixSaveError.notAllowed }
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject else { return }
        let target = asset
        switch destination {
        case .editOriginal:
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest(for: target).revertAssetContentToOriginal()
            }
        case .newPhoto:
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets([target] as NSArray)
            }
        }
    }

    static func requestFullAccess() async -> Bool {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized, .limited: return true
        case .notDetermined:
            let s = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            return s == .authorized || s == .limited
        default: return false
        }
    }

    private func edit(_ asset: PHAsset, data: Data, format: FixOutput.Format, recipe: FixRecipe) async throws {
        let input: PHContentEditingInput = try await withCheckedThrowingContinuation { cont in
            let o = PHContentEditingInputRequestOptions()
            o.isNetworkAccessAllowed = true
            // Always rendered from the DNG, so an earlier fix's adjustment data isn't needed.
            o.canHandleAdjustmentData = { _ in false }
            asset.requestContentEditingInput(with: o) { input, _ in
                if let input { cont.resume(returning: input) } else { cont.resume(throwing: FixSaveError.noEditingInput) }
            }
        }
        let output = PHContentEditingOutput(contentEditingInput: input)
        output.adjustmentData = PHAdjustmentData(formatIdentifier: Self.fixFormat, formatVersion: "1",
                                                 data: (try? JSONEncoder().encode(recipe)) ?? Data())
        let url: URL
        if format == .heic {
            url = try output.renderedContentURL(for: .heic)
        } else {
            url = output.renderedContentURL
        }
        try data.write(to: url, options: .atomic)
        let target = asset
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest(for: target).contentEditingOutput = output
        }
    }

    private func addFixedCopy(of asset: PHAsset, data: Data, format: FixOutput.Format, name: String) async throws -> String {
        let opts = options
        var collection: PHAssetCollection?
        if let album = opts.albumName, !album.isEmpty { collection = try? await self.album(named: album) }
        let target = collection
        let created = asset.creationDate
        let location = asset.location
        let box = IDBox()
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            let o = PHAssetResourceCreationOptions()
            o.originalFilename = name
            request.addResource(with: .photo, data: data, options: o)
            request.creationDate = created
            request.location = location
            box.set(request.placeholderForCreatedAsset?.localIdentifier)
            if let target, let p = request.placeholderForCreatedAsset, let change = PHAssetCollectionChangeRequest(for: target) {
                change.addAssets([p] as NSArray)
            }
        }
        guard let id = box.get() else { throw SaveError.nothingToSave }
        return id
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
