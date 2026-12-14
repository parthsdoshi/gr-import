import Foundation

// Image Control "looks" as stored in the GR IV's Custom 1–3 slots.
//
// Wire format (jeph/gr-photo research/protocol/ble.md § Image Control blob and
// research/protocol/image-control.md §1–4; GR IV firmware 1.20, verified on hardware for reads
// and for Standard-base writes on a GR IV Monochrome fw 1.11):
//   byte 0      format version (the GR IV / IV HDF accept ≤ 1; we write 1)
//   byte 1      unknown, never read by the camera (we keep whatever the camera gave us, else 0)
//   byte 2      base image (`BaseImage`)
//   byte 3      parameter count (never read by the camera; we write it anyway)
//   byte 4+2i   parameter id, byte 5+2i value (signed int8)
//   … zero padding to exactly 56 bytes. The camera refuses any other length.
// The camera rejects the whole write unless the base's parameter ids appear exactly, in ascending
// order, and every value is in range. So we always build the full list for the base.

public enum BaseImage: UInt8, Codable, CaseIterable, Sendable, Identifiable {
    case standard = 0x00, vivid = 0x01, monotone = 0x02, softMonotone = 0x03, hardMonotone = 0x04
    case hiContrastBW = 0x05, positiveFilm = 0x06, bleachBypass = 0x07, retro = 0x08, hdrTone = 0x09
    case negativeFilm = 0x0d, cinemaYellow = 0x0e, cinemaGreen = 0x0f, crossProcessing = 0x10
    case monoStandard = 0x11, monoSoft = 0x12, monoHighContrast = 0x13, monoGrainy = 0x14
    case monoSolid = 0x15, monoHDRTone = 0x16, solarized = 0x18

    public var id: UInt8 { rawValue }

    public var label: String {
        switch self {
        case .standard: return "Standard"
        case .vivid: return "Vivid"
        case .monotone: return "Monotone"
        case .softMonotone: return "Soft Monotone"
        case .hardMonotone: return "Hard Monotone"
        case .hiContrastBW: return "Hi-Contrast B&W"
        case .positiveFilm: return "Positive Film"
        case .bleachBypass: return "Bleach Bypass"
        case .retro: return "Retro"
        case .hdrTone: return "HDR Tone"
        case .negativeFilm: return "Negative Film"
        case .cinemaYellow: return "Cinema (Yellow)"
        case .cinemaGreen: return "Cinema (Green)"
        case .crossProcessing: return "Cross Processing"
        case .monoStandard: return "Standard"
        case .monoSoft: return "Soft"
        case .monoHighContrast: return "High Contrast"
        case .monoGrainy: return "Grainy"
        case .monoSolid: return "Solid"
        case .monoHDRTone: return "HDR Tone"
        case .solarized: return "Solarized Effect"
        }
    }

    /// Bases of the GR IV Monochrome body; the others belong to the GR IV and GR IV HDF.
    public var isMonochromeBody: Bool { rawValue >= 0x11 }

    /// The camera's menu order for the colour bodies.
    public static let colourBodyOrder: [BaseImage] = [
        .standard, .vivid, .monotone, .softMonotone, .hardMonotone, .hiContrastBW, .positiveFilm,
        .bleachBypass, .retro, .hdrTone, .negativeFilm, .cinemaYellow, .cinemaGreen, .crossProcessing,
    ]
    public static let monochromeBodyOrder: [BaseImage] = [
        .monoStandard, .monoSoft, .monoHighContrast, .monoGrainy, .monoSolid, .monoHDRTone, .solarized,
    ]

    /// Bases a body offers, chosen by the model name the camera reports ("GR IV Monochrome", …).
    public static func available(forModel model: String?) -> [BaseImage] {
        if let m = model?.lowercased(), m.contains("mono") { return monochromeBodyOrder }
        return colourBodyOrder
    }

    static let filterIDs: [ImageControlParam] = [.filterRHi, .filterRLo, .filterGHi, .filterGLo, .filterBHi, .filterBLo]

    /// Exactly the parameter ids the camera expects for this base, ascending (image-control.md §3).
    public var parameters: [ImageControlParam] {
        let basic: [ImageControlParam] = [.saturation, .hue, .key, .contrast, .contrastHigh, .contrastLow, .sharpness]
        let tone: [ImageControlParam] = [.key, .contrast, .contrastHigh, .contrastLow, .sharpness, .toningMonotone]
        let grain: [ImageControlParam] = [.grain, .grainSize, .grainStrength]
        switch self {
        case .standard, .vivid: return basic + [.shading, .clarity]
        case .monotone, .hiContrastBW:
            return tone + [.filterEffect] + Self.filterIDs + [.shading, .clarity] + grain
        case .softMonotone: return tone + [.filterEffect] + Self.filterIDs + [.shading] + grain
        case .hardMonotone: return tone + [.shading, .clarity] + grain
        case .positiveFilm, .negativeFilm: return basic + [.shading, .clarity] + grain
        case .bleachBypass: return basic + [.toningBleachBypass, .shading, .clarity]
        case .retro: return basic + [.toningRetro, .shading, .clarity]
        case .hdrTone: return [.saturation, .hue, .toningHDR, .hdrStrength]
        case .cinemaYellow, .cinemaGreen: return basic + [.toningCinema, .shading, .clarity] + grain
        case .crossProcessing: return basic + [.shading, .clarity, .crossProcess]
        case .monoStandard, .monoHighContrast, .monoSolid: return tone + [.shading, .clarity] + grain
        case .monoSoft, .monoGrainy: return tone + [.shading] + grain
        case .monoHDRTone: return [.toningHDR, .hdrStrength]
        case .solarized: return [.key, .sharpness, .toningMonotone, .clarity] + grain + [.solarizationType]
        }
    }

    /// Starting values when switching to this base in the editor. Numeric steps start at 0; enums at
    /// the firmware defaults listed in image-control.md §4. (The camera's own per-base defaults differ,
    /// e.g. Positive Film is key −1, contrast +3; reading a slot gives the real values.)
    public var defaultValues: [ImageControlParam: Int] {
        var v: [ImageControlParam: Int] = [:]
        for p in parameters { v[p] = p.defaultValue }
        if self == .hiContrastBW || self == .monoHighContrast { v[.grain] = 1; v[.grainStrength] = 2 }
        if self == .monoGrainy { v[.grain] = 1 }
        if self == .monoHDRTone { v[.toningHDR] = 0 }
        return v
    }
}

public enum ImageControlParam: UInt8, Codable, CaseIterable, Sendable, Identifiable {
    case saturation = 0x00, hue = 0x01, key = 0x02, contrast = 0x03, contrastHigh = 0x04, contrastLow = 0x05
    case sharpness = 0x06, toningMonotone = 0x07, toningCinema = 0x08, toningBleachBypass = 0x09
    case toningRetro = 0x0a, toningHDR = 0x0b, filterEffect = 0x0c
    case filterRHi = 0x0d, filterRLo = 0x0e, filterGHi = 0x0f, filterGLo = 0x10, filterBHi = 0x11, filterBLo = 0x12
    case shading = 0x13, clarity = 0x14, grain = 0x15, grainSize = 0x16, grainStrength = 0x17
    case hdrStrength = 0x18, crossProcess = 0x19, solarizationType = 0x23

    public var id: UInt8 { rawValue }

    public var label: String {
        switch self {
        case .saturation: return "Saturation"
        case .hue: return "Hue"
        case .key: return "High/Low Key"
        case .contrast: return "Contrast"
        case .contrastHigh: return "Contrast (Highlight)"
        case .contrastLow: return "Contrast (Shadow)"
        case .sharpness: return "Sharpness"
        case .toningMonotone, .toningCinema, .toningBleachBypass, .toningRetro, .toningHDR: return "Toning"
        case .filterEffect: return "Filter Effect"
        case .filterRHi, .filterRLo: return "Filter Red"
        case .filterGHi, .filterGLo: return "Filter Green"
        case .filterBHi, .filterBLo: return "Filter Blue"
        case .shading: return "Shading"
        case .clarity: return "Clarity"
        case .grain: return "Grain Effect"
        case .grainSize: return "Grain Size"
        case .grainStrength: return "Grain Intensity"
        case .hdrStrength: return "HDR Tone Level"
        case .crossProcess: return "Color Tone"
        case .solarizationType: return "Solarization Type"
        }
    }

    /// Allowed values (image-control.md §4). Filter byte halves are handled through `ImageControlLook.filterMix`.
    public var range: ClosedRange<Int> {
        switch self {
        case .saturation, .hue, .key, .contrast, .contrastHigh, .contrastLow, .sharpness,
             .shading, .clarity, .toningRetro: return -4...4
        case .toningMonotone: return 0...5
        case .toningCinema, .grainSize, .grainStrength, .toningHDR, .crossProcess: return 0...2
        case .toningBleachBypass, .hdrStrength: return 0...3
        case .filterEffect, .grain: return 0...1
        case .solarizationType: return 1...3
        case .filterRHi, .filterRLo, .filterGHi, .filterGLo, .filterBHi, .filterBLo: return -128...127
        }
    }

    /// Names for enumerated values; nil means show the number (with a sign).
    public var valueNames: [String]? {
        switch self {
        case .toningMonotone: return ["Off", "Sepia", "Red", "Green", "Blue", "Purple"]
        case .toningCinema, .grainStrength: return ["Low", "Medium", "High"]
        case .toningBleachBypass: return ["Off", "Normal", "Cool", "Warm"]
        case .toningHDR: return ["Off", "Black & White", "Sepia"]
        case .filterEffect, .grain: return ["Off", "On"]
        case .grainSize: return ["Small", "Medium", "Large"]
        case .hdrStrength: return ["Off", "Low", "Medium", "High"]
        case .crossProcess: return ["Basic", "Magenta", "Yellow"]
        case .solarizationType: return ["Type 1", "Type 2", "Type 3"]
        default: return nil
        }
    }

    public func format(_ value: Int) -> String {
        if let names = valueNames {
            let i = value - range.lowerBound
            return names.indices.contains(i) ? names[i] : "\(value)"
        }
        return value > 0 ? "+\(value)" : "\(value)"
    }

    public var isFilterByte: Bool { BaseImage.filterIDs.contains(self) }

    public var defaultValue: Int {
        switch self {
        case .toningCinema, .toningBleachBypass, .grainSize, .grainStrength, .toningRetro: return 1
        case .hdrStrength: return 2
        case .solarizationType: return 1
        default: return 0
        }
    }
}

public enum ImageControlError: Error, Equatable, CustomStringConvertible, Sendable {
    case wrongLength(Int)
    case unsupportedVersion(UInt8)
    case unknownBase(UInt8)
    case valueOutOfRange(ImageControlParam, Int)
    case nameInvalid(String)

    public var description: String {
        switch self {
        case .wrongLength(let n): return "Look data is \(n) bytes; the camera uses 56."
        case .unsupportedVersion(let v): return "Unknown look format version \(v)."
        case .unknownBase(let b): return "Unknown base image 0x\(String(b, radix: 16))."
        case .valueOutOfRange(let p, let v): return "\(p.label) can't be \(v)."
        case .nameInvalid(let n): return "“\(n)” isn't a valid slot name (32 ASCII characters at most)."
        }
    }
}

/// A look: a base image plus its parameter values, and the slot name the camera shows.
public struct ImageControlLook: Codable, Hashable, Sendable, Identifiable {
    public static let blobLength = 56
    public static let maxNameLength = 32

    public var id: UUID
    public var name: String
    public var base: BaseImage
    public var values: [ImageControlParam: Int]
    /// Byte 1 as the camera produced it; meaning unknown, kept for round-trips.
    public var reserved: UInt8 = 0

    public init(id: UUID = UUID(), name: String, base: BaseImage, values: [ImageControlParam: Int]? = nil) {
        self.id = id
        self.name = name
        self.base = base
        self.values = base.defaultValues.merging(values ?? [:]) { _, new in new }
    }

    public func value(_ p: ImageControlParam) -> Int { values[p] ?? p.defaultValue }

    /// Changes the base, keeping every value the new base shares with the old one.
    public mutating func switchBase(to newBase: BaseImage) {
        var v = newBase.defaultValues
        for p in newBase.parameters { if let old = values[p] { v[p] = old } }
        base = newBase
        values = v
    }

    /// The three filter-channel weights (percent, −200…+200), stored as two signed bytes each.
    public var filterMix: (r: Int, g: Int, b: Int) {
        get {
            func ch(_ hi: ImageControlParam, _ lo: ImageControlParam) -> Int {
                var v = ((value(hi) & 0xff) << 8) | (value(lo) & 0xff)
                if v >= 0x8000 { v -= 0x10000 }
                return v
            }
            return (ch(.filterRHi, .filterRLo), ch(.filterGHi, .filterGLo), ch(.filterBHi, .filterBLo))
        }
        set {
            func put(_ v: Int, _ hi: ImageControlParam, _ lo: ImageControlParam) {
                let c = max(-200, min(200, v)) & 0xffff
                values[hi] = Int(Int8(bitPattern: UInt8(c >> 8)))
                values[lo] = Int(Int8(bitPattern: UInt8(c & 0xff)))
            }
            put(newValue.r, .filterRHi, .filterRLo)
            put(newValue.g, .filterGHi, .filterGLo)
            put(newValue.b, .filterBHi, .filterBLo)
        }
    }

    /// The parameters the editor shows: the filter bytes are edited as one mix, and grain size and
    /// intensity only while grain is on (as on the camera).
    public var editableParameters: [ImageControlParam] {
        base.parameters.filter { p in
            if p.isFilterByte { return false }
            if (p == .grainSize || p == .grainStrength) && value(.grain) == 0 { return false }
            return true
        }
    }

    // MARK: Wire encoding

    public static func decode(_ data: Data, name: String = "") throws -> ImageControlLook {
        let b = [UInt8](data)
        guard b.count >= 4 else { throw ImageControlError.wrongLength(b.count) }
        guard [0, 1, 2, 4].contains(b[0]) else { throw ImageControlError.unsupportedVersion(b[0]) }
        guard let base = BaseImage(rawValue: b[2]) else { throw ImageControlError.unknownBase(b[2]) }
        var values: [ImageControlParam: Int] = [:]
        let count = Int(b[3])
        var i = 4
        for _ in 0..<count {
            guard i + 1 < b.count else { break }
            if let p = ImageControlParam(rawValue: b[i]) {
                values[p] = Int(Int8(bitPattern: b[i + 1]))
            }
            i += 2
        }
        var look = ImageControlLook(name: name, base: base, values: values)
        look.reserved = b[1]
        return look
    }

    /// Validates and encodes to the exact 56-byte layout the camera accepts.
    public func encode() throws -> Data {
        var out: [UInt8] = [1, reserved, base.rawValue]
        let params = base.parameters
        out.append(UInt8(params.count))
        for p in params {
            let v = value(p)
            guard p.range.contains(v) else { throw ImageControlError.valueOutOfRange(p, v) }
            out.append(p.rawValue)
            out.append(UInt8(bitPattern: Int8(v)))
        }
        if params.contains(.filterRHi) {
            let m = filterMix
            for c in [m.r, m.g, m.b] where !(-200...200).contains(c) {
                throw ImageControlError.valueOutOfRange(.filterEffect, c)
            }
        }
        precondition(out.count <= Self.blobLength, "base \(base) has too many parameters")
        out += [UInt8](repeating: 0, count: Self.blobLength - out.count)
        return Data(out)
    }

    /// Slot names: up to 32 ASCII letters, digits, spaces and common symbols (image-control.md §2).
    public static func isValidName(_ s: String) -> Bool {
        guard !s.isEmpty, s.utf8.count <= maxNameLength else { return false }
        let allowed = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 @#%:.,/+\\\"'`~^*=()<>[]!?&_-")
        return s.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    public func encodedName() throws -> Data {
        guard Self.isValidName(name) else { throw ImageControlError.nameInvalid(name) }
        return Data(name.utf8)
    }

    public static func decodeName(_ data: Data) -> String {
        String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
    }

    /// A one-line summary for lists: the base and the non-default values.
    public var summary: String {
        let defaults = base.defaultValues
        let changed = editableParameters.filter { value($0) != defaults[$0] }.prefix(3)
        let parts = changed.map { "\(shortLabel($0)) \($0.format(value($0)))" }
        return ([base.label] + parts).joined(separator: " · ")
    }

    private func shortLabel(_ p: ImageControlParam) -> String {
        switch p {
        case .saturation: return "Sat"
        case .key: return "Key"
        case .contrastHigh: return "Highlights"
        case .contrastLow: return "Shadows"
        case .grain: return "Grain"
        default: return p.label
        }
    }
}

/// The Bluetooth characteristics for the Custom slots (Camera Control service 9F00F387-…).
public enum CustomSlot: Int, Codable, CaseIterable, Sendable, Identifiable {
    case one = 1, two = 2, three = 3
    public var id: Int { rawValue }

    public static let serviceUUID = "9F00F387-8345-4BBC-8B92-B87B52E3091A"

    public var dataUUID: String {
        switch self {
        case .one: return "3E0673E0-1C7B-4F97-8CA6-5C2C8BC56680"
        case .two: return "0936B04C-7269-4CEF-9F34-07217D40CC55"
        case .three: return "CD879E7A-AB9F-4C58-90ED-689BAE67EF8E"
        }
    }

    public var nameUUID: String {
        switch self {
        case .one: return "30ADB439-1BC0-4B8E-9C8B-2BD1892AD6B0"
        case .two: return "E799198F-CF3F-4650-9373-B15DDA1B618C"
        case .three: return "DF77DD09-0A48-44AA-9664-2116D03B6FD7"
        }
    }

    public var label: String { "Custom \(rawValue)" }
}
