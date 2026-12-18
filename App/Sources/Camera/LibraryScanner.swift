import Foundation
import GRKit
import Photos

/// How far the app can see into the photo library.
enum LibraryAccess: Equatable {
    /// Not asked yet, or matching is off.
    case unknown
    case full
    /// Only the photos you picked: shots imported by other apps mostly can't be seen.
    case limited
    /// No read access (denied, restricted, or only "Add Photos Only").
    case denied
}

/// Reads what's already in the photo library, for `LibraryMatcher`.
enum LibraryScanner {
    static var access: LibraryAccess {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized: return .full
        case .limited: return .limited
        case .notDetermined: return .unknown
        default: return .denied
        }
    }

    /// Asks for full access once, if it hasn't been asked before. Read access needs
    /// `.readWrite`: "Add Photos Only" (which saving alone asks for) can't see the library.
    static func requestAccess() async -> LibraryAccess {
        if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
            _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        return access
    }

    /// Photos and videos created between `from` and `to`, with their resources' original file
    /// names and pixel sizes. Hidden items count: they're still in the library.
    static func assets(from: Date, to: Date) async -> [LibraryAsset] {
        await Task.detached(priority: .utility) { () -> [LibraryAsset] in
            let opts = PHFetchOptions()
            opts.predicate = NSPredicate(format: "creationDate >= %@ AND creationDate <= %@", from as NSDate, to as NSDate)
            opts.includeAssetSourceTypes = [.typeUserLibrary, .typeCloudShared, .typeiTunesSynced]
            opts.includeHiddenAssets = true
            let result = PHAsset.fetchAssets(with: opts)
            var out: [LibraryAsset] = []
            out.reserveCapacity(result.count)
            result.enumerateObjects { asset, _, _ in
                guard asset.mediaType == .image || asset.mediaType == .video else { return }
                let names = PHAssetResource.assetResources(for: asset).map(\.originalFilename)
                out.append(LibraryAsset(filenames: names, date: asset.creationDate,
                                        pixelWidth: asset.pixelWidth, pixelHeight: asset.pixelHeight,
                                        isVideo: asset.mediaType == .video))
            }
            return out
        }.value
    }
}

/// Calls back (on the main actor) when the photo library changes, e.g. another app saved photos.
final class LibraryWatcher: NSObject, PHPhotoLibraryChangeObserver {
    private let onChange: @MainActor @Sendable () -> Void
    private var registered = false

    init(onChange: @escaping @MainActor @Sendable () -> Void) {
        self.onChange = onChange
    }

    /// Starts watching; call once read access is granted.
    func start() {
        guard !registered else { return }
        registered = true
        PHPhotoLibrary.shared().register(self)
    }

    func photoLibraryDidChange(_ changeInstance: PHChange) {
        let callback = onChange
        Task { @MainActor in callback() }
    }

    deinit {
        if registered { PHPhotoLibrary.shared().unregisterChangeObserver(self) }
    }
}
