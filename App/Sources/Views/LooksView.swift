import GRKit
import SwiftUI

/// Screen 4: the camera's Custom 1–3 slots and your library of looks.
struct LooksView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var ble: CameraBluetooth
    @State private var reading = false

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        SectionLabel("On the camera")
                        ForEach(CustomSlot.allCases) { slot in
                            NavigationLink(value: EditTarget.slot(slot)) {
                                SlotCard(slot: slot, look: model.slots[slot])
                            }
                            .buttonStyle(.plain)
                        }
                        if !ble.isPaired {
                            Text("Pair the camera (Settings → Camera) to read and write its Custom slots over Bluetooth.")
                                .font(.system(size: 13)).foregroundStyle(Theme.text2)
                        }
                        SectionLabel("Your library")
                        VStack(spacing: 0) {
                            ForEach(model.library) { look in
                                NavigationLink(value: EditTarget.library(look.id)) {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(look.name.isEmpty ? "Untitled" : look.name).foregroundStyle(Theme.text)
                                            Text(look.summary).font(.system(size: 12)).foregroundStyle(Theme.text2)
                                        }
                                        Spacer()
                                        Image(systemName: "chevron.right").foregroundStyle(Theme.text3)
                                    }
                                    .padding(.horizontal, 14).padding(.vertical, 12)
                                }
                                .buttonStyle(.plain)
                                Divider().overlay(Theme.line)
                            }
                            NavigationLink(value: EditTarget.new) {
                                HStack {
                                    Label("New look", systemImage: "plus")
                                    Spacer()
                                }
                                .foregroundStyle(Theme.accent)
                                .padding(.horizontal, 14).padding(.vertical, 12)
                            }
                            .buttonStyle(.plain)
                        }
                        .background(RoundedRectangle(cornerRadius: 14).fill(Theme.surface))
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 30)
                }
            }
            .navigationTitle("Looks")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if reading {
                        ProgressView()
                    } else {
                        Button("Read from camera") {
                            reading = true
                            Task {
                                await model.readSlots()
                                reading = false
                            }
                        }
                        .disabled(!ble.isPaired)
                    }
                }
            }
            .navigationDestination(for: EditTarget.self) { target in
                LookEditorView(target: target)
            }
        }
    }
}

/// What the editor opens: a camera slot, a library look, or a new look.
enum EditTarget: Hashable {
    case slot(CustomSlot)
    case library(UUID)
    case new
}

struct SlotCard: View {
    let slot: CustomSlot
    let look: ImageControlLook?

    var body: some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 12)
                .fill(LookSwatch.gradient(look?.base))
                .frame(width: 56, height: 56)
            VStack(alignment: .leading, spacing: 2) {
                Text(slot.label.uppercased())
                    .font(.system(size: 11, weight: .semibold)).kerning(0.8).foregroundStyle(Theme.text2)
                Text(look.map { $0.name.isEmpty ? "Unnamed" : $0.name } ?? "Not read yet")
                    .font(.system(size: 17, weight: .semibold)).foregroundStyle(Theme.text)
                Text(look?.summary ?? "Tap Read from camera")
                    .font(.system(size: 12.5)).foregroundStyle(Theme.text2).lineLimit(1)
            }
            Spacer()
        }
        .card()
    }
}

/// A rough colour swatch per base image, so the list reads at a glance.
enum LookSwatch {
    static func gradient(_ base: BaseImage?) -> LinearGradient {
        let colors: [Color]
        switch base {
        case .vivid?: colors = [Color(hex: 0x1F6FD1), Color(hex: 0xF2B233)]
        case .positiveFilm?: colors = [Color(hex: 0x7C2F1D), Color(hex: 0xD9894D)]
        case .negativeFilm?: colors = [Color(hex: 0x6B6F62), Color(hex: 0xC9B38C)]
        case .bleachBypass?: colors = [Color(hex: 0x3A4045), Color(hex: 0x9FA6A0)]
        case .retro?: colors = [Color(hex: 0x6B4A2A), Color(hex: 0xD8C08E)]
        case .cinemaYellow?: colors = [Color(hex: 0x3A3320), Color(hex: 0xE0C35A)]
        case .cinemaGreen?: colors = [Color(hex: 0x1B221A), Color(hex: 0x6A7F5D)]
        case .crossProcessing?: colors = [Color(hex: 0x4C3B52), Color(hex: 0xB78E78)]
        case .standard?, .hdrTone?: colors = [Color(hex: 0x3B4A55), Color(hex: 0xC9B38C)]
        case nil: colors = [Theme.surface2, Theme.surface2]
        default: colors = [Color(hex: 0x111111), Color(hex: 0xDDDDDD)]   // monochrome bases
        }
        return LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}
