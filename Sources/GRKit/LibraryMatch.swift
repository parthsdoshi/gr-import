import Foundation

/// A photo or video already in the phone's library: its resources' original file names
/// (a RAW+JPEG asset has two) and its creation date.
public struct LibraryAsset: Hashable, Sendable {
    public var filenames: [String]
    public var date: Date?

    public init(filenames: [String], date: Date?) {
        self.filenames = filenames
        self.date = date
    }
}

/// Finds the camera's files that are already in the library, imported earlier by another app
/// (GR WORLD, Image Capture, an SD card reader) or before this app kept its ledger.
///
/// 1. **By name.** A library resource named like the camera file (`R0001234.JPG`, any case) is
///    that file when the dates agree. The dates may differ by whole time-zone steps (the camera's
///    clock has no zone), so a difference of up to 26 hours in 15-minute steps, ±2 s, still
///    counts. GR file numbers wrap after 9999, which the date check catches.
/// 2. **By capture second.** Apps that rename on save (`IMG_1234.JPG`) leave only the date. A shot
///    counts when the library has at least as many unclaimed assets from that exact second
///    as the camera has shots, so a burst isn't half-claimed by one frame. Assets named like a
///    different GR file are never used for this.
public enum LibraryMatcher {
    /// File ids (`CameraFile.id`) found in the library.
    /// - Parameter dates: capture date per shot id, in absolute time.
    public static func match(shots: [Shot], dates: [String: Date], library: [LibraryAsset]) -> Set<String> {
        var byName: [String: [Int]] = [:]
        for (i, a) in library.enumerated() {
            for n in Set(a.filenames.map { $0.lowercased() }) { byName[n, default: []].append(i) }
        }
        var found = Set<String>()
        var claimed = Set<Int>()

        for shot in shots {
            let d = dates[shot.id]
            for f in shot.files {
                guard let candidates = byName[f.name.lowercased()] else { continue }
                if let i = candidates.first(where: { datesAgree(d, library[$0].date) }) {
                    found.insert(f.id)
                    claimed.insert(i)
                }
            }
        }

        // By capture second, for shots whose main file wasn't found by name.
        var cameraBySecond: [Int64: [Shot]] = [:]
        for shot in shots {
            guard let main = shot.previewFile, !found.contains(main.id), let d = dates[shot.id] else { continue }
            cameraBySecond[second(d), default: []].append(shot)
        }
        guard !cameraBySecond.isEmpty else { return found }
        var libraryBySecond: [Int64: Int] = [:]
        for (i, a) in library.enumerated() where !claimed.contains(i) {
            guard let d = a.date, !a.filenames.contains(where: isCameraName) else { continue }
            libraryBySecond[second(d), default: 0] += 1
        }
        for (s, list) in cameraBySecond where (libraryBySecond[s] ?? 0) >= list.count {
            for shot in list { if let main = shot.previewFile { found.insert(main.id) } }
        }
        return found
    }

    /// True when two capture dates can be the same moment read in different time zones.
    static func datesAgree(_ a: Date?, _ b: Date?) -> Bool {
        guard let a, let b else { return true }
        let delta = abs(a.timeIntervalSince(b))
        guard delta <= 26 * 3600 + 2 else { return false }
        let r = delta.truncatingRemainder(dividingBy: 900)
        return r <= 2 || r >= 898
    }

    static func second(_ d: Date) -> Int64 { Int64(d.timeIntervalSince1970.rounded(.down)) }

    /// `R0001234.JPG`, `_R001234.DNG` and similar Ricoh names.
    static func isCameraName(_ name: String) -> Bool {
        let stem = name.split(separator: ".").first.map(String.init) ?? name
        let digits = stem.drop { !$0.isNumber }
        let prefix = stem.prefix(stem.count - digits.count)
        return digits.count >= 4 && digits.allSatisfy(\.isNumber) && prefix.count <= 3
            && prefix.allSatisfy { $0.isLetter || $0 == "_" } && prefix.uppercased().contains("R")
    }
}
