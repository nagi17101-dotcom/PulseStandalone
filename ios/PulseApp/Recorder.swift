import SwiftUI
import QuartzCore

/// Records one row per second. Rows are appended to disk at once, so a crash loses little.
@MainActor
final class Recorder: ObservableObject {
    @Published private(set) var sessions = [Session]()
    @Published private(set) var trash = [Session]()
    @Published private(set) var elapsed: Double?
    @Published var issue = ""
    /// Exact time for PiP. `elapsed` changes once a second, and only while Pulse is on screen.
    private(set) var seconds: Double?
    var visible = true
    /// Keep every frame time, or only one average per second.
    private var singleFrames = true
    private var title: String?
    private var fromGame = false

    private var current: Session?
    private var file: FileHandle?
    private var began = 0.0
    private var next = 1.0
    private var pending = [Double]()
    private var names = [String: Int]()
    private var written = [Row]()
    nonisolated static let folder = URL.documentsDirectory.appending(path: "Sessions")

    nonisolated private static func meta(_ id: String) -> URL { folder.appending(path: id + ".json") }
    nonisolated private static func rows(_ id: String) -> URL { folder.appending(path: id + ".rows") }

    nonisolated static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    nonisolated static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    init() {
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        reload()
    }

    private func reload() {
        let files = (try? FileManager.default.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: nil)) ?? []
        let all: [Session] = files.filter { $0.pathExtension == "json" }.compactMap { url in
            guard let data = try? Data(contentsOf: url),
                  var s = try? Self.decoder().decode(Session.self, from: data) else { return nil }
            if s.reason == nil {
                // Pulse was closed during this recording. Keep what reached the disk.
                s = Self.load(s)
                s.duration = (s.rows.last?.t ?? 0) + 1
                s.reason = "Yarıda kaldı"
                s.stats = Report(s).brief
                s.rows = []
                try? save(s)
            }
            return s
        }.sorted { $0.date > $1.date }
        sessions = all.filter { $0.deleted != true }
        trash = all.filter { $0.deleted == true }
    }

    nonisolated static func load(_ session: Session) -> Session {
        var s = session
        let text = (try? String(contentsOf: rows(s.id), encoding: .utf8)) ?? ""
        let json = Self.decoder()
        // The last line may be incomplete after a crash.
        s.rows = text.split(separator: "\n").compactMap { try? json.decode(Row.self, from: Data($0.utf8)) }
        return s
    }

    private func save(_ session: Session) throws {
        var s = session
        s.rows = []
        try Self.encoder().encode(s).write(to: Self.meta(s.id), options: .atomic)
    }

    func start(singleFrames: Bool, title: String? = nil) {
        guard current == nil else { return }
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let now = Date()
        var s = Session(id: stamp.string(from: now), name: "Oturum", date: now)
        s.reportDevice = Self.device
        do {
            try save(s)
            try Data().write(to: Self.rows(s.id))
            file = try FileHandle(forWritingTo: Self.rows(s.id))
        } catch {
            issue = "Kayıt dosyası açılamadı. " + error.localizedDescription
            try? FileManager.default.removeItem(at: Self.meta(s.id))
            return
        }
        issue = ""
        self.singleFrames = singleFrames
        self.title = title
        current = s
        began = CACurrentMediaTime()
        next = 1
        pending = []
        names = [:]
        written = []
        elapsed = 0
        seconds = 0
    }

    func add(_ s: PulseSnapshot, app: String, frames: [Double]) {
        guard current != nil else { return }
        let now = CACurrentMediaTime() - began
        seconds = now
        if visible && Int(now) != Int(elapsed ?? -1) { elapsed = now }
        if fromGame != (s.source == 4) {
            fromGame = s.source == 4
            pending = []
        }
        pending += frames
        guard now >= next else { return }
        next = now.rounded(.down) + 1
        if !app.isEmpty { names[app, default: 0] += 1 }

        func value(_ number: Double, _ places: Double = 100) -> Double? {
            number.isFinite ? (number * places).rounded() / places : nil
        }
        var row = Row()
        row.t = (now * 1000).rounded() / 1000
        row.time = Date().ISO8601Format()
        row.fps = value(s.fps)
        if singleFrames {
            row.frameSource = s.source == 4 ? "game" : nil
            // The game reports about once a second. Do not repeat an old value.
            if s.source == 4 && pending.isEmpty { row.fps = nil }
            row.tapStatus = s.source == 2 ? "fallback" : "ok"
            row.tapMs = pending.isEmpty ? nil : pending.compactMap { value($0) }.filter { $0 > 0 }
        }
        row.temp = value(s.battery_c)
        row.external = s.power == 3
        row.chargeW = value(s.input_w, 1000)
        if s.power != 3 {
            row.w = value(s.system_w.isFinite ? s.system_w : s.watts, 1000)
            row.est_live_w = value(s.live_w, 1000)
            row.est_error_w = value(s.live_error, 1000)
        }
        row.mv = value(s.volts * 1000, 1)
        row.cpu = value(s.app_cpu)
        row.systemCpu = value(s.cpu)
        row.ram = value(s.app_ram)
        let cores = s.coreLoads
        if !cores.isEmpty && cores.allSatisfy(\.isFinite) {
            row.cores = cores.compactMap { value($0) }
            if cores.count == 6 { row.coreTypes = ["E", "E", "E", "E", "P", "P"] }
        }
        row.gpu = value(s.gpu)
        row.pulseCpu = value(s.own_cpu)
        row.renderer = value(s.renderer)
        row.tiler = value(s.tiler)
        row.est_e_mhz = value(s.e_mhz, 1)
        row.est_p_mhz = value(s.p_mhz, 1)
        row.est_gpu_mhz = value(s.gpu_mhz, 1)
        row.est_e_cluster_w = value(s.e_w, 1000)
        row.est_p_cluster_w = value(s.p_w, 1000)
        row.cpuW = value(s.e_w + s.p_w, 1000)
        row.gpuW = value(s.gpu_w, 1000)
        row.est_cpu_temp_c = value(s.cpu_c)
        row.est_gpu_temp_c = value(s.gpu_c)
        pending = []
        do {
            var line = try Self.encoder().encode(row)
            line.append(10)
            try file?.write(contentsOf: line)
            written.append(row)
        } catch {
            finish("Yazma hatası")
            issue = "Kayıt durdu. " + error.localizedDescription
        }
    }

    func finish(_ reason: String) {
        guard var s = current else { return }
        try? file?.close()
        file = nil
        current = nil
        elapsed = nil
        seconds = nil
        guard !written.isEmpty else {
            removeFiles(s.id)
            return
        }
        s.duration = max(CACurrentMediaTime() - began, written.last?.t ?? 0)
        s.reason = reason
        // The app that was busiest for most of the recording is usually the game.
        if let title { s.name = title } else if let name = names.max(by: { $0.value < $1.value })?.key { s.name = name }
        s.rows = written
        s.stats = Report(s).brief
        s.rows = []
        written = []
        do { try save(s) } catch { issue = "Kayıt özeti yazılamadı. " + error.localizedDescription }
        sessions.insert(s, at: 0)
    }

    func update(_ session: Session) {
        var s = session
        s.rows = []
        do { try save(s) } catch { issue = error.localizedDescription }
        if let index = sessions.firstIndex(where: { $0.id == s.id }) { sessions[index] = s }
    }

    private func removeFiles(_ id: String) {
        try? FileManager.default.removeItem(at: Self.meta(id))
        try? FileManager.default.removeItem(at: Self.rows(id))
    }

    func setDeleted(_ session: Session, _ deleted: Bool) {
        var s = session
        s.deleted = deleted ? true : nil
        s.rows = []
        do { try save(s) } catch { issue = error.localizedDescription; return }
        sessions.removeAll { $0.id == s.id }
        trash.removeAll { $0.id == s.id }
        if deleted { trash.append(s) } else { sessions.append(s) }
        sessions.sort { $0.date > $1.date }
        trash.sort { $0.date > $1.date }
    }

    func purge(_ session: Session) {
        removeFiles(session.id)
        trash.removeAll { $0.id == session.id }
    }

    /// Add a session exported as JSON, by this app or by the PC version.
    func importFile(_ url: URL) {
        issue = ""
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size < 100_000_000 else { issue = "Dosya çok büyük."; return }
            var s = try Self.decoder().decode(Session.self, from: Data(contentsOf: url))
            // The id becomes a file name.
            let safe = !s.id.isEmpty && s.id.count <= 64
                && s.id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
            guard safe, !s.rows.isEmpty, s.rows.allSatisfy({ $0.t.isFinite && $0.t >= 0 && $0.t <= s.duration + 1 }),
                  s.duration.isFinite else { issue = "Bu bir Pulse kaydı değil."; return }
            guard !(sessions + trash).contains(where: { $0.id == s.id }), current?.id != s.id else {
                issue = "Bu kayıt zaten var."
                return
            }
            var lines = Data()
            for row in s.rows {
                lines.append(try Self.encoder().encode(row))
                lines.append(10)
            }
            try lines.write(to: Self.rows(s.id), options: .atomic)
            s.deleted = nil
            s.reason = s.reason ?? "İçe aktarıldı"
            s.stats = Report(s).brief
            try save(s)
            s.rows = []
            sessions.append(s)
            sessions.sort { $0.date > $1.date }
        } catch { issue = "Dosya okunamadı. Pulse’tan alınmış bir JSON seçin." }
    }

    private static var device: String {
        var info = utsname()
        uname(&info)
        let model = withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        let name = ["iPhone18,1": "iPhone 17 Pro", "iPhone18,2": "iPhone 17 Pro Max"][model] ?? model
        return name + " · iOS " + UIDevice.current.systemVersion
    }
}
