import SwiftUI

@main
struct PulseApp: App {
    @StateObject private var model = Telemetry()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            TabView(selection: $model.tab) {
                Dashboard(model: model, hud: model.hud, recorder: model.recorder)
                    .tabItem { Label("Canlı", systemImage: "waveform.path.ecg") }.tag(0)
                Games(model: model)
                    .tabItem { Label("Oyunlar", systemImage: "gamecontroller") }.tag(3)
                Reports(recorder: model.recorder)
                    .tabItem { Label("Raporlar", systemImage: "chart.xyaxis.line") }.tag(2)
            }
            .sheet(isPresented: $model.setup) { Setup(model: model).preferredColorScheme(.dark).tint(.pulse) }
            .preferredColorScheme(.dark)
            .tint(.pulse)
            .onChange(of: phase) { _, next in
                model.setForeground(next != .background)
                if next == .active { model.resume() }
            }
            .onAppear { model.resume() }
        }
    }
}

extension Color {
    static let pulse = Color(red: 0.26, green: 0.94, blue: 0.76)
    static let canvas = Color(red: 0.035, green: 0.047, blue: 0.067)
    static let panel = Color(red: 0.082, green: 0.103, blue: 0.137)
}

extension Double {
    func reading(_ places: Int = 0) -> String {
        isFinite ? String(format: "%.*f", places, self) : "—"
    }
}
