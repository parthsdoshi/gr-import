import GRKit
import SwiftUI
import UIKit

/// What the SwiftUI chrome needs to know about the UIKit pager.
@MainActor
final class ViewerState: ObservableObject {
    /// The page on screen.
    @Published var index: Int
    /// Bars hidden by a single tap.
    @Published var chromeHidden = false
    /// A swipe down is in progress.
    @Published var dragging = false
    /// The page on screen is still waiting for its full-size image.
    @Published var loadingFull = false
    /// The pager, for moving it from SwiftUI (cull mode's Like and Skip).
    weak var pager: PhotoPagerController?

    init(index: Int) { self.index = index }
}

struct PhotoPager: UIViewControllerRepresentable {
    let shots: [Shot]
    let state: ViewerState
    let model: AppModel
    let onClose: () -> Void
    /// Cull mode: flicking the photo up likes it. Nil: swipe down to close only.
    var onFlickUp: (() -> Void)? = nil

    func makeUIViewController(context: Context) -> PhotoPagerController {
        let vc = PhotoPagerController(shots: shots, state: state, model: model, onClose: onClose)
        vc.onFlickUp = onFlickUp
        state.pager = vc
        return vc
    }

    // The pager owns its pages; SwiftUI redraws (a selection toggle, an info arriving) change nothing here.
    func updateUIViewController(_ vc: PhotoPagerController, context: Context) {}
}

/// Horizontal paging over the shots, one zoomable page each, with swipe down to close.
///
/// Each page shows the best image it has: the grid's thumbnail at once, the camera's 720 px
/// preview a moment later, then the full-size photo decoded to the screen's size. Previews are
/// fetched three pages ahead and behind; full-size images only for this page and its two
/// neighbours, and dropped (downloads cancelled) as soon as a page is further away.
final class PhotoPagerController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout,
    UIGestureRecognizerDelegate {
    private let shots: [Shot]
    private let state: ViewerState
    private let model: AppModel
    private let onClose: () -> Void
    var onFlickUp: (() -> Void)?
    /// The swipe in progress goes up (a like), not down (close).
    private var flicking = false

    private let gap: CGFloat = 20
    private let backdrop = UIView()
    private var collectionView: UICollectionView!
    private var dismissPan: UIPanGestureRecognizer!
    private var current: Int
    private var laidOut = false
    private var maxPixel = 2560

    private var previewImages: [Int: UIImage] = [:]
    private var previewTasks: [Int: Task<Void, Never>] = [:]
    private var fullImages: [Int: UIImage] = [:]
    private var fullTasks: [Int: Task<Void, Never>] = [:]
    /// Pages whose full-size image couldn't be had (camera gone, RAW-only); not retried while open.
    private var fullUnavailable: Set<Int> = []

    private let fullRadius = 1
    private let previewRadius = 3
    /// The grid's own decoded sizes (see `ShotCell` and `PhotoDetailView`).
    private static let previewPixel: CGFloat = 1200
    private static let gridPixel: CGFloat = 300

    init(shots: [Shot], state: ViewerState, model: AppModel, onClose: @escaping () -> Void) {
        self.shots = shots
        self.state = state
        self.model = model
        self.onClose = onClose
        self.current = min(max(0, state.index), max(0, shots.count - 1))
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit {
        for t in previewTasks.values { t.cancel() }
        for t in fullTasks.values { t.cancel() }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        backdrop.backgroundColor = .black
        backdrop.frame = view.bounds
        backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(backdrop)

        let layout = UICollectionViewFlowLayout()
        layout.scrollDirection = .horizontal
        layout.minimumLineSpacing = 0
        layout.minimumInteritemSpacing = 0
        collectionView = UICollectionView(frame: view.bounds.insetBy(dx: -gap / 2, dy: 0), collectionViewLayout: layout)
        collectionView.backgroundColor = .clear
        collectionView.isPagingEnabled = true
        collectionView.showsHorizontalScrollIndicator = false
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.decelerationRate = .fast
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(PhotoPageCell.self, forCellWithReuseIdentifier: PhotoPageCell.reuseID)
        view.addSubview(collectionView)

        dismissPan = UIPanGestureRecognizer(target: self, action: #selector(handleDismissPan(_:)))
        dismissPan.delegate = self
        view.addGestureRecognizer(dismissPan)
        // Paging waits until the pan has decided it isn't a swipe down.
        collectionView.panGestureRecognizer.require(toFail: dismissPan)

        // Fade in from the grid.
        backdrop.alpha = 0
        collectionView.alpha = 0
        collectionView.transform = CGAffineTransform(scaleX: 0.94, y: 0.94)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
            self.backdrop.alpha = 1
            self.collectionView.alpha = 1
            self.collectionView.transform = .identity
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        maxPixel = ViewerMath.fullImageMaxPixel(screen: view.bounds.size, scale: traitCollection.displayScale)
        let frame = view.bounds.insetBy(dx: -gap / 2, dy: 0)
        guard frame.width > 0 else { return }
        if collectionView.bounds.size != frame.size || !laidOut {
            // Set the frame without the fade-in transform, then put the transform back.
            let t = collectionView.transform
            collectionView.transform = .identity
            collectionView.frame = frame
            collectionView.transform = t
            collectionView.collectionViewLayout.invalidateLayout()
            collectionView.layoutIfNeeded()
            collectionView.contentOffset = CGPoint(x: CGFloat(current) * frame.width, y: 0)
        }
        if !laidOut {
            laidOut = true
            pageChanged(to: current, force: true)
        }
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        fullImages = fullImages.filter { $0.key == current }
        previewImages = previewImages.filter { $0.key == current }
    }

    // MARK: Collection view

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int { shots.count }

    func collectionView(_ collectionView: UICollectionView, layout: UICollectionViewLayout,
                        sizeForItemAt indexPath: IndexPath) -> CGSize {
        collectionView.bounds.size
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: PhotoPageCell.reuseID, for: indexPath) as! PhotoPageCell
        let i = indexPath.item
        cell.gap = gap
        cell.page = i
        cell.zoom.onSingleTap = { [weak self] in self?.state.chromeHidden.toggle() }
        cell.zoom.show(bestImage(i), resetZoom: true)
        ensurePreview(i)
        return cell
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView === collectionView, laidOut else { return }
        let w = scrollView.bounds.width
        guard w > 0 else { return }
        let page = Int((scrollView.contentOffset.x / w).rounded())
        if page != current, page >= 0, page < shots.count { pageChanged(to: page) }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        guard scrollView === collectionView else { return }
        // A page swiped away comes back unzoomed, as in Photos.
        for case let cell as PhotoPageCell in collectionView.visibleCells where cell.page != current {
            cell.zoom.resetZoom()
        }
    }

    // MARK: Loading

    private func cell(_ i: Int) -> PhotoPageCell? {
        collectionView.cellForItem(at: IndexPath(item: i, section: 0)) as? PhotoPageCell
    }

    private func bestImage(_ i: Int) -> UIImage? {
        if let f = fullImages[i] { return f }
        if let p = previewImages[i] { return p }
        // Already decoded for the grid: show it at once, upscaled, while the preview loads.
        guard let file = shots[i].previewFile else { return nil }
        let o = model.infos[shots[i].id]?.orientation
        for px in [Self.previewPixel, Self.gridPixel] {
            if let d = DecodedPreviews.shared.get(file, maxPixel: px) {
                return UIImage(cgImage: d.image, scale: 1, orientation: ImageTools.uiOrientation(d.pendingOrientation(info: o)))
            }
        }
        return nil
    }

    private func pageChanged(to page: Int, force: Bool = false) {
        guard force || page != current else { return }
        current = page
        if state.index != page { state.index = page }

        // Drop what's far away, then load nearest first.
        for (i, t) in fullTasks where ViewerWindow.shouldEvict(i, current: page, radius: fullRadius) {
            t.cancel()
            fullTasks[i] = nil
        }
        for i in fullImages.keys where ViewerWindow.shouldEvict(i, current: page, radius: fullRadius) {
            fullImages[i] = nil
            // A page still on screen mid-swipe falls back to its preview.
            if let c = cell(i) { c.zoom.show(bestImage(i), resetZoom: false) }
        }
        for (i, t) in previewTasks where ViewerWindow.shouldEvict(i, current: page, radius: previewRadius) {
            t.cancel()
            previewTasks[i] = nil
        }
        for i in previewImages.keys where ViewerWindow.shouldEvict(i, current: page, radius: previewRadius) {
            previewImages[i] = nil
        }
        // A page that failed (camera busy, out of range) gets another try once it has been away.
        fullUnavailable = fullUnavailable.filter { !ViewerWindow.shouldEvict($0, current: page, radius: fullRadius) }

        for i in ViewerWindow.fullPages(around: page, count: shots.count, radius: fullRadius) {
            ensurePreview(i)
            ensureFull(i)
        }
        for i in ViewerWindow.previewPages(around: page, count: shots.count, radius: previewRadius) {
            ensurePreview(i)
        }
        updateLoadingState()
    }

    private func updateLoadingState() {
        let loading = fullTasks[current] != nil
        if state.loadingFull != loading { state.loadingFull = loading }
    }

    private func ensurePreview(_ i: Int) {
        guard previewImages[i] == nil, fullImages[i] == nil, previewTasks[i] == nil,
              !ViewerWindow.shouldEvict(i, current: current, radius: previewRadius),
              let file = shots[i].previewFile else { return }
        let orientation = model.infos[shots[i].id]?.orientation
        let store = model.previews
        let px = Self.previewPixel
        previewTasks[i] = Task { [weak self] in
            var decoded = DecodedPreviews.shared.get(file, maxPixel: px)
            if decoded == nil, let data = try? await store.data(for: file, size: .view), !Task.isCancelled {
                decoded = await Task.detached(priority: .userInitiated) { ImageTools.thumbnail(data, maxPixel: px) }.value
                if let decoded { DecodedPreviews.shared.set(decoded, file, maxPixel: px) }
            }
            var image: UIImage?
            if let decoded, !Task.isCancelled {
                image = await Task.detached(priority: .userInitiated) { ImageTools.displayImage(decoded, orientation: orientation) }.value
            }
            guard let self, !Task.isCancelled else { return }
            self.previewTasks[i] = nil
            guard let image else { return }
            self.previewImages[i] = image
            if self.fullImages[i] == nil { self.cell(i)?.zoom.show(image, resetZoom: false) }
        }
    }

    private func ensureFull(_ i: Int) {
        guard fullImages[i] == nil, fullTasks[i] == nil, !fullUnavailable.contains(i) else { return }
        let shot = shots[i]
        // RAW-only shots and movies: the camera's preview is all the viewer shows.
        guard let jpeg = shot.jpeg else { fullUnavailable.insert(i); return }
        let assetID = model.session.imported.contains(jpeg.id) ? model.session.assets[shot.id] : nil
        let cameraUp = model.connection == .connected
        guard assetID != nil || cameraUp else { return }   // tried again on the next swipe
        let orientation = model.infos[shot.id]?.orientation
        let px = maxPixel
        let store = model.fullPhotos
        fullTasks[i] = Task { [weak self] in
            var image: UIImage?
            if let assetID {
                image = await Task.detached(priority: .userInitiated) { ImageTools.libraryImage(assetID: assetID, maxPixel: px) }.value
            }
            if image == nil, cameraUp, !Task.isCancelled, let url = try? await store.file(for: jpeg), !Task.isCancelled {
                image = await Task.detached(priority: .userInitiated) {
                    ImageTools.downsample(url, maxPixel: px).map { ImageTools.displayImage($0, orientation: orientation) }
                }.value
            }
            guard let self, !Task.isCancelled else { return }
            self.fullTasks[i] = nil
            if let image {
                self.fullImages[i] = image
                self.cell(i)?.zoom.show(image, resetZoom: false)
            } else {
                self.fullUnavailable.insert(i)
            }
            self.updateLoadingState()
        }
    }

    /// Shows page `index`, sliding to it, or cutting when `animated` is false.
    func go(to index: Int, animated: Bool) {
        guard index >= 0, index < shots.count, collectionView.bounds.width > 0 else { return }
        cell(current)?.zoom.resetZoom()
        collectionView.setContentOffset(CGPoint(x: CGFloat(index) * collectionView.bounds.width, y: 0), animated: animated)
        if !animated { pageChanged(to: index) }
    }

    // MARK: Swipe down to close

    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard g === dismissPan else { return true }
        if cell(current)?.zoom.isZoomedIn == true { return false }
        let v = dismissPan.velocity(in: view)
        if onFlickUp != nil, v.y < 0, -v.y > abs(v.x) { return true }
        return v.y > 0 && v.y > abs(v.x)
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        // The page's own (unzoomed, so idle) scroll view pan may run alongside.
        g === dismissPan && other.view is ZoomImageView
    }

    @objc private func handleDismissPan(_ g: UIPanGestureRecognizer) {
        let page = cell(current)?.zoom
        let t = g.translation(in: view)
        let h = view.bounds.height
        switch g.state {
        case .began:
            flicking = g.velocity(in: view).y < 0 && onFlickUp != nil
            state.dragging = true
        case .changed where flicking:
            page?.transform = CGAffineTransform(translationX: t.x * 0.3, y: min(t.y, 20))
        case .ended where flicking, .cancelled where flicking, .failed where flicking:
            let v = g.velocity(in: view)
            if g.state == .ended && ViewerMath.shouldFlickUp(translationY: t.y, velocityY: v.y, height: h) {
                UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseIn]) {
                    page?.transform = CGAffineTransform(translationX: t.x * 0.3, y: -h * 0.8).scaledBy(x: 0.85, y: 0.85)
                    page?.alpha = 0
                } completion: { _ in
                    // Moves on to the next shot; then this page is put back for when it's shown again.
                    self.onFlickUp?()
                    page?.transform = .identity
                    page?.alpha = 1
                    self.state.dragging = false
                }
            } else {
                UIView.animate(withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0,
                               options: [.allowUserInteraction]) {
                    page?.transform = .identity
                }
                state.dragging = false
            }
        case .changed:
            let p = ViewerMath.dismissProgress(translationY: t.y, height: h)
            let s = 1 - 0.25 * p
            page?.transform = CGAffineTransform(translationX: t.x, y: max(t.y, -20)).scaledBy(x: s, y: s)
            backdrop.alpha = 1 - p
        case .ended, .cancelled, .failed:
            let v = g.velocity(in: view)
            if g.state == .ended && ViewerMath.shouldDismiss(translationY: t.y, velocityY: v.y, height: h) {
                collectionView.isUserInteractionEnabled = false
                UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseIn]) {
                    page?.transform = CGAffineTransform(translationX: t.x, y: h).scaledBy(x: 0.75, y: 0.75)
                    self.backdrop.alpha = 0
                } completion: { _ in
                    self.onClose()
                }
            } else {
                UIView.animate(withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0,
                               options: [.allowUserInteraction]) {
                    page?.transform = .identity
                    self.backdrop.alpha = 1
                }
                state.dragging = false
            }
        default:
            break
        }
    }
}

/// One page: a zoomable photo, inset by half the gap on each side.
final class PhotoPageCell: UICollectionViewCell {
    static let reuseID = "page"
    let zoom = ZoomImageView()
    var page = -1
    var gap: CGFloat = 0 { didSet { setNeedsLayout() } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.addSubview(zoom)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let t = zoom.transform
        zoom.transform = .identity
        zoom.frame = contentView.bounds.insetBy(dx: gap / 2, dy: 0)
        zoom.transform = t
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        zoom.transform = .identity
        zoom.show(nil, resetZoom: true)
        page = -1
    }
}

/// A photo that pinches, double-taps and pans like Photos.
final class ZoomImageView: UIScrollView, UIScrollViewDelegate {
    let imageView = UIImageView()
    var onSingleTap: (() -> Void)?
    private var imageSize: CGSize = .zero
    private var laidOutSize: CGSize = .zero

    var isZoomedIn: Bool { zoomScale > minimumZoomScale + 0.01 }

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        decelerationRate = .fast
        bouncesZoom = true
        minimumZoomScale = 1
        maximumZoomScale = 4
        imageView.contentMode = .scaleAspectFit
        imageView.clipsToBounds = true
        addSubview(imageView)

        let double = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
        double.numberOfTapsRequired = 2
        addGestureRecognizer(double)
        let single = UITapGestureRecognizer(target: self, action: #selector(singleTapped))
        single.require(toFail: double)
        addGestureRecognizer(single)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Shows `image`. A sharper copy of the same picture keeps the current zoom and position.
    func show(_ image: UIImage?, resetZoom: Bool) {
        let newSize = image?.size ?? .zero
        let sameShape = imageSize.width > 0 && imageSize.height > 0 && newSize.width > 0 && newSize.height > 0
            && abs(newSize.width / newSize.height - imageSize.width / imageSize.height) < 0.01
        imageView.image = image
        imageSize = newSize
        if resetZoom || !sameShape {
            fitImage()
        } else {
            updateMaxZoom()
        }
    }

    func resetZoom() {
        if isZoomedIn { setZoomScale(minimumZoomScale, animated: false) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size != laidOutSize {
            laidOutSize = bounds.size
            fitImage()
        }
    }

    private func fitImage() {
        zoomScale = 1
        let fitted = ViewerMath.fittedSize(image: imageSize, in: bounds.size)
        imageView.frame = CGRect(origin: .zero, size: fitted)
        contentSize = fitted
        updateMaxZoom()
        center()
    }

    private func updateMaxZoom() {
        let scale = imageView.image?.scale ?? 1
        let px = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        maximumZoomScale = ViewerMath.maxZoom(imagePixels: px, fitted: imageView.bounds.size,
                                              screenScale: traitCollection.displayScale)
    }

    private func center() {
        let inset = ViewerMath.centeringInset(content: contentSize, bounds: bounds.size)
        contentInset = UIEdgeInsets(top: inset.top, left: inset.left, bottom: inset.top, right: inset.left)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) { center() }

    @objc private func doubleTapped(_ g: UITapGestureRecognizer) {
        if isZoomedIn {
            setZoomScale(minimumZoomScale, animated: true)
            return
        }
        let scale = min(maximumZoomScale, ViewerMath.doubleTapZoom)
        let rect = ViewerMath.zoomRect(around: g.location(in: imageView), scale: scale,
                                       bounds: bounds.size, content: imageView.bounds.size)
        zoom(to: rect, animated: true)
    }

    @objc private func singleTapped() { onSingleTap?() }
}
