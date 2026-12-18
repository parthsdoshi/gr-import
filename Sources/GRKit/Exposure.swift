import Foundation

/// A 256-bin luminance histogram. The iOS app builds one from the camera's
/// small preview JPEG (`?size=view` or `thumb`); tests build them directly.
public struct Histogram: Codable, Hashable, Sendable {
    public private(set) var bins: [UInt32]

    public init(bins: [UInt32]) {
        precondition(bins.count == 256, "histogram needs 256 bins")
        self.bins = bins
    }

    /// Builds a luminance histogram from interleaved 8-bit RGBA (or RGBX) pixels.
    /// `stride` lets callers subsample big buffers (every Nth pixel).
    public init(rgba: [UInt8], stride: Int = 1) {
        var b = [UInt32](repeating: 0, count: 256)
        let step = max(1, stride) * 4
        var i = 0
        while i + 2 < rgba.count {
            // Rec. 709 luma, integer math.
            let y = (2126 * Int(rgba[i]) + 7152 * Int(rgba[i + 1]) + 722 * Int(rgba[i + 2])) / 10000
            b[min(255, max(0, y))] += 1
            i += step
        }
        self.bins = b
    }

    public var total: UInt64 { bins.reduce(0) { $0 + UInt64($1) } }

    /// Fraction of pixels at or above `level` (0–255).
    public func fraction(atOrAbove level: Int) -> Double {
        let t = total
        guard t > 0 else { return 0 }
        let n = bins[max(0, min(255, level))...].reduce(0) { $0 + UInt64($1) }
        return Double(n) / Double(t)
    }

    /// Fraction of pixels at or below `level` (0–255).
    public func fraction(atOrBelow level: Int) -> Double {
        let t = total
        guard t > 0 else { return 0 }
        let n = bins[...max(0, min(255, level))].reduce(0) { $0 + UInt64($1) }
        return Double(n) / Double(t)
    }

    /// Mean luminance, 0–255.
    public var mean: Double {
        let t = total
        guard t > 0 else { return 0 }
        var s: UInt64 = 0
        for (i, c) in bins.enumerated() { s += UInt64(i) * UInt64(c) }
        return Double(s) / Double(t)
    }
}

/// When a shot counts as over- or under-exposed. Every knob of the auto-RAW rule is here.
///
/// Over-exposed means real clipping over a meaningful area: at least `highlightClipFraction` of
/// the picture blown to (nearly) pure white, such as a patch of blown sky or a big window. A few
/// street lights or reflections don't count, and neither does a picture that's just bright (snow,
/// a white wall, a high-key look) or shot with plus exposure compensation: none of those lose
/// highlight detail, and plus compensation is usually you brightening a backlit subject on purpose.
///
/// Under-exposed: at least `shadowClipFraction` of the picture crushed to black, a very dark
/// picture overall (`darkMean`), or minus compensation of `compensationEV` or more.
public struct ExposureThresholds: Codable, Hashable, Sendable {
    /// Version 2 (December 2026) made over-exposure stricter. Settings saved under version 1 get
    /// the new highlight limits; the shadow and compensation ones carry over.
    public static let currentVersion = 2
    public var version = ExposureThresholds.currentVersion
    /// Luma level counted as blown highlight (0–255). 252 is white with no detail left.
    public var highlightLevel: Int = 252
    /// Over-exposed when at least this fraction of pixels is blown highlight.
    public var highlightClipFraction: Double = 0.08
    /// Luma level counted as crushed shadow (0–255).
    public var shadowLevel: Int = 6
    /// Under-exposed when at least this fraction of pixels is crushed shadow.
    public var shadowClipFraction: Double = 0.10
    /// Under-exposed when mean luma is at or below this.
    public var darkMean: Double = 45
    /// Under-exposed when shot with exposure compensation of −this EV or lower (you dialled it
    /// down because the scene was hard). `nil` disables. Plus compensation never counts.
    public var compensationEV: Double? = 1.7

    public init() {}

    public static let `default` = ExposureThresholds()

    enum CodingKeys: String, CodingKey {
        case version, highlightLevel, highlightClipFraction, shadowLevel, shadowClipFraction, darkMean, compensationEV
    }

    /// Tolerates settings saved before a field existed, and moves version-1 settings to the
    /// stricter over-exposure limits.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ExposureThresholds()
        let saved = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        shadowLevel = try c.decodeIfPresent(Int.self, forKey: .shadowLevel) ?? d.shadowLevel
        shadowClipFraction = try c.decodeIfPresent(Double.self, forKey: .shadowClipFraction) ?? d.shadowClipFraction
        darkMean = try c.decodeIfPresent(Double.self, forKey: .darkMean) ?? d.darkMean
        // Absent means you switched it off: an Optional left nil isn't written.
        compensationEV = try c.decodeIfPresent(Double.self, forKey: .compensationEV)
        if saved >= 2 {
            highlightLevel = try c.decodeIfPresent(Int.self, forKey: .highlightLevel) ?? d.highlightLevel
            highlightClipFraction = try c.decodeIfPresent(Double.self, forKey: .highlightClipFraction)
                ?? d.highlightClipFraction
        }
        version = ExposureThresholds.currentVersion
    }
}

public enum ExposureVerdict: String, Codable, Hashable, Sendable {
    case over, under, ok, unknown

    public var flagged: Bool { self == .over || self == .under }
}

public struct ExposureReport: Codable, Hashable, Sendable {
    public var verdict: ExposureVerdict
    public var mean: Double?
    public var highlightClip: Double?
    public var shadowClip: Double?
    public var compensation: Double?
    /// Human-readable reasons, shown in the shot's detail view.
    public var reasons: [String]
    /// The `ExposureAnalyzer.ruleVersion` this verdict came from (nil: before versions). The app
    /// re-checks shots judged under an older rule.
    public var rule: Int? = nil
}

public enum ExposureAnalyzer {
    /// Bumped when the rule itself changes. 2: over-exposure needs real clipping; plus
    /// compensation and a bright picture no longer count.
    public static let ruleVersion = 2

    /// Combines the histogram (if we have one) with EXIF exposure compensation.
    public static func analyze(histogram: Histogram?, info: PhotoInfo?,
                               thresholds t: ExposureThresholds = .default) -> ExposureReport {
        var reasons: [String] = []
        var over = false, under = false
        var mean: Double?, hi: Double?, lo: Double?
        if let h = histogram, h.total > 0 {
            let m = h.mean, hc = h.fraction(atOrAbove: t.highlightLevel), sc = h.fraction(atOrBelow: t.shadowLevel)
            mean = m; hi = hc; lo = sc
            if hc >= t.highlightClipFraction {
                over = true
                reasons.append(String(format: "%.1f%% of the picture blown to white", hc * 100))
            }
            if sc >= t.shadowClipFraction {
                under = true
                reasons.append(String(format: "%.1f%% of pixels crushed black", sc * 100))
            }
            if m <= t.darkMean {
                under = true
                reasons.append(String(format: "dark overall (mean %.0f)", m))
            }
        }
        let comp = info?.exposureCompensation
        // Minus compensation only: plus is you brightening a backlit subject, not a lost highlight.
        if let limit = t.compensationEV, let c = comp, c <= -limit {
            reasons.append(String(format: "exposure compensation %+.1f EV", c))
            under = true
        }
        let verdict: ExposureVerdict
        if histogram == nil && comp == nil {
            verdict = .unknown
        } else if over && under {
            // High-contrast scene clipped at both ends: RAW helps most here; call it by the bigger problem.
            verdict = (hi ?? 0) >= (lo ?? 0) ? .over : .under
            reasons.append("clipped at both ends")
        } else if over {
            verdict = .over
        } else if under {
            verdict = .under
        } else {
            verdict = .ok
        }
        return ExposureReport(verdict: verdict, mean: mean, highlightClip: hi, shadowClip: lo,
                              compensation: comp, reasons: reasons, rule: ruleVersion)
    }
}
