import GRKit
import SwiftUI

/// The "Auto-fixed" review list: each flagged shot developed from its DNG, before/after, light
/// sliders, Accept or Revert, then one "Save N as HEIC".
struct AutoFixView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var fixes: FixStore
    @Environment(\.dismiss) private var dismiss
    @State private var expanded: String?

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                if fixes.queue.items.isEmpty {
                    empty
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            Text(subtitle)
                                .font(.system(size: 14))
                                .foregroundStyle(Theme.text2)
                                .padding(.horizontal, 4)
                            ForEach(fixes.queue.sorted) { item in
                                FixRow(fixes: fixes, item: item, expanded: Binding(
                                    get: { expanded == item.id },
                                    set: { expanded = $0 ? item.id : nil }
                                ))
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 120)
                    }
                }
            }
            .navigationTitle("Auto-fixed")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("Accept all", systemImage: "checkmark.circle") { fixes.acceptAll() }
                            .disabled(fixes.queue.pending.isEmpty)
                        Button("Clear saved and reverted", systemImage: "tray") { fixes.clearDone() }
                            .disabled(fixes.queue.done.isEmpty)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
            .safeAreaInset(edge: .bottom) { dock }
            .alert("Auto-fix", isPresented: Binding(
                get: { fixes.errorMessage != nil },
                set: { if !$0 { fixes.errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) { fixes.errorMessage = nil }
            } message: {
                Text(fixes.errorMessage ?? "")
            }
        }
        .preferredColorScheme(.dark)
    }

    private var subtitle: String {
        let n = fixes.queue.items.count
        return "\(n) \(n == 1 ? "shot" : "shots") developed from RAW. Drag across a photo to compare with the camera JPEG."
    }

    private var empty: some View {
        VStack(spacing: 10) {
            Image(systemName: "wand.and.stars").font(.system(size: 34)).foregroundStyle(Theme.text3)
            Text("Nothing to review").font(.system(size: 17, weight: .semibold))
            Text("Over- and under-exposed shots imported with their RAW show up here, developed on your phone.")
                .font(.system(size: 14))
                .foregroundStyle(Theme.text2)
                .multilineTextAlignment(.center)
        }
        .padding(32)
    }

    @ViewBuilder private var dock: some View {
        let accepted = fixes.queue.accepted.count
        let pending = fixes.queue.pending.count
        if fixes.saving != nil || accepted > 0 || pending > 0 {
            HStack(spacing: 10) {
                if let s = fixes.saving {
                    HStack(spacing: 10) {
                        ProgressView().tint(Theme.text)
                        Text("Saving \(min(s.done + 1, s.total)) of \(s.total)…")
                    }
                    .frame(maxWidth: .infinity)
                    .font(.system(size: 17, weight: .bold))
                    .padding(.vertical, 15)
                    .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.surface2))
                } else {
                    if pending > 0 {
                        Button("Accept all") { fixes.acceptAll() }
                            .buttonStyle(DockButtonStyle(primary: accepted == 0))
                            .frame(maxWidth: accepted == 0 ? .infinity : 130)
                    }
                    if accepted > 0 {
                        Button("Save \(accepted) as \(model.settings.fixOutput.format.label)") {
                            let output = model.settings.fixOutput
                            Task { await fixes.saveAccepted(output) }
                        }
                        .buttonStyle(DockButtonStyle())
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 6)
            .background(.ultraThinMaterial)
        }
    }
}

/// One shot: before/after, what was flagged, the sliders (tap to open), Accept / Revert.
struct FixRow: View {
    @ObservedObject var fixes: FixStore
    let item: FixItem
    @Binding var expanded: Bool
    /// The recipe on screen; written to the store when a slider is let go.
    @State private var recipe: FixRecipe
    @State private var showMore = false

    init(fixes: FixStore, item: FixItem, expanded: Binding<Bool>) {
        self.fixes = fixes
        self.item = item
        self._expanded = expanded
        self._recipe = State(initialValue: item.recipe)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            BeforeAfterView(fixes: fixes, item: item, recipe: recipe)
                .opacity(item.state == .reverted ? 0.55 : 1)
            Button { withAnimation(.snappy) { expanded.toggle() } } label: { header }
                .buttonStyle(.plain)
            if expanded { sliders }
            actions
        }
        .card(border: item.state == .accepted ? Theme.accent.opacity(0.6) : Theme.line)
        .onChange(of: item.recipe) { _, new in if new != recipe { recipe = new } }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(item.name).font(Theme.mono(13, .semibold)).foregroundStyle(Theme.text)
                    verdictLabel
                }
                Text(recipe.summary).font(Theme.mono(12)).foregroundStyle(Theme.text2)
                if let reason = item.reasons.first {
                    Text(reason).font(.system(size: 12)).foregroundStyle(Theme.text3)
                }
            }
            Spacer()
            Image(systemName: "slider.horizontal.3")
                .foregroundStyle(expanded ? Theme.accent : Theme.text2)
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder private var verdictLabel: some View {
        switch item.verdict {
        case .over:
            Label("OVER", systemImage: "sun.max.fill").font(Theme.mono(11)).foregroundStyle(Theme.hot)
        case .under:
            Label("UNDER", systemImage: "moon.fill").font(Theme.mono(11)).foregroundStyle(Theme.cold)
        default:
            EmptyView()
        }
    }

    private var sliders: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach([FixRecipe.Slider.exposure, .highlights, .shadows]) { s in sliderRow(s) }
            if showMore {
                ForEach([FixRecipe.Slider.warmth, .tint, .noise]) { s in sliderRow(s) }
                Toggle(isOn: Binding(get: { recipe.auto }, set: { recipe.auto = $0; commit() })) {
                    Text("Auto enhance").font(.system(size: 14))
                }
                .tint(Theme.accent)
            }
            HStack {
                Button(showMore ? "Fewer" : "Warmth, tint, noise…") { withAnimation(.snappy) { showMore.toggle() } }
                Spacer()
                if recipe != item.suggested {
                    Button("Reset") { recipe = item.suggested; commit() }
                }
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Theme.text2)
        }
        .padding(.top, 2)
    }

    private func sliderRow(_ s: FixRecipe.Slider) -> some View {
        VStack(spacing: 2) {
            HStack {
                Text(s.title).font(.system(size: 14))
                Spacer()
                Text(s.label(recipe[s])).font(Theme.mono(12)).foregroundStyle(Theme.text2)
            }
            Slider(value: Binding(get: { recipe[s] }, set: { recipe[s] = $0 }),
                   in: s.range, step: s == .exposure ? 0.1 : 0.05,
                   onEditingChanged: { editing in if !editing { commit() } })
            .tint(Theme.accent)
        }
    }

    private func commit() {
        if recipe != item.recipe { fixes.setRecipe(item.id, recipe) }
    }

    @ViewBuilder private var actions: some View {
        HStack(spacing: 10) {
            switch item.state {
            case .pending:
                capsule("Accept", systemImage: "checkmark", primary: true) { commit(); fixes.accept(item.id) }
                capsule("Revert", systemImage: "arrow.uturn.backward", primary: false) { Task { await fixes.revert(item.id) } }
            case .accepted:
                status("Accepted · saves with the others", "checkmark.circle.fill", Theme.accent)
                Spacer()
                capsule("Revert", systemImage: "arrow.uturn.backward", primary: false) { Task { await fixes.revert(item.id) } }
            case .saved(_, let destination):
                status(destination == .editOriginal ? "Saved to Photos (as an edit)" : "Saved to Photos (new photo)",
                       "checkmark.seal.fill", Theme.ok)
                Spacer()
                capsule("Revert", systemImage: "arrow.uturn.backward", primary: false) { Task { await fixes.revert(item.id) } }
            case .reverted:
                status("Kept the camera JPEG", "arrow.uturn.backward.circle", Theme.text2)
                Spacer()
                capsule("Accept", systemImage: "checkmark", primary: true) { commit(); fixes.accept(item.id) }
            }
        }
        .disabled(fixes.saving != nil)
    }

    private func status(_ text: String, _ symbol: String, _ color: Color) -> some View {
        Label(text, systemImage: symbol)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(color)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
    }

    private func capsule(_ title: String, systemImage: String, primary: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(primary ? Color(hex: 0x140700) : Theme.text)
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(Capsule().fill(primary ? Theme.accent : Theme.surface2))
        }
        .buttonStyle(.plain)
    }
}

/// The camera JPEG and the fix, one over the other, split by a divider: drag its handle, or tap
/// where it should go.
struct BeforeAfterView: View {
    @ObservedObject var fixes: FixStore
    let item: FixItem
    let recipe: FixRecipe
    @State private var before: CGImage?
    @State private var after: CGImage?
    @State private var split: CGFloat = 0.5
    @State private var developing = false

    private let maxPixel: CGFloat = 1200

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            ZStack(alignment: .topLeading) {
                Theme.surface2
                if let after {
                    Image(decorative: after, scale: 1).resizable().scaledToFill()
                        .frame(width: w, height: geo.size.height).clipped()
                }
                if let before {
                    Image(decorative: before, scale: 1).resizable().scaledToFill()
                        .frame(width: w, height: geo.size.height).clipped()
                        .mask(alignment: .leading) { Rectangle().frame(width: w * split) }
                }
                Rectangle().fill(Color.white.opacity(0.9))
                    .frame(width: 2, height: geo.size.height)
                    .offset(x: w * split - 1)
                    .shadow(radius: 2)
                Circle().fill(Color.white).frame(width: 26, height: 26)
                    .overlay(Image(systemName: "arrow.left.and.right").font(.system(size: 11, weight: .bold)).foregroundStyle(.black))
                    .offset(x: w * split - 13, y: geo.size.height / 2 - 13)
                // The handle: a finger-wide strip you can drag, so the list still scrolls elsewhere.
                Color.clear
                    .frame(width: 44, height: geo.size.height)
                    .contentShape(Rectangle())
                    .offset(x: w * split - 22)
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("beforeAfter"))
                        .onChanged { v in split = min(1, max(0, v.location.x / max(1, w))) })
                HStack {
                    tag("BEFORE")
                    Spacer()
                    if developing { ProgressView().controlSize(.small).tint(.white) }
                    tag("AFTER")
                }
                .padding(8)
                if before == nil && after == nil {
                    ProgressView().tint(Theme.text2).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .coordinateSpace(name: "beforeAfter")
            .contentShape(Rectangle())
            .onTapGesture { p in withAnimation(.snappy) { split = min(1, max(0, p.x / max(1, w))) } }
        }
        .aspectRatio(3 / 2, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .task(id: item.id + item.dngFile) {
            let url = fixes.dngURL(item)
            before = await FixPreviews.shared.before(item, url: url, maxPixel: maxPixel)
        }
        .task(id: recipe) {
            let url = fixes.dngURL(item)
            if after != nil {
                // A slider is moving: wait for it to settle, show a quick draft, then the real one.
                try? await Task.sleep(nanoseconds: 120_000_000)
                if Task.isCancelled { return }
                developing = true
                if let d = await FixPreviews.shared.after(item, url: url, recipe, maxPixel: 700, draft: true), !Task.isCancelled {
                    after = d
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
                if Task.isCancelled { return }
            }
            developing = true
            let img = await FixPreviews.shared.after(item, url: url, recipe, maxPixel: maxPixel)
            if !Task.isCancelled {
                if let img { after = img }
                developing = false
            }
        }
    }

    private func tag(_ text: String) -> some View {
        Text(text)
            .font(Theme.mono(10, .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Capsule().fill(Color.black.opacity(0.55)))
    }
}

/// On the Camera screen: shots waiting in the review list.
struct FixBanner: View {
    @ObservedObject var fixes: FixStore
    let open: () -> Void

    var body: some View {
        let n = fixes.openCount
        if n > 0 {
            Button(action: open) {
                HStack(spacing: 12) {
                    Image(systemName: "wand.and.stars")
                        .font(.system(size: 20))
                        .foregroundStyle(Theme.accent)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(n) \(n == 1 ? "shot" : "shots") auto-fixed")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Theme.text)
                        Text("Developed from RAW. Review them before they replace the camera JPEGs.")
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.text2)
                            .multilineTextAlignment(.leading)
                    }
                    Spacer()
                    Text("Review")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color(hex: 0x140700))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Capsule().fill(Theme.accent))
                }
                .card(border: Theme.warnLine, fill: Theme.warnSurface)
            }
            .buttonStyle(.plain)
        }
    }
}
