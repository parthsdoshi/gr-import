import CoreImage
import GRKit
import ImageIO
import PhotosUI
import SwiftUI
import UIKit

/// Applies a `LookRecipe` with Core Image. An approximation of the camera's look, not Ricoh's
/// processing: good for comparing looks and seeing what a slider does.
enum LookRenderer {
    private static let context = CIContext(options: [.cacheIntermediates: false])

    /// Renders `source` (already upright) with the recipe. Call it off the main thread.
    static func render(_ source: CIImage, _ r: LookRecipe) -> CGImage? {
        let extent = source.extent
        guard !extent.isEmpty else { return nil }
        var img = source
        if r.exposureEV != 0 {
            img = img.applyingFilter("CIExposureAdjust", parameters: ["inputEV": r.exposureEV])
        }
        if r.monochrome {
            let w = CIVector(x: r.mix[0], y: r.mix[1], z: r.mix[2], w: 0)
            img = img.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": w, "inputGVector": w, "inputBVector": w,
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            ])
        } else {
            if r.saturation != 1 {
                img = img.applyingFilter("CIColorControls", parameters: ["inputSaturation": r.saturation])
            }
            if r.hueDegrees != 0 {
                img = img.applyingFilter("CIHueAdjust", parameters: ["inputAngle": r.hueDegrees * .pi / 180])
            }
        }
        if r.warmth != 0 || r.greenMagenta != 0 {
            // Channel gains: warmer = more red, less blue; magenta = less green.
            let red = 1 + 0.15 * r.warmth + 0.05 * r.greenMagenta
            let green = 1 - 0.12 * r.greenMagenta
            let blue = 1 - 0.15 * r.warmth + 0.05 * r.greenMagenta
            img = img.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: red, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: green, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: blue, w: 0),
            ])
        }
        if let t = r.tint, r.tintAmount > 0 {
            img = img.applyingFilter("CIColorMonochrome", parameters: [
                "inputColor": CIColor(red: t[0], green: t[1], blue: t[2]),
                "inputIntensity": r.tintAmount,
            ])
        }
        if r.curve != LookRecipe.identityCurve {
            let xs: [Double] = [0, 0.25, 0.5, 0.75, 1]
            var params: [String: Any] = [:]
            for i in 0..<5 { params["inputPoint\(i)"] = CIVector(x: xs[i], y: r.curve[i]) }
            img = img.applyingFilter("CIToneCurve", parameters: params)
        }
        if r.clarity != 0 {
            img = img.applyingFilter("CIUnsharpMask", parameters: [
                "inputRadius": max(extent.width, extent.height) * 0.02,
                "inputIntensity": r.clarity,
            ])
        }
        if r.sharpness > 0 {
            img = img.applyingFilter("CISharpenLuminance", parameters: ["inputSharpness": r.sharpness * 2])
        } else if r.sharpness < 0 {
            img = img.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: ["inputRadius": -r.sharpness * 4])
                .cropped(to: extent)
        }
        if r.vignette != 0 {
            img = img.applyingFilter("CIVignette", parameters: ["inputIntensity": r.vignette * 1.5, "inputRadius": 1.6])
        }
        if r.grain > 0, let noise = CIFilter(name: "CIRandomGenerator")?.outputImage {
            // Grey noise around 50%, soft-light blended: 50% grey changes nothing.
            let k = r.grain * 4
            let grey = noise
                .transformed(by: CGAffineTransform(scaleX: r.grainSize, y: r.grainSize))
                .applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: 0, y: k, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: k, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: k, z: 0, w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputBiasVector": CIVector(x: 0.5 - k / 2, y: 0.5 - k / 2, z: 0.5 - k / 2, w: 1),
                ])
                .cropped(to: extent)
            img = grey.applyingFilter("CISoftLightBlendMode", parameters: ["inputBackgroundImage": img])
        }
        return context.createCGImage(img.cropped(to: extent), from: extent)
    }

    /// A preview JPEG (or any image data), at most `maxPixel` on its long edge, turned upright.
    static func source(_ data: Data, orientation info: Int?, maxPixel: CGFloat = 1000) -> CIImage? {
        guard let d = ImageTools.thumbnail(data, maxPixel: maxPixel) else { return nil }
        let o = CGImagePropertyOrientation(rawValue: UInt32(d.pendingOrientation(info: info))) ?? .up
        return CIImage(cgImage: d.image).oriented(o)
    }
}

/// The look applied to one of your photos, labelled as an approximation. Press and hold for the
/// photo as it is. Uses the newest shot on the camera, or a photo you pick.
struct LookPreviewCard: View {
    @EnvironmentObject var model: AppModel
    let look: ImageControlLook

    @State private var source: CIImage?
    @State private var sourceName: String?
    @State private var original: UIImage?
    @State private var rendered: UIImage?
    @State private var showOriginal = false
    @State private var loading = true
    @State private var picked: PhotosPickerItem?
    @State private var sourceVersion = 0

    private var recipe: LookRecipe { LookRecipe(look) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 12).fill(Theme.surface2)
                if let shown = showOriginal ? original : (rendered ?? original) {
                    Image(uiImage: shown)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                } else if loading {
                    ProgressView().tint(Theme.text2)
                } else {
                    Text("Pick a photo to preview this look on.")
                        .font(.system(size: 13)).foregroundStyle(Theme.text2)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 230)
            .overlay(alignment: .topLeading) {
                if source != nil {
                    Text(showOriginal ? "ORIGINAL" : "APPROXIMATE")
                        .font(Theme.mono(10))
                        .foregroundStyle(Theme.text)
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(Capsule().fill(Color.black.opacity(0.55)))
                        .padding(8)
                }
            }
            .contentShape(Rectangle())
            .onLongPressGesture(minimumDuration: 0.1, maximumDistance: 30, perform: {},
                                onPressingChanged: { showOriginal = $0 })
            HStack(alignment: .firstTextBaseline) {
                Text("An approximation: the camera's own processing will look different. Hold the photo to compare.")
                    .font(.system(size: 12)).foregroundStyle(Theme.text2)
                Spacer(minLength: 8)
                PhotosPicker(selection: $picked, matching: .images) {
                    Text(source == nil ? "Pick photo" : "Change").font(.system(size: 13, weight: .semibold))
                }
                .foregroundStyle(Theme.accent)
            }
            if let sourceName {
                Text(sourceName).font(Theme.mono(11)).foregroundStyle(Theme.text3)
            }
        }
        .card()
        .task { await loadNewestShot() }
        .task(id: RenderKey(recipe: recipe, source: sourceVersion)) { await render() }
        .onChange(of: picked) { _, item in
            guard let item else { return }
            Task { await loadPicked(item) }
        }
    }

    private struct RenderKey: Hashable {
        let recipe: LookRecipe
        let source: Int
    }

    private func loadNewestShot() async {
        defer { loading = false }
        guard source == nil else { return }
        // Newest first: the last shot with a JPEG whose preview is cached or reachable.
        for shot in model.shots.reversed().prefix(5) {
            guard let jpeg = shot.jpeg, let data = try? await model.previews.data(for: jpeg, size: .view) else { continue }
            let info = model.infos[shot.id]?.orientation
            if await setSource(data, orientation: info, name: jpeg.name) { return }
        }
    }

    private func loadPicked(_ item: PhotosPickerItem) async {
        guard let data = try? await item.loadTransferable(type: Data.self) else { return }
        _ = await setSource(data, orientation: nil, name: "Your photo")
    }

    private func setSource(_ data: Data, orientation: Int?, name: String) async -> Bool {
        let made: (CIImage, UIImage)? = await Task.detached(priority: .userInitiated) {
            guard let ci = LookRenderer.source(data, orientation: orientation),
                  let cg = CIContext().createCGImage(ci, from: ci.extent) else { return nil }
            return (CIImage(cgImage: cg), UIImage(cgImage: cg))
        }.value
        guard let made else { return false }
        source = made.0
        original = made.1
        rendered = nil
        sourceName = name
        sourceVersion += 1
        return true
    }

    private func render() async {
        guard let source else { return }
        let r = recipe
        if r.isIdentity { rendered = original; return }
        // Debounce slider drags a little.
        try? await Task.sleep(nanoseconds: 60_000_000)
        if Task.isCancelled { return }
        let image: UIImage? = await Task.detached(priority: .userInitiated) {
            LookRenderer.render(source, r).map { UIImage(cgImage: $0) }
        }.value
        if !Task.isCancelled, let image { rendered = image }
    }
}
