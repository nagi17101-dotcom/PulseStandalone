import SwiftUI
import Network
import Darwin

struct Point: Identifiable {
    let id: UInt64
    let fps: Double
    let ms: Double
}

@MainActor
final class Telemetry: ObservableObject {
    let hud = PictureInPicture()
    let recorder = Recorder()
    let calibrator = Calibrator()
    @Published var tab = 0
    @Published var setup = false
    @Published private(set) var appName = ""
    @Published private(set) var apps = [InstalledApp]()
    @Published private(set) var launching: String?
    /// Home Screen icons by bundle, kept in the caches folder.
    @Published private(set) var icons = [String: UIImage]()
    private var missingIcons = 0
    private lazy var iconBytes = [UInt8](repeating: 0, count: 1_048_576)
    /// The app list was read from this connection.
    private var listed = false
    @Published private(set) var launchIssue = ""
    /// pulse_game_status of the last opened game.
    @Published private(set) var game: Int32 = 0
    /// Frame times of about the last ten seconds.
    @Published private(set) var recent = [Double]()
    @Published var singleFrames = UserDefaults.standard.object(forKey: "singleFrames") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(singleFrames, forKey: "singleFrames")
            pulse_single_frames(singleFrames)
            recent = []
        }
    }
    @Published var address = UserDefaults.standard.string(forKey: "address") ?? "10.7.0.1"
    @Published var port = UserDefaults.standard.string(forKey: "pairingPort") ?? ""
    @Published private(set) var mock = false
    @Published private(set) var sample = pulse_snapshot()
    @Published private(set) var history = [Point]()
    @Published private(set) var stage = 0
    @Published private(set) var error: Int32 = 0
    @Published private(set) var detail = ""
    @Published private(set) var target = ""
    @Published private(set) var networkDenied = false
    @Published private(set) var paired = false
    @Published private(set) var thermal = "—"
    @Published private(set) var battery = "—"
    @Published private(set) var running = false

    private var timer: Timer?
    private var browser: NWBrowser?
    private var browseResponded = false
    private var resolver: NWConnection?
    private var foundPort: UInt16?
    private var foundLocally = false
    private var permissionTask: Task<Void, Never>?
    private var foreground = true
    private var stoppedByUser = false
    private var retry: Task<Void, Never>?
    private var retries = 0
    private var openPanel = false
    private let record = URL.documentsDirectory.appending(path: "Pulse.mobiledevicepairing")

    init() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        paired = pulse_validate(record.path) == 0
        pulse_single_frames(singleFrames)
        hud.onStop = { [weak self] in
            guard let self, !self.foreground else { return }
            self.stop()
        }
        localReadings()
    }

    var source: String {
        switch sample.source {
        case 1: return "Kare bazlı"
        case 2: return "Saniyelik ortalama"
        case 3: return "Mock · Sentetik"
        case 4: return "Yalnızca oyun"
        default: return error != 0 ? "Bağlantı hatası" : running ? "Bağlanıyor" : "Çevrimdışı"
        }
    }

    func setForeground(_ value: Bool) {
        guard foreground != value else { return }
        foreground = value
        recorder.visible = value
        if !value && !hud.presenting {
            recorder.finish("PiP kapalıyken arka plana alındı")
            stop()
        }
        if value { localReadings() }
        if timer != nil { schedule() }
    }

    // Connect without a tap on launch and on every return, unless the user stopped it.
    func resume() {
        retries = 0
        reconnect()
    }

    private func reconnect() {
        guard paired, foreground, !running, !stoppedByUser else { return }
        connect(address: address, port: port)
    }

    func stopByUser() {
        stoppedByUser = true
        stop()
    }

    func startByUser() {
        stoppedByUser = false
        retries = 0
        openPanel = true
        connect(address: address, port: port)
    }

    // Retry faults that pass by themselves, such as a VPN that is still connecting.
    private func retryLater(_ code: Int32) {
        let passing = (203...204).contains(code) || (300...301).contains(code)
            || (400...412).contains(code) || (501...514).contains(code)
        guard passing, foreground, paired, !stoppedByUser, retries < 5 else { return }
        retries += 1
        retry = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 4_000_000_000) } catch { return }
            self?.reconnect()
        }
    }

    private func localReadings() {
        let thermal: String, battery: String
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermal = "Normal"
        case .fair: thermal = "Ilık"
        case .serious: thermal = "Sıcak"
        case .critical: thermal = "Kritik"
        @unknown default: thermal = "—"
        }
        let device = UIDevice.current
        let status: String
        switch device.batteryState {
        case .charging: status = "Şarj oluyor"
        case .full: status = "Dolu"
        case .unplugged: status = "Pilde"
        default: status = "Bilinmiyor"
        }
        battery = device.batteryLevel < 0 ? "—" : "%\(Int((device.batteryLevel * 100).rounded())) · \(status)"
        if thermal != self.thermal { self.thermal = thermal }
        if battery != self.battery { self.battery = battery }
    }

    func importRecord(_ url: URL) {
        stop()
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard ["plist", "mobiledevicepairing"].contains(url.pathExtension.lowercased()) else { fail(102); return }
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            guard let bytes = try handle.read(upToCount: 1_048_577), !bytes.isEmpty else {
                fail(100); return
            }
            guard bytes.count <= 1_048_576 else { fail(101); return }
            var tmp = record.deletingLastPathComponent().appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: tmp) }
            try bytes.write(to: tmp, options: [.atomic, .completeFileProtection])
            var attributes = URLResourceValues()
            attributes.isExcludedFromBackup = true
            try tmp.setResourceValues(attributes)
            let code = pulse_validate(tmp.path)
            guard code == 0 else { fail(code); return }
            // rename(2) atomically swaps the protected file in the same directory.
            guard rename(tmp.path, record.path) == 0 else { fail(100); return }
            paired = true
            stage = 1
        } catch { fail(100) }
    }

    /// PiP first: without it iOS suspends Pulse as soon as the game appears.
    func open(_ app: InstalledApp, record: Bool, mode: Int32) {
        guard running, launching == nil else { return }
        launching = app.name
        launchIssue = ""
        tab = 0
        if mode > 0 && !singleFrames && recorder.seconds == nil { singleFrames = true }
        Task { @MainActor in
            defer { launching = nil }
            try? await Task.sleep(nanoseconds: 500_000_000)
            if !hud.presenting { hud.toggle() }
            for _ in 0..<40 {
                if hud.active || !hud.presenting { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard hud.active, running else {
                launchIssue = "PiP açılamadığı için \(app.name) başlatılmadı."
                return
            }
            pulse_launch(app.id, mode)
            for _ in 0..<40 {
                try? await Task.sleep(nanoseconds: 250_000_000)
                let status = pulse_launch_status()
                if status == 2 {
                    if record && recorder.seconds == nil { recorder.start(singleFrames: singleFrames, title: app.name) }
                    return
                }
                if status != 1 { break }
            }
            launchIssue = "iPhone \(app.name) uygulamasını açmadı. Elle açabilirsin, PiP çalışıyor."
        }
    }

    private func readApps() {
        var bytes = [CChar](repeating: 0, count: 262_144)
        pulse_apps(&bytes, 262_144)
        let own = Bundle.main.bundleIdentifier
        let list: [InstalledApp] = String(cString: bytes).split(separator: "\n").compactMap { line in
            let part = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard part.count == 3, part[0] != own else { return nil }
            return InstalledApp(id: part[0], name: part[1], game: part[2] == "1")
        }
        guard !list.isEmpty else { return }
        apps = list
        listed = true
        try? FileManager.default.createDirectory(at: Self.iconFolder, withIntermediateDirectories: true)
        var missing = [String]()
        for app in list {
            let file = Self.iconFile(app.id)
            if icons[app.id] == nil, let data = try? Data(contentsOf: file) { icons[app.id] = Self.icon(data) }
            // Ask again after a week, because an update can change the icon.
            let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if icons[app.id] == nil || (date ?? .distantPast).timeIntervalSinceNow < -604_800 { missing.append(app.id) }
        }
        missingIcons = missing.count
        if !missing.isEmpty { pulse_want_icons(missing.joined(separator: "\n")) }
    }

    private static let iconFolder = URL.cachesDirectory.appending(path: "icons")
    private static func iconFile(_ id: String) -> URL { iconFolder.appending(path: id + ".png") }
    private static func icon(_ data: Data) -> UIImage? {
        UIImage(data: data)?.preparingThumbnail(of: CGSize(width: 114, height: 114))
    }

    private func readIcons() {
        var name = [CChar](repeating: 0, count: 512)
        var found = [String: UIImage]()
        for _ in 0..<16 {
            let size = Int(pulse_icon(&name, 512, &iconBytes, 1_048_576))
            guard size > 0 else { break }
            missingIcons -= 1
            let id = String(cString: name), data = Data(iconBytes[..<size])
            guard let image = Self.icon(data) else { continue }
            found[id] = image
            try? data.write(to: Self.iconFile(id))
        }
        if !found.isEmpty { icons.merge(found) { $1 } }
    }

    func removeRecord() {
        stop()
        do {
            try FileManager.default.removeItem(at: record)
            paired = false
        } catch { fail(100) }
    }

    private func endBrowse() {
        browser?.stateUpdateHandler = nil
        browser?.cancel()
        browser = nil
        browseResponded = false
        resolver?.cancel()
        resolver = nil
        foundPort = nil
        foundLocally = false
        permissionTask?.cancel()
        permissionTask = nil
    }

    func stop() {
        recorder.finish("Tamamlandı")
        endBrowse()
        retry?.cancel()
        retry = nil
        appName = ""
        timer?.invalidate()
        timer = nil
        hud.stop()
        pulse_stop()
        running = false
        mock = false
        history.removeAll()
        recent = []
        stage = 0
        error = 0
        detail = ""
        target = ""
        networkDenied = false
        sample = pulse_snapshot()
    }

    func fail(_ code: Int32, _ reason: String = "") {
        recorder.finish("Bağlantı kesildi · E\(code)")
        let failedAt = stage
        let denied = networkDenied && failedAt == 2
        stop()
        error = code
        networkDenied = denied
        detail = reason + (denied ? "\nBonjour · Yerel ağ erişimi engellendi." : "")
        stage = max(1, failedAt)
        retryLater(code)
    }

    func setMock(_ enabled: Bool) {
        stop()
        guard enabled else { return }
        let code = pulse_mock()
        guard code == 0 else { fail(code); return }
        mock = true
        running = true
        beginPolling()
        setup = false
        tab = 0
    }

    func connect(address input: String, port portText: String) {
        guard !running, foreground else { return }
        stop()
        stage = 1
        let code = pulse_validate(record.path)
        guard code == 0 else { fail(code); return }
        stage = 2
        let endpoint: DeviceEndpoint
        let automatic = DeviceEndpoint.isAutomatic(portText)
        do {
            let blank = input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            endpoint = try DeviceEndpoint(address: blank ? "10.7.0.1" : input,
                                          portText: automatic ? String(DeviceEndpoint.usualPort) : portText)
        } catch DeviceEndpoint.Invalid.address {
            fail(200, "Tünel IP alanı geçersiz."); return
        } catch {
            fail(200, "Eşleştirme portu geçersiz."); return
        }
        address = endpoint.host
        port = automatic ? "" : String(endpoint.port)
        target = automatic ? endpoint.host + " · port aranıyor" : endpoint.label
        UserDefaults.standard.set(address, forKey: "address")
        UserDefaults.standard.set(port, forKey: "pairingPort")
        running = true
        prepareNetwork(for: endpoint, findPort: automatic)
    }

    // Browsing asks for local network access while Pulse is in front, and reveals
    // the port of this iPhone's Remote Pairing service, which iOS may change.
    private func prepareNetwork(for endpoint: DeviceEndpoint, findPort: Bool) {
        let parameters = NWParameters()
        parameters.includePeerToPeer = true
        let check = NWBrowser(for: .bonjour(type: "_remotepairing._tcp", domain: "local."),
                              using: parameters)
        browser = check
        check.stateUpdateHandler = { [weak self, weak check] state in
            DispatchQueue.main.async {
                guard let self, let check, self.browser === check else { return }
                switch state {
                case .waiting(.dns(let code)), .failed(.dns(let code)):
                    self.networkDenied = code == -65570 // kDNSServiceErr_PolicyDenied
                case .ready: self.networkDenied = false
                case .waiting, .failed: break
                default: return
                }
                self.browseResponded = true
            }
        }
        if findPort {
            check.browseResultsChangedHandler = { [weak self, weak check] results, _ in
                DispatchQueue.main.async {
                    guard let self, let check, self.browser === check else { return }
                    self.probe(results)
                }
            }
        }
        check.start(queue: .main)
        permissionTask = Task { @MainActor [weak self, weak check] in
            // Do not consume the Rust connect timeout while the system alert is visible.
            var activeTicks = 0
            while activeTicks < 40 {
                do { try await Task.sleep(nanoseconds: 125_000_000) } catch { return }
                activeTicks = UIApplication.shared.applicationState == .active ? activeTicks + 1 : 0
                guard let self else { return }
                let settled = !findPort || self.networkDenied || (self.foundPort != nil && self.foundLocally)
                if activeTicks >= 8 && self.browseResponded && settled { break }
            }
            guard let self, let check, self.browser === check, self.foreground else { return }
            var chosen = endpoint
            if let port = self.foundPort,
               let found = try? DeviceEndpoint(address: endpoint.host, portText: String(port)) {
                chosen = found
            }
            self.endBrowse()
            self.target = chosen.label
            self.startCore(chosen)
        }
    }

    // Other iPhones may advertise the same service. Prefer the one on loopback.
    private func probe(_ results: Set<NWBrowser.Result>) {
        let local = results.first { $0.interfaces.contains { $0.type == .loopback } }
        guard let pick = local ?? results.first,
              resolver == nil || (local != nil && !foundLocally) else { return }
        resolver?.cancel()
        foundLocally = local != nil
        foundPort = nil
        let link = NWConnection(to: pick.endpoint, using: .tcp)
        resolver = link
        let read: () -> Void = { [weak self, weak link] in
            DispatchQueue.main.async {
                guard let self, let link, self.resolver === link, self.foundPort == nil,
                      case .hostPort(_, let port)? = link.currentPath?.remoteEndpoint,
                      port.rawValue != 0 else { return }
                self.foundPort = port.rawValue
                link.cancel()
            }
        }
        link.pathUpdateHandler = { _ in read() }
        link.stateUpdateHandler = { _ in read() }
        link.start(queue: .main)
    }

    private func startCore(_ endpoint: DeviceEndpoint) {
        do {
            // Restrict KDebug to the display subclass, without stack sampling.
            let filter = NSSet(array: [0x31800000])
            let trace: [String: Any] = ["tk": 3, "uuid": UUID().uuidString, "kdf2": filter, "ta": [[0], [2]]]
            let config: [String: Any] = ["rp": 10, "tc": [trace], "ur": 333, "bm": 0]
            let archive = try NSKeyedArchiver.archivedData(withRootObject: config, requiringSecureCoding: true)
            var timebase = mach_timebase_info_data_t()
            guard mach_timebase_info(&timebase) == KERN_SUCCESS, timebase.denom > 0 else {
                fail(500); return
            }
            let scale = Double(timebase.numer) / Double(timebase.denom)
            let code = archive.withUnsafeBytes { ptr in
                pulse_start(record.path, endpoint.host, endpoint.port,
                            ptr.bindMemory(to: UInt8.self).baseAddress, ptr.count, scale)
            }
            guard code == 0 else { fail(code, endpoint.label); return }
            beginPolling()
        } catch { fail(500) }
    }

    private func beginPolling() {
        listed = false
        missingIcons = 0
        schedule()
        poll()
    }

    // Behind a game only PiP is visible, and most of its values change once a second.
    private func schedule() {
        timer?.invalidate()
        let clock = Timer(timeInterval: foreground ? 1.0 / 3 : 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        clock.tolerance = foreground ? 0.03 : 0.1
        timer = clock
        RunLoop.main.add(clock, forMode: .common)
    }

    private func poll() {
        let value = pulse_snapshot()
        if !mock && value.stage > stage { stage = Int(value.stage) }
        if value.error != 0 {
            if value.stage == 2 {
                var message = [CChar](repeating: 0, count: 256)
                pulse_tcp_error(&message, 256)
                let tcp = String(cString: message)
                let os = value.detail != 0 ? DeviceEndpoint.errnoLabel(value.detail)
                    : value.error == 204 ? "Uygulama zaman aşımı (9 sn) · OS errno yok"
                    : "OS errno yok"
                fail(value.error, (tcp.isEmpty ? target : tcp) + "\n" + os)
            } else {
                fail(value.error)
            }
            return
        }
        if value.source > 0 {
            retries = 0
            if openPanel && !mock {
                setup = false
                tab = 0
            }
            openPanel = false
        }
        var name = [CChar](repeating: 0, count: 128)
        pulse_app_name(&name, 128)
        let current = String(cString: name)
        // Always collect them, so that a new recording starts without old frames.
        var frames = [Double](repeating: 0, count: 4096)
        let received = Int(pulse_frames(&frames, 4096))
        frames.removeLast(4096 - received)
        if value.source > 0 { recorder.add(value, app: current, frames: frames) }
        if (tab == 0 && foreground) || hud.presenting {
            hud.render(value, recording: recorder.seconds)
        }
        // Publishing redraws every screen, so skip it while nobody sees them.
        guard foreground else { return }
        if tab == 3 && !listed && !mock { readApps() }
        if tab == 3 && missingIcons > 0 && !mock { readIcons() }
        if !frames.isEmpty && value.source != 2 { recent = Array((recent + frames).suffix(600)) }
        localReadings()
        let state = pulse_game_status()
        if state != game { game = state }
        if current != appName { appName = current }
        if value.source != sample.source { history.removeAll() }
        if value.fps.isFinite && value.sequence != sample.sequence {
            history.append(Point(id: value.sequence, fps: value.fps, ms: value.frame_ms))
            if history.count > 90 { history.removeFirst() }
        }
        sample = value
    }
}

extension PulseSnapshot {
    /// ≈ marks an estimate that moves every second. Without it the gauge value is shown.
    var powerText: String {
        if live_w.isFinite { return "≈" + live_w.reading(1) + " W" }
        if power == 3 { return charging.map { $0.watts.reading(1) + " W" } ?? "Şarjda" }
        return (system_w.isFinite ? system_w : watts).reading(1) + " W"
    }

    /// What the charger gives, or without that reading only what flows into the battery.
    var charging: (watts: Double, whole: Bool)? {
        guard power == 3 else { return nil }
        if input_w.isFinite { return (input_w, true) }
        return amps > 0 && volts.isFinite ? (amps * volts, false) : nil
    }

    /// Share of the cluster's estimated power, by load.
    func coreWatts(_ index: Int) -> Double {
        let loads = coreLoads
        guard loads.count == 6, index < 6 else { return .nan }
        let sum = (index < 4 ? loads[0..<4] : loads[4..<6]).reduce(0, +)
        return sum > 0 ? (index < 4 ? e_w : p_w) * loads[index] / sum : .nan
    }

    var coreLoads: [Double] {
        Array([core0, core1, core2, core3, core4, core5, core6, core7].prefix(Int(max(0, min(8, cores)))))
    }
}

/// A19 Pro lists its four efficiency cores first. Same names as the PC version.
func coreName(_ index: Int, of count: Int) -> String {
    count == 6 ? (index < 4 ? "E" : "P") + String(index) : "C" + String(index)
}
