import Foundation

// Auto-fix: shots the exposure check flags get their DNG developed on the phone, and the result
// waits in a review list until you accept it (saved to Photos) or revert it (the camera JPEG stays).
//
// Everything here is platform-neutral: the slider values of a fix, the starting values for a
// flagged shot, and the review list with its rules. The app does the RAW develop (Core Image's
// CIRAWFilter) and the Photos edit.

/// The adjustments of one fix. Every value is a slider position on the review screen.
public struct FixRecipe: Codable, Hashable, Sendable {
    /// Exposure change in EV (−3…+3).
    public var exposure: Double = 0
    /// Highlight recovery, 0 (none) … 1 (strongest).
    public var highlights: Double = 0
    /// Shadow lift, 0 (none) … 1 (strongest).
    public var shadows: Double = 0
    /// Warmer (+) or cooler (−) than the camera's white balance, −1…+1.
    public var warmth: Double = 0
    /// Magenta (+) or green (−) relative to the camera's, −1…+1.
    public var tint: Double = 0
    /// Noise reduction, 0…1.
    public var noise: Double = 0
    /// Core Image's automatic enhancement (tone curve, vibrance) on top.
    public var auto: Bool = true

    public init(exposure: Double = 0, highlights: Double = 0, shadows: Double = 0, warmth: Double = 0,
                tint: Double = 0, noise: Double = 0, auto: Bool = true) {
        self.exposure = exposure; self.highlights = highlights; self.shadows = shadows
        self.warmth = warmth; self.tint = tint; self.noise = noise; self.auto = auto
    }

    public enum Slider: String, CaseIterable, Codable, Sendable, Identifiable {
        case exposure, highlights, shadows, warmth, tint, noise
        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .exposure: return "Exposure"
            case .highlights: return "Highlights"
            case .shadows: return "Shadows"
            case .warmth: return "Warmth"
            case .tint: return "Tint"
            case .noise: return "Noise"
            }
        }

        public var range: ClosedRange<Double> {
            switch self {
            case .exposure: return -3...3
            case .highlights, .shadows, .noise: return 0...1
            case .warmth, .tint: return -1...1
            }
        }

        public var keyPath: WritableKeyPath<FixRecipe, Double> {
            switch self {
            case .exposure: return \.exposure
            case .highlights: return \.highlights
            case .shadows: return \.shadows
            case .warmth: return \.warmth
            case .tint: return \.tint
            case .noise: return \.noise
            }
        }

        /// The value as the slider shows it: "+1.3 EV" for exposure, "+40" for the others.
        public func label(_ v: Double) -> String {
            switch self {
            case .exposure: return String(format: "%+.1f EV", v)
            default:
                let n = Int((v * 100).rounded())
                return n == 0 ? "0" : String(format: "%+ld", n)
            }
        }
    }

    public subscript(_ s: Slider) -> Double {
        get { self[keyPath: s.keyPath] }
        set { self[keyPath: s.keyPath] = min(s.range.upperBound, max(s.range.lowerBound, newValue)) }
    }

    /// The same recipe with every value inside its slider's range.
    public var clamped: FixRecipe {
        var r = self
        for s in Slider.allCases { r[s] = self[keyPath: s.keyPath] }
        return r
    }

    /// One line for the review list: "+1.3 EV · shadows +50 · noise +60". Sliders left at zero
    /// are skipped.
    public var summary: String {
        var parts: [String] = []
        for s in Slider.allCases {
            let v = self[s]
            if abs(v) < 0.005 { continue }
            parts.append(s == .exposure ? s.label(v) : "\(s.title.lowercased()) \(s.label(v))")
        }
        if parts.isEmpty { parts.append(auto ? "auto only" : "no change") }
        return parts.joined(separator: " · ")
    }

    /// Starting values for a shot the exposure check flagged. Moderate on purpose: you see the
    /// result before anything is saved, and it's easier to push a fix further than to notice it
    /// went too far.
    public static func suggested(for report: ExposureReport) -> FixRecipe {
        var r = FixRecipe()
        let mean = report.mean
        switch report.verdict {
        case .over:
            // Pull exposure down by how much is blown: 8% blown ≈ −0.7 EV, 30% or more ≈ −1.5 EV.
            let blown = report.highlightClip ?? 0
            r.exposure = -min(1.5, 0.5 + blown * 3)
            if let m = mean, m < 110 {
                // Blown sky over a dark scene: recover highlights, don't darken the rest much.
                r.exposure = max(r.exposure, -0.6)
                r.shadows = 0.3
            }
            r.highlights = 0.8
        case .under:
            // Bring the mean toward mid grey (≈115), at most +2.5 EV.
            var ev: Double
            if let m = mean, m > 0 {
                ev = log2(115 / max(m, 2))
            } else if let c = report.compensation, c < 0 {
                ev = -c * 0.6
            } else {
                ev = 1
            }
            if let c = report.compensation, c < 0, let m = mean, m > 80 {
                // Dialled down on purpose but the picture isn't dark: just a nudge.
                ev = min(ev, -c * 0.3)
            }
            r.exposure = (min(2.5, max(0.3, ev)) * 10).rounded() / 10
            r.shadows = 0.5
            r.highlights = (report.highlightClip ?? 0) > 0.01 ? 0.5 : 0.2
            // Lifted shadows are noisy: more lift, more noise reduction.
            r.noise = min(0.8, 0.2 + r.exposure * 0.2)
        case .ok, .unknown:
            break
        }
        r.exposure = (r.exposure * 10).rounded() / 10
        return r.clamped
    }
}

/// How an accepted fix is written to Photos.
public struct FixOutput: Codable, Hashable, Sendable {
    public enum Format: String, Codable, CaseIterable, Sendable {
        case heic, jpeg
        public var label: String { self == .heic ? "HEIC" : "JPEG" }
        public var fileExtension: String { self == .heic ? "heic" : "jpg" }
    }

    public enum Destination: String, Codable, CaseIterable, Sendable {
        /// An edit of the imported photo: Photos' Revert brings the camera JPEG back.
        case editOriginal
        /// A new photo next to the camera's.
        case newPhoto
    }

    public var format: Format = .heic
    public var destination: Destination = .editOriginal

    public init(format: Format = .heic, destination: Destination = .editOriginal) {
        self.format = format
        self.destination = destination
    }
}

/// One shot in the review list.
public struct FixItem: Codable, Hashable, Sendable, Identifiable {
    public enum State: Codable, Hashable, Sendable {
        /// Developed with the suggested values, waiting for you.
        case pending
        /// You accepted it; it's written to Photos with the next "Save".
        case accepted
        /// Written to Photos: `assetID` holds the fix (the original photo, or a new one).
        case saved(assetID: String, destination: FixOutput.Destination)
        /// You kept the camera JPEG.
        case reverted
    }

    /// The camera shot ("SD/100RICOH/R0001234").
    public var id: String
    /// The camera JPEG's file name, shown in the list ("R0001234.JPG").
    public var name: String
    /// The Photos asset holding the camera JPEG.
    public var assetID: String
    /// The DNG's file name in the app's fixes folder.
    public var dngFile: String
    public var verdict: ExposureVerdict
    public var reasons: [String]
    /// What the app suggested, for "Reset".
    public var suggested: FixRecipe
    public var recipe: FixRecipe
    public var state: State = .pending
    public var added: Date
    /// When the shot was taken, for sorting.
    public var captured: Date?

    public init(id: String, name: String, assetID: String, dngFile: String, report: ExposureReport,
                added: Date = Date(), captured: Date? = nil) {
        self.id = id
        self.name = name
        self.assetID = assetID
        self.dngFile = dngFile
        self.verdict = report.verdict
        self.reasons = report.reasons
        self.suggested = FixRecipe.suggested(for: report)
        self.recipe = suggested
        self.added = added
        self.captured = captured
    }

    public var isEdited: Bool { recipe != suggested }

    public var isSaved: Bool {
        if case .saved = state { return true }
        return false
    }
}

/// The review list: what's waiting, what you accepted, what's in Photos. Saved by the app as JSON.
public struct FixQueue: Codable, Hashable, Sendable {
    public private(set) var items: [FixItem] = []

    public init(items: [FixItem] = []) { self.items = items }

    /// Newest shot first.
    public var sorted: [FixItem] {
        items.sorted { ($0.captured ?? $0.added) > ($1.captured ?? $1.added) }
    }

    public subscript(id: String) -> FixItem? { items.first { $0.id == id } }

    /// Adds a shot. A shot already in the list (imported again) keeps your edits but points at the
    /// new photo and DNG, unless its fix is already in Photos.
    @discardableResult
    public mutating func add(_ item: FixItem) -> Bool {
        if let i = items.firstIndex(where: { $0.id == item.id }) {
            if items[i].isSaved { return false }
            items[i].assetID = item.assetID
            items[i].dngFile = item.dngFile
            return true
        }
        items.append(item)
        return true
    }

    public mutating func update(_ id: String, _ change: (inout FixItem) -> Void) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[i])
    }

    public mutating func setRecipe(_ id: String, _ recipe: FixRecipe) {
        update(id) { item in
            item.recipe = recipe.clamped
            // Moving a slider on a fix that's in Photos makes it a new decision.
            if item.state == .reverted { item.state = .pending }
        }
    }

    public mutating func accept(_ id: String) {
        update(id) { if !$0.isSaved { $0.state = .accepted } }
    }

    /// Accepts every shot still waiting.
    public mutating func acceptAll() {
        for i in items.indices where items[i].state == .pending { items[i].state = .accepted }
    }

    public mutating func revert(_ id: String) {
        update(id) { $0.state = .reverted }
    }

    public mutating func markSaved(_ id: String, assetID: String, destination: FixOutput.Destination) {
        update(id) { $0.state = .saved(assetID: assetID, destination: destination) }
    }

    /// Takes shots out of the list and returns them (the app deletes their DNGs).
    @discardableResult
    public mutating func remove(where shouldRemove: (FixItem) -> Bool) -> [FixItem] {
        let gone = items.filter(shouldRemove)
        items.removeAll(where: shouldRemove)
        return gone
    }

    /// Saved and reverted shots: what "Clear done" takes away.
    public var done: [FixItem] { items.filter { $0.isSaved || $0.state == .reverted } }
    public var pending: [FixItem] { items.filter { $0.state == .pending } }
    public var accepted: [FixItem] { items.filter { $0.state == .accepted } }
    /// Shots still waiting for a decision or a save: the badge on the Camera screen.
    public var openCount: Int { items.filter { $0.state == .pending || $0.state == .accepted }.count }
}

public extension ExposureVerdict {
    /// Whether auto-fix takes shots with this verdict, given the over/under switches.
    func wantsFix(over: Bool, under: Bool) -> Bool {
        switch self {
        case .over: return over
        case .under: return under
        case .ok, .unknown: return false
        }
    }
}
