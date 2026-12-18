import GRKit
import SwiftUI

/// Screen 3: the running import, including the "camera went to sleep" case.
struct ImportingView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    private var queue: [QueueItem] { model.session.queue }
    private var doneCount: Int { queue.filter { $0.state.isDone }.count }
    private var failed: [QueueItem] {
        queue.filter { if case .failed = $0.state { return true } else { return false } }
    }
    private var inFlight: [QueueItem] {
        queue.filter {
            if case .downloading = $0.state { return true }
            return model.liveBytes[$0.id] != nil && !$0.state.isDone
        }
    }
    private var bytesDone: Int64 {
        var total: Int64 = 0
        for q in queue {
            switch q.state {
            case .downloading(let b, _): total += model.liveBytes[q.id] ?? b
            case .downloaded(_, let b): total += b
            default: break
            }
        }
        return total
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                Theme.bg.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        banner
                        counter
                        ProgressView(value: Double(doneCount), total: Double(max(queue.count, 1)))
                            .tint(model.isReconnecting ? Theme.text2 : Theme.accent)
                        if !inFlight.isEmpty {
                            SectionLabel("In flight")
                            list(inFlight) { q in
                                if let b = model.liveBytes[q.id] { return Bytes.format(b) }
                                if case .downloading(let b, _) = q.state, b > 0 { return Bytes.format(b) }
                                return "waiting"
                            }
                        }
                        if !failed.isEmpty {
                            SectionLabel("Didn't make it")
                            list(failed) { q in
                                if case .failed(let m, _) = q.state { return String(m.prefix(40)) }
                                return ""
                            }
                            HStack(spacing: 20) {
                                Button("Try these again") { model.retryFailed() }
                                Button("Skip them") { model.skipFailed() }
                                    .foregroundStyle(Theme.text2)
                            }
                            .font(.system(size: 15, weight: .semibold))
                        }
                        let saved = queue.filter { $0.state.isDone }.suffix(8)
                        if !saved.isEmpty {
                            SectionLabel("Just saved")
                            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 3), count: 4), spacing: 3) {
                                ForEach(Array(saved), id: \.id) { q in
                                    Color.clear.aspectRatio(1, contentMode: .fit)
                                        .overlay(PreviewImage(file: q.planned.file.kind == .raw ? nil : q.planned.file,
                                                              orientation: model.infos[q.planned.shotID]?.orientation,
                                                              store: model.previews).scaledToFill())
                                        .clipped()
                                        .clipShape(RoundedRectangle(cornerRadius: 3))
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 100)
                }
                dock
            }
            .navigationTitle("Importing")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Close") { dismiss() }
                }
            }
        }
    }

    @ViewBuilder private var banner: some View {
        if model.isReconnecting {
            VStack(alignment: .leading, spacing: 4) {
                Text("Camera went to sleep · reconnecting…").font(.system(size: 15, weight: .semibold))
                Text("Waking it over Bluetooth. Nothing is lost: \(doneCount) files are already in Photos and the rest of the queue is saved. Closing the app is fine too.")
                    .font(.system(size: 13)).foregroundStyle(Theme.text2)
            }
            .card(border: Theme.warnLine, fill: Theme.warnSurface)
        } else if !model.isImporting && model.hasResumableWork {
            VStack(alignment: .leading, spacing: 4) {
                Text("Paused").font(.system(size: 15, weight: .semibold))
                Text(model.connection == .connected
                     ? "The queue is saved. Resume whenever you like."
                     : "The queue is saved and picks up where it stopped when the camera is back.")
                    .font(.system(size: 13)).foregroundStyle(Theme.text2)
            }
            .card()
        } else if !model.isImporting && !queue.isEmpty && doneCount == queue.count {
            VStack(alignment: .leading, spacing: 4) {
                Label("All in Photos", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.ok)
            }
            .card()
        }
    }

    private var counter: some View {
        HStack(alignment: .firstTextBaseline) {
            (Text("\(doneCount)") + Text("/\(queue.count)").foregroundColor(Theme.text3))
                .font(Theme.mono(40, .semibold))
            Spacer()
            Text(Bytes.format(bytesDone)).font(Theme.mono(13)).foregroundStyle(Theme.text2)
        }
        .padding(.top, 14)
    }

    private func list(_ items: [QueueItem], trailing: @escaping (QueueItem) -> String) -> some View {
        VStack(spacing: 0) {
            ForEach(items, id: \.id) { q in
                HStack {
                    Text(q.planned.file.name).font(Theme.mono(13))
                    if q.planned.reason == .rawExposure {
                        Image(systemName: "sun.max.fill").font(.system(size: 11)).foregroundStyle(Theme.hot)
                    }
                    Spacer()
                    Text(trailing(q)).font(Theme.mono(13)).foregroundStyle(Theme.text2).lineLimit(1)
                }
                .padding(.horizontal, 14).padding(.vertical, 11)
                Divider().overlay(Theme.line)
            }
        }
        .background(RoundedRectangle(cornerRadius: 14).fill(Theme.surface))
    }

    @ViewBuilder private var dock: some View {
        Group {
            if model.isImporting {
                Button(model.isPausing ? "Pausing after the current files…" : "Pause") { model.pause() }
                    .buttonStyle(DockButtonStyle(primary: false))
                    .disabled(model.isPausing)
            } else if model.hasResumableWork {
                Button("Resume") {
                    if model.connection == .connected { model.resumeImport() } else { model.connect() }
                }
                .buttonStyle(DockButtonStyle())
            } else {
                Button("Done") { dismiss() }
                    .buttonStyle(DockButtonStyle(primary: false))
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 10)
    }
}
