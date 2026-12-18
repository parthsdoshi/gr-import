import Foundation
import GRKit

/// Everything on the Settings screen, saved as JSON in Application Support.
struct AppSettings: Codable, Equatable {
    /// GRKit's import rules (JPEG policy, thresholds, album, parallel downloads…).
    var rules = ImportRules()
    /// Bring the DNG when the JPEG is over-exposed.
    var rawWhenOver = true
    /// Bring the DNG when the JPEG is under-exposed.
    var rawWhenUnder = true
    /// Bring every DNG, ignoring the rules.
    var rawAlways = false
    /// Start importing new shots as soon as the camera connects.
    var importOnConnect = false
    /// Save a JPEG and its DNG as one photo (RAW+JPEG), as an SD card import in Photos does.
    var pairRAWWithJPEG = true
    /// Put imports into an album.
    var useAlbum = true
    /// Notify when a card is fully imported (safe to format on the camera).
    var notifyCardFullyImported = true
    /// Turn the camera's Wi-Fi off when an import finishes.
    var wifiOffWhenDone = false
    /// Count shots already in the photo library (imported by another app) as imported.
    var matchLibrary = true
    /// Develop the DNG of over- or under-exposed shots on the phone and list them for review.
    var autoFix = true
    /// How accepted fixes are saved: HEIC or JPEG, as an edit of the photo or a new one.
    var fixOutput = FixOutput()

    init() {
        rules.rawPolicy = .exposureOrMarked
        rules.jpegPolicy = .allNew
        rules.deleteAfterImport = false
    }

    init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        rules = (try? c.decode(ImportRules.self, forKey: .rules)) ?? rules
        rawWhenOver = (try? c.decode(Bool.self, forKey: .rawWhenOver)) ?? rawWhenOver
        rawWhenUnder = (try? c.decode(Bool.self, forKey: .rawWhenUnder)) ?? rawWhenUnder
        rawAlways = (try? c.decode(Bool.self, forKey: .rawAlways)) ?? rawAlways
        importOnConnect = (try? c.decode(Bool.self, forKey: .importOnConnect)) ?? importOnConnect
        pairRAWWithJPEG = (try? c.decode(Bool.self, forKey: .pairRAWWithJPEG)) ?? pairRAWWithJPEG
        useAlbum = (try? c.decode(Bool.self, forKey: .useAlbum)) ?? useAlbum
        notifyCardFullyImported = (try? c.decode(Bool.self, forKey: .notifyCardFullyImported)) ?? notifyCardFullyImported
        wifiOffWhenDone = (try? c.decode(Bool.self, forKey: .wifiOffWhenDone)) ?? wifiOffWhenDone
        matchLibrary = (try? c.decode(Bool.self, forKey: .matchLibrary)) ?? matchLibrary
        autoFix = (try? c.decode(Bool.self, forKey: .autoFix)) ?? autoFix
        fixOutput = (try? c.decode(FixOutput.self, forKey: .fixOutput)) ?? fixOutput
    }

    /// The rules handed to GRKit's planner. Manual picks always count; the exposure rule is
    /// narrowed to over/under in `AppModel.exposureForPlanning()`.
    var effectiveRules: ImportRules {
        var r = rules
        r.deleteAfterImport = false
        if rawAlways {
            r.rawPolicy = .all
        } else if rawWhenOver || rawWhenUnder {
            r.rawPolicy = .exposureOrMarked
        } else {
            r.rawPolicy = .markedOnly
        }
        r.parallelDownloads = max(1, min(4, r.parallelDownloads))
        return r
    }
}

/// Small JSON files in Application Support.
enum Store {
    static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("GRImport", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func load<T: Decodable>(_ type: T.Type, _ name: String) -> T? {
        guard let d = try? Data(contentsOf: directory.appendingPathComponent(name)) else { return nil }
        return try? JSONDecoder().decode(T.self, from: d)
    }

    static func save<T: Encodable>(_ value: T, _ name: String) {
        guard let d = try? JSONEncoder().encode(value) else { return }
        try? d.write(to: directory.appendingPathComponent(name), options: .atomic)
    }
}
