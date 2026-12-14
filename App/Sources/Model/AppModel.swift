import Foundation
import GRKit
import SwiftUI
import UserNotifications

/// The app's state and the glue between the screens and GRKit.
///
/// What survives the camera sleeping or the app being killed lives in GRKit's `JournalStore`
/// (selection, RAW picks, queue, per-file progress, exposure reports, the imported ledger).
/// On launch the journal is reloaded, and an unfinished queue resumes as soon as the camera is
/// reachable again.
@MainActor
final class AppModel: ObservableObject {
    enum Connection: Equatable {
        case idle, waking, joining, listing, connected
        case offline(String)

        var label: String {
            switch self {
            case .idle: return "Not connected"
            case .waking: return "Waking the camera…"
            case .joining: return "Joining its Wi-Fi…"
            case .listing: return "Reading the card…"
            case .connected: return "Connected"
            case .offline(let why): return why
            }
        }
        var isBusy: Bool { self == .waking || self == .joining || self == .listing }
    }

    enum Filter: String, CaseIterable, Identifiable {
        case new = "New", raw = "RAW coming", picked = "Picked", all = "All"
        var id: String { rawValue }
    }

    enum RawBadge { case over, under, picked, always }

    struct DaySection: Identifiable {
        let id: String
        let title: String
        let shots: [Shot]
    }

    struct PlanSummary: Equatable {
        var jpegs = 0
        var raws = 0
        var checking = 0
        var bytes: Int64 = 0
        var isEmpty: Bool { jpegs == 0 && raws == 0 && checking == 0 }
    }

    // MARK: Published state

    @Published private(set) var connection: Connection = .idle
    @Published private(set) var props: CameraProps? = nil
    @Published private(set) var shots: [Shot] = []
    @Published var storage: StorageSlot? = nil
    @Published var filter: Filter = .new
    @Published var selecting = false
    @Published private(set) var session: SessionState
    @Published private(set) var infos: [String: PhotoInfo] = [:]
    @Published private(set) var liveBytes: [String: Int64] = [:]
    @Published private(set) var isImporting = false
    @Published private(set) var isPausing = false
    @Published private(set) var isReconnecting = false
    @Published var showImporting = false
    @Published var settings: AppSettings {
        didSet { settingsChanged(from: oldValue) }
    }
    /// Shots where you switched the RAW off although a rule would bring it.
    var rawDeclined: Set<String> { session.selection.rawDeclined }
    @Published var slots: [CustomSlot: ImageControlLook] = [:]
    @Published var library: [ImageControlLook] {
        didSet { Store.save(library, "looks.json") }
    }
    @Published var errorMessage: String? = nil

    // MARK: Services

    let ble = CameraBluetooth()
    let client: CameraClient
    let journal: JournalStore
    let previews: PreviewStore
    private let saver = PhotoSaver()
    private let background = BackgroundImport()
    private lazy var link = BluetoothWiFiLink(model: self)
    private var engineTask: Task<Void, Never>?
    private var infoTask: Task<Void, Never>?
    private var connectTask: Task<Void, Never>?
    private var joinedSSID: String?
    private var infoCacheDirty = 0
    private var isStartingImport = false

    init() {
        let dir = Store.directory.appendingPathComponent("journal", isDirectory: true)
        let j: JournalStore
        if let store = try? JournalStore(directory: dir) {
            j = store
        } else {
            // Should never happen; keep the app usable with a throwaway journal.
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            j = try! JournalStore(directory: tmp)
        }
        journal = j
        session = j.snapshot
        let camera = CameraClient()
        client = camera
        previews = PreviewStore(client: camera)
        settings = Store.load(AppSettings.self, "settings.json") ?? AppSettings()
        library = Store.load([ImageControlLook].self, "looks.json") ?? []
        infos = Store.load([String: PhotoInfo].self, "info-cache.json") ?? [:]
        applySaverOptions()
        background.onExpire = { [weak self] in self?.pause() }
    }

    // MARK: Derived data

    var cameraName: String {
        if let m = props?.model, !m.isEmpty { return m.replacingOccurrences(of: "RICOH ", with: "") }
        return ble.pairedName ?? "GR"
    }

    var storages: [StorageSlot] {
        var seen: [StorageSlot] = []
        for s in shots { if let st = s.storage, !seen.contains(st) { seen.append(st) } }
        for s in props?.storageSlots ?? [] where !seen.contains(s) { seen.append(s) }
        return seen
    }

    var shotsInStorage: [Shot] {
        guard storage != nil else { return shots }
        return shots.filter { $0.storage == storage }
    }

    func isImported(_ shot: Shot) -> Bool {
        guard let main = shot.jpeg ?? shot.raw ?? shot.movie else { return false }
        return session.imported.contains(main.id)
    }

    func report(_ shot: Shot) -> ExposureReport? { session.exposure[shot.id] }

    /// Why (if at all) this shot's DNG will be imported.
    func rawBadge(_ shot: Shot) -> RawBadge? {
        guard let raw = shot.raw, !session.imported.contains(raw.id) else { return nil }
        if shot.jpeg == nil { return nil }
        if session.selection.rawMarked.contains(shot.id) { return .picked }
        if rawDeclined.contains(shot.id) { return nil }
        if settings.rawAlways { return .always }
        guard let r = report(shot) else { return nil }
        if r.verdict == .over && settings.rawWhenOver { return .over }
        if r.verdict == .under && settings.rawWhenUnder { return .under }
        return nil
    }

    func willBringRAW(_ shot: Shot) -> Bool { rawBadge(shot) != nil }

    func count(_ f: Filter) -> Int { filtered(f, shotsInStorage).count }

    func filtered(_ f: Filter, _ list: [Shot]) -> [Shot] {
        switch f {
        case .new: return list.filter { !isImported($0) }
        case .raw: return list.filter { rawBadge($0) != nil }
        case .picked: return list.filter { session.selection.rawMarked.contains($0.id) || session.selection.shots.contains($0.id) }
        case .all: return list
        }
    }

    /// Visible shots grouped by capture day, newest first.
    var sections: [DaySection] {
        let list = filtered(filter, shotsInStorage)
        let cal = Calendar.current
        var order: [String] = []
        var groups: [String: [Shot]] = [:]
        var titles: [String: String] = [:]
        var sortDates: [String: Date] = [:]
        let fmt = DateFormatter()
        fmt.setLocalizedDateFormatFromTemplate("EEEE d MMM")
        for shot in list.reversed() {
            let key: String
            if let d = infos[shot.id]?.captureDate() {
                let day = cal.startOfDay(for: d)
                key = "d\(Int(day.timeIntervalSince1970))"
                if titles[key] == nil {
                    titles[key] = cal.isDateInToday(d) ? "Today · " + fmt.string(from: d) : fmt.string(from: d)
                    sortDates[key] = day
                }
            } else {
                key = "f" + shot.dir
                if titles[key] == nil { titles[key] = shot.dir }
            }
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(shot)
        }
        return order.map { DaySection(id: $0, title: titles[$0] ?? $0, shots: groups[$0] ?? []) }
    }

    var cardStatus: CardStatus {
        CardStatus.compute(shots: shots, imported: session.imported, storage: storage)
    }

    var planSummary: PlanSummary {
        let plan = makePlan()
        var s = PlanSummary()
        for p in plan.files {
            if p.file.kind == .raw { s.raws += 1 } else { s.jpegs += 1 }
            let size = infos[p.shotID]?.size ?? 0
            s.bytes += p.file.kind == .raw ? 30_000_000 : (size > 0 ? size : 9_000_000)
        }
        s.checking = plan.needsAnalysis.count
        return s
    }

    // MARK: Selection and RAW picks (journaled)

    func toggleSelected(_ shot: Shot) {
        try? journal.update { s in
            if s.selection.shots.contains(shot.id) { s.selection.shots.remove(shot.id) } else { s.selection.shots.insert(shot.id) }
        }
        refreshSession()
    }

    func isSelected(_ shot: Shot) -> Bool { session.selection.shots.contains(shot.id) }

    func clearSelection() {
        try? journal.update { $0.selection.shots = [] }
        refreshSession()
    }

    func setRAW(_ shot: Shot, on: Bool) {
        try? journal.update { s in
            if on {
                s.selection.rawMarked.insert(shot.id)
                s.selection.rawDeclined.remove(shot.id)
            } else {
                s.selection.rawMarked.remove(shot.id)
                s.selection.rawDeclined.insert(shot.id)
            }
        }
        refreshSession()
    }

    func setExcluded(_ shot: Shot, excluded: Bool) {
        try? journal.update { s in
            if excluded { s.selection.excluded.insert(shot.id) } else { s.selection.excluded.remove(shot.id) }
        }
        refreshSession()
    }

    func isExcluded(_ shot: Shot) -> Bool { session.selection.excluded.contains(shot.id) }

    /// True while the queue has files still to fetch or save (failed ones count until they've used up their retries).
    var hasResumableWork: Bool { session.hasResumableWork() }

    var failedCount: Int {
        session.queue.filter { if case .failed = $0.state { return true } else { return false } }.count
    }

    private func refreshSession() { session = journal.snapshot }

    // MARK: Connecting

    /// Wakes the paired camera over Bluetooth, joins its Wi-Fi and reads the card.
    /// Without a paired camera it just looks for one on the current Wi-Fi.
    func connect() {
        guard connectTask == nil, connection != .connected else { return }
        connectTask = Task {
            await connectNow()
            connectTask = nil
        }
    }

    private func connectNow() async {
        var wakeError: String?
        if ble.isPaired {
            do {
                connection = .waking
                let creds = try await ble.wakeAndEnableWiFi()
                connection = .joining
                try await WiFiJoiner.join(ssid: creds.ssid, passphrase: creds.passphrase)
                joinedSSID = creds.ssid
            } catch {
                // Maybe we're already on its Wi-Fi; the ping below decides.
                wakeError = error.localizedDescription
            }
        } else {
            connection = .joining
        }
        // Cancelled by `disconnect()`, which already set the state: no error, no "offline".
        guard !Task.isCancelled else { return }
        let ok = await waitForCamera(timeout: ble.isPaired ? 45 : 6)
        guard ok else {
            guard !Task.isCancelled else { return }
            connection = .offline(ble.isPaired ? "Camera not reachable" : "Pair the camera, or join its Wi-Fi")
            if let wakeError { errorMessage = wakeError }
            return
        }
        errorMessage = nil
        await didConnect()
    }

    private func waitForCamera(timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if await client.ping() { return true }
            if (try? await client.props()) != nil { return true }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        } while Date() < deadline && !Task.isCancelled
        return false
    }

    private func didConnect() async {
        connection = .listing
        // A camera that has just woken can answer ping before props. Without props the listing
        // has no storage names (different file ids, so the ledger wouldn't match), and the identity
        // must not fall back to another key: switching ids starts a fresh session, dropping the
        // saved queue and moving the imported-files ledger away.
        var p = try? await client.props()
        for _ in 0..<3 where p == nil && !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            p = try? await client.props()
        }
        props = p
        if let id = p?.serialNo ?? p?.ssid {
            let before = journal.snapshot.cameraID
            try? journal.switchCamera(to: id)
            if before != nil && before != id {
                infos = [:]
                await previews.clear()
            }
            refreshSession()
            removeOrphanedJournalFiles()
        }
        await refreshListing()
        connection = .connected
        if hasResumableWork {
            resumeImport()
        } else if settings.importOnConnect && !planSummary.isEmpty {
            await startImport()
        }
    }

    /// Re-reads the camera's file list.
    func refreshListing() async {
        do {
            let files = try await client.listAllFiles(props: props)
            let grouped = Shot.group(files)
            shots = grouped
            if storage == nil || !storages.contains(storage!) {
                storage = storages.first(where: { $0.rawValue.hasPrefix("sd") }) ?? storages.first
            }
            startInfoLoop()
        } catch {
            errorMessage = "Couldn't read the camera's files: \(error)"
            // The camera went to sleep since we connected: say so, so Connect is offered again.
            if connection == .connected, !isImporting, !(await client.ping()) {
                connection = .offline("Camera not reachable")
            }
        }
    }

    /// Back in the app with the camera still marked connected: it may have gone to sleep (or the
    /// phone left its Wi-Fi) meanwhile, and `connect()` refuses while we claim to be connected.
    func verifyConnection() async {
        guard connection == .connected, !isImporting else { return }
        if await client.ping() { return }
        guard connection == .connected, !isImporting else { return }
        connection = .offline("Camera not reachable")
        if ble.isPaired { connect() }
    }

    /// Called by the import engine when it lost the camera mid-import.
    func reconnectForEngine() async -> Bool {
        isReconnecting = true
        defer { isReconnecting = false }
        if await client.ping() { return true }
        // Cancelled = the import was paused: stop instead of waking the camera.
        if ble.isPaired, !Task.isCancelled, let creds = try? await ble.wakeAndEnableWiFi() {
            joinedSSID = creds.ssid
            try? await WiFiJoiner.join(ssid: creds.ssid, passphrase: creds.passphrase)
        }
        guard !Task.isCancelled else { return false }
        return await waitForCamera(timeout: 60)
    }

    func disconnect() {
        // A running import would otherwise lose the camera and wake it straight back up over
        // Bluetooth (the engine's reconnect). The queue stays journaled for a later resume.
        pause()
        connectTask?.cancel()
        connectTask = nil
        infoTask?.cancel()
        if let ssid = joinedSSID { WiFiJoiner.leave(ssid: ssid) }
        joinedSSID = nil
        Task { await ble.disableWiFi() }
        connection = .idle
    }

    // MARK: Shot info and exposure (background loop)

    private func startInfoLoop() {
        infoTask?.cancel()
        // New shots first, newest first; RAW+JPEG shots also get their exposure checked so the
        // grid can show which DNGs will come.
        let fresh = shots.filter { !isImported($0) }.reversed()
        let rest = shots.filter { isImported($0) }.reversed()
        let queue = Array(fresh) + Array(rest)
        infoTask = Task {
            for shot in queue {
                if Task.isCancelled { break }
                await loadInfo(shot)
                if shot.raw != nil, shot.jpeg != nil, !isImported(shot), report(shot) == nil {
                    await analyze(shot)
                }
            }
            saveInfoCache(force: true)
        }
    }

    private func loadInfo(_ shot: Shot) async {
        guard infos[shot.id] == nil, let f = shot.jpeg ?? shot.raw ?? shot.movie else { return }
        guard let info = try? await client.info(f) else { return }
        infos[shot.id] = info
        saveInfoCache(force: false)
    }

    private func saveInfoCache(force: Bool) {
        infoCacheDirty += 1
        if force || infoCacheDirty >= 50 {
            infoCacheDirty = 0
            Store.save(infos, "info-cache.json")
        }
    }

    /// Exposure check of one shot from its preview's histogram and EXIF compensation.
    func analyze(_ shot: Shot) async {
        guard let jpeg = shot.jpeg else { return }
        let data = try? await previews.data(for: jpeg, size: .view)
        // JPEG decode + pixel pass: keep it off the main actor (the info loop runs this per shot).
        let histogram: Histogram? = await Task.detached(priority: .utility) {
            data.flatMap { ImageTools.histogram($0) }
        }.value
        if infos[shot.id] == nil { await loadInfo(shot) }
        let info = infos[shot.id]
        guard histogram != nil || info != nil else { return }
        let r = ExposureAnalyzer.analyze(histogram: histogram, info: info, thresholds: settings.rules.thresholds)
        try? journal.update { $0.exposure[shot.id] = r }
        refreshSession()
    }

    // MARK: Planning

    /// Exposure reports as the planner should see them: your "RAW off" overrides and the
    /// over/under switches turn a flagged verdict into OK.
    private func exposureForPlanning() -> [String: ExposureReport] {
        var out = session.exposure
        for (id, r) in out {
            var keep = r.verdict.flagged
            if r.verdict == .over && !settings.rawWhenOver { keep = false }
            if r.verdict == .under && !settings.rawWhenUnder { keep = false }
            if rawDeclined.contains(id) { keep = false }
            if !keep && r.verdict.flagged {
                var copy = r
                copy.verdict = .ok
                out[id] = copy
            }
        }
        return out
    }

    func makePlan() -> ImportPlan {
        var rules = settings.effectiveRules
        var selection = session.selection
        if !selection.shots.isEmpty {
            rules.jpegPolicy = .selectedOnly
        } else {
            selection.shots = []
        }
        var plan = ImportPlanner.plan(shots: shotsInStorage, selection: selection, rules: rules,
                                      exposure: exposureForPlanning(), imported: session.imported)
        // "Always" still respects a shot where you switched the RAW off.
        if settings.rawAlways && !rawDeclined.isEmpty {
            plan.files.removeAll { $0.file.kind == .raw && $0.reason == .rawAll && rawDeclined.contains($0.shotID) }
        }
        return plan
    }

    // MARK: Importing

    func startImport() async {
        // `isImporting` only turns true in `runEngine`, after the awaits below (exposure checks,
        // the Photos prompt). Without this flag a second tap, or import-on-connect, gets through
        // too and two engines download and save the same files.
        guard !isImporting, !isStartingImport, connection == .connected else { return }
        isStartingImport = true
        defer { isStartingImport = false }
        var plan = makePlan()
        if !plan.needsAnalysis.isEmpty {
            for id in plan.needsAnalysis {
                if let shot = shots.first(where: { $0.id == id }) { await analyze(shot) }
            }
            plan = makePlan()
        }
        guard !plan.files.isEmpty else { return }
        guard await PhotoSaver.requestAccess(needsAlbum: settings.useAlbum) else {
            errorMessage = PhotoSaver.SaveError.notAllowed.errorDescription
            return
        }
        guard !isImporting, connection == .connected else { return }
        do {
            try journal.enqueue(plan)
        } catch {
            errorMessage = "Couldn't save the import queue: \(error)"
            return
        }
        refreshSession()
        removeOrphanedJournalFiles()
        runEngine()
    }

    /// Continues the queue saved in the journal (after a crash, or the camera sleeping).
    func resumeImport() {
        guard !isImporting, !isStartingImport, hasResumableWork else { return }
        runEngine()
    }

    func pause() {
        guard isImporting else { return }
        isPausing = true
        engineTask?.cancel()
    }

    private func runEngine() {
        applySaverOptions()
        isImporting = true
        isPausing = false
        showImporting = true
        let engine = ImportEngine(journal: journal, source: WiFiCameraSource(client: client), link: link,
                                  sink: saver) { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }
        let parallel = settings.effectiveRules.parallelDownloads
        background.begin(total: session.queue.filter { !$0.state.isDone }.count)
        engineTask = Task {
            let summary = await engine.run(parallel: parallel)
            finishedImport(summary)
        }
    }

    private func handle(_ event: EngineEvent) {
        switch event {
        case .progress(let id, let bytes, _):
            liveBytes[id] = bytes
        case .stateChanged(let id, let state):
            if state.isDone { liveBytes[id] = nil }
            refreshSession()
            background.update(done: session.queue.filter { $0.state.isDone }.count,
                              total: session.queue.count)
        case .connectionLost:
            isReconnecting = true
        case .reconnected:
            isReconnecting = false
        case .finished, .deleteUnsupported:
            break
        }
    }

    private func finishedImport(_ summary: ImportEngine.Summary) {
        let paused = isPausing
        isImporting = false
        isPausing = false
        isReconnecting = false
        liveBytes = [:]
        refreshSession()
        background.end()
        if summary.remaining == 0 && summary.failed == 0 {
            try? journal.clearFinished()
            refreshSession()
        }
        removeOrphanedJournalFiles()
        if !paused && summary.remaining > 0 {
            // The engine gave up reconnecting. Don't keep claiming "Connected": that blocks
            // `connect()` (Connect button, coming back to the app), which is what resumes later.
            Task {
                if !(await client.ping()) && !isImporting && connection == .connected {
                    connection = .offline("Camera not reachable")
                }
            }
        }
        if settings.notifyCardFullyImported, cardStatus.isFullyImported() {
            Self.notifyCardDone(cameraName, storage: storage)
        }
        if settings.wifiOffWhenDone && summary.remaining == 0 {
            disconnect()
        }
    }

    /// Deletes part and done files that no queue item refers to any more (a new plan replaced the
    /// queue, failed files were skipped, another camera started a fresh session). Nothing else
    /// removes them, and a half-fetched DNG is tens of MB in Application Support. Only while no
    /// engine runs, since the engine creates these files.
    private func removeOrphanedJournalFiles() {
        guard !isImporting else { return }
        var keep = Set<String>()
        for q in journal.snapshot.queue {
            keep.insert(journal.partURL(for: q.planned.file).lastPathComponent)
            keep.insert(journal.completedURL(for: q.planned.file).lastPathComponent)
        }
        let fm = FileManager.default
        for dir in [journal.partsDirectory, journal.completedDirectory] {
            for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where !keep.contains(name) {
                try? fm.removeItem(at: dir.appendingPathComponent(name))
            }
        }
    }

    /// Drops files that failed for good from the queue (they stay on the camera).
    func skipFailed() {
        try? journal.update { s in
            s.queue.removeAll { if case .failed = $0.state { return true } else { return false } }
        }
        refreshSession()
    }

    func retryFailed() {
        try? journal.update { s in
            for i in s.queue.indices {
                if case .failed = s.queue[i].state {
                    s.queue[i].state = .pending
                    s.queue[i].attempts = 0
                }
            }
        }
        refreshSession()
        if connection == .connected { resumeImport() }
    }

    // MARK: Looks (Custom 1–3 over Bluetooth)

    func readSlots() async {
        do {
            for slot in CustomSlot.allCases {
                slots[slot] = try await ble.readSlot(slot)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func write(_ look: ImageControlLook, to slot: CustomSlot) async throws {
        let stored = try await ble.writeSlot(slot, look: look)
        slots[slot] = stored
    }

    func saveToLibrary(_ look: ImageControlLook) {
        if let i = library.firstIndex(where: { $0.id == look.id }) {
            library[i] = look
        } else {
            library.append(look)
        }
    }

    // MARK: Settings

    private func settingsChanged(from old: AppSettings) {
        Store.save(settings, "settings.json")
        applySaverOptions()
        if old.rules.thresholds != settings.rules.thresholds {
            // Thresholds changed: earlier verdicts no longer apply.
            try? journal.update { $0.exposure = [:] }
            refreshSession()
            if connection == .connected { startInfoLoop() }
        }
        if settings.notifyCardFullyImported && !old.notifyCardFullyImported {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
    }

    private func applySaverOptions() {
        saver.options = PhotoSaver.Options(albumName: settings.useAlbum ? (settings.rules.albumName ?? "GR IV") : nil,
                                           pairRAWWithJPEG: settings.pairRAWWithJPEG)
    }

    private static func notifyCardDone(_ camera: String, storage: StorageSlot?) {
        let content = UNMutableNotificationContent()
        content.title = "\(storage?.label ?? "Card") fully imported"
        content.body = "Everything on the \(camera)'s \(storage?.label.lowercased() ?? "card") is in Photos. It's safe to format it on the camera."
        let req = UNNotificationRequest(identifier: "card-done", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }
}
