import GRKit
import SwiftUI

/// Screen 1: what's on the camera, newest first, with one Import button.
struct CameraView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var ble: CameraBluetooth
    @State private var showPairing = false
    @State private var cover: Cover?

    /// What's full screen over the grid.
    private enum Cover: Identifiable {
        case viewer(ViewerRequest)
        case cull(ViewerRequest, source: String)
        var id: UUID {
            switch self {
            case .viewer(let r), .cull(let r, _): return r.id
            }
        }
    }

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 3), count: 4)

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                Theme.bg.ignoresSafeArea()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        FixBanner(fixes: model.fixes) { model.showFixes = true }
                        if model.connection != .connected || model.shots.isEmpty {
                            ConnectionCard(showPairing: $showPairing)
                        }
                        if model.storages.count > 1 { storagePicker }
                        if !model.shots.isEmpty {
                            filterChips
                            newSinceNote
                            libraryNote
                            cardBanner
                            ForEach(model.sections) { section in
                                sectionView(section)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 110)
                }
                .refreshable {
                    if model.connection == .connected { await model.refreshListing() } else { model.connect() }
                }
                ImportDock()
            }
            .navigationTitle(model.cameraName)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { ConnectionPill() }
                ToolbarItem(placement: .topBarLeading) {
                    if !model.shots.isEmpty {
                        Button(model.selecting ? "Done" : "Select") {
                            model.selecting.toggle()
                        }
                    }
                }
                ToolbarItem(placement: .principal) {
                    if !model.shots.isEmpty && !model.selecting {
                        Button { openCull() } label: { Label("Cull", systemImage: "heart") .labelStyle(.titleAndIcon) }
                            .font(.system(size: 16))
                    }
                }
            }
            .fullScreenCover(item: $cover) { cover in
                Group {
                    switch cover {
                    case .viewer(let r):
                        PhotoViewer(shots: r.shots, start: r.start) { closeCover() }
                    case .cull(let r, let source):
                        CullView(shots: r.shots, source: source) { closeCover() }
                    }
                }
                .environmentObject(model)
                .presentationBackground(.clear)   // the grid shows through as you swipe down
            }
            .sheet(isPresented: $showPairing) {
                PairingView().environmentObject(model).environmentObject(ble)
            }
        }
    }

    private var storagePicker: some View {
        Picker("Storage", selection: Binding(
            get: { model.storage ?? model.storages.first ?? StorageSlot.sd },
            set: { model.storage = $0 }
        )) {
            ForEach(model.storages, id: \.self) { s in
                Text("\(s.label) · \(model.shots.filter { $0.storage == s }.count)").tag(s)
            }
        }
        .pickerStyle(.segmented)
    }

    private var filterChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                // Liked only once there are likes (cull mode).
                ForEach(AppModel.Filter.allCases.filter { $0 != .liked || model.filter == .liked || model.count(.liked) > 0 }) { f in
                    Chip(title: f == .liked ? "♥ Liked" : f.rawValue, count: f == .all ? nil : model.count(f), on: model.filter == f) {
                        model.filter = f
                    }
                }
            }
        }
    }

    /// Camera-roll matching: a prompt when Photos access is too narrow to find shots imported by
    /// other apps, otherwise how many were found.
    @ViewBuilder private var libraryNote: some View {
        let access = model.libraryAccess
        if model.settings.matchLibrary && (access == .limited || access == .denied) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "photo.on.rectangle.angled").foregroundStyle(Theme.accent)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Can't check Photos for these shots").font(.system(size: 15, weight: .semibold))
                        Text(access == .limited
                             ? "GR Import can only see the photos you picked, so shots you already imported with GR WORLD or another app show as new. Allow full access to skip them."
                             : "GR Import can't read your photo library, so shots you already imported with GR WORLD or another app show as new. Allow full access to skip them.")
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.text2)
                    }
                }
                HStack(spacing: 10) {
                    Button("Allow full access") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                    .buttonStyle(.borderedProminent)
                    Button("Don't check") { model.settings.matchLibrary = false }
                        .buttonStyle(.bordered)
                }
                .font(.system(size: 14, weight: .semibold))
            }
            .card()
        } else if model.settings.matchLibrary && model.inPhotosCount > 0 {
            let n = model.inPhotosCount
            Label("\(n) \(n == 1 ? "shot is" : "shots are") already in Photos (from another app), so \(n == 1 ? "it's" : "they're") skipped. See them under Imported.",
                  systemImage: "photo.on.rectangle")
                .font(.system(size: 13))
                .foregroundStyle(Theme.text2)
        }
    }

    /// In New: what "since the last import" means right now, and the switch to show every shot
    /// not imported yet.
    @ViewBuilder private var newSinceNote: some View {
        let since = model.newSince
        let older = model.olderNotImportedCount
        if model.filter == .new && since.hasCutoff && (older > 0 || model.showAllNew) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: model.showAllNew ? "tray.full" : "clock.arrow.circlepath")
                    .foregroundStyle(Theme.accent)
                Text(newSinceText(since, older: older))
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.text2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(model.showAllNew ? "Since last import" : "Show all") {
                    model.showAllNew.toggle()
                }
                .font(.system(size: 13, weight: .semibold))
                .buttonStyle(.bordered)
            }
        }
    }

    private static let cutoffFormatter: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("EEE d MMM jmm")
        return f
    }()

    private func newSinceText(_ since: NewSince.Result, older: Int) -> String {
        if model.showAllNew {
            return "Showing every shot not imported yet, including \(older) from before your last import."
        }
        let when = since.cutoff.map { " (\(Self.cutoffFormatter.string(from: $0)))" } ?? ""
        let from = since.fromPhotos ? "the newest shot already in Photos\(when)" : "your last import\(when)"
        return "Shots since \(from). \(older) older \(older == 1 ? "shot isn't" : "shots aren't") imported."
    }

    @ViewBuilder private var cardBanner: some View {
        let status = model.cardStatus
        if status.isFullyImported() && !model.isImporting {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "checkmark.seal.fill").foregroundStyle(Theme.ok)
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(status.storage?.label ?? "Card") fully imported").font(.system(size: 15, weight: .semibold))
                    Text(status.skippedRAW > 0
                         ? "Every shot is in Photos (\(status.skippedRAW) DNGs skipped by your rules). It's safe to format it on the camera."
                         : "Every shot is in Photos. It's safe to format it on the camera.")
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.text2)
                }
            }
            .card()
        }
    }

    private func sectionView(_ section: AppModel.DaySection) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(section.title)
                Spacer()
                Text("\(section.shots.count)").font(Theme.mono(12))
            }
            .font(.system(size: 13))
            .foregroundStyle(Theme.text2)
            .padding(.top, 6)
            LazyVGrid(columns: columns, spacing: 3) {
                ForEach(section.shots) { shot in
                    cell(shot)
                }
            }
        }
    }

    /// Opens the viewer on `shot`, paging through the grid as it is now (filter, storage and order).
    /// The viewer fades itself in and out, so the cover's own slide is turned off.
    private func openViewer(_ shot: Shot) {
        let list = model.sections.flatMap(\.shots)
        guard let start = list.firstIndex(where: { $0.id == shot.id }) else { return }
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) { cover = .viewer(ViewerRequest(shots: list, start: start)) }
    }

    /// Cull mode over the grid's shots as they are now, newest first.
    private func openCull() {
        let list = model.sections.flatMap(\.shots)
        guard !list.isEmpty else { return }
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) { cover = .cull(ViewerRequest(shots: list, start: 0), source: model.filter.rawValue) }
    }

    private func closeCover() {
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) { cover = nil }
    }

    @ViewBuilder private func cell(_ shot: Shot) -> some View {
        let state = ShotCell.Values(
            shot: shot,
            orientation: model.infos[shot.id]?.orientation,
            imported: model.isImported(shot),
            inLibrary: model.isOnlyInLibrary(shot),
            selecting: model.selecting,
            selected: model.isSelected(shot),
            excluded: model.isExcluded(shot),
            raw: model.rawChoice(shot),
            liked: model.isLiked(shot)
        )
        Button {
            if model.selecting { model.toggleSelected(shot) } else { openViewer(shot) }
        } label: {
            ShotCell(state: state, store: model.previews).equatable()
        }
        .buttonStyle(.plain)
        // Long press pops the photo out, as in Photos. Handy while selecting, where a tap selects.
        .contextMenu {
            Button { openViewer(shot) } label: { Label("Open", systemImage: "arrow.up.left.and.arrow.down.right") }
            Button { model.toggleSelected(shot) } label: {
                if state.selected {
                    Label("Deselect", systemImage: "circle")
                } else {
                    Label("Select", systemImage: "checkmark.circle")
                }
            }
            if let raw = state.raw, !state.imported {
                Button { model.setRAW(shot, on: !raw.on) } label: {
                    if raw.on {
                        Label("Don't bring the RAW", systemImage: "square.stack.fill")
                    } else {
                        Label("Bring the RAW", systemImage: "square.stack")
                    }
                }
                if raw.byYou {
                    Button { model.resetRAW(shot) } label: {
                        Label("RAW: let the app decide", systemImage: "arrow.uturn.backward")
                    }
                }
            }
        } preview: {
            ShotPeek(file: shot.previewFile, orientation: state.orientation, store: model.previews)
        }
    }
}

/// One thumbnail with its badges.
///
/// Takes plain values instead of observing the whole model, and is `Equatable`, so a change
/// elsewhere (an info arriving for another shot, download progress) doesn't redraw every cell.
struct ShotCell: View, Equatable {
    struct Values: Equatable {
        var shot: Shot
        var orientation: Int?
        var imported: Bool
        /// Counted as imported because it was found in Photos, not imported by this app.
        var inLibrary: Bool
        var selecting: Bool
        var selected: Bool
        var excluded: Bool
        /// The DNG's fate and who decided it (nil: no DNG to decide about).
        var raw: AppModel.RawChoice?
        /// Hearted in cull mode.
        var liked = false
    }

    let state: Values
    let store: PreviewStore

    static func == (a: ShotCell, b: ShotCell) -> Bool { a.state == b.state && a.store === b.store }

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay(PreviewImage(file: state.shot.previewFile, orientation: state.orientation, store: store, maxPixel: 300)
                .scaledToFill())
            .clipped()
            .overlay(state.imported ? Theme.bg.opacity(0.55) : Color.clear)
            .overlay(alignment: .topTrailing) { badge.padding(5) }
            .overlay(alignment: .bottomTrailing) {
                if state.imported {
                    // Where it already is: imported by this app, or found in Photos (another app).
                    HStack(spacing: 2) {
                        Image(systemName: state.inLibrary ? "photo.on.rectangle" : "checkmark")
                        if !state.selecting { Text(state.inLibrary ? "In Photos" : "Imported") }
                    }
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.65)))
                    .padding(5)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if state.selecting {
                    Image(systemName: state.selected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 17))
                        .foregroundStyle(state.selected ? Theme.accent : Color.white.opacity(0.85))
                        .padding(5)
                } else if state.liked {
                    Image(systemName: "heart.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.accent)
                        .shadow(color: .black.opacity(0.6), radius: 2)
                        .padding(5)
                }
            }
            .overlay {
                if state.excluded {
                    Image(systemName: "nosign").foregroundStyle(Color.white.opacity(0.8))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 3))
            .contentShape(Rectangle())
    }

    /// RAW coming by the auto rule: its reason's symbol and colour on black. By you: a person on
    /// an accent tag. Switched off by you: struck through.
    @ViewBuilder private var badge: some View {
        if let r = state.raw, !state.imported {
            if r.byYou {
                HStack(spacing: 2) {
                    Image(systemName: RawBadgeStyle.symbol(.picked))
                    Text("RAW").strikethrough(!r.on)
                }
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(r.on ? Color.black : Theme.text2)
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 4).fill(r.on ? Theme.accent : Color.black.opacity(0.6)))
            } else if r.on, let b = r.auto {
                HStack(spacing: 2) {
                    Image(systemName: RawBadgeStyle.symbol(b))
                    Text("RAW")
                }
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(RawBadgeStyle.color(b))
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.6)))
            }
        }
    }
}

enum RawBadgeStyle {
    static func symbol(_ b: AppModel.RawBadge) -> String {
        switch b {
        case .over: return "sun.max.fill"
        case .under: return "moon.fill"
        case .picked: return "person.fill"
        case .always: return "square.stack.fill"
        }
    }

    static func color(_ b: AppModel.RawBadge) -> Color {
        switch b {
        case .over: return Theme.hot
        case .under: return Theme.cold
        case .picked: return Theme.accent
        case .always: return Theme.text2
        }
    }

    static func reason(_ b: AppModel.RawBadge) -> String {
        switch b {
        case .over: return "it's over-exposed"
        case .under: return "it's under-exposed"
        case .picked: return "you picked it"
        case .always: return "Always is on in Settings"
        }
    }

    /// One line on who decided the DNG and why, e.g. "Auto: on, it's over-exposed".
    static func explain(_ c: AppModel.RawChoice) -> String {
        let auto: String
        if !c.autoKnown {
            auto = "still checking the exposure"
        } else if let a = c.auto {
            auto = "on, " + reason(a)
        } else {
            auto = "off, the exposure is fine"
        }
        guard c.byYou else { return "Auto: " + auto }
        return (c.on ? "You: on" : "You: off") + " (auto: " + auto + ")"
    }
}

/// The long-press preview: the shot at the camera preview's size, shaped to the photo.
struct ShotPeek: View {
    let file: CameraFile?
    let orientation: Int?
    let store: PreviewStore

    var body: some View {
        let portrait = PreviewOrientation.isQuarterTurn(orientation ?? 1)
        PreviewImage(file: file, orientation: orientation, store: store, maxPixel: 1200, fallbackPixel: 300)
            .aspectRatio(portrait ? 2.0 / 3.0 : 3.0 / 2.0, contentMode: .fit)
            .frame(width: portrait ? 300 : 370)
    }
}

/// Loads a camera preview (cached on disk and, decoded, in memory) and shows it upright.
///
/// `orientation` is the photo's EXIF orientation from `/info`. The camera's preview JPEG has none
/// of its own, so without it a portrait shot shows on its side.
struct PreviewImage: View {
    let file: CameraFile?
    var orientation: Int?
    let store: PreviewStore
    var maxPixel: CGFloat = 300
    @State private var decoded: DecodedPreview?
    @State private var decodedID: String?
    /// Showing a smaller cached copy while the `maxPixel` one loads.
    @State private var isFallback = false

    init(file: CameraFile?, orientation: Int? = nil, store: PreviewStore, maxPixel: CGFloat = 300,
         fallbackPixel: CGFloat? = nil) {
        self.file = file
        self.orientation = orientation
        self.store = store
        self.maxPixel = maxPixel
        // A cell scrolled back into view shows its picture in the first frame.
        if let file, let hit = DecodedPreviews.shared.get(file, maxPixel: maxPixel) {
            _decoded = State(initialValue: hit)
            _decodedID = State(initialValue: file.id)
        } else if let file, let fallbackPixel, let hit = DecodedPreviews.shared.get(file, maxPixel: fallbackPixel) {
            // Already decoded for the grid: show it at once, then the sharper one.
            _decoded = State(initialValue: hit)
            _decodedID = State(initialValue: file.id)
            _isFallback = State(initialValue: true)
        }
    }

    var body: some View {
        ZStack {
            if let decoded, decodedID == file?.id {
                Image(decorative: decoded.image, scale: 1,
                      orientation: ImageTools.orientation(decoded.pendingOrientation(info: orientation)))
                    .resizable()
            } else {
                Theme.surface2
            }
        }
        .task(id: file?.id) {
            guard let file else { decoded = nil; decodedID = nil; return }
            if decodedID == file.id, decoded != nil, !isFallback { return }
            if let hit = DecodedPreviews.shared.get(file, maxPixel: maxPixel) {
                decoded = hit; decodedID = file.id; isFallback = false
                return
            }
            guard let data = try? await store.data(for: file, size: .view), !Task.isCancelled else { return }
            let px = maxPixel
            guard let d = await Task.detached(priority: .userInitiated, operation: { ImageTools.thumbnail(data, maxPixel: px) }).value
            else { return }
            DecodedPreviews.shared.set(d, file, maxPixel: px)
            decoded = d
            decodedID = file.id
            isFallback = false
        }
    }
}

/// "● Connected · 82%" in the navigation bar.
struct ConnectionPill: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(model.connection == .connected ? Theme.ok : (model.connection.isBusy ? Theme.hot : Theme.text3))
                .frame(width: 7, height: 7)
            if model.connection == .connected, let b = model.props?.battery {
                Text("\(b)%").font(Theme.mono(12.5))
            } else {
                Text(model.connection == .connected ? "Connected" : (model.connection.isBusy ? "Connecting" : "Offline"))
                    .font(.system(size: 12.5))
            }
        }
        .foregroundStyle(Theme.text2)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Capsule().fill(Theme.surface))
        .overlay(Capsule().stroke(Theme.line))
    }
}

/// Shown until the camera is connected: what's happening, or how to connect.
struct ConnectionCard: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var ble: CameraBluetooth
    @Binding var showPairing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.connection.isBusy {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(model.connection.label).font(.system(size: 15, weight: .semibold))
                }
                Text("Leave the camera on or off: the app wakes it over Bluetooth and joins its Wi-Fi.")
                    .font(.system(size: 13)).foregroundStyle(Theme.text2)
            } else if !ble.isPaired {
                Text("Pair your GR").font(.system(size: 17, weight: .semibold))
                Text("Pair once over Bluetooth. After that the app wakes the camera, turns its Wi-Fi on and joins it by itself.")
                    .font(.system(size: 13)).foregroundStyle(Theme.text2)
                Button("Pair camera") { showPairing = true }
                    .buttonStyle(DockButtonStyle())
                Button("I'm already on the camera's Wi-Fi") { model.connect() }
                    .font(.system(size: 14))
                    .frame(maxWidth: .infinity)
            } else if model.connection == .connected {
                Text("No photos on this camera yet.").font(.system(size: 15, weight: .semibold))
            } else {
                Text(model.connection.label).font(.system(size: 15, weight: .semibold))
                Text("Turn the camera on if it's in a bag pocket out of Bluetooth range, then try again.")
                    .font(.system(size: 13)).foregroundStyle(Theme.text2)
                Button("Connect") { model.connect() }
                    .buttonStyle(DockButtonStyle())
            }
        }
        .card()
        .padding(.top, 8)
    }
}

/// The sticky Import button (or the running import's progress).
struct ImportDock: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack {
            if model.isImporting || model.hasResumableWork {
                Button { model.showImporting = true } label: {
                    HStack {
                        Text(model.isImporting ? "Importing" : "Import paused")
                        Spacer()
                        Text(progressText).font(Theme.mono(13))
                    }
                }
                .buttonStyle(DockButtonStyle(primary: false))
            } else if model.failedCount > 0 {
                Button { model.showImporting = true } label: {
                    HStack {
                        Text("\(model.failedCount) files didn't import")
                        Spacer()
                        Image(systemName: "chevron.up")
                    }
                }
                .buttonStyle(DockButtonStyle(primary: false))
            } else if model.connection == .connected {
                let s = model.planSummary
                if !s.isEmpty {
                    Button {
                        Task { await model.startImport(model.dockScope) }
                    } label: {
                        HStack {
                            Text(title(s))
                            Spacer()
                            Text("≈ " + Bytes.format(s.bytes)).font(Theme.mono(13)).opacity(0.75)
                        }
                    }
                    .buttonStyle(DockButtonStyle())
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 24)
        .padding(.bottom, 10)
        .background(LinearGradient(colors: [Theme.bg.opacity(0), Theme.bg.opacity(0.95), Theme.bg],
                                   startPoint: .top, endPoint: .bottom))
    }

    private var progressText: String {
        let done = model.session.queue.filter { $0.state.isDone }.count
        return "\(done)/\(model.session.queue.count)"
    }

    private func title(_ s: AppModel.PlanSummary) -> String {
        let selected = !model.session.selection.shots.isEmpty
        var t = model.filter == .liked ? "Import liked: " : (selected ? "Import selected: " : "Import ")
        t += "\(s.jpegs) JPG"
        if s.raws > 0 { t += " + \(s.raws) RAW" }
        return t
    }
}
