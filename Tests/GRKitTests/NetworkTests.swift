import XCTest
@testable import GRKit

/// Against the Perl mock camera (mock-camera/mock_camera.pl).
final class CameraClientTests: XCTestCase {
    func testListsBothStoragesOnGRIV() async throws {
        let cam = try MockCamera(model: "gr4", photos: 6)
        let client = CameraClient(baseURL: cam.baseURL)
        let ok = await client.ping()
        XCTAssertTrue(ok)
        let props = try await client.props()
        XCTAssertEqual(props.model, "RICOH GR IV")
        XCTAssertEqual(props.storageSlots, [.internalMemory, .sd])
        let files = try await client.listAllFiles(props: props)
        // 6 shots × (JPG+DNG) + 1 MOV
        XCTAssertEqual(files.count, 13)
        XCTAssertEqual(Set(files.compactMap(\.storage)), [.internalMemory, .sd])
        XCTAssertEqual(Shot.group(files).count, 7)
    }

    func testSingleStorageGRIII() async throws {
        let cam = try MockCamera(model: "gr3", photos: 3)
        let client = CameraClient(baseURL: cam.baseURL)
        let files = try await client.listAllFiles()
        XCTAssertEqual(files.count, 7)
        XCTAssertTrue(files.allSatisfy { $0.storage == nil })
    }

    func testStorageParamFallback() async throws {
        let cam = try MockCamera(model: "gr4", photos: 2)
        try cam.configure(["storage_param": "storageId"])
        let client = CameraClient(baseURL: cam.baseURL)
        let files = try await client.listFiles(storage: .internalMemory)
        XCTAssertEqual(files.map(\.name), ["R0000102.JPG", "R0000102.DNG"])
        XCTAssertEqual(client.storageParam, "storageId", "remembers the spelling that worked")
        XCTAssertTrue(client.fileURL(files[0]).absoluteString.hasSuffix("?storageId=in"))
    }

    func testInfoAndPreview() async throws {
        let cam = try MockCamera(model: "gr4", photos: 2)
        let client = CameraClient(baseURL: cam.baseURL)
        let f = CameraFile(storage: .sd, dir: "101RICOH", name: "R0000101.JPG")
        let info = try await client.info(f)
        XCTAssertEqual(info.exposureCompensation, 2.0)
        XCTAssertEqual(info.size, 200_000)
        let thumb = try await client.preview(f, size: .thumb)
        XCTAssertEqual(thumb.count, 4000)
        XCTAssertEqual(Array(thumb.prefix(3)), [0xFF, 0xD8, 0xFF])
    }

    func testSetImageControl() async throws {
        let cam = try MockCamera()
        let client = CameraClient(baseURL: cam.baseURL)
        try await client.setImageControl("col_positiveFilm")
        XCTAssertEqual(try cam.effect(), "col_positiveFilm")
        do {
            try await client.setImageControl("nope")
            XCTFail("expected error")
        } catch let e as CameraError {
            if case .camera(let code, _) = e { XCTAssertEqual(code, 400) }
            else if case .http(let s, _) = e { XCTAssertEqual(s, 400) }
            else { XCTFail("\(e)") }
        }
    }

    func testDeleteUnsupportedAndSupported() async throws {
        let cam = try MockCamera(photos: 2)
        let client = CameraClient(baseURL: cam.baseURL)
        let f = CameraFile(storage: .sd, dir: "101RICOH", name: "R0000101.DNG")
        do {
            try await client.delete(f)
            XCTFail("expected deleteUnsupported")
        } catch let e as CameraError {
            XCTAssertEqual(e, .deleteUnsupported)
        }
        try cam.configure(["delete": 1])
        try await client.delete(f)
        let files = try await client.listFiles(storage: .sd)
        XCTAssertFalse(files.contains(f))
    }

    func testUnreachable() async throws {
        let client = CameraClient(baseURL: URL(string: "http://127.0.0.1:9/v1")!)
        let ok = await client.ping()
        XCTAssertFalse(ok)
        do { _ = try await client.props(); XCTFail() } catch let e as CameraError {
            XCTAssertTrue(e.isConnectivity)
        }
    }
}

final class DownloaderTests: XCTestCase {
    let file = CameraFile(storage: .sd, dir: "101RICOH", name: "R0000101.DNG")

    func testFullDownload() async throws {
        let cam = try MockCamera(photos: 1)
        let client = CameraClient(baseURL: cam.baseURL)
        let part = tempDir("dl").appendingPathComponent("x.part")
        let size = try await ResumableDownloader().download(client.fileURL(file), to: part)
        XCTAssertEqual(size, 600_000)
        XCTAssertEqual(try Data(contentsOf: part), expectedBytes(dir: "101RICOH", name: "R0000101.DNG", size: 600_000))
    }

    /// Real GR cameras ignore Range: a dropped file restarts from zero and still ends up intact.
    func testDropWithoutRangeRestarts() async throws {
        let cam = try MockCamera(photos: 1)
        try cam.configure(["drop_after": 100_000, "drop_count": 1, "range": 0])
        let client = CameraClient(baseURL: cam.baseURL)
        let part = tempDir("dl").appendingPathComponent("x.part")
        let d = ResumableDownloader()
        do {
            _ = try await d.download(client.fileURL(file), to: part)
            XCTFail("expected a drop")
        } catch let e as CameraError {
            XCTAssertTrue(e.isConnectivity, "\(e)")
        }
        // Whether any bytes reached the part file before the cut depends on timing (URLSession may
        // report the drop before delivering the buffered data), so it isn't asserted: without Range
        // the next download starts from zero either way.
        let size = try await d.download(client.fileURL(file), to: part)
        XCTAssertEqual(size, 600_000)
        XCTAssertEqual(try Data(contentsOf: part), expectedBytes(dir: "101RICOH", name: "R0000101.DNG", size: 600_000))
    }

    /// If a firmware ever honours Range, we resume instead of restarting.
    func testDropWithRangeResumes() async throws {
        let cam = try MockCamera(photos: 1)
        try cam.configure(["range": 1])
        let client = CameraClient(baseURL: cam.baseURL)
        let part = tempDir("dl").appendingPathComponent("x.part")
        let d = ResumableDownloader()
        // Seed the part file as a dropped download would leave it. (Letting the mock cut the
        // connection was flaky on macOS: URLSession sometimes drops the bytes it had buffered.)
        let full = expectedBytes(dir: "101RICOH", name: "R0000101.DNG", size: 600_000)
        try full.prefix(250_000).write(to: part)
        let kept = ResumableDownloader.fileSize(part)
        XCTAssertEqual(kept, 250_000)
        var firstReport: Int64?
        let size = try await d.download(client.fileURL(file), to: part) { bytes, _ in
            if firstReport == nil { firstReport = bytes }
        }
        XCTAssertEqual(size, 600_000)
        XCTAssertGreaterThanOrEqual(firstReport ?? 0, kept, "progress continued from the kept bytes")
        XCTAssertEqual(try Data(contentsOf: part), expectedBytes(dir: "101RICOH", name: "R0000101.DNG", size: 600_000))
    }
}

final class EngineTests: XCTestCase {
    struct Rig {
        let cam: MockCamera
        let client: CameraClient
        let journal: JournalStore
        let sink: FolderSink
        let shots: [Shot]
    }

    func rig(photos: Int = 4, journalDir: URL? = nil, rules: ImportRules = ImportRules(),
             exposureAll: ExposureVerdict = .ok, cam existing: MockCamera? = nil) async throws -> Rig {
        let cam = try existing ?? MockCamera(photos: photos)
        let client = CameraClient(baseURL: cam.baseURL)
        let journal = try JournalStore(directory: journalDir ?? tempDir("engine"))
        let props = try await client.props()
        try journal.switchCamera(to: props.serialNo ?? "x")
        let files = try await client.listAllFiles(props: props)
        let shots = Shot.group(files)
        // Exposure from EXIF compensation only (no thumbnails decoded on Linux).
        var exposure: [String: ExposureReport] = [:]
        for s in shots where s.jpeg != nil {
            let info = try await client.info(s.jpeg!)
            exposure[s.id] = ExposureAnalyzer.analyze(histogram: nil, info: info, thresholds: rules.thresholds)
        }
        let snap = journal.snapshot
        let plan = ImportPlanner.plan(shots: shots, selection: snap.selection, rules: rules,
                                      exposure: exposure, imported: snap.imported)
        try journal.update { $0.exposure = exposure; if rules.deleteAfterImport { $0.pendingDeletes = plan.deletions } }
        try journal.enqueue(plan)
        return Rig(cam: cam, client: client, journal: journal, sink: try FolderSink(), shots: shots)
    }

    func testImportsWithRulesAndPairsRAW() async throws {
        let r = try await rig(photos: 4)
        // Mock xv by shot: R101 +2.0, R102 -2.0 (under), R103 +0.3, R104 -0.7.
        // Plus compensation alone doesn't bring the RAW (no histogram here, so no clipping seen).
        let names = r.journal.snapshot.queue.map(\.planned.file.name)
        XCTAssertEqual(Set(names), ["R0000101.JPG", "R0000102.JPG", "R0000102.DNG",
                                    "R0000103.JPG", "R0000104.JPG"])
        let engine = ImportEngine(journal: r.journal, source: WiFiCameraSource(client: r.client),
                                  link: PingLink(client: r.client, timeout: 5), sink: r.sink)
        let summary = await engine.run(parallel: 2)
        XCTAssertEqual(summary.saved, 5)
        XCTAssertEqual(summary.remaining, 0)
        XCTAssertEqual(r.sink.saves.count, 4, "one Photos asset per shot")
        let pair = r.sink.saves.first { $0.shotID.hasSuffix("R0000102") }
        XCTAssertNotNil(pair?.jpeg)
        XCTAssertNotNil(pair?.raw, "JPEG + DNG saved together")
        XCTAssertEqual(r.journal.snapshot.imported.count, 5)
        let stats = try r.cam.stats()
        XCTAssertLessThanOrEqual(stats["max_active"] as? Int ?? 99, 2, "never more parallel downloads than asked")
        // Nothing left behind locally.
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: r.journal.completedDirectory.path)
        XCTAssertEqual(leftovers, [])
    }

    func testSecondRunSkipsImported() async throws {
        let dir = tempDir("engine")
        let r = try await rig(photos: 2, journalDir: dir)
        let engine = ImportEngine(journal: r.journal, source: WiFiCameraSource(client: r.client), link: nil, sink: r.sink)
        await engine.run()
        try r.journal.clearFinished()
        let r2 = try await rig(journalDir: dir, cam: r.cam)
        XCTAssertTrue(r2.journal.snapshot.queue.isEmpty, "everything was imported already")
    }

    func testCameraSleepsMidImportAndResumes() async throws {
        var rules = ImportRules()
        rules.rawPolicy = .all
        let cam = try MockCamera(photos: 3)
        try cam.configure(["rate": 2_000_000])  // ~2 MB/s so the sleep lands mid-transfer
        let r = try await rig(rules: rules, cam: cam)
        let events = EventLog()
        let engine = ImportEngine(journal: r.journal, source: WiFiCameraSource(client: r.client,
                                      downloader: ResumableDownloader(idleTimeout: 2)),
                                  link: PingLink(client: r.client, timeout: 20, interval: 0.5),
                                  sink: r.sink, onEvent: { events.add($0) })
        let run = Task { await engine.run(parallel: 2) }
        try await Task.sleep(nanoseconds: 300_000_000)
        try cam.sleep(seconds: 3)   // camera "turns off" for 3 s
        let summary = await run.value
        XCTAssertEqual(summary.saved, 6, "\(summary): 3 JPG + 3 DNG")
        XCTAssertTrue(events.sawConnectionLost)
        XCTAssertTrue(events.sawReconnected)
        XCTAssertEqual(r.sink.saves.count, 3)
    }

    func testCrashMidImportThenRelaunch() async throws {
        let dir = tempDir("engine")
        var rules = ImportRules()
        rules.rawPolicy = .all
        let cam = try MockCamera(photos: 4)
        try cam.configure(["rate": 3_000_000])
        let r = try await rig(journalDir: dir, rules: rules, cam: cam)
        let engine = ImportEngine(journal: r.journal, source: WiFiCameraSource(client: r.client), link: nil, sink: r.sink)
        let run = Task { await engine.run(parallel: 2) }
        try await Task.sleep(nanoseconds: 400_000_000)
        run.cancel()                  // the app is killed mid-transfer
        _ = await run.value
        let firstSaves = r.sink.saves.count
        XCTAssertLessThan(firstSaves, 4, "the 'crash' hit before the end")

        // Relaunch: a new journal instance from disk, new engine, same sink.
        try cam.configure(["rate": 0])
        let journal2 = try JournalStore(directory: dir)
        XCTAssertTrue(journal2.snapshot.hasUnfinishedWork)
        let engine2 = ImportEngine(journal: journal2, source: WiFiCameraSource(client: r.client), link: nil, sink: r.sink)
        let summary = await engine2.run(parallel: 2)
        XCTAssertEqual(summary.saved, 8, "\(summary): 4 JPG + 4 DNG")
        XCTAssertEqual(Set(r.sink.savedShotIDs).count, r.sink.saves.count, "no shot saved twice")
    }

    /// Pausing (cancelling `run`) while the link is reconnecting must end the run promptly, not
    /// wait for the link (a BLE wake + Wi-Fi join in the app) to give up on its own.
    func testPauseDuringReconnectEndsPromptly() async throws {
        let journal = try JournalStore(directory: tempDir("engine"))
        let file = CameraFile(storage: .sd, dir: "100RICOH", name: "R0000001.JPG")
        try journal.enqueue(ImportPlan(files: [PlannedFile(file: file, shotID: "sd/100RICOH/R0000001", reason: .jpeg)]))
        let client = CameraClient(baseURL: URL(string: "http://127.0.0.1:9/v1")!)  // nothing listens
        let link = SlowLink()
        let events = EventLog()
        let engine = ImportEngine(journal: journal, source: WiFiCameraSource(client: client), link: link,
                                  sink: try FolderSink(), onEvent: { events.add($0) })
        let run = Task { await engine.run(parallel: 2) }
        var waited = 0
        while !link.started && waited < 100 {
            try await Task.sleep(nanoseconds: 50_000_000)
            waited += 1
        }
        XCTAssertTrue(link.started, "the engine asked the link to reconnect")
        let paused = Date()
        run.cancel()
        let summary = await run.value
        XCTAssertLessThan(Date().timeIntervalSince(paused), 5, "pause waited for the reconnect to time out")
        XCTAssertEqual(summary.remaining, 1, "the file stays queued for the next run")
        XCTAssertTrue(journal.snapshot.hasResumableWork())
    }

    func testDeleteAfterImportOnlyDeletesSavedFiles() async throws {
        var rules = ImportRules()
        rules.deleteAfterImport = true
        let cam = try MockCamera(photos: 3)
        try cam.configure(["delete": 1])
        let r = try await rig(rules: rules, cam: cam)
        r.sink.failNext = 100   // Photos refuses everything
        let engine = ImportEngine(journal: r.journal, source: WiFiCameraSource(client: r.client), link: nil, sink: r.sink)
        await engine.run()
        XCTAssertEqual((try cam.stats()["deleted"] as? [Any])?.count, 0, "nothing deleted when nothing was saved")

        r.sink.failNext = 0
        try r.journal.enqueue(ImportPlan(files: r.journal.snapshot.queue.map(\.planned)))
        try r.journal.update { s in for i in s.queue.indices { s.queue[i].state = .pending; s.queue[i].attempts = 0 } }
        let engine2 = ImportEngine(journal: r.journal, source: WiFiCameraSource(client: r.client), link: nil, sink: r.sink)
        let s = await engine2.run()
        let deleted = (try cam.stats()["deleted"] as? [String]) ?? []
        XCTAssertEqual(s.deleted, s.saved)
        XCTAssertFalse(deleted.contains { $0.hasSuffix("R0000103.DNG") }, "skipped RAW stays on the card")
        XCTAssertTrue(r.journal.snapshot.pendingDeletes.allSatisfy { $0.kind == .raw })
    }

    func testDeleteUnsupportedIsReported() async throws {
        var rules = ImportRules()
        rules.deleteAfterImport = true
        let r = try await rig(photos: 1, rules: rules)
        let events = EventLog()
        let engine = ImportEngine(journal: r.journal, source: WiFiCameraSource(client: r.client), link: nil,
                                  sink: r.sink, onEvent: { events.add($0) })
        let s = await engine.run()
        XCTAssertGreaterThan(s.saved, 0)
        XCTAssertEqual(s.deleted, 0)
        XCTAssertTrue(events.sawDeleteUnsupported)
        XCTAssertFalse(r.journal.snapshot.pendingDeletes.isEmpty, "kept for a later USB delete")
    }
}

/// A link that takes 60 s to give up unless its task is cancelled.
final class SlowLink: CameraLink, @unchecked Sendable {
    private let lock = NSLock()
    private var _started = false
    var started: Bool { lock.lock(); defer { lock.unlock() }; return _started }

    func reconnect() async -> Bool {
        lock.lock(); _started = true; lock.unlock()
        try? await Task.sleep(nanoseconds: 60_000_000_000)
        return false
    }
}

final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [EngineEvent] = []
    func add(_ e: EngineEvent) { lock.lock(); events.append(e); lock.unlock() }
    private func any(_ f: (EngineEvent) -> Bool) -> Bool { lock.lock(); defer { lock.unlock() }; return events.contains(where: f) }
    var sawConnectionLost: Bool { any { if case .connectionLost = $0 { return true }; return false } }
    var sawReconnected: Bool { any { if case .reconnected = $0 { return true }; return false } }
    var sawDeleteUnsupported: Bool { any { if case .deleteUnsupported = $0 { return true }; return false } }
}
