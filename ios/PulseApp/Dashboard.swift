import SwiftUI

struct Dashboard: View {
    @ObservedObject var model: Telemetry
    @ObservedObject var hud: PictureInPicture
    @ObservedObject var recorder: Recorder
    @State private var showMS = false
    private var s: PulseSnapshot { model.sample }
    private var accent: Color { model.mock ? .orange : .pulse }

    private var gameNote: String? {
        switch model.game {
        case 1: return "Oyunun kendi kareleri: oyundan henüz çıktı gelmedi."
        case 2: return "Oyunun kendi kareleri: çıktı geldi, içinde kare süresi yok."
        case 3: return "Oyunun kendi kareleri: iOS süreleri gizledi."
        case 4: return "Oyunun kendi kareleri alındı."
        default: return nil
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Label("Pulse", systemImage: "waveform.path.ecg").font(.title.bold())
                    Spacer()
                    Text(model.source).font(.caption.bold()).foregroundStyle(accent)
                    Button { model.setup = true } label: { Image(systemName: "gearshape") }
                        .foregroundStyle(.secondary).accessibilityLabel("Kurulum")
                }
                if !model.running {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(model.error == 0 ? "Ölçüme başla" : "Bağlantı durdu · E\(model.error)")
                            .font(.title2.bold())
                        Text(model.paired ? "Clash Mi bağlı olmalı. Ayrıntı ayar simgesinde."
                                : "Ayar simgesinden eşleştirme kaydını seç veya Mock moduyla paneli incele.")
                            .foregroundStyle(.secondary)
                        HStack {
                            if model.paired {
                                Button("Bağlan") { model.startByUser() }.buttonStyle(.borderedProminent)
                                Button("Kurulum") { model.setup = true }.buttonStyle(.bordered)
                            } else {
                                Button("Kurulum") { model.setup = true }.buttonStyle(.borderedProminent)
                                Button("Mock başlat") { model.setMock(true) }.buttonStyle(.bordered)
                            }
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
                    Sparkline(values: showMS && s.source != 2 ? model.recent : model.history.map(\.fps),
                              milliseconds: showMS && s.source != 2, tint: accent)
                        .frame(height: 88)
                    HStack {
                        metric("%1 LOW", s.low1.reading())
                        metric("%5 LOW", s.low5.reading())
                        metric("JITTER", "%" + s.jitter.reading(2))
                    }
                    Toggle("Tekil kare modu", isOn: $model.singleFrames).font(.subheadline.bold())
                        .disabled(recorder.elapsed != nil || model.mock)
                    if !model.singleFrames {
                        Text("Saniyede bir ortalama FPS alınır. Kare süresi, Low ve jitter ölçülmez.")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else if s.source == 2 {
                        Text("Kare akışı şu an alınamıyor, ortalama FPS gösteriliyor. 30 sn sonra yeniden denenir.")
                            .font(.footnote).foregroundStyle(.orange)
                    } else if s.source == 1 || s.source >= 3 {
                        Text("Son kare \(s.frame_ms.reading(2)) ms  ·  Low ve jitter son 10 sn")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let note = gameNote {
                        Text(note).font(.footnote).foregroundStyle(model.game == 4 ? Color.pulse : .orange)
                    }
                }.card()
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Label("PiP HUD", systemImage: "pip").font(.headline)
                        Spacer()
                        Button(hud.presenting ? "PiP kapat" : "PiP aç") { hud.toggle() }
                            .buttonStyle(.borderedProminent)
                            .disabled(!hud.supported || (!hud.presenting && !s.fps.isFinite))
                    }
                    Preview(hud: hud).aspectRatio(hud.aspect, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    HStack {
                        Picker("Görünüm", selection: $hud.layout) {
                            Text("Genel").tag(0)
                            Text("Çekirdek").tag(1)
                            Text("İkisi").tag(2)
                        }.pickerStyle(.segmented)
                        Toggle("Detaylı", isOn: $hud.details).toggleStyle(.button).font(.subheadline)
                    }
                    Divider()
                    HStack {
                        if let elapsed = recorder.elapsed {
                            Label(clock(elapsed), systemImage: "record.circle").foregroundStyle(.red).bold()
                            Spacer()
                            Button("Kaydı bitir") {
                                recorder.finish("Tamamlandı")
                                model.tab = 2
                            }.buttonStyle(.borderedProminent).tint(.red)
                        } else {
                            Text("Kaydı başlat, PiP’i aç, oyuna gir.").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button("Kaydı başlat") { recorder.start(singleFrames: model.singleFrames) }
                                .buttonStyle(.bordered).disabled(!model.running || s.source == 0)
                        }
                    }
                    if !recorder.issue.isEmpty { Text(recorder.issue).font(.footnote).foregroundStyle(.orange) }
                    if let name = model.launching { Label("\(name) açılıyor", systemImage: "gamecontroller").font(.footnote) }
                    if !model.launchIssue.isEmpty {
                        Text(model.launchIssue).font(.footnote).foregroundStyle(.orange)
                    }
                    if !hud.issue.isEmpty {
                        Text(hud.issue).font(.footnote).foregroundStyle(.orange)
                    }
                }.card()
                VStack(alignment: .leading, spacing: 14) {
                    Label("İşlemci", systemImage: "cpu").font(.headline)
                    HStack {
                        metric("CPU", percent(s.cpu))
                        metric("GPU", percent(s.gpu))
                        metric("RENDER", percent(s.renderer))
                        metric("TILER", percent(s.tiler))
                    }
                    if !s.coreLoads.isEmpty { CoreBars(loads: s.coreLoads, tint: accent) }
                    HStack {
                        metric("≈ E / P GHz", (s.e_mhz / 1000).reading(1) + " / " + (s.p_mhz / 1000).reading(1))
                        metric("≈ CPU", s.e_w.isFinite ? (s.e_w + s.p_w).reading(1) + " W" : "—")
                        metric("≈ CPU ISI", s.cpu_c.reading() + " °C")
                    }
                    HStack {
                        metric("≈ GPU MHz", s.gpu_mhz.reading())
                        metric("≈ GPU", s.gpu_w.reading(1) + " W")
                        metric("≈ GPU ISI", s.gpu_c.reading() + " °C")
                    }
                    Text("≈ işaretliler model tahminidir. Isılar kalibre edilmemiştir."
                         + (s.own_cpu.isFinite ? " Pulse’un kendi CPU yükü %\(s.own_cpu.reading(1))." : ""))
                        .font(.caption).foregroundStyle(.secondary)
                    if s.load == -1 {
                        Text("CPU ve GPU yükü alınamadı.").font(.caption).foregroundStyle(.orange)
                    }
                }.card()
                VStack(alignment: .leading, spacing: 14) {
                    Label(model.appName.isEmpty ? "En yoğun uygulama" : model.appName,
                          systemImage: "gamecontroller").font(.headline).lineLimit(1)
                    HStack {
                        metric("CPU", percent(s.app_cpu))
                        metric("RAM", s.app_ram.reading() + " MB")
                    }
                    Text("O anda işlemciyi en çok kullanan uygulama")
                        .font(.caption).foregroundStyle(.secondary)
                }.card()
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        metric(s.charging.map { $0.whole ? "ŞARJ GÜCÜ" : "PİLE GİREN" } ?? "CANLI GÜÇ", s.powerText)
                        metric(s.power == 3 ? "TELEFON" : "ÖLÇÜLEN", s.system_w.reading(2) + " W")
                        metric("PİL ISISI", s.battery_c.reading(1) + " °C")
                    }
                    HStack {
                        metric("PİL GÜCÜ", s.watts.reading(2) + " W")
                        metric("AKIM", s.amps.reading(2) + " A")
                        metric("VOLTAJ", s.volts.reading(2) + " V")
                    }
                    if s.live_w.isFinite {
                        Text("≈ yükten tahmin edilir, her sensör ölçümünde düzelir (yaklaşık 20 sn)."
                             + (s.live_error.isFinite ? " Son ölçümlerde ortalama sapma \(s.live_error.reading(2)) W." : ""))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Divider()
                    Label(model.battery, systemImage: "battery.75percent")
                    Label("Termal durum · \(model.thermal)", systemImage: "thermometer.medium")
                    Text(s.power == 2 ? "Sentetik güç · Gerçek pil ve sıcaklık durumu" :
                            s.power == 3 ? (s.input_w.isFinite ? "Şarjda · Şarj aletinden çekilen toplam güç" : "Şarjda · Şarj aletinin verdiği güç okunamıyor") : s.power == 1 ? "Pil uçlarındaki güç · |V × A|" : "Güç verisi yok")
                        .font(.caption).foregroundStyle(.secondary)
                }.card()
                if model.running {
                    Button("Oturumu durdur", role: .destructive) { model.stopByUser() }
                        .buttonStyle(.bordered).frame(maxWidth: .infinity)
                }
            }
            .monospacedDigit().padding()
        }
        .background(Color.canvas.ignoresSafeArea())
    }

    private func percent(_ value: Double) -> String { value.isFinite ? "%" + value.reading() : "—" }

    private func metric(_ name: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(name).font(.caption2.bold()).tracking(1.2).foregroundStyle(.secondary)
            Text(value).font(.title3.bold()).lineLimit(1).minimumScaleFactor(0.6)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension View {
    func card() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .padding(16).background(Color.panel, in: RoundedRectangle(cornerRadius: 20))
    }
}

private struct CoreBars: View {
    let loads: [Double]
    let tint: Color

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            ForEach(loads.indices, id: \.self) { index in
                let load = loads[index].isFinite ? loads[index] : 0
                VStack(spacing: 4) {
                    ZStack(alignment: .bottom) {
                        RoundedRectangle(cornerRadius: 5).fill(.white.opacity(0.08))
                        RoundedRectangle(cornerRadius: 5).fill(tint).frame(height: 54 * load / 100)
                    }.frame(height: 54)
                    Text(coreName(index, of: loads.count)).font(.caption2.bold()).foregroundStyle(.secondary)
                    Text(loads[index].reading()).font(.caption2)
                }.frame(maxWidth: .infinity)
            }
        }
    }
}

private struct Sparkline: View {
    let values: [Double]
    let milliseconds: Bool
    let tint: Color

    var body: some View {
        Canvas { context, size in
            let values = values.filter(\.isFinite)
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
