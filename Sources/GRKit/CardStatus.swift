import Foundation

/// Whether everything on a card (or internal memory) is safely in Photos, so the user can format it
/// on the camera. The GR IV can't delete files from a phone (its Wi-Fi server answers GET only for
/// photos, Bluetooth has no delete, and USB answers PTP DeleteObject with OperationNotSupported;
/// jeph/gr-photo research/protocol/http-api.md §2.6), so "card fully imported" replaces
/// "delete after import".
public struct CardStatus: Equatable, Sendable {
    public var storage: StorageSlot?
    public var totalShots = 0
    /// Shots whose JPEG (or only file) is imported.
    public var importedShots = 0
    /// DNGs not imported because the rules skipped them.
    public var skippedRAW = 0
    /// Movies not imported.
    public var skippedMovies = 0
    /// Shots with nothing imported yet.
    public var remainingShots = 0

    /// True when every shot has its main file imported. With `requireRAW`, every DNG must be too.
    public func isFullyImported(requireRAW: Bool = false) -> Bool {
        totalShots > 0 && remainingShots == 0 && (!requireRAW || skippedRAW == 0)
    }

    public static func compute(shots: [Shot], imported: Set<String>, storage: StorageSlot?) -> CardStatus {
        var s = CardStatus(storage: storage)
        for shot in shots where shot.storage == storage {
            s.totalShots += 1
            let main = shot.jpeg ?? shot.raw ?? shot.movie
            if let m = main, imported.contains(m.id) {
                s.importedShots += 1
            } else {
                s.remainingShots += 1
                continue
            }
            if let r = shot.raw, shot.jpeg != nil, !imported.contains(r.id) { s.skippedRAW += 1 }
            if let mv = shot.movie, main != mv, !imported.contains(mv.id) { s.skippedMovies += 1 }
        }
        return s
    }
}
