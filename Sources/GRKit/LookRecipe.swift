import Foundation

/// An approximation of what a look does to a photo, as plain numbers the app turns into Core Image
/// filters. It is not Ricoh's processing: the camera develops from the sensor data with its own
/// curves. This is close enough to compare looks and see what a slider does.
///
/// Every number is here (and tested on Linux) so the rendering code only has to apply them.
public struct LookRecipe: Hashable, Sendable {
    /// Black and white, from `mix`.
    public var monochrome = false
    /// Red, green and blue weights for black and white (they sum to about 1).
    public var mix: [Double] = [0.2126, 0.7152, 0.0722]
    /// Colour saturation multiplier (1 = unchanged).
    public var saturation = 1.0
    /// Hue rotation in degrees.
    public var hueDegrees = 0.0
    /// Brightness change in EV (High/Low Key).
    public var exposureEV = 0.0
    /// Tone curve: output levels (0…1) at inputs 0, 0.25, 0.5, 0.75 and 1.
    public var curve: [Double] = LookRecipe.identityCurve
    /// −1 cooler … +1 warmer.
    public var warmth = 0.0
    /// −1 greener … +1 more magenta.
    public var greenMagenta = 0.0
    /// Toning colour for black and white (RGB 0…1), and how strongly it's applied (0…1).
    public var tint: [Double]? = nil
    public var tintAmount = 0.0
    /// Vignette: + darkens the corners, − lightens them (about −1…1).
    public var vignette = 0.0
    /// Local contrast: + crisper, − softer (about −1…1).
    public var clarity = 0.0
    /// Edge sharpening: + sharper, − softer (about −0.4…0.4).
    public var sharpness = 0.0
    /// Film grain strength (0 = none) and size (1 = fine).
    public var grain = 0.0
    public var grainSize = 1.0

    public static let identityCurve: [Double] = [0, 0.25, 0.5, 0.75, 1]

    public init() {}

    /// True when it changes nothing (the preview can show the photo as it is).
    public var isIdentity: Bool { self == LookRecipe() }

    public init(_ look: ImageControlLook) {
        let params = Set(look.base.parameters)
        /// A parameter's value, or 0 when this base doesn't have it.
        func v(_ p: ImageControlParam) -> Double { params.contains(p) ? Double(look.value(p)) : 0 }
        func pick(_ p: ImageControlParam, _ options: [Double]) -> Double {
            let i = Int(v(p)) - p.range.lowerBound
            return options[max(0, min(options.count - 1, i))]
        }

        var contrast = 0.0    // in the camera's contrast steps
        var fade = 0.0        // lifted blacks, 0…1
        var solarize: Int? = nil

        switch look.base {
        case .standard:
            break
        case .vivid:
            saturation = 1.35; contrast = 1
        case .monotone, .monoStandard:
            monochrome = true
        case .softMonotone, .monoSoft:
            monochrome = true; contrast = -2; clarity = -0.3
        case .hardMonotone, .monoSolid:
            monochrome = true; contrast = 2; clarity = 0.3
        case .hiContrastBW, .monoHighContrast:
            monochrome = true; contrast = 4
        case .monoGrainy:
            monochrome = true; contrast = 1
        case .positiveFilm:
            saturation = 1.2; contrast = 2
        case .negativeFilm:
            saturation = 0.85; contrast = -1; fade = 0.04; warmth = 0.05
        case .bleachBypass:
            saturation = 0.4; contrast = 3
            warmth = pick(.toningBleachBypass, [0, 0, -0.3, 0.3])
        case .retro:
            saturation = 0.7; contrast = -1; fade = 0.08
            warmth = 0.25 + 0.06 * v(.toningRetro)
        case .hdrTone, .monoHDRTone:
            clarity = 0.3 + 0.25 * v(.hdrStrength)
            contrast = -1
            let toning = Int(v(.toningHDR))
            if look.base == .monoHDRTone || toning >= 1 { monochrome = true }
            if toning == 2 { tint = LookRecipe.sepia; tintAmount = 0.6 }
        case .cinemaYellow:
            let s = pick(.toningCinema, [0.6, 1, 1.4])
            saturation = 0.85; fade = 0.03
            warmth = 0.3 * s; greenMagenta = -0.05 * s
        case .cinemaGreen:
            let s = pick(.toningCinema, [0.6, 1, 1.4])
            saturation = 0.85; fade = 0.03
            greenMagenta = -0.3 * s; warmth = -0.05 * s
        case .crossProcessing:
            saturation = 1.2; contrast = 2
            switch Int(v(.crossProcess)) {
            case 1: greenMagenta = 0.3
            case 2: warmth = 0.35; greenMagenta = -0.05
            default: greenMagenta = -0.2; warmth = 0.15
            }
        case .solarized:
            monochrome = true
            solarize = Int(v(.solarizationType))
        }

        // Your adjustments, on top of the base.
        saturation = max(0, saturation * (1 + 0.12 * v(.saturation)))
        hueDegrees = 4 * v(.hue)
        exposureEV = 0.2 * v(.key)
        contrast += v(.contrast)
        vignette = 0.2 * v(.shading)
        clarity += 0.15 * v(.clarity)
        sharpness = 0.1 * v(.sharpness)

        if monochrome {
            if params.contains(.filterEffect), v(.filterEffect) == 1 {
                let m = look.filterMix
                if m.r != 0 || m.g != 0 || m.b != 0 {
                    mix = [Double(m.r) / 100, Double(m.g) / 100, Double(m.b) / 100]
                }
            }
            let toning = Int(v(.toningMonotone))
            if toning > 0, toning <= LookRecipe.toningColours.count {
                tint = LookRecipe.toningColours[toning - 1]
                tintAmount = 0.6
            }
            saturation = 0
            hueDegrees = 0
        }

        if params.contains(.grain), v(.grain) == 1 {
            grain = pick(.grainStrength, [0.04, 0.07, 0.11])
            grainSize = pick(.grainSize, [1, 1.6, 2.4])
        } else if look.base == .monoGrainy {
            grain = 0.07
        }

        if let type = solarize {
            curve = LookRecipe.solarizationCurves[max(0, min(2, type - 1))]
        } else {
            curve = LookRecipe.toneCurve(contrast: contrast, highlights: v(.contrastHigh),
                                         shadows: v(.contrastLow), fade: fade)
        }
    }

    /// An S-curve from the camera's contrast steps. `highlights` + brightens the top end,
    /// `shadows` + deepens the bottom end, `fade` lifts the blacks. Always rising.
    static func toneCurve(contrast: Double, highlights: Double, shadows: Double, fade: Double) -> [Double] {
        var y = identityCurve
        y[0] = fade
        y[1] = 0.25 - 0.018 * contrast - 0.02 * shadows + 0.5 * fade
        y[3] = 0.75 + 0.018 * contrast + 0.02 * highlights
        y[4] = 1 - 0.5 * fade
        // Keep it rising and inside 0…1.
        for i in y.indices { y[i] = max(0, min(1, y[i])) }
        for i in 1..<y.count where y[i] <= y[i - 1] { y[i] = min(1, y[i - 1] + 0.01) }
        return y
    }

    static let sepia: [Double] = [0.80, 0.62, 0.42]
    /// Sepia, red, green, blue, purple (Toning 1…5).
    static let toningColours: [[Double]] = [
        sepia, [0.90, 0.45, 0.45], [0.50, 0.80, 0.50], [0.45, 0.60, 0.95], [0.75, 0.50, 0.90],
    ]
    static let solarizationCurves: [[Double]] = [
        [0, 0.5, 1, 0.5, 0], [0, 0.4, 0.8, 0.6, 0.25], [0.2, 0.55, 0.9, 0.45, 0.1],
    ]
}
