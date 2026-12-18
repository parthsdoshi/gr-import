import XCTest
@testable import GRKit

final class ModelsTests: XCTestCase {
    func testDecodePhotoListGR3() throws {
        let json = #"{"errCode":200,"errMsg":"OK","dirs":[{"name":"100RICOH","files":["R0000001.JPG","R0000001.DNG","R0000002.JPG"]}]}"#
        let r = try JSONDecoder().decode(PhotoListResponse.self, from: Data(json.utf8))
        XCTAssertEqual(r.dirs?.first?.files.count, 3)
    }

    func testPhotoInfoLossy() throws {
        let json = #"{"errCode":200,"size":"12345","orientation":"1","xv":"-1.3","av":2.8,"lat":"35.6"}"#
        let i = try JSONDecoder().decode(PhotoInfo.self, from: Data(json.utf8))
        XCTAssertEqual(i.size, 12345)
        XCTAssertEqual(i.orientation, 1)
        XCTAssertEqual(i.av, "2.8")
        XCTAssertEqual(i.lat, 35.6)
        XCTAssertEqual(i.exposureCompensation!, -1.3, accuracy: 0.001)
    }

    func testExposureCompensationFormats() {
        func ev(_ s: String) -> Double? { PhotoInfo(xv: s).exposureCompensation }
        XCTAssertEqual(ev("+0.7")!, 0.7, accuracy: 1e-9)
        XCTAssertEqual(ev("0.0")!, 0, accuracy: 1e-9)
        XCTAssertEqual(ev("-1 1/3")!, -4.0 / 3, accuracy: 1e-9)
        XCTAssertEqual(ev("+2/3EV")!, 2.0 / 3, accuracy: 1e-9)
        XCTAssertNil(ev(""))
    }

    func testCaptureDate() {
        let i = PhotoInfo(datetime: "2026-12-13T15:04:05")
        let d = i.captureDate(timeZone: TimeZone(identifier: "UTC")!)
        XCTAssertEqual(d?.timeIntervalSince1970, 1_797_174_245)
    }

    func testShotGrouping() {
        let files = [
            CameraFile(storage: .sd, dir: "100RICOH", name: "R0000001.JPG"),
            CameraFile(storage: .sd, dir: "100RICOH", name: "R0000001.DNG"),
            CameraFile(storage: .sd, dir: "100RICOH", name: "R0000002.DNG"),
            CameraFile(storage: .internalMemory, dir: "100RICOH", name: "R0000001.JPG"),
            CameraFile(storage: .sd, dir: "100RICOH", name: "R0000003.MOV"),
            CameraFile(storage: .sd, dir: "100RICOH", name: "INFO.TXT"),
        ]
        let shots = Shot.group(files)
        XCTAssertEqual(shots.count, 4, "same stem on another storage is another shot; TXT ignored")
        XCTAssertNotNil(shots[0].jpeg)
        XCTAssertNotNil(shots[0].raw)
        XCTAssertNil(shots[1].jpeg)
        XCTAssertEqual(shots[1].previewFile?.name, "R0000002.DNG")
        XCTAssertEqual(shots[3].movie?.name, "R0000003.MOV")
    }

    func testPropsStorages() throws {
        let json = #"{"errCode":200,"model":"RICOH GR IV","battery":"77","storages":[{"name":"in","equipped":true},{"name":"sd1","equipped":false}],"effect":"col_vivid"}"#
        let p = try JSONDecoder().decode(CameraProps.self, from: Data(json.utf8))
        XCTAssertEqual(p.battery, 77)
        XCTAssertEqual(p.storageSlots, [.internalMemory], "unequipped SD slot is skipped")
    }
}

final class ExposureTests: XCTestCase {
    func hist(level: Int, fraction: Double, rest: Int) -> Histogram {
        var b = [UInt32](repeating: 0, count: 256)
        b[level] = UInt32(fraction * 10000)
        b[rest] += UInt32((1 - fraction) * 10000)
        return Histogram(bins: b)
    }

    func testHistogramFromPixels() {
        // 2 white, 1 black, 1 mid-grey pixel.
        let px: [UInt8] = [255, 255, 255, 255, 255, 255, 255, 255, 0, 0, 0, 255, 128, 128, 128, 255]
        let h = Histogram(rgba: px)
        XCTAssertEqual(h.total, 4)
        XCTAssertEqual(h.bins[255], 2)
        XCTAssertEqual(h.bins[0], 1)
        XCTAssertEqual(h.fraction(atOrAbove: 250), 0.5)
    }

    func testOverExposed() {
        let r = ExposureAnalyzer.analyze(histogram: hist(level: 255, fraction: 0.2, rest: 140), info: nil)
        XCTAssertEqual(r.verdict, .over)
        XCTAssertFalse(r.reasons.isEmpty)
    }

    func testUnderExposed() {
        let r = ExposureAnalyzer.analyze(histogram: hist(level: 2, fraction: 0.5, rest: 40), info: nil)
        XCTAssertEqual(r.verdict, .under)
    }

    func testWellExposed() {
        let r = ExposureAnalyzer.analyze(histogram: hist(level: 255, fraction: 0.01, rest: 120), info: PhotoInfo(xv: "+0.3"))
        XCTAssertEqual(r.verdict, .ok)
    }

    func testCompensationAloneFlags() {
        let r = ExposureAnalyzer.analyze(histogram: nil, info: PhotoInfo(xv: "-2.0"))
        XCTAssertEqual(r.verdict, .under)
        var t = ExposureThresholds()
        t.compensationEV = nil
        XCTAssertEqual(ExposureAnalyzer.analyze(histogram: nil, info: PhotoInfo(xv: "-2.0"), thresholds: t).verdict, .ok)
    }

    func testSmallClippedAreaIsNotOver() {
        // 6% blown (street lights, reflections, a bit of sky) stays JPEG-only; 8% is the limit.
        XCTAssertEqual(ExposureAnalyzer.analyze(histogram: hist(level: 255, fraction: 0.06, rest: 140), info: nil).verdict, .ok)
        XCTAssertEqual(ExposureAnalyzer.analyze(histogram: hist(level: 253, fraction: 0.09, rest: 140), info: nil).verdict, .over)
        // Near-white but not blown (250) doesn't count.
        XCTAssertEqual(ExposureAnalyzer.analyze(histogram: hist(level: 250, fraction: 0.3, rest: 140), info: nil).verdict, .ok)
    }

    func testBrightPictureIsNotOver() {
        // Snow or a white wall: bright overall, nothing blown.
        let r = ExposureAnalyzer.analyze(histogram: hist(level: 235, fraction: 0.7, rest: 200), info: nil)
        XCTAssertEqual(r.verdict, .ok)
        XCTAssertEqual(r.rule, ExposureAnalyzer.ruleVersion)
    }

    func testPlusCompensationDoesNotFlag() {
        XCTAssertEqual(ExposureAnalyzer.analyze(histogram: nil, info: PhotoInfo(xv: "+2.0")).verdict, .ok)
        XCTAssertEqual(ExposureAnalyzer.analyze(histogram: hist(level: 255, fraction: 0.02, rest: 170),
                                                info: PhotoInfo(xv: "+2.0")).verdict, .ok)
        XCTAssertEqual(ExposureAnalyzer.analyze(histogram: nil, info: PhotoInfo(xv: "-1.7")).verdict, .under)
    }

    func testVersion1ThresholdsMoveToStricterHighlights() throws {
        let v1 = #"{"highlightLevel":250,"highlightClipFraction":0.04,"shadowLevel":8,"shadowClipFraction":0.12,"brightMean":185,"darkMean":45,"compensationEV":1.7}"#
        let t = try JSONDecoder().decode(ExposureThresholds.self, from: Data(v1.utf8))
        XCTAssertEqual(t.highlightLevel, 252)
        XCTAssertEqual(t.highlightClipFraction, 0.08)
        XCTAssertEqual(t.shadowLevel, 8, "your shadow settings carry over")
        XCTAssertEqual(t.shadowClipFraction, 0.12)
        XCTAssertEqual(t.compensationEV, 1.7)
        XCTAssertEqual(t.version, ExposureThresholds.currentVersion)
        // Compensation switched off (nil isn't written) stays off.
        let off = #"{"highlightLevel":250,"highlightClipFraction":0.04,"shadowLevel":6,"shadowClipFraction":0.1,"darkMean":45}"#
        XCTAssertNil(try JSONDecoder().decode(ExposureThresholds.self, from: Data(off.utf8)).compensationEV)
        // Version 2 settings you tuned are kept as they are.
        var mine = ExposureThresholds()
        mine.highlightClipFraction = 0.15
        let back = try JSONDecoder().decode(ExposureThresholds.self, from: JSONEncoder().encode(mine))
        XCTAssertEqual(back, mine)
        // Whole settings files with old thresholds still decode.
        let rules = #"{"jpegPolicy":"allNew","rawPolicy":"exposureOrMarked","thresholds":"# + v1 + #","includeMovies":false,"rawWhenNoJPEG":true,"deleteAfterImport":false,"deleteSkippedRAW":false,"confirmBeforeDelete":true,"albumPerDay":true,"albumName":"GR IV","geotagFromPhone":true,"parallelDownloads":3}"#
        XCTAssertEqual(try JSONDecoder().decode(ImportRules.self, from: Data(rules.utf8)).thresholds.highlightClipFraction, 0.08)
    }

    func testUnknownWithoutData() {
        XCTAssertEqual(ExposureAnalyzer.analyze(histogram: nil, info: nil).verdict, .unknown)
    }

    func testThresholdsAdjustable() {
        let h = hist(level: 255, fraction: 0.03, rest: 120)
        XCTAssertEqual(ExposureAnalyzer.analyze(histogram: h, info: nil).verdict, .ok)
        var strict = ExposureThresholds()
        strict.highlightClipFraction = 0.02
        XCTAssertEqual(ExposureAnalyzer.analyze(histogram: h, info: nil, thresholds: strict).verdict, .over)
    }
}

final class ImportRulesTests: XCTestCase {
    let shots: [Shot] = Shot.group([
        CameraFile(dir: "100RICOH", name: "R1.JPG"), CameraFile(dir: "100RICOH", name: "R1.DNG"),   // over
        CameraFile(dir: "100RICOH", name: "R2.JPG"), CameraFile(dir: "100RICOH", name: "R2.DNG"),   // ok
        CameraFile(dir: "100RICOH", name: "R3.JPG"), CameraFile(dir: "100RICOH", name: "R3.DNG"),   // ok, marked RAW
        CameraFile(dir: "100RICOH", name: "R4.DNG"),                                                 // RAW only
        CameraFile(dir: "100RICOH", name: "R5.JPG"),                                                 // JPEG only
        CameraFile(dir: "100RICOH", name: "R6.MOV"),
    ])
    func report(_ v: ExposureVerdict) -> ExposureReport { ExposureReport(verdict: v, reasons: []) }
    var exposure: [String: ExposureReport] {
        ["-/100RICOH/R1": report(.over), "-/100RICOH/R2": report(.ok), "-/100RICOH/R3": report(.ok)]
    }
    func names(_ p: ImportPlan) -> [String] { p.files.map(\.file.name) }

    func testDefaultRules() {
        let sel = Selection(rawMarked: ["-/100RICOH/R3"])
        let p = ImportPlanner.plan(shots: shots, selection: sel, rules: ImportRules(), exposure: exposure, imported: [])
        XCTAssertEqual(names(p), ["R1.JPG", "R1.DNG", "R2.JPG", "R3.JPG", "R3.DNG", "R4.DNG", "R5.JPG"])
        XCTAssertEqual(p.files.first { $0.file.name == "R1.DNG" }?.reason, .rawExposure)
        XCTAssertEqual(p.files.first { $0.file.name == "R3.DNG" }?.reason, .rawMarked)
        XCTAssertEqual(p.files.first { $0.file.name == "R4.DNG" }?.reason, .rawOnlyFile)
        XCTAssertEqual(p.skippedRAW.map(\.name), ["R2.DNG"])
        XCTAssertTrue(p.deletions.isEmpty)
        XCTAssertTrue(p.needsAnalysis.isEmpty)
    }

    func testNeedsAnalysisWhenNoReport() {
        let p = ImportPlanner.plan(shots: shots, selection: Selection(), rules: ImportRules(), exposure: [:], imported: [])
        XCTAssertEqual(Set(p.needsAnalysis), ["-/100RICOH/R1", "-/100RICOH/R2", "-/100RICOH/R3"])
        XCTAssertFalse(names(p).contains("R1.DNG"))
        XCTAssertTrue(p.skippedRAW.isEmpty, "unanalysed RAW isn't 'skipped' yet")
    }

    func testSelectedOnlyAndLedger() {
        var rules = ImportRules()
        rules.jpegPolicy = .selectedOnly
        rules.rawPolicy = .markedOnly
        let sel = Selection(shots: ["-/100RICOH/R1", "-/100RICOH/R2"], rawMarked: ["-/100RICOH/R2"])
        let p = ImportPlanner.plan(shots: shots, selection: sel, rules: rules, exposure: exposure,
                                   imported: ["-/100RICOH/R1.JPG"])
        XCTAssertEqual(names(p), ["R2.JPG", "R2.DNG"], "R1.JPG already imported; R1 RAW not marked")
    }

    func testExcludedAndMovies() {
        var rules = ImportRules()
        rules.includeMovies = true
        rules.rawPolicy = .none
        let sel = Selection(excluded: ["-/100RICOH/R5"])
        let p = ImportPlanner.plan(shots: shots, selection: sel, rules: rules, exposure: exposure, imported: [])
        XCTAssertEqual(names(p), ["R1.JPG", "R2.JPG", "R3.JPG", "R4.DNG", "R6.MOV"])
    }

    func testDeletionKeepsSkippedRAWByDefault() {
        var rules = ImportRules()
        rules.deleteAfterImport = true
        let p = ImportPlanner.plan(shots: shots, selection: Selection(), rules: rules, exposure: exposure, imported: [])
        XCTAssertFalse(p.deletions.map(\.name).contains("R2.DNG"), "never delete a RAW the rules skipped unless asked")
        XCTAssertTrue(p.deletions.map(\.name).contains("R2.JPG"))
        rules.deleteSkippedRAW = true
        let p2 = ImportPlanner.plan(shots: shots, selection: Selection(), rules: rules, exposure: exposure, imported: [])
        XCTAssertTrue(p2.deletions.map(\.name).contains("R2.DNG"))
    }

    func testDeletionIncludesPreviouslyImported() {
        var rules = ImportRules()
        rules.deleteAfterImport = true
        let p = ImportPlanner.plan(shots: shots, selection: Selection(), rules: rules, exposure: exposure,
                                   imported: ["-/100RICOH/R5.JPG"])
        XCTAssertFalse(names(p).contains("R5.JPG"))
        XCTAssertTrue(p.deletions.map(\.name).contains("R5.JPG"))
    }

    func testRulesCodableRoundTrip() throws {
        var r = ImportRules()
        r.thresholds.highlightClipFraction = 0.07
        r.parallelDownloads = 3
        let back = try JSONDecoder().decode(ImportRules.self, from: JSONEncoder().encode(r))
        XCTAssertEqual(back, r)
    }
}

final class JournalTests: XCTestCase {
    func plan(_ names: [String]) -> ImportPlan {
        var p = ImportPlan()
        p.files = names.map { n in
            let f = CameraFile(storage: .sd, dir: "100RICOH", name: n)
            return PlannedFile(file: f, shotID: "sd1/100RICOH/\(f.stem)", reason: .jpeg)
        }
        return p
    }

    func testPersistsAcrossInstances() throws {
        let dir = tempDir("journal")
        do {
            let j = try JournalStore(directory: dir)
            try j.switchCamera(to: "GR-1")
            try j.update { $0.selection.shots = ["a", "b"]; $0.selection.rawMarked = ["b"] }
            try j.enqueue(plan(["R1.JPG", "R2.JPG"]))
            try j.setState("sd1/100RICOH/R1.JPG", .saved(assetID: "x"))
        }
        // "Crash": new process, same directory.
        let j2 = try JournalStore(directory: dir)
        let s = j2.snapshot
        XCTAssertEqual(s.cameraID, "GR-1")
        XCTAssertEqual(s.selection.shots, ["a", "b"])
        XCTAssertEqual(s.selection.rawMarked, ["b"])
        XCTAssertEqual(s.queue.count, 2)
        XCTAssertEqual(s.queue[0].state, .saved(assetID: "x"))
        XCTAssertTrue(s.hasUnfinishedWork)
    }

    func testRecoversPartialDownloadFromDisk() throws {
        let dir = tempDir("journal")
        do {
            let j = try JournalStore(directory: dir)
            try j.enqueue(plan(["R1.JPG", "R2.JPG", "R3.JPG"]))
            let f1 = j.snapshot.queue[0].planned.file
            // Journal says 1000 bytes, but 5000 made it to disk before the crash.
            try j.setState(f1.id, .downloading(bytes: 1000, total: 9000))
            try Data(count: 5000).write(to: j.partURL(for: f1))
            // Downloading with no bytes on disk → back to pending.
            try j.setState(j.snapshot.queue[1].id, .downloading(bytes: 10, total: nil))
            // "Downloaded" but the file vanished → pending.
            try j.setState(j.snapshot.queue[2].id, .downloaded(localPath: "gone", bytes: 1))
        }
        let s = try JournalStore(directory: dir).snapshot
        XCTAssertEqual(s.queue[0].state, .downloading(bytes: 5000, total: 9000))
        XCTAssertEqual(s.queue[1].state, .pending)
        XCTAssertEqual(s.queue[2].state, .pending)
    }

    func testFallsBackToPreviousCopyWhenMainIsCorrupt() throws {
        let dir = tempDir("journal")
        do {
            let j = try JournalStore(directory: dir)
            try j.update { $0.selection.shots = ["first"] }
            try j.update { $0.selection.shots = ["second"] }
        }
        try Data("{ torn wri".utf8).write(to: dir.appendingPathComponent("session.json"))
        let s = try JournalStore(directory: dir).snapshot
        XCTAssertEqual(s.selection.shots, ["first"], "previous good copy is used")
    }

    func testEnqueueKeepsProgressAndResetsFailures() throws {
        let j = try JournalStore(directory: tempDir("journal"))
        try j.enqueue(plan(["R1.JPG", "R2.JPG"]))
        try j.setState("sd1/100RICOH/R1.JPG", .downloading(bytes: 42, total: 100))
        try j.setState("sd1/100RICOH/R2.JPG", .failed(message: "x", attempts: 2))
        try j.enqueue(plan(["R1.JPG", "R2.JPG", "R3.JPG"]))
        let q = j.snapshot.queue
        XCTAssertEqual(q.map(\.state), [.downloading(bytes: 42, total: 100), .pending, .pending])
    }

    func testSwitchCameraKeepsLedgers() throws {
        let j = try JournalStore(directory: tempDir("journal"))
        try j.switchCamera(to: "A")
        try j.update { $0.imported = ["a1"]; $0.selection.shots = ["s"] }
        try j.switchCamera(to: "B")
        XCTAssertEqual(j.snapshot.imported, [])
        XCTAssertEqual(j.snapshot.selection.shots, [])
        try j.switchCamera(to: "A")
        XCTAssertEqual(j.snapshot.imported, ["a1"])
    }
}
