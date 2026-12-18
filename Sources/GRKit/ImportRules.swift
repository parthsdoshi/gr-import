import Foundation

/// The user's import settings. Persisted (UserDefaults in the app, JSON in tests).
public struct ImportRules: Codable, Hashable, Sendable {
    public enum JPEGPolicy: String, Codable, CaseIterable, Sendable {
        /// Every JPEG not imported before.
        case allNew
        /// Only JPEGs of shots you selected.
        case selectedOnly
        /// No JPEGs (RAW-only workflow).
        case none
    }

    public enum RAWPolicy: String, Codable, CaseIterable, Sendable {
        /// RAW only for over/under-exposed shots, plus the ones you marked "RAW".
        case exposureOrMarked
        /// RAW only for shots you marked "RAW".
        case markedOnly
        /// RAW for every imported shot.
        case all
        /// Never import RAW.
        case none
    }

    public var jpegPolicy: JPEGPolicy = .allNew
    public var rawPolicy: RAWPolicy = .exposureOrMarked
    public var thresholds: ExposureThresholds = .default
    /// Import movies (MOV) too.
    public var includeMovies: Bool = false
    /// When a shot has a DNG but no JPEG (RAW-only shooting), import the DNG anyway.
    public var rawWhenNoJPEG: Bool = true
    /// Delete files from the camera once they're safely in Photos.
    public var deleteAfterImport: Bool = false
    /// With delete on: also delete the DNGs the rules skipped. Off by default —
    /// a skipped RAW deleted from the card is gone for good.
    public var deleteSkippedRAW: Bool = false
    /// Ask before every delete batch (in addition to the setting itself).
    public var confirmBeforeDelete: Bool = true
    /// Save into a per-day album ("GR · 14 Dec 2026") as well as the library.
    public var albumPerDay: Bool = true
    /// Name of the album all imports go into (nil = none).
    public var albumName: String? = "GR IV"
    /// Tag photos with the phone's location log when the camera didn't geotag.
    public var geotagFromPhone: Bool = true
    /// Parallel downloads. The camera's HTTP server is small; 2–3 is the sweet spot.
    public var parallelDownloads: Int = 3

    public init() {}
}

/// What the user picked in the grid. Survives crashes via the journal.
public struct Selection: Codable, Hashable, Sendable {
    /// Shots selected for import (shot ids).
    public var shots: Set<String> = []
    /// Shots marked "also import RAW" by hand (shot ids).
    public var rawMarked: Set<String> = []
    /// Shots excluded even under an "all new" policy.
    public var excluded: Set<String> = []
    /// Shots whose RAW you switched off by hand: no exposure rule or "always" brings it.
    public var rawDeclined: Set<String> = []
    /// Shots you hearted in cull mode (shot ids). "Import liked" imports just these.
    public var liked: Set<String> = []

    public init(shots: Set<String> = [], rawMarked: Set<String> = [], excluded: Set<String> = [],
                rawDeclined: Set<String> = [], liked: Set<String> = []) {
        self.shots = shots; self.rawMarked = rawMarked; self.excluded = excluded; self.rawDeclined = rawDeclined
        self.liked = liked
    }

    enum CodingKeys: String, CodingKey { case shots, rawMarked, excluded, rawDeclined, liked }

    /// Tolerates journals written before a field existed.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        shots = try c.decodeIfPresent(Set<String>.self, forKey: .shots) ?? []
        rawMarked = try c.decodeIfPresent(Set<String>.self, forKey: .rawMarked) ?? []
        excluded = try c.decodeIfPresent(Set<String>.self, forKey: .excluded) ?? []
        rawDeclined = try c.decodeIfPresent(Set<String>.self, forKey: .rawDeclined) ?? []
        liked = try c.decodeIfPresent(Set<String>.self, forKey: .liked) ?? []
    }
}

/// One file to transfer, with the reason (shown in the queue view).
public struct PlannedFile: Codable, Hashable, Sendable {
    public enum Reason: String, Codable, Sendable {
        case jpeg, rawExposure, rawMarked, rawAll, rawOnlyFile, movie
    }
    public var file: CameraFile
    public var shotID: String
    public var reason: Reason
}

public struct ImportPlan: Codable, Hashable, Sendable {
    public var files: [PlannedFile] = []
    /// Shots whose RAW is skipped (kept on camera unless deleteSkippedRAW).
    public var skippedRAW: [CameraFile] = []
    /// Files to delete from the camera after a successful import.
    public var deletions: [CameraFile] = []
    /// Shots that need exposure analysis before the plan is final.
    public var needsAnalysis: [String] = []
}

public enum ImportPlanner {
    /// Builds the plan.
    /// - Parameters:
    ///   - shots: the camera's shots.
    ///   - selection: what the user picked.
    ///   - exposure: exposure reports by shot id (missing = not analysed yet).
    ///   - imported: file ids already imported in earlier sessions (the ledger).
    public static func plan(shots: [Shot], selection: Selection, rules: ImportRules,
                            exposure: [String: ExposureReport], imported: Set<String>) -> ImportPlan {
        var plan = ImportPlan()
        for shot in shots {
            if selection.excluded.contains(shot.id) { continue }
            let selected = selection.shots.contains(shot.id)
            let marked = selection.rawMarked.contains(shot.id)
            let inScope: Bool
            switch rules.jpegPolicy {
            case .allNew: inScope = true
            case .selectedOnly, .none: inScope = selected || marked
            }
            guard inScope else { continue }

            var wantsJPEG = false
            if let j = shot.jpeg, !imported.contains(j.id) {
                switch rules.jpegPolicy {
                case .allNew, .selectedOnly: wantsJPEG = true
                case .none: wantsJPEG = false
                }
            }

            var rawReason: PlannedFile.Reason?
            if let r = shot.raw, !imported.contains(r.id) {
                if shot.jpeg == nil && rules.rawWhenNoJPEG {
                    rawReason = .rawOnlyFile
                } else if selection.rawDeclined.contains(shot.id) && !marked {
                    rawReason = nil
                } else {
                    switch rules.rawPolicy {
                    case .all: rawReason = .rawAll
                    case .none: rawReason = nil
                    case .markedOnly: rawReason = marked ? .rawMarked : nil
                    case .exposureOrMarked:
                        if marked {
                            rawReason = .rawMarked
                        } else if let rep = exposure[shot.id] {
                            if rep.verdict.flagged { rawReason = .rawExposure }
                        } else {
                            plan.needsAnalysis.append(shot.id)
                        }
                    }
                }
            }

            if wantsJPEG, let j = shot.jpeg {
                plan.files.append(PlannedFile(file: j, shotID: shot.id, reason: .jpeg))
            }
            if let reason = rawReason, let r = shot.raw {
                plan.files.append(PlannedFile(file: r, shotID: shot.id, reason: reason))
            } else if let r = shot.raw, !imported.contains(r.id), !plan.needsAnalysis.contains(shot.id) {
                plan.skippedRAW.append(r)
            }
            if rules.includeMovies, let m = shot.movie, !imported.contains(m.id) {
                plan.files.append(PlannedFile(file: m, shotID: shot.id, reason: .movie))
            }

            if rules.deleteAfterImport {
                let planned = plan.files.filter { $0.shotID == shot.id }.map(\.file)
                plan.deletions.append(contentsOf: planned)
                // Files imported in an earlier session are also safe to delete.
                for f in shot.files where imported.contains(f.id) && !planned.contains(f) {
                    plan.deletions.append(f)
                }
                if rules.deleteSkippedRAW, let r = shot.raw, plan.skippedRAW.contains(r) {
                    plan.deletions.append(r)
                }
            }
        }
        return plan
    }
}
