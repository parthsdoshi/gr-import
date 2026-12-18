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

    func testCameraNames() {
        XCTAssertTrue(LibraryMatcher.isCameraName("R0001234.JPG"))
        XCTAssertTrue(LibraryMatcher.isCameraName("_R001234.DNG"))
        XCTAssertFalse(LibraryMatcher.isCameraName("IMG_1234.JPG"))
        XCTAssertFalse(LibraryMatcher.isCameraName("DSC01234.JPG"))
        XCTAssertFalse(LibraryMatcher.isCameraName("IMG_1234.HEIC"))
    }
}
