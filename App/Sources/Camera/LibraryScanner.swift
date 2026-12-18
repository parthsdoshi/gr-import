import Foundation
import GRKit
import Photos

/// Reads what's already in the photo library, for `LibraryMatcher`.
enum LibraryScanner {
    /// Assets created between `from` and `to`, with their resources' original file names.
    /// Nil when the app can't read the library. Asks once if it hasn't asked before.
    static func assets(from: Date, to: Date) async -> [LibraryAsset]? {
        var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        guard status == .authorized || status == .limited else { return nil }
        return await Task.detached(priority: .utility) { () -> [LibraryAsset] in
            let opts = PHFetchOptions()
            opts.predicate = NSPredicate(format: "creationDate >= %@ AND creationDate <= %@", from as NSDate, to as NSDate)
            opts.includeAssetSourceTypes = [.typeUserLibrary, .typeCloudShared, .typeiTunesSynced]
            let result = PHAsset.fetchAssets(with: opts)
            var out: [LibraryAsset] = []
            out.reserveCapacity(result.count)
            result.enumerateObjects { asset, _, _ in
                let names = PHAssetResource.assetResources(for: asset).map(\.originalFilename)
                out.append(LibraryAsset(filenames: names, date: asset.creationDate))
            }
            return out
        }.value
    }
}
