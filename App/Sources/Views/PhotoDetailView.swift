import GRKit
import SwiftUI

/// Screen 2: one shot, why its RAW is (or isn't) coming, and the override.
struct PhotoDetailView: View {
    @EnvironmentObject var model: AppModel
    let shotID: String
    @State private var histogram: Histogram?

    private var shot: Shot? { model.shots.first { $0.id == shotID } }

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            if let shot {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        PreviewImage(file: shot.previewFile, orientation: model.infos[shot.id]?.orientation,
                                     store: model.previews, maxPixel: 1200)
                            .scaledToFit()
                            .frame(maxWidth: .infinity)
                        VStack(alignment: .leading, spacing: 12) {
                            exposureCard(shot)
                            optionsList(shot)
                        }
                        .padding(.horizontal, 16)
                    }
                    .padding(.bottom, 30)
                }
                .task(id: shot.id) { await load(shot) }
            } else {
                Text("This shot is no longer on the camera.").foregroundStyle(Theme.text2)
            }
        }
        .navigationTitle(shot?.jpeg?.name ?? shot?.raw?.name ?? "")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func load(_ shot: Shot) async {
        if model.report(shot) == nil, shot.jpeg != nil {
            await model.analyze(shot)
        }
        if let jpeg = shot.jpeg, let data = try? await model.previews.data(for: jpeg, size: .view) {
            histogram = await Task.detached(priority: .utility) { ImageTools.histogram(data) }.value
        }
    }

    @ViewBuilder private func exposureCard(_ shot: Shot) -> some View {
        let report = model.report(shot)
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("EXPOSURE").font(.system(size: 12, weight: .semibold)).kerning(0.8).foregroundStyle(Theme.text2)
                Spacer()
                verdictLabel(report?.verdict)
            }
            HistogramView(histogram: histogram,
                          highlightLevel: model.settings.rules.thresholds.highlightLevel,
                          shadowLevel: model.settings.rules.thresholds.shadowLevel)
                .frame(height: 64)
            Text(detailText(report))
                .font(.system(size: 13))
                .foregroundStyle(Theme.text2)
        }
        .card()
    }

    @ViewBuilder private func verdictLabel(_ v: ExposureVerdict?) -> some View {
        switch v {
        case .over?:
            Label("OVER-EXPOSED", systemImage: "sun.max.fill").font(Theme.mono(12)).foregroundStyle(Theme.hot)
        case .under?:
            Label("UNDER-EXPOSED", systemImage: "moon.fill").font(Theme.mono(12)).foregroundStyle(Theme.cold)
        case .ok?:
            Text("OK").font(Theme.mono(12)).foregroundStyle(Theme.ok)
        default:
            Text("CHECKING…").font(Theme.mono(12)).foregroundStyle(Theme.text3)
        }
    }

    private func detailText(_ r: ExposureReport?) -> String {
        guard let r else { return "Reading the preview from the camera…" }
        var parts: [String] = []
        if let h = r.highlightClip {
            parts.append(String(format: "%.1f%% blown white (limit %.0f%%)", h * 100,
                                model.settings.rules.thresholds.highlightClipFraction * 100))
        }
        if let s = r.shadowClip {
            parts.append(String(format: "%.1f%% crushed black (limit %.0f%%)", s * 100,
                                model.settings.rules.thresholds.shadowClipFraction * 100))
        }
        if let c = r.compensation { parts.append(String(format: "compensation %+.1f EV", c)) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private func optionsList(_ shot: Shot) -> some View {
        VStack(spacing: 0) {
            if let raw = shot.raw, shot.jpeg != nil {
                let imported = model.isFileImported(raw)
                Toggle(isOn: Binding(get: { model.willBringRAW(shot) }, set: { model.setRAW(shot, on: $0) })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Bring the RAW")
                        Text(rawSubtitle(shot, imported: imported))
                            .font(.system(size: 12)).foregroundStyle(Theme.text2)
                    }
                }
                .disabled(imported)
                .padding(.horizontal, 14).padding(.vertical, 11)
                Divider().overlay(Theme.line)
                if let c = model.rawChoice(shot), c.byYou {
                    Button { model.resetRAW(shot) } label: {
                        HStack {
                            Label("Let the app decide", systemImage: "arrow.uturn.backward")
                            Spacer()
                        }
                    }
                    .foregroundStyle(Theme.accent)
                    .padding(.horizontal, 14).padding(.vertical, 11)
                    Divider().overlay(Theme.line)
                }
            }
            Toggle(isOn: Binding(get: { !model.isExcluded(shot) }, set: { model.setExcluded(shot, excluded: !$0) })) {
                Text("Import this shot")
            }
            .padding(.horizontal, 14).padding(.vertical, 11)
            if let info = model.infos[shot.id] {
                Divider().overlay(Theme.line)
                HStack {
                    Text(ViewerText.exif(info)).font(Theme.mono(13)).foregroundStyle(Theme.text2)
                    Spacer()
                }
                .padding(.horizontal, 14).padding(.vertical, 11)
            }
        }
        .tint(Theme.accent)
        .background(RoundedRectangle(cornerRadius: 14).fill(Theme.surface))
    }

    private func rawSubtitle(_ shot: Shot, imported: Bool) -> String {
        if imported { return "DNG already in Photos" }
        guard let c = model.rawChoice(shot) else { return "DNG stays on the camera" }
        return (c.on ? "DNG comes along · " : "DNG stays on the camera · ") + RawBadgeStyle.explain(c)
    }
}

/// Luminance histogram with the clipped ends shaded.
struct HistogramView: View {
    let histogram: Histogram?
    var highlightLevel: Int = 250
    var shadowLevel: Int = 6

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            ZStack(alignment: .topLeading) {
                if let hist = histogram {
                    let bins = hist.bins
                    let peak = max(1.0, bins.map { log1p(Double($0)) }.max() ?? 1)
                    Path { p in
                        p.move(to: CGPoint(x: 0, y: h))
                        for (i, c) in bins.enumerated() {
                            let x = w * CGFloat(i) / 255
                            let y = h - h * CGFloat(log1p(Double(c)) / peak)
                            p.addLine(to: CGPoint(x: x, y: y))
                        }
                        p.addLine(to: CGPoint(x: w, y: h))
                        p.closeSubpath()
                    }
                    .fill(Color(hex: 0x3A3A3E))
                    Rectangle()
                        .fill(Theme.hot.opacity(0.3))
                        .frame(width: w * CGFloat(255 - highlightLevel) / 255, height: h)
                        .offset(x: w * CGFloat(highlightLevel) / 255)
                    Rectangle()
                        .fill(Theme.cold.opacity(0.3))
                        .frame(width: max(1, w * CGFloat(shadowLevel) / 255), height: h)
                } else {
                    RoundedRectangle(cornerRadius: 4).fill(Theme.surface2)
                }
            }
        }
    }
}
