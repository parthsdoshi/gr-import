import Foundation

/// "New since last import": which of the card's not-yet-imported shots were taken after the
/// last import, so older shots you skipped on purpose stay out of the default view.
///
/// The cutoff is the newest shot already imported: by this app (its ledger, or the newest
/// capture time it saved at the end of an import, for shots since deleted from the card) or
/// found in Photos (imported with GR WORLD or another app). Times are the camera's own clock,
/// the same clock as every shot on the card, so a camera set to another zone doesn't shift it.
public enum NewSince {
    public struct Result: Equatable, Sendable {
        /// Ids of the shots taken after the cutoff, whether imported or not. All shots when
        /// there is no cutoff.
        public var after: Set<String> = []
        /// Capture time of the newest imported shot, when known.
        public var cutoff: Date?
        /// True when that shot was found in Photos rather than imported by this app.
        public var fromPhotos = false
        /// Whether there is a cutoff at all (some shot imported, or a saved time).
        public var hasCutoff = false

        public init() {}
    }

    /// - Parameters:
    ///   - shots: the card's shots in camera order, oldest first.
    ///   - dates: capture time per shot id (camera clock), for the shots whose info has loaded.
    ///   - importedByApp: the shot's main file is in this app's ledger.
    ///   - inPhotos: the shot's main file was found in Photos.
    ///   - saved: the newest capture time this app imported from this camera, saved at the end
    ///     of an import (covers shots deleted from the card after importing).
    public static func compute(shots: [Shot], dates: [String: Date],
                               importedByApp: (Shot) -> Bool, inPhotos: (Shot) -> Bool,
                               saved: Date?) -> Result {
        var r = Result()
        // The newest imported shot on the card, by camera order.
        var lastIndex: Int?
        var lastFromPhotos = false
        for (i, shot) in shots.enumerated().reversed() {
            let app = importedByApp(shot)
            if app || inPhotos(shot) {
                lastIndex = i
                lastFromPhotos = !app
                break
            }
        }
        // The newest imported capture time: any imported shot on the card, or the saved time.
        var cutoff = saved
        var cutoffFromPhotos = false
        for shot in shots {
            guard let d = dates[shot.id] else { continue }
            let app = importedByApp(shot)
            guard app || inPhotos(shot) else { continue }
            if cutoff == nil || d > cutoff! {
                cutoff = d
                cutoffFromPhotos = !app
            }
        }
        r.hasCutoff = lastIndex != nil || cutoff != nil
        r.cutoff = cutoff
        r.fromPhotos = cutoff != nil ? cutoffFromPhotos : lastFromPhotos
        for (i, shot) in shots.enumerated() {
            if let lastIndex, i <= lastIndex { continue }
            // Later in camera order but not dated yet: keep it until its time says otherwise.
            if let cutoff, let d = dates[shot.id], d < cutoff { continue }
            r.after.insert(shot.id)
        }
        return r
    }
}
