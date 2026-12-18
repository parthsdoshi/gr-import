import Foundation

/// Which card a file lives on. The GR IV has internal memory plus an SD slot;
/// the GR III has one storage and no `storage` parameter at all (`nil`).
/// Values are whatever the camera reports in `props.storages[].name` ("in", "sd", "sd1").
public struct StorageSlot: RawRepresentable, Codable, Hashable, Sendable {
    public var rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(_ raw: String) { self.rawValue = raw }

    public static let internalMemory = StorageSlot("in")
    public static let sd = StorageSlot("sd1")  // the GR IV names its SD slot "sd1" (http-api.md §1)

    public init(from decoder: Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }

    public var label: String {
        if rawValue == "in" { return "Internal" }
        if rawValue.hasPrefix("sd") { return "SD card" }
        return rawValue
    }
}

public enum FileKind: String, Codable, Hashable, Sendable {
    case jpeg, raw, movie, other

    public init(fileName: String) {
        switch (fileName as NSString).pathExtension.uppercased() {
        case "JPG", "JPEG": self = .jpeg
        case "DNG": self = .raw
        case "MOV", "MP4": self = .movie
        default: self = .other
        }
    }
}

/// One file on the camera, e.g. `100RICOH/R0001234.DNG` on the SD card.
public struct CameraFile: Codable, Hashable, Sendable, Identifiable {
    public var storage: StorageSlot?
    public var dir: String
    public var name: String

    public init(storage: StorageSlot? = nil, dir: String, name: String) {
        self.storage = storage
        self.dir = dir
        self.name = name
    }

    /// Stable key used by the journal and the imported-files ledger.
    public var id: String { "\(storage?.rawValue ?? "-")/\(dir)/\(name)" }
    public var kind: FileKind { FileKind(fileName: name) }
    /// File name without extension: `R0001234`. JPEG and DNG of one shot share it.
    public var stem: String { (name as NSString).deletingPathExtension }
    /// Path relative to `/v1/photos/`.
    public var path: String { "\(dir)/\(name)" }
}

/// A shot groups the files that share a stem in one folder (JPEG + DNG, or a MOV).
public struct Shot: Codable, Hashable, Sendable, Identifiable {
    public var storage: StorageSlot?
    public var dir: String
    public var stem: String
    public var jpeg: CameraFile?
    public var raw: CameraFile?
    public var movie: CameraFile?

    public var id: String { "\(storage?.rawValue ?? "-")/\(dir)/\(stem)" }
    public var files: [CameraFile] { [jpeg, raw, movie].compactMap { $0 } }
    /// The file used for thumbnails and exposure analysis.
    public var previewFile: CameraFile? { jpeg ?? raw ?? movie }

    /// Groups a flat camera listing into shots, oldest first (camera order).
    public static func group(_ files: [CameraFile]) -> [Shot] {
        var order: [String] = []
        var byID: [String: Shot] = [:]
        for f in files {
            let id = "\(f.storage?.rawValue ?? "-")/\(f.dir)/\(f.stem)"
            var shot = byID[id] ?? Shot(storage: f.storage, dir: f.dir, stem: f.stem)
            if byID[id] == nil { order.append(id) }
            switch f.kind {
            case .jpeg: shot.jpeg = f
            case .raw: shot.raw = f
            case .movie: shot.movie = f
            case .other: continue
            }
            byID[id] = shot
        }
        return order.compactMap { byID[$0] }.filter { !$0.files.isEmpty }
    }
}

// MARK: - Wire formats (tolerant decoding: the API is unofficial and varies by model/firmware)

struct PhotoListResponse: Decodable {
    struct Dir: Decodable {
        var name: String
        var files: [String]
    }
    struct StorageDirs: Decodable {
        var name: String?
        var dirs: [Dir]?
    }
    var errCode: Int?
    var errMsg: String?
    var dirs: [Dir]?
    var storages: [StorageDirs]?
}

/// Per-file metadata from `GET /v1/photos/<dir>/<file>/info`.
/// Every field is optional: models disagree on names and formats.
public struct PhotoInfo: Codable, Hashable, Sendable {
    public var cameraModel: String?
    public var size: Int64?
    public var datetime: String?
    public var orientation: Int?
    public var aspectRatio: String?
    /// Aperture, e.g. "2.8" or "F2.8".
    public var av: String?
    /// Shutter, e.g. "1/250".
    public var tv: String?
    /// ISO, e.g. "200".
    public var sv: String?
    /// Exposure compensation in EV, e.g. "+0.7" or "-1.3".
    public var xv: String?
    public var lat: Double?
    public var lng: Double?

    public init(cameraModel: String? = nil, size: Int64? = nil, datetime: String? = nil,
                orientation: Int? = nil, aspectRatio: String? = nil, av: String? = nil,
                tv: String? = nil, sv: String? = nil, xv: String? = nil,
                lat: Double? = nil, lng: Double? = nil) {
        self.cameraModel = cameraModel; self.size = size; self.datetime = datetime
        self.orientation = orientation; self.aspectRatio = aspectRatio
        self.av = av; self.tv = tv; self.sv = sv; self.xv = xv; self.lat = lat; self.lng = lng
    }

    enum CodingKeys: String, CodingKey {
        case cameraModel, size, datetime, orientation, aspectRatio, av, tv, sv, xv, lat, lng
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cameraModel = c.lossyString(.cameraModel)
        size = c.lossyInt64(.size)
        datetime = c.lossyString(.datetime)
        orientation = c.lossyInt64(.orientation).map(Int.init)
        aspectRatio = c.lossyString(.aspectRatio)
        av = c.lossyString(.av)
        tv = c.lossyString(.tv)
        sv = c.lossyString(.sv)
        xv = c.lossyString(.xv)
        lat = c.lossyDouble(.lat)
        lng = c.lossyDouble(.lng)
    }

    /// Exposure compensation in EV, parsed from `xv` ("+0.7", "-1.3", "0.0", "+1/3").
    public var exposureCompensation: Double? {
        guard var s = xv?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
        s = s.replacingOccurrences(of: "EV", with: "").trimmingCharacters(in: .whitespaces)
        var sign = 1.0
        if s.hasPrefix("+") { s.removeFirst() } else if s.hasPrefix("-") { sign = -1; s.removeFirst() }
        if let slash = s.firstIndex(of: "/") {
            // "1 1/3" or "1/3"
            let parts = s.split(separator: " ")
            var whole = 0.0
            var frac = String(s)
            if parts.count == 2 { whole = Double(parts[0]) ?? 0; frac = String(parts[1]) }
            let fp = frac.split(separator: "/")
            guard fp.count == 2, let n = Double(fp[0]), let d = Double(fp[1]), d != 0 else { return nil }
            _ = slash
            return sign * (whole + n / d)
        }
        return Double(s).map { sign * $0 }
    }

    /// Capture time. `datetime` is the camera's clock with no zone (`YYYY-MM-DDThh:mm:ss`), read
    /// in `timeZone`; a trailing `Z` or `±hh[:]mm` is honoured. Parsed by hand: the grid groups
    /// every shot by day, and a DateFormatter per call made that a visible stall.
    public func captureDate(timeZone: TimeZone = .current) -> Date? {
        guard let s = datetime else { return nil }
        return Self.parseCaptureDate(s, timeZone: timeZone)
    }

    static func parseCaptureDate(_ s: String, timeZone: TimeZone) -> Date? {
        let u = Array(s.utf8)
        guard u.count >= 19 else { return nil }
        func num(_ at: Int, _ len: Int) -> Int? {
            guard at + len <= u.count else { return nil }
            var v = 0
            for i in at..<(at + len) {
                let c = u[i]
                guard c >= 48 && c <= 57 else { return nil }
                v = v * 10 + Int(c - 48)
            }
            return v
        }
        let dash = UInt8(ascii: "-"), colon = UInt8(ascii: ":"), t = UInt8(ascii: "T"), space = UInt8(ascii: " ")
        guard (u[4] == dash || u[4] == colon), u[7] == u[4], (u[10] == t || u[10] == space),
              u[13] == colon, u[16] == colon,
              let y = num(0, 4), let mo = num(5, 2), let d = num(8, 2),
              let h = num(11, 2), let mi = num(14, 2), let se = num(17, 2),
              (1...12).contains(mo), (1...31).contains(d), h < 24, mi < 60, se < 61
        else { return nil }
        // Days since 1970-01-01 (proleptic Gregorian), H. Hinnant's days_from_civil.
        let yy = mo <= 2 ? y - 1 : y
        let era = (yy >= 0 ? yy : yy - 399) / 400
        let yoe = yy - era * 400
        let doy = (153 * (mo > 2 ? mo - 3 : mo + 9) + 2) / 5 + d - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = era * 146_097 + doe - 719_468
        guard d <= Self.daysIn(month: mo, year: y) else { return nil }
        let local = TimeInterval(days * 86_400 + h * 3_600 + mi * 60 + se)

        let rest = u[19...]
        if rest.isEmpty {
            // Local wall time → UTC; the second pass gets the offset right across a DST change.
            let guess = timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: local))
            let offset = timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: local - TimeInterval(guess)))
            return Date(timeIntervalSince1970: local - TimeInterval(offset))
        }
        if rest.count == 1 && rest.first == UInt8(ascii: "Z") { return Date(timeIntervalSince1970: local) }
        let sign = rest.first == UInt8(ascii: "+") ? 1 : (rest.first == dash ? -1 : 0)
        guard sign != 0 else { return nil }
        let digits = rest.dropFirst().filter { $0 != colon }
        guard digits.count == 4 || digits.count == 2, digits.allSatisfy({ $0 >= 48 && $0 <= 57 }) else { return nil }
        let ds = digits.map { Int($0 - 48) }
        let oh = ds[0] * 10 + ds[1], om = ds.count == 4 ? ds[2] * 10 + ds[3] : 0
        return Date(timeIntervalSince1970: local - TimeInterval(sign * (oh * 3_600 + om * 60)))
    }

    private static func daysIn(month: Int, year: Int) -> Int {
        switch month {
        case 2: return (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 ? 29 : 28
        case 4, 6, 9, 11: return 30
        default: return 31
        }
    }
}

/// The parts of `GET /v1/props` the app uses. Unknown keys are ignored.
public struct CameraProps: Codable, Hashable, Sendable {
    public struct Storage: Codable, Hashable, Sendable {
        public var name: String?
        public var remain: Int64?
        public var equipped: Bool?
    }
    public var model: String?
    public var serialNo: String?
    public var firmwareVersion: String?
    public var battery: Int?
    public var ssid: String?
    public var storages: [Storage]?
    /// Current Image Control (the API calls it `effect`), e.g. "col_vivid", "efc_hiContrastBW".
    public var effect: String?
    public var effectList: [String]?
    public var exposureMode: String?

    enum CodingKeys: String, CodingKey {
        case model, serialNo, firmwareVersion, battery, ssid, storages, effect, effectList, exposureMode
    }

    public init(model: String? = nil, serialNo: String? = nil, firmwareVersion: String? = nil,
                battery: Int? = nil, ssid: String? = nil, storages: [Storage]? = nil,
                effect: String? = nil, effectList: [String]? = nil, exposureMode: String? = nil) {
        self.model = model; self.serialNo = serialNo; self.firmwareVersion = firmwareVersion
        self.battery = battery; self.ssid = ssid; self.storages = storages
        self.effect = effect; self.effectList = effectList; self.exposureMode = exposureMode
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        model = c.lossyString(.model)
        serialNo = c.lossyString(.serialNo)
        firmwareVersion = c.lossyString(.firmwareVersion)
        battery = c.lossyInt64(.battery).map(Int.init)
        ssid = c.lossyString(.ssid)
        storages = try? c.decodeIfPresent([Storage].self, forKey: .storages)
        effect = c.lossyString(.effect)
        effectList = try? c.decodeIfPresent([String].self, forKey: .effectList)
        exposureMode = c.lossyString(.exposureMode)
    }

    /// Storages the camera reports, mapped to slots we know. Empty for single-storage models.
    public var storageSlots: [StorageSlot] {
        (storages ?? []).compactMap { s in
            if s.equipped == false { return nil }
            return s.name.map(StorageSlot.init(rawValue:))
        }
    }
}

extension KeyedDecodingContainer {
    func lossyString(_ key: Key) -> String? {
        if let s = try? decodeIfPresent(String.self, forKey: key) { return s }
        if let i = try? decodeIfPresent(Int64.self, forKey: key) { return String(i) }
        if let d = try? decodeIfPresent(Double.self, forKey: key) { return String(d) }
        return nil
    }
    func lossyInt64(_ key: Key) -> Int64? {
        if let i = try? decodeIfPresent(Int64.self, forKey: key) { return i }
        if let d = try? decodeIfPresent(Double.self, forKey: key) { return Int64(d) }
        if let s = try? decodeIfPresent(String.self, forKey: key) { return Int64(s.filter { $0.isNumber || $0 == "-" }) }
        return nil
    }
    func lossyDouble(_ key: Key) -> Double? {
        if let d = try? decodeIfPresent(Double.self, forKey: key) { return d }
        if let s = try? decodeIfPresent(String.self, forKey: key) { return Double(s) }
        return nil
    }
}
