import GRKit
import SwiftUI

/// Cull mode: one photo at a time, like (♥ or flick up) or skip, then import the liked.
/// Likes are journaled as you go, so stopping halfway loses nothing.
struct CullView: View {
    @EnvironmentObject var model: AppModel
    let shots: [Shot]
    /// The grid filter the shots came from ("New").
    let source: String
    let onClose: () -> Void
    @StateObject private var state: ViewerState
    @State private var deck: CullDeck
    @State private var showSummary = false
    @State private var burst = 0

    init(shots: [Shot], source: String, onClose: @escaping () -> Void) {
        self.shots = shots
        self.source = source
        self.onClose = onClose
        _state = StateObject(wrappedValue: ViewerState(index: 0))
        _deck = State(initialValue: CullDeck(ids: shots.map(\.id)))
    }

    private var shot: Shot? { shots.indices.contains(state.index) ? shots[state.index] : nil }
    private var likedCount: Int { deck.likedCount(model.session.selection.liked) }

    var body: some View {
        ZStack {
            PhotoPager(shots: shots, state: state, model: model, onClose: onClose,
                       onFlickUp: { decide(.liked, animated: false) })
                .ignoresSafeArea()
            if let shot, model.isImported(shot), !showSummary {
                // Already imported: dimmed a little, as in the grid.
                Color.black.opacity(0.25).ignoresSafeArea().allowsHitTesting(false)
            }
            HeartBurst(trigger: burst)
            if !state.dragging, !showSummary, let shot {
                VStack(spacing: 0) {
                    topBar(shot)
                    Spacer(minLength: 0)
                    bottom(shot)
                }
                .transition(.opacity)
            }
            if showSummary {
                CullSummary(shots: shots.filter { model.isLiked($0) }, total: shots.count,
                            keepCulling: keepCulling, done: onClose)
                    .transition(.move(edge: .bottom))
            }
        }
        .animation(.easeInOut(duration: 0.18), value: state.dragging)
        .onChange(of: state.index) { _, i in
            // Swiping around moves the deck without deciding.
            if !showSummary, i != deck.index { deck.jump(to: i) }
        }
    }

    // MARK: Actions

    private func decide(_ d: CullDeck.Decision, animated: Bool = true) {
        guard !deck.isFinished else { return }
        model.decide(&deck, d)
        if d == .liked { burst += 1 }
        if deck.isFinished {
            withAnimation(.easeOut(duration: 0.25)) { showSummary = true }
        } else {
            state.pager?.go(to: deck.index, animated: animated)
        }
    }

    private func toggleLike(_ shot: Shot) {
        if model.isLiked(shot) {
            model.setLiked(shot, false)   // came back to a liked one: unlike, stay
        } else {
            decide(.liked)
        }
    }

    private func back() {
        model.back(&deck)
        state.pager?.go(to: min(deck.index, shots.count - 1), animated: true)
    }

    private func keepCulling() {
        deck.jump(to: state.index)
        withAnimation(.easeOut(duration: 0.25)) { showSummary = false }
    }

    /// The top bar's Import button: the end card, without having to reach the last photo.
    private func showImport() {
        withAnimation(.easeOut(duration: 0.25)) { showSummary = true }
    }

    private func close() {
        if likedCount > 0 {
            withAnimation(.easeOut(duration: 0.25)) { showSummary = true }
        } else {
            onClose()
        }
    }

    // MARK: Bars

    private func topBar(_ shot: Shot) -> some View {
        HStack(spacing: 12) {
            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(Color.black.opacity(0.45)))
            }
            .accessibilityLabel(likedCount > 0 ? "Close. Your likes are kept" : "Close")
            Spacer()
            VStack(spacing: 2) {
                Text(shot.previewFile?.name ?? shot.stem).font(.system(size: 15, weight: .semibold))
                    .lineLimit(1).minimumScaleFactor(0.7)
                Text("\(state.index + 1) of \(shots.count) · \(source)")
                    .font(Theme.mono(12))
                    .foregroundStyle(Theme.text2)
                    .lineLimit(1).minimumScaleFactor(0.7)
            }
            Spacer()
            if likedCount > 0 {
                // Always there once something is liked: opens the end card (Import N liked).
                Button(action: showImport) {
                    HStack(spacing: 5) {
                        Image(systemName: "heart.fill")
                        Text("Import \(likedCount) liked")
                            .font(.system(size: 14, weight: .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(Color(hex: 0x140700))
                    .padding(.horizontal, 11)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(Theme.accent))
                }
                .buttonStyle(.plain)
                .fixedSize()
                .accessibilityLabel("Import \(likedCount) liked")
            } else {
                HStack(spacing: 5) {
                    Image(systemName: "heart.fill").foregroundStyle(Theme.accent)
                    Text("0").font(Theme.mono(14, .semibold))
                }
                .foregroundStyle(Theme.text)
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(Capsule().fill(Color.black.opacity(0.45)))
                .accessibilityLabel("0 liked")
            }
        }
        .foregroundStyle(Theme.text)
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 18)
        .background(LinearGradient(colors: [Color.black.opacity(0.65), Color.black.opacity(0)],
                                   startPoint: .top, endPoint: .bottom)
            .ignoresSafeArea(edges: .top))
    }

    private func bottom(_ shot: Shot) -> some View {
        let liked = model.isLiked(shot)
        return VStack(spacing: 14) {
            if let line = ViewerText.details(model.infos[shot.id]) {
                Text(line).font(Theme.mono(12)).foregroundStyle(Theme.text2).lineLimit(1).minimumScaleFactor(0.8)
                    .padding(.horizontal, 16)
            }
            HStack(spacing: 8) {
                if model.isImported(shot) {
                    let inPhotos = model.isOnlyInLibrary(shot)
                    Label(inPhotos ? "In Photos" : "Already imported",
                          systemImage: inPhotos ? "photo.on.rectangle" : "checkmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.text)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Color.black.opacity(0.5)))
                }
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
            }
            .padding(.horizontal, 16)
            strip
            // Skip on the left (an arrow, not an X: it only moves on, it never drops likes),
            // Like on the right (thumb-side), a small Back (undo) between.
            HStack(alignment: .top) {
                RoundAction(symbol: "arrow.right", caption: "Skip", size: 76, fill: Theme.surface2, glass: true) { decide(.skipped) }
                Spacer()
                RoundAction(symbol: "arrow.uturn.backward", caption: "Back", size: 48, glass: true) { back() }
                    .disabled(!deck.canGoBack)
                    .opacity(deck.canGoBack ? 1 : 0.4)
                    .padding(.top, 14)
                Spacer()
                RoundAction(symbol: "heart.fill", caption: liked ? "Liked" : "Like · or flick up", size: 76,
                            fill: liked ? .white : Theme.accent, tint: liked ? Theme.accent : Color(hex: 0x140700)) {
                    toggleLike(shot)
                }
            }
            .padding(.horizontal, 26)
        }
        .padding(.top, 30)
        .padding(.bottom, 8)
        .background(LinearGradient(colors: [Color.black.opacity(0), Color.black.opacity(0.8)],
                                   startPoint: .top, endPoint: .center)
            .ignoresSafeArea(edges: .bottom))
    }

    /// A few thumbnails each side of the current one; hearts on the liked. Tap one to go there.
    private var strip: some View {
        let lo = max(0, state.index - 4), hi = min(shots.count - 1, state.index + 4)
        return HStack(spacing: 4) {
            if lo <= hi {
                ForEach(lo...hi, id: \.self) { i in
                    let s = shots[i]
                    let current = i == state.index
                    Button { state.pager?.go(to: i, animated: true) } label: {
                        PreviewImage(file: s.previewFile, orientation: model.infos[s.id]?.orientation,
                                     store: model.previews, maxPixel: 300)
                            .scaledToFill()
                            .frame(width: current ? 34 : 30, height: 40)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                            .overlay(alignment: .bottomTrailing) {
                                if model.isLiked(s) {
                                    Image(systemName: "heart.fill").font(.system(size: 8)).foregroundStyle(Theme.accent)
                                        .padding(2)
                                }
                            }
                            .overlay(RoundedRectangle(cornerRadius: 5).stroke(current ? Theme.text : .clear, lineWidth: 2)
                                .padding(-2))
                            .opacity(current ? 1 : (model.isLiked(s) ? 0.9 : 0.55))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(height: 44)
    }
}

private struct RoundAction: View {
    let symbol: String
    let caption: String
    let size: CGFloat
    var fill: Color = Color.white.opacity(0.1)
    var tint: Color = Theme.text
    /// Liquid Glass on iOS 26.
    var glass = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: size * 0.38, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: size, height: size)
                    .background(Circle().fill(fill))
                    .overlay(Circle().stroke(Color.white.opacity(fill == Theme.accent || fill == .white ? 0 : 0.18)))
                    .glassCircle(glass)
                Text(caption).font(.system(size: 11)).foregroundStyle(Theme.text2)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(caption)
    }
}

private extension View {
    @ViewBuilder func glassCircle(_ on: Bool) -> some View {
        if on, #available(iOS 26.0, *) {
            self.glassEffect(.regular.interactive(), in: Circle())
        } else {
            self
        }
    }
}

/// The heart that pops on a like.
private struct HeartBurst: View {
    let trigger: Int
    @State private var shown = false

    var body: some View {
        Image(systemName: "heart.fill")
            .font(.system(size: 110))
            .foregroundStyle(Theme.accent)
            .shadow(color: Theme.accent.opacity(0.6), radius: 20)
            .scaleEffect(shown ? 1 : 0.5)
            .opacity(shown ? 0.95 : 0)
            .allowsHitTesting(false)
            .onChange(of: trigger) { _, _ in
                withAnimation(.spring(response: 0.25, dampingFraction: 0.6)) { shown = true }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                    withAnimation(.easeOut(duration: 0.25)) { shown = false }
                }
            }
    }
}

/// The end of a cull: what you liked, and one button to import it.
private struct CullSummary: View {
    @EnvironmentObject var model: AppModel
    let shots: [Shot]
    let total: Int
    let keepCulling: () -> Void
    let done: () -> Void
    @State private var bringRAW = false

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 3), count: 4)

    var body: some View {
        let pending = shots.filter { !model.isImported($0) }
        let summary = model.summary(for: .liked(bringRAW: bringRAW))
        ZStack(alignment: .bottom) {
            Theme.bg.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Button(action: keepCulling) {
                            Label("Keep culling", systemImage: "chevron.left").labelStyle(.titleAndIcon)
                        }
                        Spacer()
                        Button("Done", action: done).fontWeight(.semibold)
                    }
                    .font(.system(size: 16))
                    .foregroundStyle(Theme.accent)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("DONE").font(.system(size: 12, weight: .semibold)).kerning(0.8).foregroundStyle(Theme.text2)
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: "heart.fill").foregroundStyle(Theme.accent)
                            Text("\(shots.count) liked").font(.system(size: 30, weight: .bold))
                            if summary.bytes > 0 {
                                Text("· " + Bytes.format(summary.bytes)).font(.system(size: 20)).foregroundStyle(Theme.text2)
                            }
                        }
                        Text("of \(total) looked at").font(Theme.mono(12)).foregroundStyle(Theme.text2)
                    }
                    if !shots.isEmpty {
                        LazyVGrid(columns: columns, spacing: 3) {
                            ForEach(shots) { s in
                                Color.clear
                                    .aspectRatio(1, contentMode: .fit)
                                    .overlay(PreviewImage(file: s.previewFile, orientation: model.infos[s.id]?.orientation,
                                                          store: model.previews, maxPixel: 300).scaledToFill())
                                    .clipped()
                                    .overlay(model.isImported(s) ? Theme.bg.opacity(0.55) : Color.clear)
                                    .overlay(alignment: .bottomTrailing) {
                                        Image(systemName: model.isImported(s) ? "checkmark.circle.fill" : "heart.fill")
                                            .font(.system(size: 11))
                                            .foregroundStyle(model.isImported(s) ? Theme.ok : Theme.accent)
                                            .shadow(color: .black.opacity(0.6), radius: 2)
                                            .padding(4)
                                    }
                                    .clipShape(RoundedRectangle(cornerRadius: 3))
                                    .contextMenu {
                                        Button(role: .destructive) { model.setLiked(s, false) } label: {
                                            Label("Unlike", systemImage: "heart.slash")
                                        }
                                    }
                            }
                        }
                    }
                    VStack(spacing: 0) {
                        if shots.contains(where: { $0.raw != nil && $0.jpeg != nil }) {
                            Toggle(isOn: $bringRAW) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Bring the RAW too")
                                    Text("For the liked shots only. Off: your RAW rules decide.")
                                        .font(.system(size: 12)).foregroundStyle(Theme.text2)
                                }
                            }
                            .tint(Theme.accent)
                            .padding(.horizontal, 14).padding(.vertical, 11)
                            Divider().overlay(Theme.line)
                        }
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(total - shots.count) not liked")
                                Text("Stay on the camera. Not imported, not deleted.")
                                    .font(.system(size: 12)).foregroundStyle(Theme.text2)
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 14).padding(.vertical, 11)
                    }
                    .background(RoundedRectangle(cornerRadius: 14).fill(Theme.surface))
                }
                .padding(.horizontal, 18)
                .padding(.top, 8)
                .padding(.bottom, 160)
            }
            VStack(spacing: 10) {
                if pending.isEmpty {
                    Text(shots.isEmpty ? "Nothing liked yet." : "Everything you liked is already imported.")
                        .font(.system(size: 14)).foregroundStyle(Theme.text2)
                } else {
                    Button {
                        let scope = AppModel.ImportScope.liked(bringRAW: bringRAW)
                        Task { await model.startImport(scope) }
                        done()
                    } label: {
                        HStack {
                            Text("Import \(pending.count) liked")
                            Spacer()
                            Text("≈ " + Bytes.format(summary.bytes)).font(Theme.mono(13)).opacity(0.75)
                        }
                    }
                    .buttonStyle(DockButtonStyle())
                    .disabled(model.connection != .connected || model.isImporting)
                    Button {
                        model.filter = .liked
                        done()
                    } label: {
                        Text("Review liked")
                    }
                    .buttonStyle(DockButtonStyle(primary: false))
                    Text(model.connection != .connected ? "Connect to the camera to import. Your likes are saved."
                         : model.isImporting ? "An import is running. Your likes are saved for the next one."
                         : "Or later: they stay under ♥ Liked in the grid.")
                        .font(.system(size: 13)).foregroundStyle(Theme.text2)
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 24)
            .padding(.bottom, 10)
            .background(LinearGradient(colors: [Theme.bg.opacity(0), Theme.bg.opacity(0.95), Theme.bg],
                                       startPoint: .top, endPoint: .bottom))
        }
    }
}
