import GRKit
import SwiftUI

/// Screen 5: edit a look and write it into Custom 1, 2 or 3.
///
/// Ricoh lets no app write the USER modes U1–U3 directly. The app writes the Custom slot over
/// Bluetooth, then shows the two steps that save it into a USER mode on the camera.
struct LookEditorView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var ble: CameraBluetooth
    let target: EditTarget

    @State private var look = ImageControlLook(name: "My look", base: .standard)
    @State private var slot: CustomSlot = .one
    @State private var loaded = false
    @State private var writing = false
    @State private var written: CustomSlot?
    @State private var error: String?

    private var bases: [BaseImage] { BaseImage.available(forModel: model.props?.model ?? ble.pairedName) }
    private var nameValid: Bool { ImageControlLook.isValidName(look.name) }

    var body: some View {
        ZStack(alignment: .bottom) {
            Theme.bg.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    nameField
                    LookPreviewCard(look: look)
                    basePicker
                    parameterList
                    if written != nil { finishOnCamera }
                    slotPicker
                    Button("Save to library") { model.saveToLibrary(look) }
                        .font(.system(size: 15, weight: .semibold))
                        .padding(.top, 4)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 110)
            }
            writeButton
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: loadOnce)
        .alert("Couldn't write the look", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    private var title: String {
        switch target {
        case .slot(let s): return s.label
        case .library: return "Library look"
        case .new: return "New look"
        }
    }

    private func loadOnce() {
        guard !loaded else { return }
        loaded = true
        switch target {
        case .slot(let s):
            slot = s
            if let l = model.slots[s] { look = l }
        case .library(let id):
            if let l = model.library.first(where: { $0.id == id }) { look = l }
        case .new:
            look = ImageControlLook(name: "My look", base: bases.first ?? .standard)
        }
        if !bases.contains(look.base), let first = bases.first { look.switchBase(to: first) }
    }

    // MARK: Pieces

    private var nameField: some View {
        VStack(alignment: .leading, spacing: 4) {
            TextField("Name", text: $look.name)
                .font(.system(size: 24, weight: .bold))
                .textInputAutocapitalization(.words)
                .autocorrectionDisabled()
            if !nameValid {
                Text("Up to 32 letters, digits, spaces and simple symbols (no emoji or accents).")
                    .font(.system(size: 12)).foregroundStyle(Theme.hot)
            }
        }
        .padding(.top, 8)
    }

    private var basePicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(bases) { b in
                    Chip(title: b.label, count: nil, on: look.base == b) { look.switchBase(to: b) }
                }
            }
        }
    }

    private var parameterList: some View {
        VStack(spacing: 0) {
            ForEach(look.editableParameters) { p in
                ParameterRow(param: p, value: Binding(
                    get: { look.value(p) },
                    set: { look.values[p] = $0 }
                ))
                Divider().overlay(Theme.line)
                if p == .filterEffect && look.value(.filterEffect) == 1 {
                    FilterMixRow(look: $look)
                    Divider().overlay(Theme.line)
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: 14).fill(Theme.surface))
    }

    private var slotPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionLabel("Write to")
            Picker("Slot", selection: $slot) {
                ForEach(CustomSlot.allCases) { s in Text(s.label).tag(s) }
            }
            .pickerStyle(.segmented)
        }
    }

    private var finishOnCamera: some View {
        let n = (written ?? slot).rawValue
        return VStack(alignment: .leading, spacing: 6) {
            Label("Written to Custom \(n)", systemImage: "checkmark.circle.fill")
                .font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.ok)
            Text("THEN ON THE CAMERA (ONCE)").font(.system(size: 12, weight: .semibold)).kerning(0.8).foregroundStyle(Theme.text2)
            Text("1  Turn the dial to the USER mode you want (U1, U2 or U3), then set Image Control to **Custom \(n)**.")
            Text("2  MENU → Save USER Mode Settings → pick the same U.")
            Text("Custom \(n) also stays available in every other mode.")
                .foregroundStyle(Theme.text2)
        }
        .font(.system(size: 13.5))
        .card()
    }

    private var writeButton: some View {
        Button {
            Task { await write() }
        } label: {
            HStack {
                Text(writing ? "Writing…" : "Write to \(slot.label)")
                Spacer()
                Text("via Bluetooth").font(.system(size: 13, weight: .medium)).opacity(0.75)
            }
        }
        .buttonStyle(DockButtonStyle())
        .disabled(writing || !nameValid || !ble.isPaired)
        .padding(.horizontal, 16)
        .padding(.bottom, 10)
    }

    private func write() async {
        writing = true
        defer { writing = false }
        do {
            try await model.write(look, to: slot)
            written = slot
            if case .library = target { model.saveToLibrary(look) }
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// A slider for numeric steps, a menu for named values.
struct ParameterRow: View {
    let param: ImageControlParam
    @Binding var value: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(param.label).font(.system(size: 14))
                Spacer()
                if param.valueNames != nil {
                    Menu {
                        ForEach(Array(param.range), id: \.self) { v in
                            Button(param.format(v)) { value = v }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(param.format(value))
                            Image(systemName: "chevron.up.chevron.down").font(.system(size: 10))
                        }
                        .font(.system(size: 14))
                        .foregroundStyle(Theme.accent)
                    }
                } else {
                    Text(param.format(value)).font(Theme.mono(13)).foregroundStyle(Theme.text2)
                }
            }
            if param.valueNames == nil {
                Slider(value: Binding(
                    get: { Double(value) },
                    set: { value = Int($0.rounded()) }
                ), in: Double(param.range.lowerBound)...Double(param.range.upperBound), step: 1)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

/// The custom B&W filter: red, green and blue weights in percent (−200…+200).
struct FilterMixRow: View {
    @Binding var look: ImageControlLook

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            channel("Red", \.r)
            channel("Green", \.g)
            channel("Blue", \.b)
            let m = look.filterMix
            Text("Sum \(m.r + m.g + m.b)% (100% keeps the brightness)")
                .font(.system(size: 12)).foregroundStyle(Theme.text2)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func channel(_ name: String, _ key: WritableKeyPath<Mix, Int>) -> some View {
        let binding = Binding<Int>(
            get: { Mix(look.filterMix)[keyPath: key] },
            set: { newValue in
                var m = Mix(look.filterMix)
                m[keyPath: key] = newValue
                look.filterMix = (m.r, m.g, m.b)
            }
        )
        return Stepper(value: binding, in: -200...200, step: 10) {
            HStack {
                Text(name).font(.system(size: 14))
                Spacer()
                Text("\(binding.wrappedValue)%").font(Theme.mono(13)).foregroundStyle(Theme.text2)
            }
        }
    }

    struct Mix {
        var r: Int, g: Int, b: Int
        init(_ t: (r: Int, g: Int, b: Int)) { r = t.r; g = t.g; b = t.b }
    }
}
