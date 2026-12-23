import SwiftUI

struct Dashboard: View {
    @ObservedObject var model: Telemetry
    @ObservedObject var hud: PictureInPicture
    @State private var showMS = false
    private var s: PulseSnapshot { model.sample }
    private var accent: Color { model.mock ? .orange : .pulse }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Label("Pulse", systemImage: "waveform.path.ecg").font(.title.bold())
                    Spacer()
                    Text(model.source).font(.caption.bold()).foregroundStyle(accent)
                }
                if !model.running {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(model.error == 0 ? "Ölçüme başla" : "Bağlantı durdu · E\(model.error)")
                            .font(.title2.bold())
                        Text("Kurulumdan eşleştirme kaydını seç veya Mock moduyla paneli incele.")
                            .foregroundStyle(.secondary)
                        HStack {
                            Button("Kurulum") { model.tab = 1 }.buttonStyle(.borderedProminent)
                            Button("Mock başlat") { model.setMock(true) }.buttonStyle(.bordered)
                        }
                    }.card()
                }
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .lastTextBaseline) {
                        Text(s.fps.reading()).font(.system(size: 66, weight: .bold, design: .rounded))
                            .foregroundStyle(accent)
                        Text("FPS").font(.headline).foregroundStyle(.secondary)
                        Spacer()
                        if s.source != 2 {
                            Button(showMS ? "Kare · ms" : "Grafik · FPS") { showMS.toggle() }
                                .buttonStyle(.bordered).font(.caption.bold())
                        }
                    }
                    Sparkline(points: model.history, milliseconds: showMS && s.source != 2, tint: accent)
                        .frame(height: 88)
                    HStack {
                        metric("%1 LOW", s.low1.reading())
                        metric("%5 LOW", s.low5.reading())
                        metric("JITTER", s.jitter.reading(2) + " ms")
                    }
                    if s.source == 2 {
                        Text("Yalnızca toplu FPS mevcut. Kare süreleri alınamadı.")
                            .font(.footnote).foregroundStyle(.orange)
                    } else if s.source == 1 || s.source == 3 {
                        Text("Son kare \(s.frame_ms.reading(2)) ms  ·  Low ve jitter son 10 sn")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.card()
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Label("Mini HUD", systemImage: "pip").font(.headline)
                        Spacer()
                        Button(hud.presenting ? "PiP kapat" : "PiP aç") { hud.toggle() }
                            .buttonStyle(.borderedProminent)
                            .disabled(!hud.supported || (!hud.presenting && !s.fps.isFinite))
                    }
                    Preview(hud: hud).aspectRatio(2.5, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    if !hud.issue.isEmpty {
                        Text(hud.issue).font(.footnote).foregroundStyle(.orange)
                    }
                }.card()
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        metric("GÜÇ", s.watts.reading(2) + " W")
                        metric("AKIM", s.amps.reading(2) + " A")
                        metric("VOLTAJ", s.volts.reading(2) + " V")
                    }
                    Divider()
                    Label(model.battery, systemImage: "battery.75percent")
                    Label("Termal durum · \(model.thermal)", systemImage: "thermometer.medium")
                    Text(s.power == 2 ? "Sentetik güç · Gerçek pil ve sıcaklık durumu" :
                            s.power == 1 ? "Pil uçlarındaki güç · |V × A|" : "Güç verisi yok")
                        .font(.caption).foregroundStyle(.secondary)
                }.card()
                if model.running {
                    Button("Oturumu durdur", role: .destructive) { model.stop() }
                        .buttonStyle(.bordered).frame(maxWidth: .infinity)
                }
            }
            .monospacedDigit().padding()
        }
        .background(Color.canvas.ignoresSafeArea())
    }

    private func metric(_ name: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(name).font(.caption2.bold()).tracking(1.2).foregroundStyle(.secondary)
            Text(value).font(.title3.bold()).lineLimit(1).minimumScaleFactor(0.6)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

private extension View {
    func card() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .padding(16).background(Color.panel, in: RoundedRectangle(cornerRadius: 20))
    }
}

private struct Sparkline: View {
    let points: [Point]
    let milliseconds: Bool
    let tint: Color

    var body: some View {
        Canvas { context, size in
            let values = points.map { milliseconds ? $0.ms : $0.fps }.filter { $0.isFinite }
            let top = max(milliseconds ? 20 : 60, (values.max() ?? 0) * 1.08)
            var grid = Path()
            for n in 0...3 {
                let y = size.height * CGFloat(n) / 3
                grid.move(to: CGPoint(x: 0, y: y))
                grid.addLine(to: CGPoint(x: size.width, y: y))
            }
            context.stroke(grid, with: .color(.white.opacity(0.12)), lineWidth: 1)
            guard values.count > 1 else { return }
            var line = Path()
            for (index, value) in values.enumerated() {
                let x = size.width * CGFloat(index) / CGFloat(values.count - 1)
                let p = CGPoint(x: x, y: size.height * CGFloat(1 - value / top))
                if index == 0 { line.move(to: p) } else { line.addLine(to: p) }
            }
            context.stroke(line, with: .color(tint), style: StrokeStyle(lineWidth: 2.4, lineJoin: .round))
            line.addLine(to: CGPoint(x: size.width, y: size.height))
            line.addLine(to: CGPoint(x: 0, y: size.height))
            line.closeSubpath()
            context.fill(line, with: .linearGradient(Gradient(colors: [tint.opacity(0.24), .clear]),
                startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
        }
        .accessibilityLabel(milliseconds ? "Kare süresi grafiği" : "FPS grafiği")
    }
}
