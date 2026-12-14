import XCTest
@testable import GRKit

final class ImageControlTests: XCTestCase {
    /// GR WORLD's fallback look (image-control.md §1): Standard, nine parameters all 0, 56 bytes.
    let grWorldDefault: Data = {
        var b: [UInt8] = [0x01, 0x00, 0x00, 0x09]
        for id: UInt8 in [0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x13, 0x14] { b += [id, 0] }
        return Data(b + [UInt8](repeating: 0, count: 56 - b.count))
    }()

    func testEncodesStandardExactlyLikeGRWorld() throws {
        let look = ImageControlLook(name: "Std", base: .standard)
        XCTAssertEqual(try look.encode(), grWorldDefault)
    }

    func testRoundTripKeepsValuesAndReservedByte() throws {
        var bytes = [UInt8](grWorldDefault)
        bytes[1] = 0x07                  // unknown byte from the camera
        bytes[5] = UInt8(bitPattern: -2) // saturation −2
        bytes[11] = 3                    // contrast +3
        let look = try ImageControlLook.decode(Data(bytes), name: "Mine")
        XCTAssertEqual(look.base, .standard)
        XCTAssertEqual(look.value(.saturation), -2)
        XCTAssertEqual(look.value(.contrast), 3)
        XCTAssertEqual(look.reserved, 7)
        XCTAssertEqual(try look.encode(), Data(bytes))
    }

    func testEveryBaseFitsAndIsAscending() throws {
        for base in BaseImage.allCases {
            let ids = base.parameters.map(\.rawValue)
            XCTAssertEqual(ids, ids.sorted(), "\(base) ids must be ascending")
            XCTAssertEqual(Set(ids).count, ids.count, "\(base) has duplicate ids")
            let data = try ImageControlLook(name: "x", base: base).encode()
            XCTAssertEqual(data.count, 56)
            XCTAssertEqual(data[2], base.rawValue)
            XCTAssertEqual(Int(data[3]), ids.count)
            // Everything after the pairs is zero.
            XCTAssertTrue(data.dropFirst(4 + 2 * ids.count).allSatisfy { $0 == 0 })
        }
    }

    func testParameterTablesMatchResearch() {
        XCTAssertEqual(BaseImage.hdrTone.parameters.map(\.rawValue), [0x00, 0x01, 0x0b, 0x18])
        XCTAssertEqual(BaseImage.solarized.parameters.map(\.rawValue), [0x02, 0x06, 0x07, 0x14, 0x15, 0x16, 0x17, 0x23])
        XCTAssertEqual(BaseImage.monotone.parameters.count, 18)
        XCTAssertFalse(BaseImage.softMonotone.parameters.contains(.clarity))
        XCTAssertFalse(BaseImage.hardMonotone.parameters.contains(.filterEffect))
        XCTAssertTrue(BaseImage.cinemaGreen.parameters.contains(.toningCinema))
    }

    func testRejectsOutOfRangeValues() {
        var look = ImageControlLook(name: "x", base: .standard)
        look.values[.contrast] = 5
        XCTAssertThrowsError(try look.encode()) { e in
            XCTAssertEqual(e as? ImageControlError, .valueOutOfRange(.contrast, 5))
        }
        var sol = ImageControlLook(name: "x", base: .solarized)
        sol.values[.solarizationType] = 0
        XCTAssertThrowsError(try sol.encode())
    }

    func testFilterMixSplitsIntoSignedBytes() throws {
        var look = ImageControlLook(name: "x", base: .monotone)
        look.values[.filterEffect] = 1
        look.filterMix = (r: 120, g: -10, b: -10)
        XCTAssertEqual(look.filterMix.r, 120)
        XCTAssertEqual(look.filterMix.g, -10)
        XCTAssertEqual(look.filterMix.b, -10)
        let back = try ImageControlLook.decode(look.encode())
        XCTAssertEqual(back.filterMix.r, 120)
        XCTAssertEqual(back.filterMix.g, -10)
        look.filterMix = (r: 500, g: 0, b: 0)
        XCTAssertEqual(look.filterMix.r, 200, "clamped to the camera's ±200")
        XCTAssertFalse(look.editableParameters.contains(.filterRHi))
    }

    func testSwitchBaseKeepsSharedValues() {
        var look = ImageControlLook(name: "x", base: .positiveFilm)
        look.values[.contrast] = 2
        look.values[.saturation] = 3
        look.switchBase(to: .hardMonotone)
        XCTAssertEqual(look.value(.contrast), 2)
        XCTAssertNil(look.values[.saturation], "Hard Monotone has no saturation")
        XCTAssertEqual(look.value(.grainSize), 1)
    }

    func testGrainSubparamsHiddenWhenOff() {
        var look = ImageControlLook(name: "x", base: .negativeFilm)
        XCTAssertFalse(look.editableParameters.contains(.grainSize))
        look.values[.grain] = 1
        XCTAssertTrue(look.editableParameters.contains(.grainSize))
    }

    func testRejectsBadBlobs() {
        XCTAssertThrowsError(try ImageControlLook.decode(Data([1, 0])))
        XCTAssertThrowsError(try ImageControlLook.decode(Data([9, 0, 0, 0])))
        XCTAssertThrowsError(try ImageControlLook.decode(Data([1, 0, 0x0a, 0])))  // 0x0a = a Custom slot, not a base
    }

    func testNames() throws {
        XCTAssertTrue(ImageControlLook.isValidName("Tokyo Night Mono"))
        XCTAssertFalse(ImageControlLook.isValidName(""))
        XCTAssertFalse(ImageControlLook.isValidName(String(repeating: "a", count: 33)))
        XCTAssertFalse(ImageControlLook.isValidName("Café"))
        XCTAssertEqual(ImageControlLook.decodeName(Data("Kodak\0\0\0".utf8)), "Kodak")
        XCTAssertThrowsError(try ImageControlLook(name: "Café", base: .standard).encodedName())
    }

    func testFormatting() {
        XCTAssertEqual(ImageControlParam.contrast.format(3), "+3")
        XCTAssertEqual(ImageControlParam.contrast.format(-2), "-2")
        XCTAssertEqual(ImageControlParam.toningMonotone.format(1), "Sepia")
        XCTAssertEqual(ImageControlParam.solarizationType.format(1), "Type 1")
        let s = ImageControlLook(name: "x", base: .positiveFilm, values: [.saturation: 1, .key: -1]).summary
        XCTAssertEqual(s, "Positive Film · Sat +1 · Key -1")
    }

    func testBodies() {
        XCTAssertEqual(BaseImage.available(forModel: "RICOH GR IV Monochrome").first, .monoStandard)
        XCTAssertEqual(BaseImage.available(forModel: "RICOH GR IV HDF").count, 14)
    }
}

final class CardStatusTests: XCTestCase {
    func shots() -> [Shot] {
        Shot.group([
            CameraFile(storage: .sd, dir: "100RICOH", name: "R1.JPG"),
            CameraFile(storage: .sd, dir: "100RICOH", name: "R1.DNG"),
            CameraFile(storage: .sd, dir: "100RICOH", name: "R2.JPG"),
            CameraFile(storage: .internalMemory, dir: "100RICOH", name: "R3.JPG"),
        ])
    }

    func testFullyImportedIgnoresSkippedRAWUnlessRequired() {
        let imported: Set<String> = ["sd1/100RICOH/R1.JPG", "sd1/100RICOH/R2.JPG"]
        let s = CardStatus.compute(shots: shots(), imported: imported, storage: .sd)
        XCTAssertEqual(s.totalShots, 2)
        XCTAssertEqual(s.skippedRAW, 1)
        XCTAssertTrue(s.isFullyImported())
        XCTAssertFalse(s.isFullyImported(requireRAW: true))
    }

    func testNotFullyImportedWithRemainingShots() {
        let s = CardStatus.compute(shots: shots(), imported: ["sd1/100RICOH/R1.JPG"], storage: .sd)
        XCTAssertEqual(s.remainingShots, 1)
        XCTAssertFalse(s.isFullyImported())
        let other = CardStatus.compute(shots: shots(), imported: [], storage: .internalMemory)
        XCTAssertEqual(other.totalShots, 1)
        XCTAssertFalse(CardStatus.compute(shots: [], imported: [], storage: .sd).isFullyImported())
    }
}

final class SelectionTests: XCTestCase {
    func testDeclinedRAWBeatsRulesButNotAPick() {
        let shots = Shot.group([
            CameraFile(storage: .sd, dir: "100RICOH", name: "R1.JPG"),
            CameraFile(storage: .sd, dir: "100RICOH", name: "R1.DNG"),
        ])
        let id = shots[0].id
        var rules = ImportRules()
        rules.rawPolicy = .all
        var sel = Selection(rawDeclined: [id])
        var plan = ImportPlanner.plan(shots: shots, selection: sel, rules: rules, exposure: [:], imported: [])
        XCTAssertEqual(plan.files.map(\.file.name), ["R1.JPG"])
        XCTAssertEqual(plan.skippedRAW.map(\.name), ["R1.DNG"])
        sel.rawMarked = [id]
        plan = ImportPlanner.plan(shots: shots, selection: sel, rules: rules, exposure: [:], imported: [])
        XCTAssertEqual(plan.files.map(\.file.name), ["R1.JPG", "R1.DNG"])
    }

    func testOldJournalWithoutNewFieldsDecodes() throws {
        let s = try JSONDecoder().decode(Selection.self, from: Data(#"{"shots":["a"],"rawMarked":[]}"#.utf8))
        XCTAssertEqual(s.shots, ["a"])
        XCTAssertTrue(s.rawDeclined.isEmpty)
    }
}
