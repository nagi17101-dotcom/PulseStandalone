import SwiftUI

struct Reports: View {
    @ObservedObject var recorder: Recorder
    @State private var picking = false
    @State private var picked = [String]()
    @State private var comparing = false
    @State private var doomed: Session?

    var body: some View {
        NavigationStack {
            List {
                if let elapsed = recorder.elapsed {
                    Label("Kayıt sürüyor · " + clock(elapsed), systemImage: "record.circle").foregroundStyle(.red)
                }
                if !recorder.issue.isEmpty { Text(recorder.issue).foregroundStyle(.orange) }
                ForEach(recorder.sessions) { session in
                    if picking {
                        Button { toggle(session.id) } label: {
                            HStack {
                                Image(systemName: picked.contains(session.id) ? "checkmark.circle.fill" : "circle")
                                line(session)
                            }
                        }.buttonStyle(.plain)
                    } else {
                        NavigationLink(value: session.id) { line(session) }
                            .swipeActions { Button("Sil") { doomed = session }.tint(.red) }
                    }
                }
            }
            .overlay {
                if recorder.sessions.isEmpty && recorder.elapsed == nil {
                    ContentUnavailableView("Henüz kayıt yok", systemImage: "chart.xyaxis.line",
                        description: Text("Canlı bölümünde Kaydı başlat’a dokun, PiP’i aç ve oyuna gir."))
                }
            }
            .navigationTitle("Raporlar")
            .toolbar {
                if picking {
                    Button("Vazgeç") { picking = false }
                    Button("Karşılaştır") { comparing = true }.disabled(picked.count != 2)
                } else {
                    Button("Karşılaştır") {
                        picked = []
                        picking = true
                    }.disabled(recorder.sessions.count < 2)
                }
            }
            .navigationDestination(for: String.self) { id in
                if let session = recorder.sessions.first(where: { $0.id == id }) {
                    ReportScreen(recorder: recorder, session: session)
                }
            }
            .navigationDestination(isPresented: $comparing) {
                Comparison(sessions: picked.compactMap { id in recorder.sessions.first { $0.id == id } })
            }
            .confirmationDialog("Kayıt kalıcı olarak silinsin mi?", isPresented: Binding(
                get: { doomed != nil }, set: { if !$0 { doomed = nil } }), titleVisibility: .visible) {
                Button("Sil", role: .destructive) {
                    if let doomed { recorder.delete(doomed) }
                    doomed = nil
                }
            }
        }
    }

    private func toggle(_ id: String) {
        if let index = picked.firstIndex(of: id) { picked.remove(at: index) } else if picked.count < 2 { picked.append(id) }
    }

    private func line(_ s: Session) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(s.name).font(.headline)
            Text(date(s) + " · " + clock(s.duration)).font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 14) {
                Text(text(s.stats?.fps, 1) + " FPS").foregroundStyle(Tone.fps)
                Text(text(s.stats?.w, 2) + " W").foregroundStyle(Tone.watt)
                Text("CPU %" + text(s.stats?.cpu)).foregroundStyle(Tone.cpu)
                Text("GPU %" + text(s.stats?.gpu)).foregroundStyle(Tone.gpu)
            }.font(.caption.bold())
        }.monospacedDigit()
    }
}

enum Tone {
    static let fps = Color(red: 0.34, green: 0.91, blue: 0.64)
    static let heat = Color(red: 1, green: 0.58, blue: 0.43)
    static let watt = Color(red: 1, green: 0.82, blue: 0.40)
    static let gpu = Color(red: 0.73, green: 0.60, blue: 1)
    static let cpu = Color(red: 0.44, green: 0.73, blue: 1)
    static let frame = Color(red: 0.40, green: 0.86, blue: 0.89)
    static let bands = [fps, Color(red: 0.81, green: 0.86, blue: 0.40), watt, Color(red: 1, green: 0.45, blue: 0.44)]
}

private func text(_ value: Double?, _ places: Int = 0, _ unit: String = "") -> String {
    guard let value, value.isFinite else { return "—" }
    return value.reading(places) + unit
}

private func date(_ s: Session) -> String {
    s.date.formatted(.dateTime.day().month(.twoDigits).year().hour().minute().locale(Locale(identifier: "tr_TR")))
}

private struct Shared: Identifiable {
    let url: URL
    var id: String { url.path }
}

private struct ShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

private struct ReportScreen: View {
    let recorder: Recorder
    @State var session: Session
    @State private var report: Report?
    @State private var start = 0.0
    @State private var end = 1.0
    @State private var cursor: Double?
    @State private var shared: Shared?
    @State private var issue = ""

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                if let report {
                    VStack(alignment: .leading, spacing: 10) {
                        TextField("Oyun adı", text: $session.name).font(.title3.bold())
                        TextField("Not: soğutucu, grafik ayarı, parlaklık…", text: Binding(
                            get: { session.note ?? "" }, set: { session.note = String($0.prefix(200)) }))
                    }
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { recorder.update(session) }
                    .card()
                    if session.rows.count > 2 { trim(report) }
                    ReportBody(session: session, report: report, cursor: $cursor)
                    if !issue.isEmpty { Text(issue).foregroundStyle(.orange) }
                } else {
                    ProgressView("Rapor hazırlanıyor").padding(60)
                }
            }.padding()
        }
        .monospacedDigit()
        .background(Color.canvas.ignoresSafeArea())
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("Seans raporu").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Menu {
                Button("Resim (PNG)", systemImage: "photo") { export("png") }
                Button("Veri (JSON)", systemImage: "curlybraces") { export("json") }
                Button("Tablo (CSV)", systemImage: "tablecells") { export("csv") }
            } label: { Image(systemName: "square.and.arrow.up") }
            .disabled(report == nil)
        }
        .sheet(item: $shared) { ShareSheet(url: $0.url) }
        .task { await open() }
        .onDisappear { if report != nil { recorder.update(session) } }
    }

    private func trim(_ report: Report) -> some View {
        let count = Double(session.rows.count)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Seans kırpma").font(.headline)
                Spacer()
                if report.trimmed {
                    Button("Sıfırla") {
                        start = 0
                        end = count
                        recount()
                    }.font(.caption.bold())
                }
            }
            HStack {
                Text("Baş").frame(width: 34, alignment: .leading)
                Slider(value: Binding(get: { start }, set: { start = min($0, end - 1) }), in: 0...(count - 1), step: 1) {
                    if !$0 { recount() }
                }
            }
            HStack {
                Text("Son").frame(width: 34, alignment: .leading)
                Slider(value: Binding(get: { end }, set: { end = max($0, start + 1) }), in: 1...count, step: 1) {
                    if !$0 { recount() }
                }
            }
            Text((report.trimmed ? "Kırpıldı · " : "Tam seans · ") + clock(session.rows[Int(start)].t) + " – "
                 + clock(Int(end) < session.rows.count ? session.rows[Int(end)].t : session.duration))
                .font(.caption).foregroundStyle(.secondary)
        }.font(.subheadline).card()
    }

    private func recount() {
        let whole = start == 0 && Int(end) == session.rows.count
        session.reportRange = whole ? nil : [Int(start), Int(end)]
        cursor = nil
        report = Report(session, range: Int(start)..<Int(end))
    }

    private func open() async {
        guard report == nil else { return }
        let source = session
        let (full, first) = await Task.detached { () -> (Session, Report) in
            let full = Recorder.load(source)
            return (full, Report(full, range: Self.range(full)))
        }.value
        let range = Self.range(full)
        start = Double(range.lowerBound)
        end = Double(range.upperBound)
        session = full
        report = first
    }

    nonisolated static func range(_ s: Session) -> Range<Int> {
        guard let r = s.reportRange, r.count == 2, r[0] >= 0, r[0] < r[1], r[1] <= s.rows.count else {
            return 0..<s.rows.count
        }
        return r[0]..<r[1]
    }

    private func export(_ kind: String) {
        guard let report else { return }
        do {
            let data: Data
            switch kind {
            case "png":
                let page = VStack(alignment: .leading, spacing: 14) {
                    ReportHeader(session: session, report: report)
                    ReportBody(session: session, report: report, cursor: .constant(nil))
                }
                .monospacedDigit().padding(16).frame(width: 440).background(Color.canvas)
                .environment(\.colorScheme, .dark)
                let renderer = ImageRenderer(content: page)
                renderer.scale = 2
                guard let image = renderer.uiImage?.pngData() else { issue = "Resim oluşturulamadı."; return }
                data = image
            case "json":
                data = try Recorder.encoder().encode(session)
            default:
                data = Data(table(report.rows).utf8)
            }
            let url = FileManager.default.temporaryDirectory.appending(path: "Pulse-\(session.id).\(kind)")
            try data.write(to: url, options: .atomic)
            shared = Shared(url: url)
        } catch { issue = error.localizedDescription }
    }

    private func table(_ rows: [Row]) -> String {
        let columns: [(String, (Row) -> Double?)] = [
            ("t", { $0.t }), ("fps", { $0.fps }), ("temp", { $0.temp }), ("w", { $0.w }), ("mv", { $0.mv }),
            ("est_live_w", { $0.est_live_w }), ("cpu", { $0.cpu }), ("systemCpu", { $0.systemCpu }),
            ("ram", { $0.ram }), ("gpu", { $0.gpu }), ("renderer", { $0.renderer }), ("tiler", { $0.tiler }),
            ("est_e_mhz", { $0.est_e_mhz }), ("est_p_mhz", { $0.est_p_mhz }), ("est_gpu_mhz", { $0.est_gpu_mhz }),
            ("cpuW", { $0.cpuW }), ("gpuW", { $0.gpuW }), ("est_cpu_temp_c", { $0.est_cpu_temp_c }),
            ("est_gpu_temp_c", { $0.est_gpu_temp_c })]
        let count = rows.map { $0.cores?.count ?? 0 }.max() ?? 0
        let head = columns.map(\.0) + (0..<count).map { "core\($0)" }
        let lines = rows.map { row -> String in
            let cores = (0..<count).map { ($0 < (row.cores?.count ?? 0)) ? row.cores?[$0] : nil }
            return (columns.map { $0.1(row) } + cores).map { $0.map { "\($0)" } ?? "" }.joined(separator: ",")
        }
        return "\u{FEFF}" + ([head.joined(separator: ",")] + lines).joined(separator: "\r\n") + "\r\n"
    }
}

private struct ReportHeader: View {
    let session: Session
    let report: Report

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("PULSE / SEANS RAPORU").font(.caption.bold()).tracking(3).foregroundStyle(Tone.fps)
            Text(session.name).font(.largeTitle.bold())
            Text((session.reportDevice ?? "iPhone") + "\n" + date(session)).foregroundStyle(.secondary)
            Text((report.trimmed ? "Kırpıldı · " : "Tam seans · ") + clock(report.from) + " – " + clock(report.to))
                .bold().foregroundStyle(Tone.fps)
            if let note = session.note, !note.isEmpty { Text(note) }
        }.font(.subheadline)
    }
}

private struct ReportBody: View {
    let session: Session
    let report: Report
    @Binding var cursor: Double?

    private var figures: [(String, String, Color)] {
        let r = report
        return [
            ("Ort. FPS", text(r.fps.mean, 1), Tone.fps), ("%1 Low", text(r.low, 1), Tone.fps),
            ("%5 Low", text(r.low5, 1), Tone.fps), ("Jitter", text(r.jitter, 2, " %"), Tone.fps),
            ("Kare ort. / maks.", text(r.ms, 1) + " / " + text(r.maxMs, 0, " ms"), Tone.fps),
            ("Ölçülen güç", text(r.watts, 2, " W"), Tone.watt),
            ("Verim", text(r.efficiency, 2, " FPS/W"), Tone.watt), ("Enerji", text(r.wattHours, 3, " Wh"), Tone.watt),
            ("Pil ilk → zirve", text(r.startTemp, 1) + " → " + text(r.extent { $0.temp }.peak, 1, "°"), Tone.heat),
            ("≈CPU / ≈GPU ısısı", text(r.extent { $0.est_cpu_temp_c }.mean) + " / "
                + text(r.extent { $0.est_gpu_temp_c }.mean, 0, "°"), Tone.heat)
        ]
    }

    var body: some View {
        VStack(spacing: 14) {
            Grid(horizontalSpacing: 10, verticalSpacing: 10) {
                ForEach(0..<5, id: \.self) { row in
                    GridRow {
                        ForEach(0..<2, id: \.self) { column in
                            let figure = figures[row * 2 + column]
                            VStack(alignment: .leading, spacing: 4) {
                                Text(figure.0).font(.caption).foregroundStyle(.secondary)
                                Text(figure.1).font(.title3.bold()).foregroundStyle(figure.2)
                            }
                            .lineLimit(1).minimumScaleFactor(0.6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12).background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
                        }
                    }
                }
            }
            charts
            groups
            Text(notes).font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func line(_ name: String, _ color: Color, right: Bool = false, _ pick: (Row) -> Double?) -> PlotLine {
        PlotLine(name: name, color: color, marks: report.rows.map { Mark(t: $0.t, v: pick($0)) }, right: right)
    }

    private func mean(_ cores: [Double]?, _ range: Range<Int>) -> Double? {
        guard let cores, cores.count == 6 else { return nil }
        return cores[range].reduce(0, +) / Double(range.count)
    }

    private var charts: some View {
        let r = report, span = r.duration
        let heat = r.extent { $0.temp }, ram = r.extent { $0.ram }
        let power = max(r.peakWatts ?? 0, r.livePeak ?? 0)
        return VStack(spacing: 14) {
            Plot(title: "FPS ve sıcaklık", lines: [line("FPS", Tone.fps) { $0.fps }, line("Pil °C", Tone.heat, right: true) { $0.temp }],
                 span: span, range: 0...max(70, (((r.fps.peak ?? 0) / 30).rounded(.up)) * 30 + 10),
                 rightRange: ((heat.least ?? 20).rounded(.down) - 1)...((heat.peak ?? 40).rounded(.up) + 1),
                 guides: [30, 60], height: 200, cursor: $cursor).card()
            VStack(alignment: .leading, spacing: 12) {
                Plot(title: "Kare süresi (ms)", lines: [PlotLine(name: "ms", color: Tone.frame, marks: r.frames)],
                     span: span, range: 0...max(20, ((r.maxMs ?? 0) / 5).rounded(.up) * 5 + 5), mean: r.ms, cursor: $cursor)
                HStack {
                    Text("FPS stabilitesi").bold()
                    Spacer()
                    Text(">33 ms  \(r.over33)   ·   >50 ms  \(r.over50)" + (r.perFrame ? " kare" : " örnek"))
                        .foregroundStyle(.secondary)
                }.font(.caption)
                GeometryReader { box in
                    HStack(spacing: 0) {
                        ForEach(0..<4, id: \.self) { n in
                            Tone.bands[n].frame(width: box.size.width * (r.bins[n] ?? 0) / 100)
                        }
                    }
                }.frame(height: 9)
                HStack {
                    ForEach(0..<4, id: \.self) { n in
                        Text(["55+", "45–55", "30–45", "<30"][n] + "\n%" + text(r.bins[n], 1))
                            .foregroundStyle(Tone.bands[n]).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }.font(.caption.bold())
            }.card()
            Plot(title: "CPU yükü (%)", lines: [line("Toplam", Tone.fps) { $0.systemCpu },
                line("E çekirdekler", Tone.cpu) { mean($0.cores, 0..<4) }, line("P çekirdekler", Tone.gpu) { mean($0.cores, 4..<6) }],
                 span: span, range: 0...100, cursor: $cursor).card()
            Plot(title: "≈ Küme frekansları (MHz)", lines: [line("E", Tone.cpu) { $0.est_e_mhz }, line("P", Tone.gpu) { $0.est_p_mhz }],
                 span: span, range: 0...4500, cursor: $cursor).card()
            Plot(title: "Güç (W)", lines: [line("Ölçülen", Tone.watt) { $0.w }, line("≈ Canlı", Tone.frame) { $0.est_live_w }],
                 span: span, range: 0...max(2, (power + 0.2).rounded(.up)), cursor: $cursor).card()
            Plot(title: "GPU yükü (%)", lines: [line("GPU", Tone.gpu) { $0.gpu }], span: span, range: 0...100, cursor: $cursor).card()
            Plot(title: "Bellek (MiB)", lines: [line("Oyun RAM", Tone.cpu) { $0.ram }], span: span,
                 range: max(0, ((ram.least ?? 0) / 100).rounded(.down) * 100 - 50)...(((ram.peak ?? 0) / 100).rounded(.up) * 100 + 50),
                 cursor: $cursor).card()
        }
    }

    private func pair(_ name: String, _ unit: String, _ places: Int = 1, estimate: Bool = false,
                      _ pick: (Row) -> Double?) -> [String] {
        let e = report.extent(pick), mark = estimate && e.mean != nil ? "≈" : ""
        return [name, mark + text(e.mean, places, unit), mark + text(e.peak, places, unit)]
    }

    private func group(_ title: String, _ color: Color, _ rows: [[String]]) -> some View {
        VStack(spacing: 9) {
            HStack {
                Text(title).font(.headline).foregroundStyle(color)
                Spacer()
                if rows.contains(where: { $0.count == 3 }) {
                    Text("Ort.").frame(width: 92, alignment: .trailing)
                    Text("Zirve").frame(width: 92, alignment: .trailing)
                }
            }.foregroundStyle(.secondary)
            ForEach(rows, id: \.first) { row in
                HStack {
                    Text(row[0]).foregroundStyle(.secondary)
                    Spacer()
                    if row.count == 3 {
                        Text(row[1]).bold().frame(width: 92, alignment: .trailing)
                        Text(row[2]).bold().frame(width: 92, alignment: .trailing)
                    } else {
                        Text(row[1]).bold()
                    }
                }
            }
        }.font(.footnote).lineLimit(1).minimumScaleFactor(0.7).card()
    }

    private var groups: some View {
        let r = report, volts = r.extent { $0.mv }, ram = r.extent { $0.ram }
        let cores = (0..<6).map { r.core($0) }
        return VStack(spacing: 14) {
            group("CPU", Tone.cpu, [
                pair("Oyun yükü", " %") { $0.cpu }, pair("Sistem yükü", " %") { $0.systemCpu },
                pair("Pulse’un yükü", " %", 2) { $0.pulseCpu },
                pair("CPU gücü", " W", 2, estimate: true) { $0.cpuW },
                pair("Sıcaklık", " °C", 0, estimate: true) { $0.est_cpu_temp_c },
                pair("E frekansı", " MHz", 0, estimate: true) { $0.est_e_mhz },
                pair("E kümesi", " W", 2, estimate: true) { $0.est_e_cluster_w },
                pair("P frekansı", " MHz", 0, estimate: true) { $0.est_p_mhz },
                pair("P kümesi", " W", 2, estimate: true) { $0.est_p_cluster_w }])
            if cores.contains(where: { $0.mean != nil }) {
                group("Çekirdekler", Tone.cpu, cores.enumerated().map { index, e in
                    [coreName(index, of: 6), text(e.mean, 1, " %"), text(e.peak, 1, " %")]
                })
            }
            group("GPU", Tone.gpu, [
                pair("GPU yükü", " %") { $0.gpu }, pair("Frekans", " MHz", 0, estimate: true) { $0.est_gpu_mhz },
                pair("GPU gücü", " W", 2, estimate: true) { $0.gpuW },
                pair("Sıcaklık", " °C", 0, estimate: true) { $0.est_gpu_temp_c },
                pair("Render yükü", " %") { $0.renderer }, pair("Tiler yükü", " %") { $0.tiler }])
            group("Performans", Tone.fps, [
                ["Ort. FPS", text(r.fps.mean, 1)], ["%1 Low FPS", text(r.low, 1)], ["%5 Low FPS", text(r.low5, 1)],
                ["Min. / maks. FPS", text(r.fps.least, 1) + " / " + text(r.fps.peak, 1)],
                ["Ort. kare süresi", text(r.ms, 2, " ms")], ["Maks. kare süresi", text(r.maxMs, 2, " ms")],
                ["Jitter", text(r.jitter, 2, " %")], ["Ort. RAM", text(ram.mean, 0, " MiB")],
                ["Zirve RAM", text(ram.peak, 0, " MiB")], ["Verimlilik", text(r.efficiency, 2, " FPS/W")]])
            group("Batarya", Tone.watt, [
                ["Ölçülen", text(r.watts, 2, " W"), text(r.peakWatts, 2, " W")],
                ["≈ Tahmin dahil", text(r.liveWatts, 2, " W"), text(r.livePeak, 2, " W")],
                pair("Tahmin sapması", " W", 2) { $0.est_error_w },
                ["Enerji", text(r.wattHours, 4, " Wh")], ["Ort. voltaj", text(volts.mean, 0, " mV")],
                ["Min. / maks. voltaj", text(volts.least) + " / " + text(volts.peak, 0, " mV")],
                ["İlk / zirve sıcaklık", text(r.startTemp, 1) + " / " + text(r.extent { $0.temp }.peak, 1, " °C")]])
        }
    }

    private var notes: String {
        (report.perFrame ? "Kare bazlı. Kare süreleri cihazın ekran olaylarından gelir."
            : "Saniye bazlı. Tekil kare akışı eksik olduğu için saniyelik ortalamalar kullanıldı, kısa takılmalar gizlenebilir.")
        + " Low FPS = 1000 / en uzun %1 veya %5 sürelerin ortalaması. Jitter = 100 × ortalama(|ΔFT|) / ortalama(FT)."
        + " ≈ işaretli değerler model tahminidir, sensörü yoktur. CPU ve GPU sıcaklıkları kalibre edilmemiştir."
        + " Güç ölçümü " + text(report.coverage, 0) + " sn. Grafikteki değerleri görmek için dokunun."
    }
}

private struct Comparison: View {
    let sessions: [Session]
    @State private var reports = [Report]()
    @State private var cursor: Double?

    var body: some View {
        ScrollView {
            if reports.count == 2, sessions.count == 2 {
                let a = reports[0], b = reports[1]
                VStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(0..<2, id: \.self) { n in
                            Text((n == 0 ? "A · " : "B · ") + sessions[n].name).bold()
                                .foregroundStyle(n == 0 ? Tone.fps : Tone.cpu)
                            Text(date(sessions[n]) + " · " + clock(reports[n].duration) + (sessions[n].note.map { " · " + $0 } ?? ""))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if a.perFrame != b.perFrame {
                            Text("Biri kare, diğeri saniye bazlı. Low ve jitter doğrudan kıyaslanamaz.")
                                .font(.caption).foregroundStyle(.orange)
                        }
                        Divider()
                        row("Ölçüm", "A", "B", "B − A").foregroundStyle(.secondary)
                        ForEach(values(a, b), id: \.0) { name, x, y, places in
                            let delta = x.flatMap { x in y.map { $0 - x } }
                            row(name, text(x, places), text(y, places), ((delta ?? 0) > 0 ? "+" : "") + text(delta, places))
                        }
                    }.font(.footnote).card()
                    plot("FPS", a, b, floor: 0, least: 70) { $0.fps }
                    plot("Pil sıcaklığı (°C)", a, b, floor: nil, least: 0) { $0.temp }
                    plot("Ölçülen güç (W)", a, b, floor: 0, least: 2) { $0.w }
                }.padding()
            } else {
                ProgressView().padding(60)
            }
        }
        .monospacedDigit()
        .background(Color.canvas.ignoresSafeArea())
        .navigationTitle("Karşılaştırma").navigationBarTitleDisplayMode(.inline)
        .task {
            let source = sessions
            reports = await Task.detached {
                source.map { let full = Recorder.load($0); return Report(full, range: ReportScreen.range(full)) }
            }.value
        }
    }

    private func row(_ name: String, _ a: String, _ b: String, _ d: String) -> some View {
        HStack {
            Text(name).frame(maxWidth: .infinity, alignment: .leading)
            ForEach(Array([a, b, d].enumerated()), id: \.offset) { Text($0.element).frame(width: 64, alignment: .trailing) }
        }.lineLimit(1).minimumScaleFactor(0.7)
    }

    private func values(_ a: Report, _ b: Report) -> [(String, Double?, Double?, Int)] {
        func item(_ name: String, _ places: Int, _ pick: (Report) -> Double?) -> (String, Double?, Double?, Int) {
            (name, pick(a), pick(b), places)
        }
        return [item("Ort. FPS", 1) { $0.fps.mean }, item("%1 Low", 1) { $0.low }, item("%5 Low", 1) { $0.low5 },
                item("Jitter %", 2) { $0.jitter }, item("Ort. ms", 2) { $0.ms }, item("Maks. ms", 1) { $0.maxMs },
                item("Güç W", 2) { $0.watts }, item("FPS/W", 2) { $0.efficiency }, item("Enerji Wh", 3) { $0.wattHours },
                item("CPU %", 1) { $0.extent { $0.systemCpu }.mean }, item("GPU %", 1) { $0.extent { $0.gpu }.mean },
                item("RAM MiB", 0) { $0.extent { $0.ram }.mean }, item("İlk pil °C", 1) { $0.startTemp },
                item("Zirve pil °C", 1) { $0.extent { $0.temp }.peak }]
    }

    private func plot(_ title: String, _ a: Report, _ b: Report, floor: Double?, least: Double,
                      _ pick: @escaping (Row) -> Double?) -> some View {
        func line(_ name: String, _ color: Color, _ r: Report) -> PlotLine {
            PlotLine(name: name, color: color, marks: r.rows.map { Mark(t: $0.t, v: pick($0)) })
        }
        let x = a.extent(pick), y = b.extent(pick)
        let low = floor ?? (min(x.least ?? 20, y.least ?? 20).rounded(.down) - 1)
        let high = max(least, low + 2, max(x.peak ?? 0, y.peak ?? 0).rounded(.up) + 1)
        return Plot(title: title, lines: [line("A", Tone.fps, a), line("B", Tone.cpu, b)],
                    span: max(a.duration, b.duration), range: low...high, cursor: $cursor).card()
    }
}
