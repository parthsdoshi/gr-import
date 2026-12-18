import XCTest
@testable import GRKit

final class LookRecipeTests: XCTestCase {
    func testStandardAtDefaultsChangesNothing() {
        XCTAssertTrue(LookRecipe(ImageControlLook(name: "x", base: .standard)).isIdentity)
    }

    func testMonochromeBases() {
        for base in [BaseImage.monotone, .hiContrastBW, .monoStandard, .monoGrainy, .solarized] {
            let r = LookRecipe(ImageControlLook(name: "x", base: base))
            XCTAssertTrue(r.monochrome, "\(base)")
            XCTAssertEqual(r.saturation, 0)
        }
        XCTAssertFalse(LookRecipe(ImageControlLook(name: "x", base: .positiveFilm)).monochrome)
    }

    func testSlidersMoveTheRightWay() {
        var look = ImageControlLook(name: "x", base: .standard)
        look.values[.contrast] = 4
        look.values[.saturation] = -4
        look.values[.key] = 2
        look.values[.shading] = 3
        let r = LookRecipe(look)
        XCTAssertLessThan(r.curve[1], 0.25)
        XCTAssertGreaterThan(r.curve[3], 0.75)
        XCTAssertLessThan(r.saturation, 1)
        XCTAssertGreaterThan(r.exposureEV, 0)
        XCTAssertGreaterThan(r.vignette, 0)
    }

    func testCurvesAlwaysRiseExceptSolarized() {
        for base in BaseImage.allCases where base != .solarized {
            for c in [-4, 4] {
                var look = ImageControlLook(name: "x", base: base)
                for p in [ImageControlParam.contrast, .contrastHigh, .contrastLow] where base.parameters.contains(p) {
                    look.values[p] = c
                }
                let y = LookRecipe(look).curve
                XCTAssertEqual(y.count, 5)
                for i in 1..<y.count { XCTAssertGreaterThan(y[i], y[i - 1], "\(base) \(c)") }
                XCTAssertTrue(y.allSatisfy { (0...1).contains($0) })
            }
        }
    }

    func testToningAndFilter() {
        var look = ImageControlLook(name: "x", base: .monotone)
        look.values[.toningMonotone] = 1
        look.values[.filterEffect] = 1
        look.filterMix = (100, 0, 0)
        let r = LookRecipe(look)
        XCTAssertEqual(r.tint, LookRecipe.sepia)
        XCTAssertGreaterThan(r.tintAmount, 0)
        XCTAssertEqual(r.mix, [1, 0, 0])
        // Filter on but no mix set: the usual luminance.
        var plain = ImageControlLook(name: "x", base: .monotone)
        plain.values[.filterEffect] = 1
        XCTAssertEqual(LookRecipe(plain).mix, LookRecipe().mix)
    }

    func testGrain() {
        var look = ImageControlLook(name: "x", base: .positiveFilm)
        XCTAssertEqual(LookRecipe(look).grain, 0)
        look.values[.grain] = 1
        look.values[.grainStrength] = 2
        look.values[.grainSize] = 2
        let r = LookRecipe(look)
        XCTAssertGreaterThan(r.grain, 0.1)
        XCTAssertGreaterThan(r.grainSize, 2)
    }

    func testColourCasts() {
        XCTAssertGreaterThan(LookRecipe(ImageControlLook(name: "x", base: .cinemaYellow)).warmth, 0)
        XCTAssertLessThan(LookRecipe(ImageControlLook(name: "x", base: .cinemaGreen)).greenMagenta, 0)
        XCTAssertGreaterThan(LookRecipe(ImageControlLook(name: "x", base: .retro)).curve[0], 0, "retro lifts the blacks")
    }
}
