import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// The arithmetic behind the full-screen photo viewer, kept out of UIKit so it can be tested.
public enum ViewerMath {
    /// Long edge, in pixels, to decode a full-size photo to: the screen's long edge.
    ///
    /// A 26 MP GR IV JPEG decoded whole is ~100 MB of pixels. At the screen's long edge a 3:2
    /// shot is ~17 MB and still has about twice the detail the screen shows when it fits the
    /// width, so zooming in stays sharp for the first 2×.
    public static func fullImageMaxPixel(screen: CGSize, scale: CGFloat, cap: Int = 4096) -> Int {
        let longEdge = max(screen.width, screen.height) * max(scale, 1)
        return max(1, min(cap, Int(longEdge.rounded(.up))))
    }

    /// The size an image of `image` points takes when fitted inside `bounds` (aspect fit).
    public static func fittedSize(image: CGSize, in bounds: CGSize) -> CGSize {
        guard image.width > 0, image.height > 0, bounds.width > 0, bounds.height > 0 else { return .zero }
        let s = min(bounds.width / image.width, bounds.height / image.height)
        return CGSize(width: image.width * s, height: image.height * s)
    }

    /// Insets that keep zoomed content centred while it is smaller than the scroll view.
    public static func centeringInset(content: CGSize, bounds: CGSize) -> (top: CGFloat, left: CGFloat) {
        (max(0, (bounds.height - content.height) / 2), max(0, (bounds.width - content.width) / 2))
    }

    /// Deepest zoom, as a multiple of the fitted size: at least 4×, and enough to reach one
    /// image pixel per screen pixel for a large image, capped at 8×.
    public static func maxZoom(imagePixels: CGSize, fitted: CGSize, screenScale: CGFloat) -> CGFloat {
        guard fitted.width > 0, screenScale > 0 else { return 4 }
        let native = imagePixels.width / (fitted.width * screenScale)
        return min(8, max(4, native))
    }

    /// Zoom level a double tap goes to.
    public static let doubleTapZoom: CGFloat = 2.5

    /// The rectangle (in the unzoomed image view's coordinates) to zoom to so that `point`
    /// ends up in the middle at `scale`, kept inside the image where possible.
    public static func zoomRect(around point: CGPoint, scale: CGFloat, bounds: CGSize, content: CGSize) -> CGRect {
        let s = max(scale, 1)
        let w = bounds.width / s, h = bounds.height / s
        var x = point.x - w / 2, y = point.y - h / 2
        if content.width >= w { x = min(max(0, x), content.width - w) }
        if content.height >= h { y = min(max(0, y), content.height - h) }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    /// How far a swipe down has gone, 0…1, for fading the background and shrinking the photo.
    public static func dismissProgress(translationY: CGFloat, height: CGFloat) -> CGFloat {
        guard height > 0 else { return 0 }
        return min(1, max(0, translationY / (height * 0.6)))
    }

    /// Whether letting go of a swipe down closes the viewer: far enough, or flicked down.
    public static func shouldDismiss(translationY: CGFloat, velocityY: CGFloat, height: CGFloat) -> Bool {
        if velocityY < -300 { return false }                 // flicked back up
        if velocityY > 900 && translationY > 20 { return true }
        return translationY > height * 0.18
    }
}

extension ViewerMath {
    /// Whether letting go of a swipe up likes the photo (cull mode): far enough, or flicked up.
    public static func shouldFlickUp(translationY: CGFloat, velocityY: CGFloat, height: CGFloat) -> Bool {
        if velocityY > 300 { return false }                  // pulled back down
        if velocityY < -900 && translationY < -20 { return true }
        return translationY < -height * 0.15
    }
}

/// Which pages the viewer keeps loaded around the one on screen.
public enum ViewerWindow {
    /// Pages to hold full-size images for, the current one first, then the next, then the previous.
    public static func fullPages(around index: Int, count: Int, radius: Int = 1) -> [Int] {
        pages(around: index, count: count, radius: radius)
    }

    /// Pages whose camera preview to fetch ahead (cheap: ~100 KB each).
    public static func previewPages(around index: Int, count: Int, radius: Int = 3) -> [Int] {
        pages(around: index, count: count, radius: radius)
    }

    /// True when a page is too far from the current one to keep its full-size image.
    public static func shouldEvict(_ page: Int, current: Int, radius: Int = 1) -> Bool {
        abs(page - current) > radius
    }

    static func pages(around index: Int, count: Int, radius: Int) -> [Int] {
        guard count > 0, index >= 0, index < count else { return [] }
        var out = [index]
        if radius > 0 {
            for d in 1...radius {
                if index + d < count { out.append(index + d) }
                if index - d >= 0 { out.append(index - d) }
            }
        }
        return out
    }
}

/// Where one shot stands, for the viewer's status line.
public enum ShotImportStatus: Equatable, Sendable {
    case notImported
    case excluded
    case queued
    /// Downloading or saving; `fraction` when the size is known.
    case importing(fraction: Double?)
    case failed
    /// Imported by this app.
    case imported
    /// Found in Photos, imported by another app.
    case inLibrary

    public static func compute(shotID: String, imported: Bool, onlyInLibrary: Bool, excluded: Bool,
                               queue: [QueueItem], liveBytes: [String: Int64] = [:]) -> ShotImportStatus {
        if imported { return onlyInLibrary ? .inLibrary : .imported }
        let items = queue.filter { $0.planned.shotID == shotID && !$0.state.isDone }
        if !items.isEmpty {
            var active = false, failed = false
            var done: Int64 = 0, total: Int64 = 0, totalKnown = true
            for item in items {
                switch item.state {
                case .pending:
                    totalKnown = false
                case .downloading(let bytes, let t):
                    active = true
                    done += liveBytes[item.id] ?? bytes
                    if let t, t > 0 { total += t } else { totalKnown = false }
                case .downloaded:
                    active = true
                case .failed:
                    failed = true
                case .saved, .deletedFromCamera:
                    break
                }
            }
            if active {
                return .importing(fraction: totalKnown && total > 0 ? min(1, Double(done) / Double(total)) : nil)
            }
            return failed ? .failed : .queued
        }
        return excluded ? .excluded : .notImported
    }
}
