import XCTest
@testable import GRKit

final class AutoFixTests: XCTestCase {
    private func report(_ v: ExposureVerdict, mean: Double? = nil, hi: Double? = nil, lo: Double? = nil,
                        comp: Double? = nil) -> ExposureReport {
        ExposureReport(verdict: v, mean: mean, highlightClip: hi, shadowClip: lo, compensation: comp,
                       reasons: ["test"])
    }

    func testOverExposedPullsDownAndRecovers() {
        let r = FixRecipe.suggested(for: report(.over, mean: 170, hi: 0.08))
        XCTAssertEqual(r.exposure, -0.7, accuracy: 0.001)
        XCTAssertEqual(r.highlights, 0.8)
        XCTAssertEqual(r.shadows, 0)
        XCTAssertEqual(r.noise, 0)
    }

    func testVeryBlownIsCapped() {
        let r = FixRecipe.suggested(for: report(.over, mean: 250, hi: 0.6))
        XCTAssertEqual(r.exposure, -1.5, accuracy: 0.001)
    }

    func testBlownSkyOverDarkSceneKeepsTheRest() {
        let r = FixRecipe.suggested(for: report(.over, mean: 80, hi: 0.2))
        XCTAssertEqual(r.exposure, -0.6, accuracy: 0.001)
        XCTAssertEqual(r.shadows, 0.3)
    }

    func testUnderExposedLiftsTowardMidGrey() {
        let r = FixRecipe.suggested(for: report(.under, mean: 30, lo: 0.2))
        XCTAssertEqual(r.exposure, 1.9, accuracy: 0.001)   // log2(115/30) ≈ 1.94
        XCTAssertEqual(r.shadows, 0.5)
        XCTAssertEqual(r.noise, 0.58, accuracy: 0.001)
    }

    func testPitchBlackIsCapped() {
        let r = FixRecipe.suggested(for: report(.under, mean: 1, lo: 0.9))
        XCTAssertEqual(r.exposure, 2.5)
        XCTAssertEqual(r.noise, 0.7, accuracy: 0.001)
    }

    func testMinusCompensationOnBrightPictureIsANudge() {
        let r = FixRecipe.suggested(for: report(.under, mean: 120, comp: -2.0))
        XCTAssertEqual(r.exposure, 0.3, accuracy: 0.001)
    }

    func testOKShotGetsNoChange() {
        let r = FixRecipe.suggested(for: report(.ok, mean: 120))
        XCTAssertEqual(r, FixRecipe())
        XCTAssertEqual(r.summary, "auto only")
    }

    func testClampAndSubscript() {
        var r = FixRecipe(exposure: 9, highlights: -1, shadows: 2, warmth: -4, tint: 0.5, noise: 3)
        r = r.clamped
        XCTAssertEqual(r.exposure, 3)
        XCTAssertEqual(r.highlights, 0)
        XCTAssertEqual(r.shadows, 1)
        XCTAssertEqual(r.warmth, -1)
        XCTAssertEqual(r.tint, 0.5)
        XCTAssertEqual(r.noise, 1)
        r[.exposure] = -7
        XCTAssertEqual(r.exposure, -3)
    }

    func testSummary() {
        let r = FixRecipe(exposure: 1.3, shadows: 0.2)
        XCTAssertEqual(r.summary, "+1.3 EV · shadows +20")
        XCTAssertEqual(FixRecipe.Slider.warmth.label(-0.25), "-25")
    }

    func testRecipeRoundTripsAsJSON() throws {
        let r = FixRecipe(exposure: -0.7, highlights: 0.8, warmth: 0.1, auto: false)
        let back = try JSONDecoder().decode(FixRecipe.self, from: JSONEncoder().encode(r))
        XCTAssertEqual(back, r)
    }

    private func item(_ id: String, captured: TimeInterval = 0) -> FixItem {
        FixItem(id: id, name: "\(id).JPG", assetID: "asset-\(id)", dngFile: "\(id).DNG",
                report: report(.over, mean: 170, hi: 0.1), captured: Date(timeIntervalSince1970: captured))
    }

    func testQueueFlow() throws {
        var q = FixQueue()
        q.add(item("a", captured: 1))
        q.add(item("b", captured: 2))
        q.add(item("c", captured: 3))
        XCTAssertEqual(q.sorted.map(\.id), ["c", "b", "a"])
        XCTAssertEqual(q.openCount, 3)

        q.accept("a")
        q.revert("b")
        XCTAssertEqual(q.accepted.map(\.id), ["a"])
        XCTAssertEqual(q.pending.map(\.id), ["c"])
        XCTAssertEqual(q.openCount, 2)

        q.acceptAll()
        XCTAssertEqual(Set(q.accepted.map(\.id)), ["a", "c"])
        XCTAssertEqual(q["b"]?.state, .reverted)

        q.markSaved("a", assetID: "asset-a", destination: .editOriginal)
        XCTAssertTrue(q["a"]!.isSaved)
        q.accept("a")   // no effect once saved
        XCTAssertTrue(q["a"]!.isSaved)
        XCTAssertEqual(q.openCount, 1)

        let doneIDs = Set(q.done.map(\.id))
        let gone = q.remove { doneIDs.contains($0.id) }
        XCTAssertEqual(Set(gone.map(\.id)), ["a", "b"])
        XCTAssertEqual(q.items.map(\.id), ["c"])

        let back = try JSONDecoder().decode(FixQueue.self, from: JSONEncoder().encode(q))
        XCTAssertEqual(back, q)
    }

    func testEditingARevertedFixReopensIt() {
        var q = FixQueue(items: [item("a")])
        q.revert("a")
        var r = q["a"]!.recipe
        r.exposure = -1
        q.setRecipe("a", r)
        XCTAssertEqual(q["a"]?.state, .pending)
        XCTAssertTrue(q["a"]!.isEdited)
    }

    func testReimportKeepsEditsButNotSavedFixes() {
        var q = FixQueue(items: [item("a")])
        q.setRecipe("a", FixRecipe(exposure: -2))
        var again = item("a")
        again.assetID = "new-asset"
        again.dngFile = "a-2.DNG"
        XCTAssertTrue(q.add(again))
        XCTAssertEqual(q.items.count, 1)
        XCTAssertEqual(q["a"]?.assetID, "new-asset")
        XCTAssertEqual(q["a"]?.recipe.exposure, -2)

        q.markSaved("a", assetID: "new-asset", destination: .newPhoto)
        XCTAssertFalse(q.add(item("a")))
        XCTAssertEqual(q["a"]?.assetID, "new-asset")
    }

    func testWantsFix() {
        XCTAssertTrue(ExposureVerdict.over.wantsFix(over: true, under: false))
        XCTAssertFalse(ExposureVerdict.over.wantsFix(over: false, under: true))
        XCTAssertTrue(ExposureVerdict.under.wantsFix(over: false, under: true))
        XCTAssertFalse(ExposureVerdict.ok.wantsFix(over: true, under: true))
    }
}
