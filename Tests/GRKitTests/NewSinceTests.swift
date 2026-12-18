import XCTest
@testable import GRKit

final class NewSinceTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_797_174_245)

    private func shots(_ n: Int) -> [Shot] {
        (1...n).map { i in
            let stem = String(format: "R%07d", i)
            var s = Shot(storage: .sd, dir: "100RICOH", stem: stem)
            s.jpeg = CameraFile(storage: .sd, dir: "100RICOH", name: stem + ".JPG")
            return s
        }
    }

    private func dates(_ list: [Shot]) -> [String: Date] {
        Dictionary(uniqueKeysWithValues: list.enumerated().map { ($1.id, t0.addingTimeInterval(Double($0) * 60)) })
    }

    private func ids(_ list: [Shot], _ idx: [Int]) -> Set<String> { Set(idx.map { list[$0].id }) }

    func testNothingImportedShowsEverything() {
        let s = shots(5)
        let r = NewSince.compute(shots: s, dates: dates(s), importedByApp: { _ in false }, inPhotos: { _ in false }, saved: nil)
        XCTAssertFalse(r.hasCutoff)
        XCTAssertNil(r.cutoff)
        XCTAssertEqual(r.after, Set(s.map(\.id)))
    }

    func testAfterTheNewestShotThisAppImported() {
        // 0 and 2 imported, 1 skipped on purpose: only 3 and 4 are new since the last import.
        let s = shots(5)
        let d = dates(s)
        let app = ids(s, [0, 2])
        let r = NewSince.compute(shots: s, dates: d, importedByApp: { app.contains($0.id) }, inPhotos: { _ in false }, saved: nil)
        XCTAssertTrue(r.hasCutoff)
        XCTAssertEqual(r.cutoff, d[s[2].id])
        XCTAssertFalse(r.fromPhotos)
        XCTAssertEqual(r.after, ids(s, [3, 4]))
    }

    func testNewestShotAlreadyInPhotosWhenTheAppNeverImported() {
        let s = shots(6)
        let d = dates(s)
        let photos = ids(s, [1, 3])
        let r = NewSince.compute(shots: s, dates: d, importedByApp: { _ in false }, inPhotos: { photos.contains($0.id) }, saved: nil)
        XCTAssertEqual(r.cutoff, d[s[3].id])
        XCTAssertTrue(r.fromPhotos)
        XCTAssertEqual(r.after, ids(s, [4, 5]))
    }

    func testSavedTimeCoversShotsDeletedAfterImport() {
        // Imported and deleted from the card; what's left is older (skipped) and newer.
        let s = shots(4)
        let d = dates(s)
        let saved = t0.addingTimeInterval(90)   // between shot 1 and shot 2
        let r = NewSince.compute(shots: s, dates: d, importedByApp: { _ in false }, inPhotos: { _ in false }, saved: saved)
        XCTAssertTrue(r.hasCutoff)
        XCTAssertEqual(r.cutoff, saved)
        XCTAssertEqual(r.after, ids(s, [2, 3]))
    }

    func testUndatedShotsAfterTheNewestImportStay() {
        let s = shots(4)
        var d = dates(s)
        d[s[3].id] = nil
        d[s[0].id] = nil
        let app = ids(s, [1])
        let r = NewSince.compute(shots: s, dates: d, importedByApp: { app.contains($0.id) }, inPhotos: { _ in false }, saved: nil)
        XCTAssertEqual(r.after, ids(s, [2, 3]))
    }

    func testSameSecondAsTheCutoffStays() {
        let s = shots(3)
        var d = dates(s)
        d[s[2].id] = d[s[1].id]
        let app = ids(s, [1])
        let r = NewSince.compute(shots: s, dates: d, importedByApp: { app.contains($0.id) }, inPhotos: { _ in false }, saved: nil)
        XCTAssertEqual(r.after, ids(s, [2]))
    }
}
