import CoreBluetooth
import SwiftUI

/// One-time Bluetooth pairing with the camera.
struct PairingView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var ble: CameraBluetooth
    @Environment(\.dismiss) private var dismiss
    @State private var pairingID: UUID?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        steps
                        SectionLabel(ble.isScanning ? "Looking for cameras…" : "Cameras")
                        if ble.discovered.isEmpty {
                            HStack(spacing: 10) {
                                if ble.isScanning { ProgressView() }
                                Text(ble.managerState == .poweredOn
                                     ? "Nothing yet. Is the camera showing Execute Pairing?"
                                     : "Turn Bluetooth on to pair.")
                                    .font(.system(size: 13)).foregroundStyle(Theme.text2)
                            }
                            .card()
                        }
                        ForEach(ble.discovered) { cam in
                            Button { pair(cam.id) } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(cam.name).font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.text)
                                        Text("Signal \(cam.rssi) dBm").font(Theme.mono(12)).foregroundStyle(Theme.text2)
                                    }
                                    Spacer()
                                    if pairingID == cam.id { ProgressView() } else { Text("Pair").foregroundStyle(Theme.accent) }
                                }
                                .card()
                            }
                            .buttonStyle(.plain)
                            .disabled(pairingID != nil)
                        }
                        if pairingID != nil {
                            Text("Accept the code on your iPhone, then press OK on the camera.")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(Theme.hot)
                        }
                        if let error {
                            Text(error).font(.system(size: 13)).foregroundStyle(Theme.hot)
                        }
                    }
                    .padding(16)
                }
            }
            .navigationTitle("Pair your GR")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("Close") { ble.stopScan(); dismiss() } }
            }
            .onAppear { ble.startScan() }
            .onChange(of: ble.managerState) { _, state in
                if state == .poweredOn && !ble.isScanning { ble.startScan() }
            }
            .onDisappear { ble.stopScan() }
        }
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("ON THE CAMERA").font(.system(size: 12, weight: .semibold)).kerning(0.8).foregroundStyle(Theme.text2)
            Text("1  MENU → Setup → Bluetooth → **Execute Pairing**")
            Text("2  Tap your camera below")
            Text("3  Check the code matches, tap Pair on the iPhone, then **OK** on the camera")
            Text("After this the app turns the camera on, enables its Wi-Fi and joins it by itself.")
                .foregroundStyle(Theme.text2)
        }
        .font(.system(size: 14))
        .card()
    }

    private func pair(_ id: UUID) {
        pairingID = id
        error = nil
        Task {
            do {
                try await ble.pair(with: id)
                pairingID = nil
                dismiss()
                model.connect()
            } catch {
                pairingID = nil
                self.error = error.localizedDescription + " Try again in 15 seconds (the camera locks out quick retries)."
                ble.startScan()
            }
        }
    }
}
