import Foundation

/// Where one queued file stands. Every transition is written to disk before
/// the next step starts, so a crash or a sleeping camera loses at most the
/// bytes in flight (and those are kept in the `.part` file too).
public enum TransferState: Codable, Hashable, Sendable {
    case pending
    /// Partially downloaded; `bytes` are on disk in the part file.
    case downloading(bytes: Int64, total: Int64?)
    /// Fully on the phone at `localPath` (relative to the journal's directory).
    case downloaded(localPath: String, bytes: Int64)
    /// In the Photos library.
    case saved(assetID: String)
    /// Saved, then removed from the camera.
    case deletedFromCamera(assetID: String)
    case failed(message: String, attempts: Int)

    public var isDone: Bool {
        switch self {
        case .saved, .deletedFromCamera: return true
        default: return false
        }
    }
}

public struct QueueItem: Codable, Hashable, Sendable, Identifiable {
    public var planned: PlannedFile
    public var state: TransferState
    public var attempts: Int = 0
    public var id: String { planned.file.id }

    public init(planned: PlannedFile, state: TransferState = .pending) {
        self.planned = planned
        self.state = state
    }
}

/// Everything the app must remember across camera sleeps, app kills and crashes.
public struct SessionState: Codable, Hashable, Sendable {
    public static let currentVersion = 1
    public var version: Int = SessionState.currentVersion
    /// Camera identity (serial number or SSID) the selection and queue belong to.
    public var cameraID: String?
    public var selection = Selection()
    /// The active import queue, in order.
    public var queue: [QueueItem] = []
    /// Exposure reports by shot id, so we don't re-analyse after a reconnect.
    public var exposure: [String: ExposureReport] = [:]
    /// File ids already imported from this camera (ledger; never shrinks on its own).
    public var imported: Set<String> = []
    /// Asset ids keyed by shot id, so a later RAW can be attached next to its JPEG.
    public var assets: [String: String] = [:]
    /// Ledgers of other cameras, by camera id, kept when you switch bodies.
    public var otherLedgers: [String: Set<String>] = [:]
    /// Deletions the user confirmed but which haven't run yet.
    public var pendingDeletes: [CameraFile] = []
    public var updatedAt: Date = Date(timeIntervalSince1970: 0)

    public init() {}

    public var hasUnfinishedWork: Bool {
        queue.contains { !$0.state.isDone } || !pendingDeletes.isEmpty
    }

    /// Files still worth running the engine for: not done, and failed ones only while they have
    /// retries left (`ImportEngine.maxAttempts`).
    public func hasResumableWork(maxAttempts: Int = ImportEngine.defaultMaxAttempts) -> Bool {
        queue.contains { q in
            switch q.state {
            case .saved, .deletedFromCamera: return false
            case .failed(_, let a): return a < maxAttempts
            default: return true
            }
        }
    }
}

/// Crash-safe persistence for `SessionState`.
///
/// Every mutation rewrites `session.json` atomically (write temp file, fsync, rename),
/// so the file on disk is always either the old or the new state, never a torn one.
/// The previous good copy is kept as `session.prev.json` and used if the main
/// file is ever unreadable. Partial downloads live next to it in `parts/`.
public final class JournalStore: @unchecked Sendable {
    public let directory: URL
    private let lock = NSLock()
    private var state: SessionState
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    public var fileURL: URL { directory.appendingPathComponent("session.json") }
    var backupURL: URL { directory.appendingPathComponent("session.prev.json") }
    public var partsDirectory: URL { directory.appendingPathComponent("parts", isDirectory: true) }
    public var completedDirectory: URL { directory.appendingPathComponent("done", isDirectory: true) }

    public init(directory: URL) throws {
        self.directory = directory
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try fm.createDirectory(at: directory.appendingPathComponent("parts"), withIntermediateDirectories: true)
        try fm.createDirectory(at: directory.appendingPathComponent("done"), withIntermediateDirectories: true)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        func load(_ url: URL) -> SessionState? {
            guard let d = try? Data(contentsOf: url) else { return nil }
            return try? decoder.decode(SessionState.self, from: d)
        }
        let main = directory.appendingPathComponent("session.json")
        let prev = directory.appendingPathComponent("session.prev.json")
        self.state = load(main) ?? load(prev) ?? SessionState()
        self.state = Self.recover(self.state, partsDirectory: directory.appendingPathComponent("parts"),
                                  completedDirectory: directory.appendingPathComponent("done"))
    }

    /// After a crash: items that were mid-download get their byte count from the part
    /// file actually on disk (it may be ahead of or behind the last journal write);
    /// "downloaded" items whose file vanished go back to pending.
    static func recover(_ s: SessionState, partsDirectory: URL, completedDirectory: URL) -> SessionState {
        var s = s
        let fm = FileManager.default
        for i in s.queue.indices {
            let item = s.queue[i]
            switch item.state {
            case .downloading(_, let total):
                let part = partsDirectory.appendingPathComponent(Self.partName(for: item.planned.file))
                let size = (try? fm.attributesOfItem(atPath: part.path)[.size] as? NSNumber)?.int64Value ?? 0
                s.queue[i].state = size > 0 ? .downloading(bytes: size, total: total) : .pending
            case .downloaded(let path, _):
                if !fm.fileExists(atPath: completedDirectory.appendingPathComponent(path).path) {
                    s.queue[i].state = .pending
                }
            default:
                break
            }
        }
        return s
    }

    public static func partName(for file: CameraFile) -> String {
        file.id.replacingOccurrences(of: "/", with: "_") + ".part"
    }

    public func partURL(for file: CameraFile) -> URL {
        partsDirectory.appendingPathComponent(Self.partName(for: file))
    }

    public func completedURL(for file: CameraFile) -> URL {
        completedDirectory.appendingPathComponent(file.id.replacingOccurrences(of: "/", with: "_"))
    }

    public var snapshot: SessionState {
        lock.lock(); defer { lock.unlock() }
        return state
    }

    /// Applies `change` and persists before returning.
    @discardableResult
    public func update<T>(_ change: (inout SessionState) throws -> T) throws -> T {
        lock.lock(); defer { lock.unlock() }
        var next = state
        let result = try change(&next)
        next.updatedAt = Date()
        try write(next)
        state = next
        return result
    }

    private func write(_ s: SessionState) throws {
        let data = try encoder.encode(s)
        let fm = FileManager.default
        let tmp = directory.appendingPathComponent("session.json.tmp")
        fm.createFile(atPath: tmp.path, contents: nil)
        let h = try FileHandle(forWritingTo: tmp)
        h.write(data)
        try? h.synchronize()
        try h.close()
        if fm.fileExists(atPath: fileURL.path) {
            _ = try? fm.removeItem(at: backupURL)
            try? fm.copyItem(at: fileURL, to: backupURL)
        }
        // rename(2) is atomic on the same volume.
        if rename(tmp.path, fileURL.path) != 0 {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    // MARK: - Conveniences

    public func setState(_ fileID: String, _ newState: TransferState) throws {
        try update { s in
            if let i = s.queue.firstIndex(where: { $0.id == fileID }) {
                s.queue[i].state = newState
                if case .failed(_, let attempts) = newState { s.queue[i].attempts = attempts }
            }
        }
    }

    /// Replaces the queue with a new plan, keeping the progress of files already queued.
    public func enqueue(_ plan: ImportPlan) throws {
        try update { s in
            var existing: [String: QueueItem] = [:]
            for q in s.queue { existing[q.id] = q }
            var next: [QueueItem] = []
            for p in plan.files {
                if var old = existing[p.file.id] {
                    old.planned = p
                    if case .failed = old.state { old.state = .pending }
                    next.append(old)
                } else {
                    next.append(QueueItem(planned: p))
                }
            }
            // Keep unfinished items from the old queue that the new plan dropped only if they
            // already have bytes on disk? No: the plan is the user's latest intent. Drop them,
            // but keep finished ones visible for the session summary.
            for q in s.queue where q.state.isDone && !next.contains(where: { $0.id == q.id }) {
                next.append(q)
            }
            s.queue = next
        }
    }

    /// Starts a fresh session for a different camera; keeps nothing but the new id.
    public func switchCamera(to id: String) throws {
        try update { s in
            guard s.cameraID != id else { return }
            if s.cameraID == nil {
                // First identification of the camera this session was started with.
                s.cameraID = id
                return
            }
            var ledgers = s.otherLedgers
            ledgers[s.cameraID!] = s.imported
            let restored = ledgers.removeValue(forKey: id) ?? []
            s = SessionState()
            s.cameraID = id
            s.imported = restored
            s.otherLedgers = ledgers
        }
    }

    /// Removes finished items from the queue (the ledger keeps them).
    public func clearFinished() throws {
        let fm = FileManager.default
        try update { s in
            for q in s.queue where q.state.isDone {
                try? fm.removeItem(at: completedURL(for: q.planned.file))
            }
            s.queue.removeAll { $0.state.isDone }
        }
    }
}
