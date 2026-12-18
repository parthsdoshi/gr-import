import GRKit
import SwiftUI

/// What the grid hands the viewer: its shots in grid order, and the one tapped.
struct ViewerRequest: Identifiable {
    let id = UUID()
    let shots: [Shot]
    let start: Int
}

/// Full screen photos: swipe between them, pinch or double-tap to zoom, swipe down to close.
/// A tap hides the bars. The bars show where the shot stands (imported, coming, RAW) and,
/// when you're picking shots, a select button.
struct PhotoViewer: View {
    @EnvironmentObject var model: AppModel
    let shots: [Shot]
    let onClose: () -> Void
    @StateObject private var state: ViewerState
    @State private var infoShot: Shot?

    init(shots: [Shot], start: Int, onClose: @escaping () -> Void) {
        self.shots = shots
        self.onClose = onClose
        _state = StateObject(wrappedValue: ViewerState(index: start))
    }

    private var shot: Shot? { shots.indices.contains(state.index) ? shots[state.index] : nil }
    private var showChrome: Bool { !state.chromeHidden && !state.dragging }

    var body: some View {
        ZStack {
            PhotoPager(shots: shots, state: state, model: model, onClose: onClose)
                .ignoresSafeArea()
            if showChrome, let shot {
                VStack(spacing: 0) {
                    topBar(shot)
                    Spacer(minLength: 0)
                    bottomBar(shot)
                }
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.18), value: showChrome)
        .statusBarHidden(!showChrome)
        .sheet(item: $infoShot) { s in
            NavigationStack {
                PhotoDetailView(shotID: s.id)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("Done") { infoShot = nil }
                        }
                    }
            }
            .environmentObject(model)
        }
    }

    // MARK: Bars

    private func topBar(_ shot: Shot) -> some View {
        HStack(spacing: 12) {
            CircleButton(symbol: "xmark", label: "Close") { onClose() }
            Spacer()
            VStack(spacing: 2) {
                Text(shot.previewFile?.name ?? shot.stem)
                    .font(.system(size: 15, weight: .semibold))
                Text("\(state.index + 1) of \(shots.count)")
                    .font(Theme.mono(12))
                    .foregroundStyle(Theme.text2)
            }
            Spacer()
            CircleButton(symbol: "info", label: "Exposure and import options") { infoShot = shot }
        }
        .foregroundStyle(Theme.text)
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 18)
        .background(LinearGradient(colors: [Color.black.opacity(0.65), Color.black.opacity(0)],
                                   startPoint: .top, endPoint: .bottom)
            .ignoresSafeArea(edges: .top))
    }

    private func bottomBar(_ shot: Shot) -> some View {
        let status = ShotImportStatus.compute(
            shotID: shot.id,
            imported: model.isImported(shot),
            onlyInLibrary: model.isOnlyInLibrary(shot),
            excluded: model.isExcluded(shot),
            queue: model.session.queue,
            liveBytes: model.liveBytes)
        let info = model.infos[shot.id]
        return HStack(alignment: .bottom, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    StatusChip(status: status)
                    if shot.jpeg == nil, shot.movie != nil {
                        Label("Video", systemImage: "video.fill").font(.system(size: 12)).foregroundStyle(Theme.text2)
                    }
                    if state.loadingFull {
                        ProgressView().controlSize(.mini).tint(Theme.text2)
                    }
                }
                if let line = ViewerText.details(info) {
                    Text(line)
                        .font(Theme.mono(12))
                        .foregroundStyle(Theme.text2)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                if let raw = model.rawChoice(shot) {
                    Text("RAW · " + RawBadgeStyle.explain(raw))
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.text2)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
            }
            Spacer(minLength: 0)
            VStack(alignment: .trailing, spacing: 8) {
                if let raw = model.rawChoice(shot) {
                    RawSwitch(choice: raw) { model.setRAW(shot, on: !raw.on) }
                        .contextMenu {
                            if raw.byYou {
                                Button { model.resetRAW(shot) } label: {
                                    Label("Let the app decide", systemImage: "arrow.uturn.backward")
                                }
                            }
                        }
                }
                if model.selecting || !model.session.selection.shots.isEmpty {
                    SelectToggle(selected: model.isSelected(shot)) { model.toggleSelected(shot) }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 28)
        .padding(.bottom, 10)
        .background(LinearGradient(colors: [Color.black.opacity(0), Color.black.opacity(0.7)],
                                   startPoint: .top, endPoint: .bottom)
            .ignoresSafeArea(edges: .bottom))
    }
}

private struct CircleButton: View {
    let symbol: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 36, height: 36)
                .background(Circle().fill(Color.black.opacity(0.45)))
        }
        .accessibilityLabel(label)
    }
}

/// The shot's RAW switch: tap to bring the DNG or leave it on the camera. Says whether that's the
/// auto rule's call (with its reason's symbol) or yours.
struct RawSwitch: View {
    let choice: AppModel.RawChoice
    let action: () -> Void

    private var tint: Color {
        if choice.byYou { return Theme.accent }
        if let a = choice.auto { return RawBadgeStyle.color(a) }
        return Color.white.opacity(0.9)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: choice.on ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 18))
                    .foregroundStyle(choice.on ? tint : Color.white.opacity(0.9))
                Text("RAW").font(.system(size: 14, weight: .semibold))
                HStack(spacing: 2) {
                    if choice.byYou {
                        Image(systemName: RawBadgeStyle.symbol(.picked))
                        Text("YOU")
                    } else {
                        if choice.on, let a = choice.auto { Image(systemName: RawBadgeStyle.symbol(a)) }
                        Text("AUTO")
                    }
                }
                .font(Theme.mono(11))
                .foregroundStyle(choice.byYou || choice.on ? tint : Theme.text2)
            }
            .foregroundStyle(Theme.text)
            .padding(.leading, 8)
            .padding(.trailing, 12)
            .padding(.vertical, 5)
            .background(Capsule().fill(Color.black.opacity(0.45)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("RAW")
        .accessibilityValue(RawBadgeStyle.explain(choice))
        .accessibilityAddTraits(choice.on ? .isSelected : [])
    }
}

private struct SelectToggle: View {
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(selected ? "Selected" : "Select").font(.system(size: 14, weight: .medium))
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 24))
                    .foregroundStyle(selected ? Theme.accent : Color.white.opacity(0.9))
            }
            .foregroundStyle(Theme.text)
            .padding(.leading, 12)
            .padding(.trailing, 6)
            .padding(.vertical, 5)
            .background(Capsule().fill(Color.black.opacity(0.45)))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct StatusChip: View {
    let status: ShotImportStatus

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
            Text(text)
        }
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(color)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Capsule().fill(Color.black.opacity(0.5)))
    }

    private var symbol: String {
        switch status {
        case .imported: return "checkmark.circle.fill"
        case .inLibrary: return "photo.circle.fill"
        case .importing: return "arrow.down.circle.fill"
        case .queued: return "clock"
        case .failed: return "exclamationmark.triangle.fill"
        case .excluded: return "nosign"
        case .notImported: return "circle.dashed"
        }
    }

    private var text: String {
        switch status {
        case .imported: return "Imported"
        case .inLibrary: return "Already in Photos"
        case .importing(let f?): return "Importing \(Int((f * 100).rounded()))%"
        case .importing(nil): return "Importing"
        case .queued: return "Waiting to import"
        case .failed: return "Didn't import"
        case .excluded: return "Won't import"
        case .notImported: return "Not imported"
        }
    }

    private var color: Color {
        switch status {
        case .imported, .inLibrary: return Theme.ok
        case .importing, .queued: return Theme.accent
        case .failed: return Theme.hot
        case .excluded, .notImported: return Theme.text2
        }
    }
}

enum ViewerText {
    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    /// "ISO 200 · f/2.8 · 1/250 · +0.3 EV"
    static func exif(_ i: PhotoInfo) -> String {
        var parts: [String] = []
        if let s = i.sv { parts.append("ISO \(s)") }
        if let a = i.av { parts.append(a.hasPrefix("F") ? a : "f/\(a)") }
        if let t = i.tv { parts.append(t) }
        if let x = i.xv, x != "0.0", x != "0" { parts.append("\(x) EV") }
        return parts.joined(separator: " · ")
    }

    /// Capture time and exposure, for the viewer's bottom bar.
    static func details(_ i: PhotoInfo?) -> String? {
        guard let i else { return nil }
        var parts: [String] = []
        if let d = i.captureDate() { parts.append(timeFormatter.string(from: d)) }
        let e = exif(i)
        if !e.isEmpty { parts.append(e) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
