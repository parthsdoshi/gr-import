import XCTest
@testable import GRKit

final class LibraryMatchTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_797_174_245)   // 2026-12-13 15:04:05 UTC

    private func shot(_ n: Int, jpeg: Bool = true, raw: Bool = false) -> Shot {
        let stem = String(format: "R%07d", n)
        var s = Shot(storage: .sd, dir: "100RICOH", stem: stem)
        if jpeg { s.jpeg = CameraFile(storage: .sd, dir: "100RICOH", name: stem + ".JPG") }
        if raw { s.raw = CameraFile(storage: .sd, dir: "100RICOH", name: stem + ".DNG") }
        return s
    }

    func testMatchesByNameAnyCase() {
        let a = shot(1), b = shot(2)
        let found = LibraryMatcher.match(
            shots: [a, b], dates: [a.id: t0, b.id: t0.addingTimeInterval(60)],
            library: [LibraryAsset(filenames: ["r0000001.jpg"], date: t0)])
        XCTAssertEqual(found, [a.jpeg!.id])
    }

    func testRAWPlusJPEGAssetMatchesBothFiles() {
        let a = shot(7, raw: true)
        let found = LibraryMatcher.match(
            shots: [a], dates: [a.id: t0],
            library: [LibraryAsset(filenames: ["R0000007.JPG", "R0000007.DNG"], date: t0)])
        XCTAssertEqual(found, [a.jpeg!.id, a.raw!.id])
    }

    func testJPEGOnlyInLibraryLeavesTheDNG() {
        let a = shot(7, raw: true)
        let found = LibraryMatcher.match(
            shots: [a], dates: [a.id: t0],
            library: [LibraryAsset(filenames: ["R0000007.JPG"], date: t0)])
        XCTAssertEqual(found, [a.jpeg!.id])
    }

    func testNameMatchToleratesTimeZoneSteps() {
        let a = shot(3)
        for offset: TimeInterval in [3600, -9 * 3600, 5.5 * 3600, 5.75 * 3600, 1] {
            let found = LibraryMatcher.match(
                shots: [a], dates: [a.id: t0],
                library: [LibraryAsset(filenames: ["R0000003.JPG"], date: t0.addingTimeInterval(offset))])
            XCTAssertEqual(found, [a.jpeg!.id], "offset \(offset)")
        }
    }

    func testSameNameFromAnotherLapOfTheCounterIsNotAMatch() {
        let a = shot(3)
        for offset: TimeInterval in [30 * 86400, 3600 + 37, 27 * 3600] {
            let found = LibraryMatcher.match(
                shots: [a], dates: [a.id: t0],
                library: [LibraryAsset(filenames: ["R0000003.JPG"], date: t0.addingTimeInterval(offset))])
            XCTAssertTrue(found.isEmpty, "offset \(offset)")
        }
    }

    func testRenamedAssetMatchesByCaptureSecond() {
        let a = shot(4), b = shot(5)
        let found = LibraryMatcher.match(
            shots: [a, b], dates: [a.id: t0, b.id: t0.addingTimeInterval(10)],
            library: [LibraryAsset(filenames: ["IMG_0042.JPG"], date: t0.addingTimeInterval(0.4))])
        XCTAssertEqual(found, [a.jpeg!.id])
    }

    func testBurstNeedsEveryFrame() {
        let a = shot(4), b = shot(5)
        let dates = [a.id: t0, b.id: t0]
        let one = LibraryMatcher.match(shots: [a, b], dates: dates,
                                       library: [LibraryAsset(filenames: ["IMG_0042.JPG"], date: t0)])
        XCTAssertTrue(one.isEmpty)
        let two = LibraryMatcher.match(shots: [a, b], dates: dates,
                                       library: [LibraryAsset(filenames: ["IMG_0042.JPG"], date: t0),
                                                 LibraryAsset(filenames: ["IMG_0043.JPG"], date: t0)])
        XCTAssertEqual(two, [a.jpeg!.id, b.jpeg!.id])
    }

    func testAnotherGRFileIsNotUsedForDateMatching() {
        let a = shot(4)
        let found = LibraryMatcher.match(shots: [a], dates: [a.id: t0],
                                         library: [LibraryAsset(filenames: ["R0009999.JPG"], date: t0)])
        XCTAssertTrue(found.isEmpty)
    }

    func testAssetClaimedByNameIsNotReusedByDate() {
        let a = shot(4), b = shot(5)
        let found = LibraryMatcher.match(shots: [a, b], dates: [a.id: t0, b.id: t0],
                                         library: [LibraryAsset(filenames: ["R0000004.JPG"], date: t0)])
        XCTAssertEqual(found, [a.jpeg!.id])
    }

    func testNoDatesStillMatchesByName() {
        let a = shot(8)
        let found = LibraryMatcher.match(shots: [a], dates: [:],
                                         library: [LibraryAsset(filenames: ["R0000008.JPG"], date: nil)])
        XCTAssertEqual(found, [a.jpeg!.id])
    }

    func testRenamedShotsMatchWithinTwoSeconds() {
        let a = shot(4)
        let found = LibraryMatcher.match(shots: [a], dates: [a.id: t0],
                                         library: [LibraryAsset(filenames: ["IMG_0042.JPG"], date: t0.addingTimeInterval(-2))])
        XCTAssertEqual(found, [a.jpeg!.id])
        let far = LibraryMatcher.match(shots: [a], dates: [a.id: t0],
                                       library: [LibraryAsset(filenames: ["IMG_0042.JPG"], date: t0.addingTimeInterval(4))])
        XCTAssertTrue(far.isEmpty)
    }

    func testCameraClockOffsetFoundFromManyRenamedShots() {
        // The camera's clock is 1 h 3 min 7 s behind what Photos recorded, for every shot.
        let offset: TimeInterval = 3787
        let shots = (1...6).map { shot($0) }
        let times: [TimeInterval] = [0, 47, 130, 151, 260, 333]
        var dates: [String: Date] = [:]
        var library: [LibraryAsset] = []
        for (k, s) in shots.enumerated() {
            let d = t0.addingTimeInterval(times[k])
            dates[s.id] = d
            if k < 5 { library.append(LibraryAsset(filenames: ["IMG_\(100 + k).JPG"], date: d.addingTimeInterval(offset))) }
        }
        let r = LibraryMatcher.matchDetailed(shots: shots, dates: dates, library: library)
        XCTAssertEqual(r.files, Set(shots.prefix(5).map { $0.jpeg!.id }))
        XCTAssertEqual(r.clockOffsets, [offset])
        XCTAssertEqual(r.shotsByDate, 5)
    }

    func testSteadyRhythmIsTooAmbiguousForAnOffset() {
        // Six shots exactly 47 s apart and five renamed items: shifted by one frame fits as well
        // as not shifted, so nothing is claimed.
        let shots = (1...6).map { shot($0) }
        var dates: [String: Date] = [:]
        var library: [LibraryAsset] = []
        for (k, s) in shots.enumerated() {
            let d = t0.addingTimeInterval(Double(k) * 47)
            dates[s.id] = d
            if k < 5 { library.append(LibraryAsset(filenames: ["IMG_\(100 + k).JPG"], date: d.addingTimeInterval(3787))) }
        }
        let r = LibraryMatcher.matchDetailed(shots: shots, dates: dates, library: library)
        XCTAssertTrue(r.clockOffsets.isEmpty)
        XCTAssertTrue(r.files.isEmpty)
    }

    func testOffsetFromNamedShotsHelpsRenamedOnes() {
        // Two shots kept their names and show the camera is 7 min 40 s off; a third was renamed.
        let offset: TimeInterval = 460
        let a = shot(1), b = shot(2), c = shot(3)
        let dates = [a.id: t0, b.id: t0.addingTimeInterval(30), c.id: t0.addingTimeInterval(90)]
        let r = LibraryMatcher.matchDetailed(shots: [a, b, c], dates: dates, library: [
            LibraryAsset(filenames: ["R0000001.JPG"], date: t0.addingTimeInterval(offset)),
            LibraryAsset(filenames: ["R0000002.JPG"], date: t0.addingTimeInterval(30 + offset)),
            LibraryAsset(filenames: ["IMG_0003.JPG"], date: t0.addingTimeInterval(90 + offset)),
        ])
        XCTAssertEqual(r.files, [a.jpeg!.id, b.jpeg!.id, c.jpeg!.id])
        XCTAssertEqual(r.shotsByName, 2)
        XCTAssertEqual(r.shotsByDate, 1)
    }

    func testRandomPairsDontMakeAnOffset() {
        // A busy day of phone photos and camera shots at unrelated times: no offset, no matches.
        let shots = (1...40).map { shot($0) }
        var dates: [String: Date] = [:]
        for (k, s) in shots.enumerated() { dates[s.id] = t0.addingTimeInterval(Double(k) * 613 + 0.5) }
        let library = (0..<60).map { k in
            LibraryAsset(filenames: ["IMG_\(k).JPG"], date: t0.addingTimeInterval(Double(k) * 1171 + 300),
                         pixelWidth: 4128, pixelHeight: 6192)
        }
        let r = LibraryMatcher.matchDetailed(shots: shots, dates: dates, library: library)
        XCTAssertTrue(r.clockOffsets.isEmpty)
        XCTAssertTrue(r.files.isEmpty)
    }

    func testShapeAndKindMustAgree() {
        let a = shot(4)
        let aspects = [a.id: 1.5]
        let phone = LibraryAsset(filenames: ["IMG_0042.HEIC"], date: t0, pixelWidth: 4032, pixelHeight: 3024)
        XCTAssertTrue(LibraryMatcher.match(shots: [a], dates: [a.id: t0], aspects: aspects, library: [phone]).isEmpty)
        let video = LibraryAsset(filenames: ["IMG_0042.MOV"], date: t0, pixelWidth: 1920, pixelHeight: 1280, isVideo: true)
        XCTAssertTrue(LibraryMatcher.match(shots: [a], dates: [a.id: t0], aspects: aspects, library: [video]).isEmpty)
        let gr = LibraryAsset(filenames: ["IMG_0042.JPG"], date: t0, pixelWidth: 4128, pixelHeight: 6192)
        XCTAssertEqual(LibraryMatcher.match(shots: [a], dates: [a.id: t0], aspects: aspects, library: [gr]), [a.jpeg!.id])
    }

    func testSameStemOtherExtensionMatchesTheMainFile() {
        let a = shot(9, raw: true)
        let found = LibraryMatcher.match(shots: [a], dates: [a.id: t0],
                                         library: [LibraryAsset(filenames: ["R0000009.jpeg"], date: t0)])
        XCTAssertEqual(found, [a.jpeg!.id])
    }

    func testAspectParsing() {
        XCTAssertEqual(LibraryMatcher.aspect("3:2"), 1.5)
        XCTAssertEqual(LibraryMatcher.aspect("2:3"), 1.5)
        XCTAssertEqual(LibraryMatcher.aspect("1:1"), 1)
        XCTAssertNil(LibraryMatcher.aspect(""))
        XCTAssertNil(LibraryMatcher.aspect(nil))
    }

    func testCameraNames() {
        XCTAssertTrue(LibraryMatcher.isCameraName("R0001234.JPG"))
        XCTAssertTrue(LibraryMatcher.isCameraName("_R001234.DNG"))
        XCTAssertFalse(LibraryMatcher.isCameraName("IMG_1234.JPG"))
        XCTAssertFalse(LibraryMatcher.isCameraName("DSC01234.JPG"))
        XCTAssertFalse(LibraryMatcher.isCameraName("IMG_1234.HEIC"))
    }
}
