import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
import XCTest
@testable import GRKit

final class ViewerMathTests: XCTestCase {
    func testFullImageIsDecodedToTheScreensLongEdge() {
        // iPhone 15 Pro: 393×852 pt at 3×.
        XCTAssertEqual(ViewerMath.fullImageMaxPixel(screen: CGSize(width: 393, height: 852), scale: 3), 2556)
        XCTAssertEqual(ViewerMath.fullImageMaxPixel(screen: CGSize(width: 852, height: 393), scale: 3), 2556)
        // Capped, and never zero.
        XCTAssertEqual(ViewerMath.fullImageMaxPixel(screen: CGSize(width: 2000, height: 3000), scale: 3), 4096)
        XCTAssertEqual(ViewerMath.fullImageMaxPixel(screen: .zero, scale: 3), 1)
    }

    func testFittedSize() {
        let screen = CGSize(width: 390, height: 844)
        let landscape = ViewerMath.fittedSize(image: CGSize(width: 6000, height: 4000), in: screen)
        XCTAssertEqual(landscape.width, 390, accuracy: 0.001)
        XCTAssertEqual(landscape.height, 260, accuracy: 0.001)
        let portrait = ViewerMath.fittedSize(image: CGSize(width: 4000, height: 6000), in: screen)
        XCTAssertEqual(portrait.width, 390, accuracy: 0.001)
        XCTAssertEqual(portrait.height, 585, accuracy: 0.001)
        let tall = ViewerMath.fittedSize(image: CGSize(width: 1000, height: 4000), in: screen)
        XCTAssertEqual(tall.height, 844, accuracy: 0.001)
        XCTAssertEqual(tall.width, 211, accuracy: 0.001)
        XCTAssertEqual(ViewerMath.fittedSize(image: .zero, in: screen), .zero)
    }

    func testCenteringInset() {
        let i = ViewerMath.centeringInset(content: CGSize(width: 390, height: 260), bounds: CGSize(width: 390, height: 844))
        XCTAssertEqual(i.top, 292, accuracy: 0.001)
        XCTAssertEqual(i.left, 0, accuracy: 0.001)
        // Zoomed past the screen: no inset.
        let z = ViewerMath.centeringInset(content: CGSize(width: 975, height: 1000), bounds: CGSize(width: 390, height: 844))
        XCTAssertEqual(z.top, 0)
        XCTAssertEqual(z.left, 0)
    }

    func testMaxZoom() {
        // A 2556 px image fitted to 390 pt at 3× is 2.2× native: the 4× floor applies.
        XCTAssertEqual(ViewerMath.maxZoom(imagePixels: CGSize(width: 2556, height: 1704),
                                          fitted: CGSize(width: 390, height: 260), screenScale: 3), 4)
        // A small preview too.
        XCTAssertEqual(ViewerMath.maxZoom(imagePixels: CGSize(width: 720, height: 480),
                                          fitted: CGSize(width: 390, height: 260), screenScale: 3), 4)
        // Never past 8×.
        XCTAssertEqual(ViewerMath.maxZoom(imagePixels: CGSize(width: 20000, height: 10000),
                                          fitted: CGSize(width: 390, height: 195), screenScale: 3), 8)
        XCTAssertEqual(ViewerMath.maxZoom(imagePixels: CGSize(width: 10, height: 10), fitted: .zero, screenScale: 3), 4)
    }

    func testZoomRectCentresOnTheTapAndStaysInsideTheImage() {
        let bounds = CGSize(width: 390, height: 844)
        let content = CGSize(width: 390, height: 260)
        let r = ViewerMath.zoomRect(around: CGPoint(x: 195, y: 130), scale: 2, bounds: bounds, content: content)
        XCTAssertEqual(r.width, 195, accuracy: 0.001)
        XCTAssertEqual(r.height, 422, accuracy: 0.001)
        XCTAssertEqual(r.midX, 195, accuracy: 0.001)
        // Taller than the image at this zoom, so it's left centred vertically on the tap.
        XCTAssertEqual(r.midY, 130, accuracy: 0.001)
        // Near the left edge: clamped so no empty band shows.
        let edge = ViewerMath.zoomRect(around: CGPoint(x: 5, y: 130), scale: 2, bounds: bounds, content: content)
        XCTAssertEqual(edge.minX, 0, accuracy: 0.001)
        let right = ViewerMath.zoomRect(around: CGPoint(x: 389, y: 130), scale: 2, bounds: bounds, content: content)
        XCTAssertEqual(right.maxX, 390, accuracy: 0.001)
    }

    func testFlickUpToLike() {
        let h: CGFloat = 844
        XCTAssertFalse(ViewerMath.shouldFlickUp(translationY: -40, velocityY: -100, height: h))
        XCTAssertTrue(ViewerMath.shouldFlickUp(translationY: -150, velocityY: 0, height: h))
        XCTAssertTrue(ViewerMath.shouldFlickUp(translationY: -40, velocityY: -1500, height: h))
        XCTAssertFalse(ViewerMath.shouldFlickUp(translationY: -300, velocityY: 800, height: h))
        XCTAssertFalse(ViewerMath.shouldFlickUp(translationY: 100, velocityY: 0, height: h))
    }

    func testSwipeDownToDismiss() {
        let h: CGFloat = 844
        XCTAssertFalse(ViewerMath.shouldDismiss(translationY: 40, velocityY: 100, height: h))
        XCTAssertTrue(ViewerMath.shouldDismiss(translationY: 200, velocityY: 0, height: h))
        XCTAssertTrue(ViewerMath.shouldDismiss(translationY: 60, velocityY: 1500, height: h))
        XCTAssertFalse(ViewerMath.shouldDismiss(translationY: 300, velocityY: -800, height: h))
        XCTAssertEqual(ViewerMath.dismissProgress(translationY: -50, height: h), 0)
        XCTAssertEqual(ViewerMath.dismissProgress(translationY: 5000, height: h), 1)
        XCTAssertEqual(ViewerMath.dismissProgress(translationY: h * 0.3, height: h), 0.5, accuracy: 0.001)
    }
}

final class ViewerWindowTests: XCTestCase {
    func testCurrentPageLoadsFirstThenNextThenPrevious() {
        XCTAssertEqual(ViewerWindow.fullPages(around: 5, count: 10), [5, 6, 4])
        XCTAssertEqual(ViewerWindow.previewPages(around: 5, count: 10), [5, 6, 4, 7, 3, 8, 2])
    }

    func testEdgesAndEmpty() {
        XCTAssertEqual(ViewerWindow.fullPages(around: 0, count: 10), [0, 1])
        XCTAssertEqual(ViewerWindow.fullPages(around: 9, count: 10), [9, 8])
        XCTAssertEqual(ViewerWindow.fullPages(around: 0, count: 1), [0])
        XCTAssertEqual(ViewerWindow.fullPages(around: 0, count: 0), [])
        XCTAssertEqual(ViewerWindow.fullPages(around: 12, count: 10), [])
    }

    func testFarPagesAreEvicted() {
        XCTAssertFalse(ViewerWindow.shouldEvict(4, current: 5))
        XCTAssertFalse(ViewerWindow.shouldEvict(6, current: 5))
        XCTAssertTrue(ViewerWindow.shouldEvict(3, current: 5))
        XCTAssertTrue(ViewerWindow.shouldEvict(7, current: 5))
    }
}

final class ShotImportStatusTests: XCTestCase {
    private func item(_ name: String, shot: String, _ state: TransferState) -> QueueItem {
        QueueItem(planned: PlannedFile(file: CameraFile(dir: "100RICOH", name: name), shotID: shot, reason: .jpeg), state: state)
    }

    func testImportedAndLibrary() {
        XCTAssertEqual(ShotImportStatus.compute(shotID: "a", imported: true, onlyInLibrary: false, excluded: false, queue: []), .imported)
        XCTAssertEqual(ShotImportStatus.compute(shotID: "a", imported: true, onlyInLibrary: true, excluded: false, queue: []), .inLibrary)
    }

    func testNotImportedOrExcluded() {
        XCTAssertEqual(ShotImportStatus.compute(shotID: "a", imported: false, onlyInLibrary: false, excluded: false, queue: []), .notImported)
        XCTAssertEqual(ShotImportStatus.compute(shotID: "a", imported: false, onlyInLibrary: false, excluded: true, queue: []), .excluded)
    }

    func testQueuedImportingAndFailed() {
        let other = item("R0000002.JPG", shot: "b", .downloading(bytes: 10, total: 100))
        let pending = item("R0000001.JPG", shot: "a", .pending)
        XCTAssertEqual(ShotImportStatus.compute(shotID: "a", imported: false, onlyInLibrary: false, excluded: false,
                                                queue: [other, pending]), .queued)

        let downloading = item("R0000001.JPG", shot: "a", .downloading(bytes: 25, total: 100))
        XCTAssertEqual(ShotImportStatus.compute(shotID: "a", imported: false, onlyInLibrary: false, excluded: false,
                                                queue: [downloading]), .importing(fraction: 0.25))
        // Live progress is newer than the journal's.
        XCTAssertEqual(ShotImportStatus.compute(shotID: "a", imported: false, onlyInLibrary: false, excluded: false,
                                                queue: [downloading], liveBytes: [downloading.id: 50]), .importing(fraction: 0.5))
        // JPEG downloading while its DNG waits: size unknown overall.
        let raw = QueueItem(planned: PlannedFile(file: CameraFile(dir: "100RICOH", name: "R0000001.DNG"), shotID: "a", reason: .rawMarked))
        XCTAssertEqual(ShotImportStatus.compute(shotID: "a", imported: false, onlyInLibrary: false, excluded: false,
                                                queue: [downloading, raw]), .importing(fraction: nil))

        let failed = item("R0000001.JPG", shot: "a", .failed(message: "x", attempts: 3))
        XCTAssertEqual(ShotImportStatus.compute(shotID: "a", imported: false, onlyInLibrary: false, excluded: false,
                                                queue: [failed]), .failed)
        // Done items don't count.
        let saved = item("R0000001.JPG", shot: "a", .saved(assetID: "x"))
        XCTAssertEqual(ShotImportStatus.compute(shotID: "a", imported: false, onlyInLibrary: false, excluded: false,
                                                queue: [saved]), .notImported)
    }
}
