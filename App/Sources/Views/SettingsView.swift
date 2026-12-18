import GRKit
import SwiftUI

/// Screen 6: import rules, where photos go, and the camera.
struct SettingsView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var ble: CameraBluetooth
    @State private var showPairing = false
    @State private var confirmForget = false

    var body: some View {
        NavigationStack {
            Form {
                rawSection
                autoFixSection
                importSection
                afterSection
                cameraSection
                aboutSection
            }
            .scrollContentBackground(.hidden)
            .background(Theme.bg)
            .navigationTitle("Settings")
            .sheet(isPresented: $showPairing) {
                PairingView().environmentObject(model).environmentObject(ble)
            }
        }
    }

    private var rawSection: some View {
        Section {
            Toggle(isOn: $model.settings.rawWhenOver) {
                rowText("Over-exposed", detail: String(format: "%.0f%% or more of the picture blown to pure white",
                                                       model.settings.rules.thresholds.highlightClipFraction * 100))
            }
            if model.settings.rawWhenOver {
                Stepper(value: percent(\.highlightClipFraction), in: 1...30) {
                    rowText("Blown-white limit", detail: "\(Int(percent(\.highlightClipFraction).wrappedValue))%")
                }
            }
            Toggle(isOn: $model.settings.rawWhenUnder) {
                rowText("Under-exposed", detail: underDetail)
            }
            if model.settings.rawWhenUnder {
                Stepper(value: percent(\.shadowClipFraction), in: 1...40) {
                    rowText("Crushed-black limit", detail: "\(Int(percent(\.shadowClipFraction).wrappedValue))%")
                }
            }
            if model.settings.rawWhenUnder {
                Toggle(isOn: compensationOn) {
                    rowText("Count minus compensation", detail: "You dialled it down because the light was hard. Plus compensation never counts.")
                }
                if model.settings.rules.thresholds.compensationEV != nil {
                    Stepper(value: compensationValue, in: 0.3...3.0, step: 0.3) {
                        rowText("Compensation limit", detail: String(format: "−%.1f EV or lower", compensationValue.wrappedValue))
                    }
                }
            }
            rowText("When you pick it", detail: "Always on: “Bring the RAW” on any photo")
            Toggle(isOn: $model.settings.rawAlways) {
                rowText("Always", detail: "Every DNG, ignoring the rules above")
            }
        } header: {
            Text("Bring the RAW (DNG) when")
        } footer: {
            Text("JPEGs always come over. A DNG stays on the camera unless one of these applies. A bright picture or plus compensation alone doesn't count as over-exposed. Your RAW switch on a photo beats these rules.")
        }
        .listRowBackground(Theme.surface)
    }

    private var autoFixSection: some View {
        Section {
            Toggle(isOn: $model.settings.autoFix) {
                rowText("Auto-fix bad shots", detail: "When an over- or under-exposed shot comes with its RAW, develop the DNG on your phone and list it for review. Nothing changes in Photos until you accept.")
            }
            if model.settings.autoFix {
                Picker(selection: $model.settings.fixOutput.format) {
                    ForEach(FixOutput.Format.allCases, id: \.self) { Text($0.label).tag($0) }
                } label: {
                    rowText("Save as", detail: "HEIC is about half the size of JPEG")
                }
                Picker(selection: $model.settings.fixOutput.destination) {
                    Text("Edit the photo").tag(FixOutput.Destination.editOriginal)
                    Text("Add a new photo").tag(FixOutput.Destination.newPhoto)
                } label: {
                    rowText("Accepted fixes", detail: model.settings.fixOutput.destination == .editOriginal
                            ? "Replaces the camera JPEG as an edit. Revert in Photos brings it back; the RAW stays attached."
                            : "Keeps the camera JPEG and adds the fix next to it")
                }
            }
            Button {
                model.showFixes = true
            } label: {
                HStack {
                    Text("Review auto-fixed shots")
                    Spacer()
                    if model.fixes.openCount > 0 {
                        Text("\(model.fixes.openCount)").font(Theme.mono(14)).foregroundStyle(Theme.text2)
                    }
                }
            }
        } header: {
            Text("Auto-fix")
        }
        .listRowBackground(Theme.surface)
    }

    private var importSection: some View {
        Section("Import") {
            Toggle("Import when the camera connects", isOn: $model.settings.importOnConnect)
            Toggle("JPG + DNG as one photo", isOn: $model.settings.pairRAWWithJPEG)
            Toggle("Import movies", isOn: $model.settings.rules.includeMovies)
            Toggle("Save into an album", isOn: $model.settings.useAlbum)
            if model.settings.useAlbum {
                TextField("Album name", text: Binding(
                    get: { model.settings.rules.albumName ?? "GR IV" },
                    set: { model.settings.rules.albumName = $0.isEmpty ? nil : $0 }
                ))
            }
            Stepper(value: $model.settings.rules.parallelDownloads, in: 1...4) {
                rowText("Downloads at once", detail: "\(model.settings.rules.parallelDownloads) · the camera's server is small; 3 is the sweet spot")
            }
        }
        .listRowBackground(Theme.surface)
    }

    private var afterSection: some View {
        Section("After import") {
            Toggle(isOn: $model.settings.notifyCardFullyImported) {
                rowText("Tell me when the card is fully imported", detail: "Then it's safe to format it on the camera")
            }
            Toggle(isOn: $model.settings.matchLibrary) {
                rowText("Skip shots already in Photos", detail: "Shots imported before by GR WORLD or another app count as imported, matched by file name or capture time. Needs full Photos access.")
            }
            Toggle(isOn: $model.settings.wifiOffWhenDone) {
                rowText("Turn the camera's Wi-Fi off when done", detail: "Saves its battery")
            }
            Toggle(isOn: .constant(false)) {
                rowText("Delete from camera", detail: "The GR IV's firmware doesn't let any app delete photos (Wi-Fi, Bluetooth or USB)")
            }
            .disabled(true)
        }
        .listRowBackground(Theme.surface)
    }

    private var cameraSection: some View {
        Section("Camera") {
            if ble.isPaired {
                HStack {
                    Text(ble.pairedName ?? "GR")
                    Spacer()
                    Text(model.connection.label).foregroundStyle(Theme.text2)
                }
                if let fw = model.props?.firmwareVersion {
                    HStack { Text("Firmware"); Spacer(); Text(fw).font(Theme.mono(14)).foregroundStyle(Theme.text2) }
                }
                Button("Pair again") { showPairing = true }
                Button("Forget this camera", role: .destructive) { confirmForget = true }
                    .confirmationDialog("Forget the camera?", isPresented: $confirmForget) {
                        Button("Forget", role: .destructive) { model.disconnect(); ble.forget() }
                    } message: {
                        Text("Also remove this iPhone from the camera's Paired Devices list, and the camera from iOS Bluetooth settings, before pairing again.")
                    }
            } else {
                Button("Pair camera") { showPairing = true }
            }
            if model.connection == .connected {
                Button("Disconnect") { model.disconnect() }
            }
        }
        .listRowBackground(Theme.surface)
    }

    private var aboutSection: some View {
        Section {
            Text("Built on community reverse-engineering of the GR's Wi-Fi and Bluetooth protocols (jeph/gr-photo, Ricoh-GRMod, CameraSync). Not made by Ricoh.")
                .font(.system(size: 12)).foregroundStyle(Theme.text2)
        }
        .listRowBackground(Theme.surface)
    }

    // MARK: Helpers

    private func rowText(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(detail).font(.system(size: 12)).foregroundStyle(Theme.text2)
        }
    }

    private var underDetail: String {
        let t = model.settings.rules.thresholds
        var s = String(format: "%.0f%% or more crushed to black, or very dark overall", t.shadowClipFraction * 100)
        if let ev = t.compensationEV { s += String(format: ", or compensation of −%.1f EV or lower", ev) }
        return s
    }

    /// A fraction threshold shown as whole percent.
    private func percent(_ key: WritableKeyPath<ExposureThresholds, Double>) -> Binding<Double> {
        Binding(
            get: { (model.settings.rules.thresholds[keyPath: key] * 100).rounded() },
            set: { model.settings.rules.thresholds[keyPath: key] = $0 / 100 }
        )
    }

    private var compensationOn: Binding<Bool> {
        Binding(
            get: { model.settings.rules.thresholds.compensationEV != nil },
            set: { model.settings.rules.thresholds.compensationEV = $0 ? 1.7 : nil }
        )
    }

    private var compensationValue: Binding<Double> {
        Binding(
            get: { model.settings.rules.thresholds.compensationEV ?? 1.7 },
            set: { model.settings.rules.thresholds.compensationEV = ($0 * 10).rounded() / 10 }
        )
    }
}
