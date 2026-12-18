import XCTest
@testable import GRKit

final class PreviewOrientationTests: XCTestCase {
    func testPortraitShotWithUntaggedLandscapePreviewIsTurned() {
        // GR IV: /info says 6 (or 8), the 720×480 maker-note preview has no tag.
        XCTAssertEqual(PreviewOrientation.pending(info: 6, embedded: nil, width: 720, height: 480), 6)
        XCTAssertEqual(PreviewOrientation.pending(info: 8, embedded: nil, width: 720, height: 480), 8)
        XCTAssertEqual(PreviewOrientation.pending(info: 3, embedded: nil, width: 720, height: 480), 3)
    }

    func testUprightAndUnknownStayAsIs() {
        XCTAssertEqual(PreviewOrientation.pending(info: 1, embedded: nil, width: 720, height: 480), 1)
        XCTAssertEqual(PreviewOrientation.pending(info: nil, embedded: nil, width: 720, height: 480), 1)
        XCTAssertEqual(PreviewOrientation.pending(info: 0, embedded: nil, width: 720, height: 480), 1)
        XCTAssertEqual(PreviewOrientation.pending(info: 9, embedded: nil, width: 720, height: 480), 1)
    }

    func testTaggedPreviewIsNotTurnedTwice() {
        // The decoder already applied the preview's own tag.
        XCTAssertEqual(PreviewOrientation.pending(info: 6, embedded: 6, width: 480, height: 720), 1)
        XCTAssertEqual(PreviewOrientation.pending(info: 6, embedded: 8, width: 480, height: 720), 1)
        // A tag of 1 means upright pixels: /info still decides.
        XCTAssertEqual(PreviewOrientation.pending(info: 6, embedded: 1, width: 720, height: 480), 6)
    }

    func testAlreadyPortraitPreviewIsNotTurnedAgain() {
        XCTAssertEqual(PreviewOrientation.pending(info: 6, embedded: nil, width: 480, height: 720), 1)
        XCTAssertEqual(PreviewOrientation.pending(info: 8, embedded: nil, width: 480, height: 720), 1)
        // 180° can't be seen from the size, so it is applied.
        XCTAssertEqual(PreviewOrientation.pending(info: 3, embedded: nil, width: 480, height: 720), 3)
    }

    func testQuarterTurn() {
        XCTAssertFalse(PreviewOrientation.isQuarterTurn(1))
        XCTAssertFalse(PreviewOrientation.isQuarterTurn(3))
        XCTAssertTrue(PreviewOrientation.isQuarterTurn(6))
        XCTAssertTrue(PreviewOrientation.isQuarterTurn(8))
    }

    func testInfoOrientationDecodesFromNumberOrString() throws {
        let a = try JSONDecoder().decode(PhotoInfo.self, from: Data(#"{"orientation":6}"#.utf8))
        let b = try JSONDecoder().decode(PhotoInfo.self, from: Data(#"{"orientation":"8"}"#.utf8))
        XCTAssertEqual(a.orientation, 6)
        XCTAssertEqual(b.orientation, 8)
    }
}

final class RequestGateTests: XCTestCase {
    func testCapsConcurrencyAndServesNewestWaiterFirst() async throws {
        let gate = RequestGate(limit: 2)
        await gate.acquire()
        await gate.acquire()
        let inUse = await gate.inUse
        XCTAssertEqual(inUse, 2)

        let order = OrderLog()
        var tasks: [Task<Void, Never>] = []
        for i in 0..<3 {
            tasks.append(Task {
                await gate.acquire()
                await order.add(i)
            })
            // Make sure waiter i is queued before i+1.
            while await gate.waiting < i + 1 { await Task.yield() }
        }
        // Free one slot at a time; each goes to the newest waiter.
        for expected in 1...3 {
            await gate.release()
            while await order.items.count < expected { await Task.yield() }
        }
        for t in tasks { await t.value }
        let got = await order.items
        XCTAssertEqual(got, [2, 1, 0])
        let stillInUse = await gate.inUse
        XCTAssertEqual(stillInUse, 2)
        await gate.release()
        await gate.release()
        let free = await gate.inUse
        XCTAssertEqual(free, 0)
    }
}

private actor OrderLog {
    var items: [Int] = []
    func add(_ i: Int) { items.append(i) }
}

final class CaptureDateTests: XCTestCase {
    /// The DateFormatter parse the app used before, as the reference.
    private func reference(_ s: String, _ tz: TimeZone) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = tz
        for fmt in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd HH:mm:ss", "yyyy:MM:dd HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ssZ"] {
            f.dateFormat = fmt
            if let d = f.date(from: s) { return d }
        }
        return nil
    }

    func testMatchesDateFormatter() {
        let zones = ["UTC", "Asia/Tokyo", "America/Los_Angeles", "Europe/London", "Australia/Adelaide"]
            .compactMap(TimeZone.init(identifier:))
        let samples = [
            "2026-12-13T15:04:05", "2026-12-13 15:04:05", "2026:12:13 15:04:05",
            "2024-02-29T23:59:59", "2000-01-01T00:00:00", "1999-12-31T23:59:59",
            "2026-03-08T01:30:00", "2026-03-08T03:30:00", "2026-11-01T00:59:59", "2026-11-01T03:00:00",
            "2026-10-25T00:30:00", "2026-06-15T12:00:00",
        ]
        for tz in zones {
            for s in samples {
                let got = PhotoInfo(datetime: s).captureDate(timeZone: tz)
                XCTAssertEqual(got, reference(s, tz), "\(s) in \(tz.identifier)")
            }
        }
    }

    func testZoneSuffix() {
        let utc = TimeZone(identifier: "UTC")!
        let tokyo = TimeZone(identifier: "Asia/Tokyo")!
        XCTAssertEqual(PhotoInfo(datetime: "2026-12-13T15:04:05Z").captureDate(timeZone: tokyo)?.timeIntervalSince1970,
                       1_797_174_245)
        XCTAssertEqual(PhotoInfo(datetime: "2026-12-13T15:04:05+0900").captureDate(timeZone: utc)?.timeIntervalSince1970,
                       1_797_174_245 - 9 * 3600)
        XCTAssertEqual(PhotoInfo(datetime: "2026-12-13T15:04:05-05:30").captureDate(timeZone: utc)?.timeIntervalSince1970,
                       1_797_174_245 + 5 * 3600 + 1800)
    }

    func testRejectsJunk() {
        let utc = TimeZone(identifier: "UTC")!
        for s in ["", "2026-12-13", "2026-13-01T00:00:00", "2026-02-30T00:00:00", "2026-12-13T25:00:00",
                  "abcd-ef-ghT00:00:00", "2026-12-13T15:04:05 junk", "2026/12/13 15:04:05"] {
            XCTAssertNil(PhotoInfo(datetime: s).captureDate(timeZone: utc), s)
        }
    }
}
