import GRKit
import SwiftUI

/// Screen 1: what's on the camera, newest first, with one Import button.
struct CameraView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var ble: CameraBluetooth
    @State private var showPairing = false

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 3), count: 4)

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                Theme.bg.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if model.connection != .connected || model.shots.isEmpty {
                            ConnectionCard(showPairing: $showPairing)
                        }
                        if model.storages.count > 1 { storagePicker }
                        if !model.shots.isEmpty {
                            filterChips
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
            }
            .navigationDestination(for: String.self) { id in
                PhotoDetailView(shotID: id)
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
                ForEach(AppModel.Filter.allCases) { f in
                    Chip(title: f.rawValue, count: f == .all ? nil : model.count(f), on: model.filter == f) {
                        model.filter = f
                    }
                }
            }
        }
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

    @ViewBuilder private func cell(_ shot: Shot) -> some View {
        if model.selecting {
            Button { model.toggleSelected(shot) } label: { ShotCell(shot: shot) }
                .buttonStyle(.plain)
        } else {
            NavigationLink(value: shot.id) { ShotCell(shot: shot) }
                .buttonStyle(.plain)
        }
    }
}

/// One thumbnail with its badges.
struct ShotCell: View {
    @EnvironmentObject var model: AppModel
    let shot: Shot

    var body: some View {
        let imported = model.isImported(shot)
        Color.clear
            .aspectRatio(2.0 / 3.0, contentMode: .fit)
            .overlay(PreviewImage(file: shot.previewFile, maxPixel: 300).scaledToFill())
            .clipped()
            .overlay(imported ? Theme.bg.opacity(0.55) : Color.clear)
            .overlay(alignment: .topTrailing) { badge.padding(5) }
            .overlay(alignment: .bottomTrailing) {
                if imported {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(Color.white.opacity(0.9), Theme.bg)
                        .padding(5)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if model.selecting {
                    Image(systemName: model.isSelected(shot) ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 17))
                        .foregroundStyle(model.isSelected(shot) ? Theme.accent : Color.white.opacity(0.85))
                        .padding(5)
                }
            }
            .overlay {
                if model.isExcluded(shot) {
                    Image(systemName: "nosign").foregroundStyle(Color.white.opacity(0.8))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 3))
            .contentShape(Rectangle())
    }

    @ViewBuilder private var badge: some View {
        if let b = model.rawBadge(shot) {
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

enum RawBadgeStyle {
    static func symbol(_ b: AppModel.RawBadge) -> String {
        switch b {
        case .over: return "sun.max.fill"
        case .under: return "moon.fill"
        case .picked: return "circle.fill"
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
        case .over: return "on because it's over-exposed"
        case .under: return "on because it's under-exposed"
        case .picked: return "on because you picked it"
        case .always: return "on because Always is on in Settings"
        }
    }
}

/// Loads a camera preview (cached on disk) and shows it.
struct PreviewImage: View {
    @EnvironmentObject var model: AppModel
    let file: CameraFile?
    var maxPixel: CGFloat = 300
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image).resizable()
            } else {
                Theme.surface2
            }
        }
        .task(id: file?.id) {
            guard let file, image == nil else { return }
            guard let data = try? await model.previews.data(for: file, size: .view) else { return }
            let px = maxPixel
            image = await Task.detached(priority: .utility) { ImageTools.thumbnail(data, maxPixel: px) }.value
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
                        Task { await model.startImport() }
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
        var t = selected ? "Import selected: " : "Import "
        t += "\(s.jpegs) JPG"
        if s.raws > 0 { t += " + \(s.raws) RAW" }
        return t
    }
}
