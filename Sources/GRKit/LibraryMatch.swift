import Foundation

/// A photo or video already in the phone's library: its resources' original file names
/// (a RAW+JPEG asset has two), its creation date and its pixel size.
public struct LibraryAsset: Hashable, Sendable {
    public var filenames: [String]
    public var date: Date?
    /// Pixel size as Photos reports it (0 when unknown).
    public var pixelWidth: Int
    public var pixelHeight: Int
    public var isVideo: Bool

    public init(filenames: [String], date: Date?, pixelWidth: Int = 0, pixelHeight: Int = 0, isVideo: Bool = false) {
        self.filenames = filenames
        self.date = date
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.isVideo = isVideo
    }

    /// Long side over short side, or nil when the size is unknown.
    var aspect: Double? {
        guard pixelWidth > 0, pixelHeight > 0 else { return nil }
        return Double(max(pixelWidth, pixelHeight)) / Double(min(pixelWidth, pixelHeight))
    }
}

/// What `LibraryMatcher` found.
public struct LibraryMatchResult: Equatable, Sendable {
    /// File ids (`CameraFile.id`) found in the library.
    public var files: Set<String> = []
    /// Shots found by file name, and by capture time alone.
    public var shotsByName = 0
    public var shotsByDate = 0
    /// Differences between the library's dates and the camera's clock (library minus camera,
    /// seconds) that many shots agree on, besides zero. A camera clock set to another time zone,
    /// or a few minutes off, shows up here.
    public var clockOffsets: [TimeInterval] = []
}

/// Finds the camera's files that are already in the library, imported earlier by another app
/// (GR WORLD, Image Capture, an SD card reader) or before this app kept its ledger.
///
/// The camera's clock has no time zone and may be off, and Photos reads the same EXIF time in
/// whatever zone the phone was in, so the two dates of one shot can differ by a fixed amount.
///
/// 1. **By name.** A library resource named like the camera file (`R0001234.JPG`, any case or
///    extension) is that file when the dates agree, give or take whole time-zone steps, ±2 s.
///    GR file numbers wrap after 9999, which the date check catches.
/// 2. **By capture time.** Apps that rename on save (`IMG_1234.JPG`) leave only the date. A shot
///    counts when a library item of the same kind (photo or video) and shape (aspect ratio) is
///    within 2 s of its capture time. Frames shot in the same second all need one, so a burst
///    isn't half-claimed by one frame. Items named like a different GR file are never used here.
/// 3. **Clock offset.** For what's left, every pair of a shot and a library item of the same
///    kind and shape within 27 hours votes for its time difference. A difference that many
///    shots share is the offset between the camera's clock and the library's dates (a clock
///    set to another zone, or a few minutes off): two name matches are enough, capture times
///    alone must stand well above chance. Steps 1 and 2 then run again at that offset.
public enum LibraryMatcher {
    /// File ids (`CameraFile.id`) found in the library.
    /// - Parameters:
    ///   - dates: capture date per shot id, in absolute time.
    ///   - aspects: long side over short side per shot id (`aspectRatio` from `/info`), when known.
    public static func match(shots: [Shot], dates: [String: Date], aspects: [String: Double] = [:],
                             library: [LibraryAsset]) -> Set<String> {
        matchDetailed(shots: shots, dates: dates, aspects: aspects, library: library).files
    }

    static let window: TimeInterval = 27 * 3600
    static let tolerance: TimeInterval = 2

    public static func matchDetailed(shots: [Shot], dates: [String: Date], aspects: [String: Double] = [:],
                                     library: [LibraryAsset]) -> LibraryMatchResult {
        var result = LibraryMatchResult()
        guard !shots.isEmpty, !library.isEmpty else { return result }

        func compatible(_ shot: Shot, _ a: LibraryAsset) -> Bool {
            let movie = shot.jpeg == nil && shot.raw == nil && shot.movie != nil
            guard movie == a.isVideo else { return false }
            guard !movie, let s = aspects[shot.id], s > 0, let l = a.aspect else { return true }
            return abs(s - l) / s <= 0.03
        }

        // Library items by lowercased file name and stem.
        var byName: [String: [Int]] = [:]
        for (i, a) in library.enumerated() {
            var keys = Set<String>()
            for n in a.filenames {
                let lower = n.lowercased()
                keys.insert(lower)
                keys.insert(stem(lower))
            }
            for k in keys { byName[k, default: []].append(i) }
        }

        // Candidates for date matching: dated, and not named like some GR file.
        let dated: [(date: Date, index: Int)] = library.enumerated()
            .compactMap { i, a in
                guard let d = a.date, !a.filenames.contains(where: isCameraName) else { return nil }
                return (d, i)
            }
            .sorted { $0.date < $1.date }
        let datedTimes = dated.map(\.date.timeIntervalSince1970)

        var found = Set<String>()
        // Which shot took each library item; a RAW+JPEG item serves both files of one shot.
        var claimedBy: [Int: String] = [:]
        var namedShots = Set<String>()
        var byDate = 0

        func unfound(_ shot: Shot) -> Bool {
            guard let main = shot.previewFile else { return false }
            return !found.contains(main.id)
        }

        /// Name matches whose dates pass `agrees(camera, library)`.
        func matchByName(_ agrees: (Date?, Date?) -> Bool) {
            for shot in shots {
                let d = dates[shot.id]
                var hit = false
                for f in shot.files where !found.contains(f.id) {
                    if let i = byName[f.name.lowercased()]?.first(where: {
                        (claimedBy[$0] == nil || claimedBy[$0] == shot.id)
                            && compatible(shot, library[$0]) && agrees(d, library[$0].date)
                    }) {
                        found.insert(f.id)
                        claimedBy[i] = shot.id
                        hit = true
                    }
                }
                // Same stem, other extension (an app that converted the JPEG, or saved `.jpeg`).
                let exact = Set(shot.files.map { $0.name.lowercased() })
                if !hit, unfound(shot), let main = shot.previewFile,
                   let i = byName[shot.stem.lowercased()]?.first(where: {
                       claimedBy[$0] == nil && !library[$0].filenames.contains { exact.contains($0.lowercased()) }
                           && compatible(shot, library[$0]) && agrees(d, library[$0].date)
                   }) {
                    found.insert(main.id)
                    claimedBy[i] = shot.id
                    hit = true
                }
                if hit { namedShots.insert(shot.id) }
            }
        }

        /// Capture-time matches `offset` seconds apart (library minus camera), ±2 s.
        func matchByDate(offset: TimeInterval) {
            var bySecond: [Int64: [Shot]] = [:]
            for shot in shots where unfound(shot) {
                guard let d = dates[shot.id] else { continue }
                bySecond[second(d), default: []].append(shot)
            }
            // The closest items first: the same second, then ±1 s, then ±2 s.
            for tol in 0...Int(tolerance) {
                for s in bySecond.keys.sorted() {
                    guard let list = bySecond[s] else { continue }
                    let target = TimeInterval(s) + offset
                    var k = lowerBound(datedTimes, target - TimeInterval(tol))
                    var picks: [(asset: Int, shot: Shot)] = []
                    var remaining = list
                    while k < dated.count, datedTimes[k] < target + TimeInterval(tol) + 1, !remaining.isEmpty {
                        let i = dated[k].index
                        if claimedBy[i] == nil, let r = remaining.firstIndex(where: { compatible($0, library[i]) }) {
                            picks.append((i, remaining.remove(at: r)))
                        }
                        k += 1
                    }
                    // Every frame of that second, or none: a burst isn't half-claimed.
                    guard remaining.isEmpty else { continue }
                    for p in picks {
                        claimedBy[p.asset] = p.shot.id
                        if let main = p.shot.previewFile { found.insert(main.id) }
                    }
                    byDate += list.count
                    bySecond[s] = nil
                }
            }
        }

        // 1. By name, the clocks agreeing up to time-zone steps; 2. by capture time, agreeing.
        matchByName { datesAgree($0, $1) }
        matchByDate(offset: 0)

        // 3. A clock offset that the remaining shots agree on, then the shots at that offset.
        // One at a time, so a regular shooting rhythm can't make echoes of a real offset.
        func support(_ votes: [Int64: Int], _ o: Int64) -> Int {
            (-2...2).reduce(0) { $0 + (votes[o + Int64($1)] ?? 0) }
        }
        var tried: [Int64] = []
        for _ in 0..<4 {
            var nameVotes: [Int64: Int] = [:]
            var dateVotes: [Int64: Int] = [:]
            var datePairs = 0
            for shot in shots where unfound(shot) {
                guard let d = dates[shot.id] else { continue }
                for i in byName[shot.stem.lowercased()] ?? [] where claimedBy[i] == nil {
                    guard let ad = library[i].date, compatible(shot, library[i]) else { continue }
                    let delta = ad.timeIntervalSince(d)
                    if abs(delta) <= window + tolerance { nameVotes[Int64(delta.rounded()), default: 0] += 1 }
                }
                let t = d.timeIntervalSince1970
                var k = lowerBound(datedTimes, t - window)
                while k < dated.count, datedTimes[k] <= t + window {
                    let i = dated[k].index
                    if claimedBy[i] == nil, compatible(shot, library[i]) {
                        dateVotes[Int64((datedTimes[k] - t).rounded()), default: 0] += 1
                        datePairs += 1
                    }
                    k += 1
                }
            }
            // Chance votes in a 5-second band, if the differences were spread evenly; a real
            // offset must stand well above that. Two name matches are enough on their own.
            let chance = Double(datePairs) * 5 / (2 * window)
            let dateThreshold = max(3, Int((chance + 4 * chance.squareRoot()).rounded(.up)) + 1)
            let ranked = Set(nameVotes.keys).union(dateVotes.keys)
                .filter { o in abs(o) > 4 && !tried.contains { abs($0 - o) <= 4 } }
                .map { o in (o, support(nameVotes, o), support(dateVotes, o)) }
                .filter { $0.1 >= 2 || $0.2 >= dateThreshold }
                .sorted { a, b in
                    (a.1, a.2, -abs(a.0)) > (b.1, b.2, -abs(b.0))
                }
            guard let pick = ranked.first else { break }
            // Capture times alone, and another offset nearly as good (shots at a steady rhythm,
            // where shifting by one frame fits as well): too ambiguous to call either way.
            if pick.1 < 2, let next = ranked.first(where: { abs($0.0 - pick.0) > 4 }),
               Double(next.2) >= 0.8 * Double(pick.2) {
                break
            }
            let o = pick.0
            tried.append(o)
            let offset = TimeInterval(o)
            result.clockOffsets.append(offset)
            matchByName { a, b in
                guard let a, let b else { return false }
                return abs(b.timeIntervalSince(a) - offset) <= tolerance
            }
            matchByDate(offset: offset)
        }

        result.shotsByName = namedShots.count
        result.shotsByDate = byDate
        result.files = found
        return result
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

    /// First index whose value is >= `x`.
    static func lowerBound(_ a: [TimeInterval], _ x: TimeInterval) -> Int {
        var lo = 0, hi = a.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if a[mid] < x { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    static func stem(_ name: String) -> String {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return name }
        return String(name[..<dot])
    }

    /// Long side over short side from `/info`'s `aspectRatio` ("3:2", "1:1", "16:9").
    public static func aspect(_ s: String?) -> Double? {
        guard let parts = s?.split(separator: ":"), parts.count == 2,
              let a = Double(parts[0].trimmingCharacters(in: .whitespaces)),
              let b = Double(parts[1].trimmingCharacters(in: .whitespaces)), a > 0, b > 0 else { return nil }
        return max(a, b) / min(a, b)
    }

    /// `R0001234.JPG`, `_R001234.DNG` and similar Ricoh names.
    static func isCameraName(_ name: String) -> Bool {
        let stem = name.split(separator: ".").first.map(String.init) ?? name
        let digits = stem.drop { !$0.isNumber }
        let prefix = stem.prefix(stem.count - digits.count)
        return digits.count >= 4 && digits.allSatisfy(\.isNumber) && prefix.count <= 3
            && prefix.allSatisfy { $0.isLetter || $0 == "_" } && prefix.uppercased().contains("R")
    }
}
