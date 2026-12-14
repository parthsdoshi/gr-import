import Foundation

/// Where files come from: the camera's Wi-Fi API, or (in the app) a USB-C
/// connection through ImageCaptureCore.
public protocol CameraSource: AnyObject, Sendable {
    /// Download `file` into `partURL`, resuming from its current size.
    func download(_ file: CameraFile, to partURL: URL,
                  progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws -> Int64
    func delete(_ file: CameraFile) async throws
}

/// Re-establishes the link after the camera sleeps or Wi-Fi drops
/// (BLE wake → join Wi-Fi → ping, in the app).
public protocol CameraLink: AnyObject, Sendable {
    /// Returns true once the camera answers again. Should give up after a while.
    func reconnect() async -> Bool
}

/// The files of one shot, downloaded and ready for the photo library.
public struct ShotFiles: Sendable {
    public var shotID: String
    public var jpeg: URL?
    public var raw: URL?
    public var movie: URL?
}

/// Saves shots into the photo library (PhotoKit in the app, a folder in tests).
public protocol PhotoLibrarySink: AnyObject, Sendable {
    /// Saves the files of one shot as one asset when possible (JPEG + DNG pair)
    /// and returns the local identifier.
    func save(_ shot: ShotFiles) async throws -> String
}

public enum EngineEvent: Sendable {
    case progress(fileID: String, bytes: Int64, total: Int64?)
    case stateChanged(fileID: String, TransferState)
    case connectionLost
    case reconnected
    case finished(saved: Int, failed: Int, deleted: Int)
    case deleteUnsupported
}

/// Runs the queue in the journal: parallel resumable downloads, then save
/// to Photos per shot, then (optionally) delete from the camera.
/// Every step is journaled first, so `run()` can be called again after any
/// interruption and continues where it stopped.
public actor ImportEngine {
    public let journal: JournalStore
    let source: CameraSource
    let link: CameraLink?
    let sink: PhotoLibrarySink
    let onEvent: @Sendable (EngineEvent) -> Void

    public static let defaultMaxAttempts = 4
    public var maxAttempts = ImportEngine.defaultMaxAttempts
    public var maxReconnects = 5
    var reconnecting: Task<Bool, Never>?
    var reconnectFailures = 0
    var inFlight: Set<String> = []
    /// Shots being written to Photos right now (actor re-entrancy guard against double saves).
    var saving: Set<String> = []
    var deleteUnsupported = false

    public init(journal: JournalStore, source: CameraSource, link: CameraLink?,
                sink: PhotoLibrarySink, onEvent: @escaping @Sendable (EngineEvent) -> Void = { _ in }) {
        self.journal = journal
        self.source = source
        self.link = link
        self.sink = sink
        self.onEvent = onEvent
    }

    public struct Summary: Equatable, Sendable {
        public var saved = 0
        public var failed = 0
        public var deleted = 0
        public var remaining = 0
    }

    /// Processes the queue until everything is saved, failed for good, or the
    /// camera can't be reached any more. Safe to call repeatedly.
    @discardableResult
    public func run(parallel: Int = 2) async -> Summary {
        reconnectFailures = 0
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<max(1, parallel) {
                group.addTask { await self.worker() }
            }
        }
        await saveCompletedShots()
        await runDeletes()
        let s = summary()
        onEvent(.finished(saved: s.saved, failed: s.failed, deleted: s.deleted))
        return s
    }

    public func summary() -> Summary {
        var s = Summary()
        for q in journal.snapshot.queue {
            switch q.state {
            case .saved: s.saved += 1
            case .deletedFromCamera: s.saved += 1; s.deleted += 1
            case .failed(_, let a) where a >= maxAttempts: s.failed += 1
            default: s.remaining += 1
            }
        }
        return s
    }

    // MARK: Workers

    func nextItem() -> QueueItem? {
        if reconnectFailures >= maxReconnects { return nil }
        for q in journal.snapshot.queue where !inFlight.contains(q.id) {
            switch q.state {
            case .pending, .downloading:
                inFlight.insert(q.id); return q
            case .failed(_, let a) where a < maxAttempts:
                inFlight.insert(q.id); return q
            default:
                continue
            }
        }
        return nil
    }

    func release(_ id: String) { inFlight.remove(id) }

    func worker() async {
        while !Task.isCancelled, let item = nextItem() {
            await transfer(item)
            release(item.id)
            await saveCompletedShots()
        }
    }

    func transfer(_ item: QueueItem) async {
        let file = item.planned.file
        let part = journal.partURL(for: file)
        let id = item.id
        do {
            let startBytes = ResumableDownloader.fileSize(part)
            try journal.setState(id, .downloading(bytes: startBytes, total: nil))
            let journal = self.journal
            let onEvent = self.onEvent
            let lastSaved = LastSaved()
            let size = try await source.download(file, to: part) { bytes, total in
                onEvent(.progress(fileID: id, bytes: bytes, total: total))
                // Journal progress every ~1 MB so the UI shows it after a relaunch.
                if lastSaved.shouldSave(bytes) {
                    try? journal.setState(id, .downloading(bytes: bytes, total: total))
                }
            }
            let done = journal.completedURL(for: file)
            let fm = FileManager.default
            try? fm.removeItem(at: done)
            try fm.moveItem(at: part, to: done)
            let state = TransferState.downloaded(localPath: done.lastPathComponent, bytes: size)
            try journal.setState(id, state)
            onEvent(.stateChanged(fileID: id, state))
        } catch let error as CameraError where error.isConnectivity {
            onEvent(.connectionLost)
            let bytes = ResumableDownloader.fileSize(part)
            try? journal.setState(id, bytes > 0 ? .downloading(bytes: bytes, total: nil) : .pending)
            if await reconnect() { onEvent(.reconnected) }
        } catch CameraError.cancelled {
            let bytes = ResumableDownloader.fileSize(part)
            try? journal.setState(id, bytes > 0 ? .downloading(bytes: bytes, total: nil) : .pending)
        } catch {
            let attempts = item.attempts + 1
            let state = TransferState.failed(message: "\(error)", attempts: attempts)
            try? journal.setState(id, state)
            onEvent(.stateChanged(fileID: id, state))
        }
    }

    /// One reconnect at a time; every worker that lost the camera waits on it.
    func reconnect() async -> Bool {
        if let r = reconnecting {
            return await withTaskCancellationHandler { await r.value } onCancel: { r.cancel() }
        }
        guard let link else {
            reconnectFailures += 1
            return false
        }
        let t = Task { await link.reconnect() }
        reconnecting = t
        // `t` is unstructured, so pausing (cancelling `run`) must be forwarded to it; otherwise a
        // pause during a BLE wake + Wi-Fi join waits for the whole reconnect to time out.
        let ok = await withTaskCancellationHandler {
            await t.value
        } onCancel: {
            t.cancel()
        }
        reconnecting = nil
        if ok { reconnectFailures = 0 } else { reconnectFailures += 1 }
        return ok
    }

    // MARK: Save to Photos

    /// Saves every shot whose planned files are all downloaded.
    func saveCompletedShots() async {
        var shotIDs: [String] = []
        for q in journal.snapshot.queue where !shotIDs.contains(q.planned.shotID) { shotIDs.append(q.planned.shotID) }
        for shotID in shotIDs {
            // Fresh read per shot: other workers may have saved it while we awaited Photos.
            let items = journal.snapshot.queue.filter { $0.planned.shotID == shotID }
            let ready = items.allSatisfy {
                if case .downloaded = $0.state { return true }
                return $0.state.isDone
            }
            let pending = items.filter { if case .downloaded = $0.state { return true } else { return false } }
            guard ready, !pending.isEmpty, !saving.contains(shotID),
                  pending.allSatisfy({ !inFlight.contains($0.id) }) else { continue }
            saving.insert(shotID)
            defer { saving.remove(shotID) }
            var files = ShotFiles(shotID: shotID)
            for q in pending {
                let url = journal.completedURL(for: q.planned.file)
                switch q.planned.file.kind {
                case .jpeg: files.jpeg = url
                case .raw: files.raw = url
                case .movie: files.movie = url
                case .other: break
                }
            }
            do {
                let asset = try await sink.save(files)
                try journal.update { s in
                    for q in pending {
                        if let i = s.queue.firstIndex(where: { $0.id == q.id }) {
                            s.queue[i].state = .saved(assetID: asset)
                        }
                        s.imported.insert(q.id)
                    }
                    s.assets[shotID] = asset
                }
                for q in pending {
                    try? FileManager.default.removeItem(at: journal.completedURL(for: q.planned.file))
                    onEvent(.stateChanged(fileID: q.id, .saved(assetID: asset)))
                }
            } catch {
                for q in pending {
                    let state = TransferState.failed(message: "Photos: \(error)", attempts: q.attempts + 1)
                    // Keep the downloaded file; a retry only re-saves.
                    try? journal.update { s in
                        if let i = s.queue.firstIndex(where: { $0.id == q.id }) {
                            s.queue[i].attempts += 1
                            if s.queue[i].attempts >= maxAttempts { s.queue[i].state = state }
                        }
                    }
                }
            }
        }
    }

    // MARK: Delete from camera

    /// Deletes the confirmed files, but only those that are verified in the library
    /// (or were imported in an earlier session). Anything else stays on the card.
    func runDeletes() async {
        let snap = journal.snapshot
        guard !snap.pendingDeletes.isEmpty, !deleteUnsupported else { return }
        for file in snap.pendingDeletes {
            let safe = snap.imported.contains(file.id) || isSkippedRawWhoseShotIsSafe(file, snap)
            guard safe else { continue }
            do {
                try await source.delete(file)
                try journal.update { s in
                    s.pendingDeletes.removeAll { $0 == file }
                    if let i = s.queue.firstIndex(where: { $0.id == file.id }), case .saved(let a) = s.queue[i].state {
                        s.queue[i].state = .deletedFromCamera(assetID: a)
                    }
                }
            } catch CameraError.deleteUnsupported {
                deleteUnsupported = true
                onEvent(.deleteUnsupported)
                return
            } catch let e as CameraError where e.isConnectivity {
                return // kept in pendingDeletes; next run retries
            } catch {
                continue
            }
        }
    }

    /// A skipped RAW may only be deleted once its shot's JPEG is safely imported.
    nonisolated func isSkippedRawWhoseShotIsSafe(_ file: CameraFile, _ s: SessionState) -> Bool {
        guard file.kind == .raw else { return false }
        let shotID = "\(file.storage?.rawValue ?? "-")/\(file.dir)/\(file.stem)"
        return s.assets[shotID] != nil
    }
}

/// Throttles journal writes during a download.
final class LastSaved: @unchecked Sendable {
    private var last: Int64 = 0
    private let lock = NSLock()
    func shouldSave(_ bytes: Int64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if bytes - last >= 1_000_000 { last = bytes; return true }
        return false
    }
}

/// Wi-Fi source: the camera's HTTP API plus the resumable downloader.
public final class WiFiCameraSource: CameraSource, @unchecked Sendable {
    public let client: CameraClient
    let downloader: ResumableDownloader

    public init(client: CameraClient, downloader: ResumableDownloader = ResumableDownloader()) {
        self.client = client
        self.downloader = downloader
    }

    public func download(_ file: CameraFile, to partURL: URL,
                         progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws -> Int64 {
        try await downloader.download(client.fileURL(file), to: partURL, progress: progress)
    }

    public func delete(_ file: CameraFile) async throws {
        try await client.delete(file)
    }
}

/// Simple link: wait for the camera to answer ping again (user turns it back on).
/// The app wraps this with a BLE wake and a Wi-Fi re-join first.
public final class PingLink: CameraLink, @unchecked Sendable {
    let client: CameraClient
    let timeout: TimeInterval
    let interval: TimeInterval

    public init(client: CameraClient, timeout: TimeInterval = 60, interval: TimeInterval = 1) {
        self.client = client; self.timeout = timeout; self.interval = interval
    }

    public func reconnect() async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if Task.isCancelled { return false }
            if await client.ping() { return true }
            try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
        }
        return false
    }
}
