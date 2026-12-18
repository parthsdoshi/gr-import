import XCTest
@testable import GRKit

final class CullDeckTests: XCTestCase {
    func testLikeAndSkipMoveOn() {
        var deck = CullDeck(ids: ["a", "b", "c"])
        var liked: Set<String> = []
        deck.decide(.liked, liked: &liked)
        XCTAssertEqual(deck.current, "b")
        deck.decide(.skipped, liked: &liked)
        XCTAssertEqual(deck.current, "c")
        deck.decide(.liked, liked: &liked)
        XCTAssertTrue(deck.isFinished)
        XCTAssertNil(deck.current)
        XCTAssertEqual(liked, ["a", "c"])
        XCTAssertEqual(deck.likedCount(liked), 2)
        // Nothing left to decide.
        deck.decide(.liked, liked: &liked)
        XCTAssertEqual(liked, ["a", "c"])
    }

    func testBackUndoesTheLastDecision() {
        var deck = CullDeck(ids: ["a", "b", "c"])
        var liked: Set<String> = []
        deck.decide(.liked, liked: &liked)
        deck.decide(.liked, liked: &liked)
        deck.back(liked: &liked)
        XCTAssertEqual(deck.current, "b")
        XCTAssertEqual(liked, ["a"])
        deck.back(liked: &liked)
        XCTAssertEqual(deck.current, "a")
        XCTAssertEqual(liked, [])
        XCTAssertFalse(deck.canGoBack)
    }

    func testUndoingKeepsALikeFromBefore() {
        // Liked in an earlier session; liking or skipping it again and undoing leaves it liked.
        var deck = CullDeck(ids: ["a", "b"])
        var liked: Set<String> = ["a"]
        deck.decide(.liked, liked: &liked)
        deck.back(liked: &liked)
        XCTAssertEqual(liked, ["a"])
        deck.decide(.skipped, liked: &liked)
        deck.back(liked: &liked)
        XCTAssertEqual(liked, ["a"])
    }

    func testBackAfterSwipingStepsBack() {
        var deck = CullDeck(ids: ["a", "b", "c"], start: 2)
        var liked: Set<String> = []
        XCTAssertTrue(deck.canGoBack)
        deck.back(liked: &liked)
        XCTAssertEqual(deck.current, "b")
        deck.jump(to: 99)
        XCTAssertTrue(deck.isFinished)
        deck.jump(to: -3)
        XCTAssertEqual(deck.current, "a")
    }

    func testEmptyDeck() {
        var deck = CullDeck(ids: [])
        var liked: Set<String> = []
        XCTAssertTrue(deck.isFinished)
        deck.decide(.liked, liked: &liked)
        deck.back(liked: &liked)
        XCTAssertEqual(deck.index, 0)
    }
}

final class LikedImportTests: XCTestCase {
    private func shot(_ n: Int, raw: Bool = true) -> Shot {
        let stem = String(format: "R%07d", n)
        return Shot(storage: .sd, dir: "100RICOH", stem: stem,
                    jpeg: CameraFile(storage: .sd, dir: "100RICOH", name: stem + ".JPG"),
                    raw: raw ? CameraFile(storage: .sd, dir: "100RICOH", name: stem + ".DNG") : nil)
    }

    func testImportsOnlyLikedShots() {
        let shots = (1...4).map { shot($0) }
        var sel = Selection(shots: [shots[3].id], rawMarked: [shots[2].id], excluded: [shots[1].id])
        sel.liked = [shots[0].id, shots[1].id]
        var rules = ImportRules()
        rules.jpegPolicy = .selectedOnly
        rules.rawPolicy = .markedOnly
        let plan = ImportPlanner.plan(shots: shots, selection: sel.likedOnly(bringRAW: false), rules: rules,
                                      exposure: [:], imported: [])
        // Liked 1 and 2 (2 was excluded, liking wins); not the selected 4 or the RAW-picked 3.
        XCTAssertEqual(plan.files.map(\.file.name), ["R0000001.JPG", "R0000002.JPG"])
    }

    func testBringTheRAWForLiked() {
        let shots = (1...3).map { shot($0) }
        var sel = Selection(rawDeclined: [shots[0].id])
        sel.liked = [shots[0].id]
        var rules = ImportRules()
        rules.jpegPolicy = .selectedOnly
        rules.rawPolicy = .markedOnly
        let plan = ImportPlanner.plan(shots: shots, selection: sel.likedOnly(bringRAW: true), rules: rules,
                                      exposure: [:], imported: [])
        XCTAssertEqual(plan.files.map(\.file.name), ["R0000001.JPG", "R0000001.DNG"])
    }

    func testOldJournalsDecodeWithoutLikes() throws {
        let json = #"{"shots":["a"],"rawMarked":[],"excluded":[]}"#.data(using: .utf8)!
        let sel = try JSONDecoder().decode(Selection.self, from: json)
        XCTAssertEqual(sel.shots, ["a"])
        XCTAssertEqual(sel.liked, [])
        var withLikes = sel
        withLikes.liked = ["b"]
        let round = try JSONDecoder().decode(Selection.self, from: JSONEncoder().encode(withLikes))
        XCTAssertEqual(round.liked, ["b"])
    }
}
