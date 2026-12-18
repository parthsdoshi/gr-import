import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import GRKit
import ImageIO

/// Develops a GR's DNG with Core Image's RAW pipeline (`CIRAWFilter`) and a recipe of slider values.
///
/// One develop at a time (an actor): a full-size develop of the GR IV's 26 MP sensor takes a few
/// hundred MB while it renders.
actor RawDeveloper {
    static let shared = RawDeveloper()

    enum DevelopError: LocalizedError {
        case unreadable, renderFailed
        var errorDescription: String? {
            switch self {
            case .unreadable: return "Couldn't read the DNG."
            case .renderFailed: return "Couldn't develop the DNG."
            }
        }
    }

    private let context = CIContext(options: [
        .workingFormat: CIFormat.RGBAh,   // half floats: keeps the headroom the RAW recovers
        .cacheIntermediates: false,       // previews of a moving slider shouldn't pile up
    ])
    private let outputSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()

    /// A preview with `recipe` applied, at most `maxPixel` on the long side. `draft` trades quality
    /// for speed while a slider moves.
    func preview(_ url: URL, _ recipe: FixRecipe, maxPixel: CGFloat, draft: Bool = false) throws -> CGImage {
        let img = try image(url, recipe, maxPixel: maxPixel, draft: draft)
        guard let cg = context.createCGImage(img, from: img.extent, format: .RGBA8, colorSpace: outputSpace) else {
            throw DevelopError.renderFailed
        }
        return cg
    }

    /// The full-size fix, encoded for Photos.
    func render(_ url: URL, _ recipe: FixRecipe, format: FixOutput.Format) throws -> Data {
        let img = try image(url, recipe, maxPixel: nil, draft: false)
        let quality = [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.9]
        let data: Data?
        switch format {
        case .heic:
            data = context.heifRepresentation(of: img, format: .RGBA8, colorSpace: outputSpace, options: quality)
        case .jpeg:
            data = context.jpegRepresentation(of: img, colorSpace: outputSpace, options: quality)
        }
        guard let data else { throw DevelopError.renderFailed }
        return data
    }

    /// The developed image. `maxPixel` scales it down inside the RAW decoder (fast); nil is full size.
    private func image(_ url: URL, _ recipe: FixRecipe, maxPixel: CGFloat?, draft: Bool) throws -> CIImage {
        let raw = try rawFilter(url, recipe, maxPixel: maxPixel, draft: draft)
        guard var img = raw.outputImage else { throw DevelopError.unreadable }
        let extent = img.extent

        if recipe.auto {
            // Core Image's auto-enhance (tone curve, vibrance, face balance), measured on a small
            // develop so it costs the same at any size, then applied to this one.
            let probe: CIImage
            if max(extent.width, extent.height) > 700, let small = try? rawFilter(url, recipe, maxPixel: 600, draft: true).outputImage {
                probe = small
            } else {
                probe = img
            }
            let filters = probe.autoAdjustmentFilters(options: [.redEye: false, .crop: false])
            for f in filters where f.name != "CIHighlightShadowAdjust" {
                // Highlights and shadows are the sliders' job, below.
                f.setValue(img, forKey: kCIInputImageKey)
                if let out = f.outputImage { img = out }
            }
        }

        if recipe.highlights > 0.001 || recipe.shadows > 0.001 {
            let hs = CIFilter.highlightShadowAdjust()
            hs.inputImage = img
            hs.highlightAmount = Float(1 - 0.75 * recipe.highlights)   // 1 = unchanged, lower recovers
            hs.shadowAmount = Float(0.9 * recipe.shadows)               // 0 = unchanged, higher lifts
            hs.radius = Float(max(extent.width, extent.height) / 200)    // scale with the image
            if let out = hs.outputImage { img = out }
        }
        return img.cropped(to: extent)
    }

    private func rawFilter(_ url: URL, _ recipe: FixRecipe, maxPixel: CGFloat?, draft: Bool) throws -> CIRAWFilter {
        guard let raw = CIRAWFilter(imageURL: url) else { throw DevelopError.unreadable }
        let size = raw.nativeSize
        if let maxPixel, size.width > 0, size.height > 0 {
            raw.scaleFactor = Float(min(1, maxPixel / max(size.width, size.height)))
        }
        raw.isDraftModeEnabled = draft
        raw.exposure = Float(recipe.exposure)
        // White balance relative to the camera's: the filter starts out at the as-shot values.
        if abs(recipe.warmth) > 0.001 {
            raw.neutralTemperature = min(12000, max(2000, raw.neutralTemperature + Float(recipe.warmth * 1500)))
        }
        if abs(recipe.tint) > 0.001 {
            raw.neutralTint = min(150, max(-150, raw.neutralTint + Float(recipe.tint * 50)))
        }
        // Noise reduction on top of the camera profile's own: 0 keeps the default.
        if recipe.noise > 0.001 {
            if raw.isLuminanceNoiseReductionSupported {
                let d = raw.luminanceNoiseReductionAmount
                raw.luminanceNoiseReductionAmount = d + (1 - d) * Float(recipe.noise)
            }
            if raw.isColorNoiseReductionSupported {
                let d = raw.colorNoiseReductionAmount
                raw.colorNoiseReductionAmount = d + (1 - d) * Float(recipe.noise)
            }
        }
        return raw
    }
}
