import Foundation

/// Which way a camera preview has to be turned to show upright.
///
/// The GR IV's `size=view` preview is the 720×480 preview stored in the JPEG's maker note. It is
/// always landscape and carries no EXIF Orientation of its own, so a shot taken in portrait shows
/// on its side unless the app applies the orientation that `/info` reports for the photo.
/// Values are EXIF/TIFF orientations (1 = upright, 3 = 180°, 6 = turn 90° clockwise,
/// 8 = turn 90° counter-clockwise, 2/4/5/7 = the mirrored forms).
public enum PreviewOrientation {
    /// The orientation still to apply to a decoded preview.
    ///
    /// - Parameters:
    ///   - info: `orientation` from `/v1/photos/<dir>/<file>/info`, if known.
    ///   - embedded: the preview's own EXIF Orientation tag, if it has one. A decoder that
    ///     applies the embedded transform (ImageIO's `kCGImageSourceCreateThumbnailWithTransform`)
    ///     has then already turned the pixels, so nothing more is applied.
    ///   - width, height: the decoded pixel size. A preview that is already portrait has been
    ///     turned by the camera, so a 90° rotation from `info` would turn it a second time.
    public static func pending(info: Int?, embedded: Int?, width: Int, height: Int) -> Int {
        if let e = embedded, (2...8).contains(e) { return 1 }
        guard let o = info, (1...8).contains(o) else { return 1 }
        if (5...8).contains(o) && height > width { return 1 }
        return o
    }

    /// True when `orientation` swaps width and height (a 90° turn).
    public static func isQuarterTurn(_ orientation: Int) -> Bool { (5...8).contains(orientation) }
}

/// Caps concurrent requests to the camera and serves the newest waiter first.
///
/// When you scroll the grid fast, every cell you fly past asks for its preview. First-come
/// order would make the cells you stopped on wait behind all of those; newest-first gets the
/// ones on screen now in next.
public actor RequestGate {
    public let limit: Int
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(limit: Int) { self.limit = max(1, limit) }

    public func acquire() async {
        if running < limit { running += 1; return }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in waiters.append(c) }
    }

    /// Hands the slot to the newest waiter, or frees it.
    public func release() {
        if waiters.isEmpty { running = max(0, running - 1) } else { waiters.removeLast().resume() }
    }

    public var waiting: Int { waiters.count }
    public var inUse: Int { running }
}
