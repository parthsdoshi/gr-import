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
        case new = "New", liked = "Liked", raw = "RAW coming", picked = "Picked", imported = "Imported", all = "All"
        var id: String { rawValue }
    }

    /// What an import takes: the usual plan (selection, or everything new), or only the shots
    /// liked in cull mode.
    enum ImportScope: Equatable {
        case normal
        case liked(bringRAW: Bool)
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
    @Published private(set) var shots: [Shot] = [] { didSet { derived = Derived() } }
    @Published var storage: StorageSlot? = nil { didSet { derived = Derived() } }
    @Published var filter: Filter = .new { didSet { derived.sections = nil; derived.planSummary = nil } }
    /// New shows only shots taken since the last import (see `newSince`) unless this is on.
    /// Not saved: every launch starts at "since last import".
    @Published var showAllNew = false { didSet { derived = Derived() } }
    @Published var selecting = false
    @Published private(set) var session: SessionState { didSet { derived = Derived() } }
    @Published private(set) var infos: [String: PhotoInfo] = [:] { didSet { derived = Derived() } }
    /// Camera files found already in the photo library (imported by another app), by `LibraryMatcher`.
    @Published private(set) var inLibrary: Set<String> = [] { didSet { derived = Derived() } }
    /// Whether the app can read the photo library to find those.
    @Published private(set) var libraryAccess: LibraryAccess = LibraryScanner.access
    @Published private(set) var liveBytes: [String: Int64] = [:]
    @Published private(set) var isImporting = false
    @Published private(set) var isPausing = false
    @Published private(set) var isReconnecting = false
    @Published var showImporting = false
    @Published var showFixes = false
    @Published var settings: AppSettings {
        didSet { derived = Derived(); settingsChanged(from: oldValue) }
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
    /// Full-size photos for the viewer.
    let fullPhotos: FullImageStore
    private let saver = PhotoSaver()
    /// The auto-fix review list.
    lazy var fixes = FixStore(saver: saver)
    private let background = BackgroundImport()
    private lazy var link = BluetoothWiFiLink(model: self)
    private var engineTask: Task<Void, Never>?
    private var infoTask: Task<Void, Never>?
    private var connectTask: Task<Void, Never>?
    private var joinedSSID: String?
    private var infoCacheDirty = 0
    /// Grid sections, counts, plan summary and card status, computed once per change of what they
    /// depend on instead of on every redraw (a redraw happens for every published change).
    private var derived = Derived()
    private struct Derived {
        var sections: [DaySection]?
        var counts: [Filter: Int] = [:]
        var planSummary: PlanSummary?
        var cardStatus: CardStatus?
        var inPhotos: Int?
        var newSince: NewSince.Result?
    }
    /// Newest capture time imported by this app, per camera, saved after each import.
    private struct LastImport: Codable {
        var cameraID: String?
        var newestCapture: Date
    }
    private var lastImport = Store.load(LastImport.self, "last-import.json")
    /// Download progress waiting to be shown (see `handle(_:)`).
    private var pendingBytes: [String: Int64] = [:]
    private var progressFlush: Task<Void, Never>?
    /// Writes the info cache in order, off the main thread.
    private static let ioQueue = DispatchQueue(label: "GRImport.info-cache", qos: .utility)
    private var isStartingImport = false
    // Camera-roll matching (see `matchLibrary()`).
    private var isMatchingLibrary = false
    private var rematchLibrary = false
    private var lastLibraryMatch = Date.distantPast
    /// Library items read for the last match and the dates they span; dropped when the library changes.
    private var libraryCache: (from: Date, to: Date, assets: [LibraryAsset])?
    private var libraryGeneration = 0
    private var libraryChangeTask: Task<Void, Never>?
    private lazy var libraryWatcher = LibraryWatcher { [weak self] in self?.libraryChanged() }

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
        fullPhotos = FullImageStore(client: camera)
        settings = Store.load(AppSettings.self, "settings.json") ?? AppSettings()
        library = Store.load([ImageControlLook].self, "looks.json") ?? []
        infos = Store.load([String: PhotoInfo].self, "info-cache.json") ?? [:]
        if let saved = Store.load(LibraryMatches.self, "library-matches.json"), saved.cameraID == session.cameraID {
            inLibrary = saved.files
        }
        applySaverOptions()
        background.onExpire = { [weak self] in self?.pause() }
        dropStaleReports()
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
        return isFileImported(main)
    }

    func isFileImported(_ f: CameraFile) -> Bool {
        session.imported.contains(f.id) || inLibrary.contains(f.id)
    }

    /// True when the shot counts as imported only because it was found in the photo library.
    func isOnlyInLibrary(_ shot: Shot) -> Bool {
        guard let main = shot.jpeg ?? shot.raw ?? shot.movie else { return false }
        return !session.imported.contains(main.id) && inLibrary.contains(main.id)
    }

    /// The import ledger plus what was found in the library.
    private var ledger: Set<String> { inLibrary.isEmpty ? session.imported : session.imported.union(inLibrary) }

    func report(_ shot: Shot) -> ExposureReport? { session.exposure[shot.id] }

    /// Why (if at all) this shot's DNG will be imported.
    func rawBadge(_ shot: Shot) -> RawBadge? {
        guard let c = rawChoice(shot), c.on else { return nil }
        return c.byYou ? .picked : c.auto
    }

    /// What happens to a shot's DNG and who decided: the auto rule, or you.
    struct RawChoice: Equatable {
        /// The DNG comes along.
        var on: Bool
        /// You switched it, overriding the auto rule.
        var byYou: Bool
        /// What the auto rule says and why (nil: it leaves the DNG on the camera).
        var auto: RawBadge?
        /// The auto rule has decided (the exposure check ran, or Always is on).
        var autoKnown: Bool
    }

    /// nil when there's nothing to decide: no DNG, a RAW-only shot, or the DNG is already imported.
    func rawChoice(_ shot: Shot) -> RawChoice? {
        guard let raw = shot.raw, shot.jpeg != nil, !isFileImported(raw) else { return nil }
        let (auto, known) = autoRAW(shot)
        if session.selection.rawMarked.contains(shot.id) {
            return RawChoice(on: true, byYou: true, auto: auto, autoKnown: known)
        }
        if rawDeclined.contains(shot.id) {
            return RawChoice(on: false, byYou: true, auto: auto, autoKnown: known)
        }
        return RawChoice(on: auto != nil, byYou: false, auto: auto, autoKnown: known)
    }

    /// The auto rule's call for a shot's DNG, ignoring your switch.
    private func autoRAW(_ shot: Shot) -> (RawBadge?, known: Bool) {
        if settings.rawAlways { return (.always, true) }
        guard let r = report(shot), r.verdict != .unknown else { return (nil, false) }
        if r.verdict == .over && settings.rawWhenOver { return (.over, true) }
        if r.verdict == .under && settings.rawWhenUnder { return (.under, true) }
        return (nil, true)
    }

    func willBringRAW(_ shot: Shot) -> Bool { rawBadge(shot) != nil }

    func count(_ f: Filter) -> Int {
        if let n = derived.counts[f] { return n }
        let n = filtered(f, shotsInStorage).count
        derived.counts[f] = n
        return n
    }

    func filtered(_ f: Filter, _ list: [Shot]) -> [Shot] {
        switch f {
        case .new: return list.filter { !isImported($0) && isSinceLastImport($0) }
        case .liked: return list.filter { session.selection.liked.contains($0.id) }
        case .raw: return list.filter { rawBadge($0) != nil }
        case .picked: return list.filter { session.selection.rawMarked.contains($0.id) || session.selection.shots.contains($0.id) }
        case .imported: return list.filter { isImported($0) }
        case .all: return list
        }
    }

    // MARK: New since last import

    /// Which shots were taken after the last import (`NewSince`), for this storage.
    var newSince: NewSince.Result {
        if let r = derived.newSince { return r }
        let list = shotsInStorage
        var dates: [String: Date] = [:]
        for shot in list { if let d = infos[shot.id]?.captureDate() { dates[shot.id] = d } }
        let saved = lastImport?.cameraID == session.cameraID ? lastImport?.newestCapture : nil
        let imported = session.imported, found = inLibrary
        let r = NewSince.compute(
            shots: list, dates: dates,
            importedByApp: { s in s.previewFile.map { imported.contains($0.id) } ?? false },
            inPhotos: { s in s.previewFile.map { found.contains($0.id) } ?? false },
            saved: saved)
        derived.newSince = r
        return r
    }

    /// In the New view: taken since the last import, or every shot when "Show all" is on.
    func isSinceLastImport(_ shot: Shot) -> Bool {
        showAllNew || newSince.after.contains(shot.id)
    }

    /// Shots not imported yet but older than the last import, left out of New until "Show all".
    var olderNotImportedCount: Int {
        let since = newSince
        guard since.hasCutoff else { return 0 }
        return shotsInStorage.filter { !isImported($0) && !since.after.contains($0.id) }.count
    }

    /// Saves the newest capture time imported by this app, so the cutoff holds after those
    /// shots are deleted from the card.
    private func rememberLastImport() {
        var newest = lastImport?.cameraID == session.cameraID ? lastImport?.newestCapture : nil
        for shot in shots {
            guard let f = shot.previewFile, session.imported.contains(f.id),
                  let d = infos[shot.id]?.captureDate() else { continue }
            if newest == nil || d > newest! { newest = d }
        }
        guard let newest, newest != lastImport?.newestCapture || lastImport?.cameraID != session.cameraID else { return }
        let record = LastImport(cameraID: session.cameraID, newestCapture: newest)
        lastImport = record
        Store.save(record, "last-import.json")
        derived = Derived()
    }

    /// Visible shots grouped by capture day, newest first.
    var sections: [DaySection] {
        if let s = derived.sections { return s }
        let s = computeSections()
        derived.sections = s
        return s
    }

    private static let dayFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.setLocalizedDateFormatFromTemplate("EEEE d MMM")
        return fmt
    }()

    private func computeSections() -> [DaySection] {
        let list = filtered(filter, shotsInStorage)
        let cal = Calendar.current
        var order: [String] = []
        var groups: [String: [Shot]] = [:]
        var titles: [String: String] = [:]
        var sortDates: [String: Date] = [:]
        let fmt = Self.dayFormatter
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
        if let c = derived.cardStatus { return c }
        let c = CardStatus.compute(shots: shots, imported: ledger, storage: storage)
        derived.cardStatus = c
        return c
    }

    var planSummary: PlanSummary {
        if let s = derived.planSummary { return s }
        let s = computePlanSummary()
        derived.planSummary = s
        return s
    }

    /// The import scope the dock's button uses: only the liked shots while the Liked filter is on.
    var dockScope: ImportScope { filter == .liked ? .liked(bringRAW: false) : .normal }

    private func computePlanSummary() -> PlanSummary { summary(for: dockScope) }

    /// What an import of `scope` would bring (cull mode's summary asks for the liked one).
    func summary(for scope: ImportScope) -> PlanSummary {
        let plan = makePlan(scope)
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

    /// Your RAW switch for one shot. Switching it to what the auto rule says anyway hands the shot
    /// back to the rule (once the rule has decided), so "you" only shows where you differ from it.
    func setRAW(_ shot: Shot, on: Bool) {
        let (auto, known) = autoRAW(shot)
        if known && on == (auto != nil) {
            resetRAW(shot)
            return
        }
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

    /// Back to the auto rule for this shot's DNG.
    func resetRAW(_ shot: Shot) {
        try? journal.update { s in
            s.selection.rawMarked.remove(shot.id)
            s.selection.rawDeclined.remove(shot.id)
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

    // MARK: Likes (cull mode, journaled)

    func isLiked(_ shot: Shot) -> Bool { session.selection.liked.contains(shot.id) }

    func setLiked(_ shot: Shot, _ on: Bool) {
        var liked = session.selection.liked
        if on { liked.insert(shot.id) } else { liked.remove(shot.id) }
        saveLikes(liked)
    }

    /// Likes or skips the deck's current shot and moves on.
    func decide(_ deck: inout CullDeck, _ decision: CullDeck.Decision) {
        var liked = session.selection.liked
        deck.decide(decision, liked: &liked)
        saveLikes(liked)
    }

    /// Steps the deck back, undoing its last decision.
    func back(_ deck: inout CullDeck) {
        var liked = session.selection.liked
        deck.back(liked: &liked)
        saveLikes(liked)
    }

    private func saveLikes(_ liked: Set<String>) {
        guard liked != session.selection.liked else { return }
        try? journal.update { $0.selection.liked = liked }
        refreshSession()
    }

    /// True while the queue has files still to fetch or save (failed ones count until they've used up their retries).
    var hasResumableWork: Bool { session.hasResumableWork() }

    var failedCount: Int {
        session.queue.filter { if case .failed = $0.state { return true } else { return false } }.count
    }

    private func refreshSession() { session = journal.snapshot }

    /// Verdicts made under an older auto-RAW rule are dropped, so those shots are checked again.
    private func dropStaleReports() {
        guard journal.snapshot.exposure.values.contains(where: { $0.rule != ExposureAnalyzer.ruleVersion }) else { return }
        try? journal.update { s in s.exposure = s.exposure.filter { $0.value.rule == ExposureAnalyzer.ruleVersion } }
        session = journal.snapshot
    }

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
                inLibrary = []
                await previews.clear()
                await fullPhotos.clear()
            }
            dropStaleReports()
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
        let client = self.client
        infoTask = Task {
            // Results are handed to the UI in batches: publishing each one redrew every screen
            // (and re-sorted the grid) once per photo, which is what made the app feel laggy.
            var newInfos: [String: PhotoInfo] = [:]
            var newReports: [String: ExposureReport] = [:]
            var lastFlush = Date()
            // Shots already in Photos, from the infos saved last time; again at the end with all of them.
            if !infos.isEmpty { await matchLibrary() }
            for shot in queue {
                if Task.isCancelled { break }
                if infos[shot.id] == nil, let f = shot.jpeg ?? shot.raw ?? shot.movie,
                   let info = try? await client.info(f) {
                    newInfos[shot.id] = info
                }
                if shot.raw != nil, shot.jpeg != nil, !isImported(shot), report(shot) == nil,
                   let r = await exposureReport(shot, info: newInfos[shot.id] ?? infos[shot.id]) {
                    newReports[shot.id] = r
                }
                // Soon after start (the shots on screen), then every couple of seconds.
                let due = Date().timeIntervalSince(lastFlush) > (infos.isEmpty ? 0.3 : 1.5)
                if due || newInfos.count >= 60 {
                    await applyInfoBatch(newInfos, newReports)
                    newInfos = [:]; newReports = [:]; lastFlush = Date()
                    // Match the shots whose dates just arrived, without waiting for the whole card.
                    if Date().timeIntervalSince(lastLibraryMatch) > 15 { await matchLibrary() }
                }
            }
            await applyInfoBatch(newInfos, newReports)
            saveInfoCache(force: true)
            if !Task.isCancelled { await matchLibrary() }
        }
    }

    private func applyInfoBatch(_ newInfos: [String: PhotoInfo], _ newReports: [String: ExposureReport]) async {
        if !newInfos.isEmpty {
            infos.merge(newInfos) { _, new in new }
            saveInfoCache(force: false)
        }
        if !newReports.isEmpty { await commitReports(newReports) }
    }

    private func loadInfo(_ shot: Shot) async {
        guard infos[shot.id] == nil, let f = shot.jpeg ?? shot.raw ?? shot.movie else { return }
        guard let info = try? await client.info(f) else { return }
        infos[shot.id] = info
        saveInfoCache(force: false)
    }

    private func saveInfoCache(force: Bool) {
        infoCacheDirty += 1
        if force || infoCacheDirty >= 10 {
            infoCacheDirty = 0
            let snapshot = infos
            Self.ioQueue.async { Store.save(snapshot, "info-cache.json") }
        }
    }

    /// Exposure check of one shot from its preview's histogram and EXIF compensation, saved to the journal.
    func analyze(_ shot: Shot) async {
        if infos[shot.id] == nil { await loadInfo(shot) }
        guard let r = await exposureReport(shot, info: infos[shot.id]) else { return }
        await commitReports([shot.id: r])
    }

    /// Computes a shot's exposure report without touching the journal.
    private func exposureReport(_ shot: Shot, info: PhotoInfo?) async -> ExposureReport? {
        guard let jpeg = shot.jpeg else { return nil }
        let data = try? await previews.data(for: jpeg, size: .view)
        // JPEG decode + pixel pass: keep it off the main actor.
        let histogram: Histogram? = await Task.detached(priority: .utility) {
            data.flatMap { ImageTools.histogram($0) }
        }.value
        guard histogram != nil || info != nil else { return nil }
        return ExposureAnalyzer.analyze(histogram: histogram, info: info, thresholds: settings.rules.thresholds)
    }

    /// Writes exposure reports to the journal in one go, off the main thread: each journal write
    /// re-encodes and fsyncs the whole session file.
    private func commitReports(_ reports: [String: ExposureReport]) async {
        let journal = self.journal
        await Task.detached(priority: .utility) {
            try? journal.update { s in
                for (id, r) in reports { s.exposure[id] = r }
            }
        }.value
        refreshSession()
    }

    // MARK: Photos already in the library

    struct LibraryMatches: Codable {
        var cameraID: String?
        var files: Set<String>
    }

    /// Marks shots that are already in the photo library (imported by another app, e.g. GR WORLD)
    /// as imported. Looks only at library items from around the days the camera's shots were
    /// taken. Runs again when more shot infos arrive, when the library changes, and when the app
    /// comes back to the foreground (e.g. after full Photos access was granted in Settings).
    func matchLibrary() async {
        guard settings.matchLibrary, !shots.isEmpty else { return }
        if isMatchingLibrary { rematchLibrary = true; return }
        isMatchingLibrary = true
        defer { isMatchingLibrary = false }
        repeat {
            rematchLibrary = false
            await matchLibraryOnce()
        } while rematchLibrary && settings.matchLibrary
    }

    private func matchLibraryOnce() async {
        lastLibraryMatch = Date()
        let access = await LibraryScanner.requestAccess()
        if access != libraryAccess {
            libraryAccess = access
            libraryCache = nil
        }
        guard access == .full || access == .limited else { return }
        libraryWatcher.start()
        var dates: [String: Date] = [:]
        var aspects: [String: Double] = [:]
        for shot in shots {
            guard let info = infos[shot.id] else { continue }
            if let d = info.captureDate() { dates[shot.id] = d }
            if let a = LibraryMatcher.aspect(info.aspectRatio) { aspects[shot.id] = a }
        }
        guard let first = dates.values.min(), let last = dates.values.max() else { return }
        let margin: TimeInterval = 27 * 3600   // the camera's clock has no time zone
        let from = first - margin, to = last + margin
        let library: [LibraryAsset]
        if let c = libraryCache, c.from <= from, c.to >= to {
            library = c.assets
        } else {
            let generation = libraryGeneration
            library = await LibraryScanner.assets(from: from, to: to)
            if generation == libraryGeneration { libraryCache = (from, to, library) }
        }
        let list = shots
        let result = await Task.detached(priority: .utility) {
            LibraryMatcher.matchDetailed(shots: list, dates: dates, aspects: aspects, library: library)
        }.value
        guard settings.matchLibrary else { return }
        if result.files != inLibrary { inLibrary = result.files }
        Store.save(LibraryMatches(cameraID: session.cameraID, files: result.files), "library-matches.json")
    }

    /// The library changed (another app saved photos, or one was deleted): read it again soon,
    /// or after the running import, whose own saves change it too.
    private func libraryChanged() {
        libraryGeneration += 1
        libraryCache = nil
        libraryChangeTask?.cancel()
        libraryChangeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            while let s = self, s.isImporting, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
            guard !Task.isCancelled else { return }
            await self?.matchLibrary()
        }
    }

    /// Shots counted as imported only because they're already in Photos.
    var inPhotosCount: Int {
        if let n = derived.inPhotos { return n }
        let n = shotsInStorage.filter { isOnlyInLibrary($0) }.count
        derived.inPhotos = n
        return n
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

    func makePlan(_ scope: ImportScope = .normal) -> ImportPlan {
        var rules = settings.effectiveRules
        var selection = session.selection
        if case .liked(let bringRAW) = scope {
            selection = selection.likedOnly(bringRAW: bringRAW)
            rules.jpegPolicy = .selectedOnly
        } else if !selection.shots.isEmpty {
            rules.jpegPolicy = .selectedOnly
        } else {
            selection.shots = []
        }
        // Importing "all new" means what New shows: since the last import, unless Show all is on.
        // Only older shots not imported yet are left out: RAWs you picked by hand still come, and
        // imported shots stay in for delete-after-import.
        var candidates = shotsInStorage
        if selection.shots.isEmpty && rules.jpegPolicy == .allNew && !showAllNew {
            let since = newSince.after
            candidates = candidates.filter { since.contains($0.id) || selection.rawMarked.contains($0.id) || isImported($0) }
        }
        var plan = ImportPlanner.plan(shots: candidates, selection: selection, rules: rules,
                                      exposure: exposureForPlanning(), imported: ledger)
        // "Always" still respects a shot where you switched the RAW off.
        if settings.rawAlways && !rawDeclined.isEmpty {
            plan.files.removeAll { $0.file.kind == .raw && $0.reason == .rawAll && rawDeclined.contains($0.shotID) }
        }
        return plan
    }

    // MARK: Importing

    func startImport(_ scope: ImportScope = .normal) async {
        // `isImporting` only turns true in `runEngine`, after the awaits below (exposure checks,
        // the Photos prompt). Without this flag a second tap, or import-on-connect, gets through
        // too and two engines download and save the same files.
        guard !isImporting, !isStartingImport, connection == .connected else { return }
        isStartingImport = true
        defer { isStartingImport = false }
        var plan = makePlan(scope)
        if !plan.needsAnalysis.isEmpty {
            var reports: [String: ExposureReport] = [:]
            for id in plan.needsAnalysis {
                guard let shot = shots.first(where: { $0.id == id }) else { continue }
                if infos[shot.id] == nil { await loadInfo(shot) }
                if let r = await exposureReport(shot, info: infos[shot.id]) { reports[id] = r }
            }
            if !reports.isEmpty { await commitReports(reports) }
            plan = makePlan(scope)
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
        let fixes = self.fixes
        let sink: PhotoLibrarySink = settings.autoFix
            ? AutoFixSink(inner: saver, candidates: fixCandidates()) { item in Task { @MainActor in fixes.add(item) } }
            : saver
        let engine = ImportEngine(journal: journal, source: WiFiCameraSource(client: client), link: link,
                                  sink: sink) { [weak self] event in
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
            // Progress arrives for every network chunk. Publishing each redrew the whole app
            // hundreds of times a second during an import; show it four times a second instead.
            pendingBytes[id] = bytes
            if progressFlush == nil {
                progressFlush = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    guard let self else { return }
                    self.progressFlush = nil
                    let pending = self.pendingBytes
                    self.pendingBytes = [:]
                    let live = self.session.queue.filter { !$0.state.isDone }.map(\.id)
                    var next = self.liveBytes
                    for id in live { if let b = pending[id] { next[id] = b } }
                    if next != self.liveBytes { self.liveBytes = next }
                }
            }
        case .stateChanged(let id, let state):
            if state.isDone { liveBytes[id] = nil; pendingBytes[id] = nil }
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
        rememberLastImport()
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

    // MARK: Auto-fix

    /// Shots in the queue whose DNG comes because the exposure check flagged them (or you picked
    /// the RAW of a flagged shot): auto-fix develops those after they're in Photos.
    private func fixCandidates() -> [String: FixCandidate] {
        var out: [String: FixCandidate] = [:]
        for q in session.queue where q.planned.file.kind == .raw && !q.state.isDone {
            let id = q.planned.shotID
            guard out[id] == nil, let report = session.exposure[id], report.verdict.flagged else { continue }
            let name = shots.first(where: { $0.id == id })?.jpeg?.name
                ?? session.queue.first(where: { $0.planned.shotID == id && $0.planned.file.kind == .jpeg })?.planned.file.name
                ?? q.planned.file.name
            out[id] = FixCandidate(report: report, name: name, captured: infos[id]?.captureDate())
        }
        return out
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
        if settings.matchLibrary != old.matchLibrary {
            if settings.matchLibrary {
                Task { await matchLibrary() }
            } else {
                inLibrary = []
                Store.save(LibraryMatches(cameraID: session.cameraID, files: []), "library-matches.json")
            }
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
