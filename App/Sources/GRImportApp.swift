import GRKit
import SwiftUI
import UIKit

@main
struct GRImportApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .environmentObject(model.ble)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
        }
    }
}

struct RootView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        TabView {
            CameraView()
                .tabItem { Label("Camera", systemImage: "camera") }
            LooksView()
                .tabItem { Label("Looks", systemImage: "circle.lefthalf.filled") }
            SettingsView()
                .tabItem { Label("Settings", systemImage: "gearshape") }
        }
        .sheet(isPresented: $model.showImporting) {
            ImportingView()
                .environmentObject(model)
                .presentationDetents([.large])
        }
        .sheet(isPresented: $model.showFixes) {
            AutoFixView(fixes: model.fixes)
                .environmentObject(model)
        }
        .alert("Something went wrong", isPresented: Binding(
            get: { model.errorMessage != nil && !model.showImporting },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
        .onAppear {
            UITabBar.appearance().unselectedItemTintColor = UIColor(Theme.text3)
            if model.ble.isPaired { model.connect() }
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            // Photos may have changed meanwhile (another app imported, or access was granted).
            Task { await model.matchLibrary() }
            // Coming back: reconnect, which also resumes an unfinished import.
            if model.connection == .connected {
                if model.hasResumableWork {
                    model.resumeImport()
                } else {
                    Task { await model.verifyConnection() }
                }
            } else if !model.connection.isBusy && model.ble.isPaired {
                model.connect()
            }
        }
    }
}
