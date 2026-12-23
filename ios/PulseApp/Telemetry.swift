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
    @Published var tab = 1
    @Published var address = UserDefaults.standard.string(forKey: "address") ?? "10.7.0.1"
    @Published var port = UserDefaults.standard.string(forKey: "port") ?? "62078"
    @Published private(set) var mock = false
    @Published private(set) var sample = pulse_snapshot()
    @Published private(set) var history = [Point]()
    @Published private(set) var stage = 0
    @Published private(set) var error: Int32 = 0
    @Published private(set) var detail = ""
    @Published private(set) var paired = false
    @Published private(set) var thermal = "—"
    @Published private(set) var battery = "—"
    @Published private(set) var running = false

    private var timer: Timer?
    private var probe: NWConnection?
    private var foreground = true
    private let record = URL.documentsDirectory.appending(path: "Pulse.mobiledevicepairing")

    init() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        paired = pulse_validate(record.path) == 0
        hud.onStop = { [weak self] in
            guard let self, !self.foreground else { return }
            self.stop()
        }
        localReadings()
    }

    var source: String {
        switch sample.source {
        case 1: return "DVT · Ekran olayları"
        case 2: return "DVT · Toplu FPS"
        case 3: return "Mock · Sentetik"
        default: return error != 0 ? "Bağlantı hatası" : running ? "Bağlanıyor" : "Çevrimdışı"
        }
    }

    func setForeground(_ value: Bool) {
        foreground = value
        if !value && !hud.presenting { stop() }
        if value { localReadings() }
    }

    private func localReadings() {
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
    }

    func importRecord(_ url: URL) {
        stop()
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard url.pathExtension.lowercased() == "mobiledevicepairing" else { fail(102); return }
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

    func removeRecord() {
        stop()
        do {
            try FileManager.default.removeItem(at: record)
            paired = false
        } catch { fail(100) }
    }

    func stop() {
        probe?.stateUpdateHandler = nil
        probe?.cancel()
        probe = nil
        timer?.invalidate()
        timer = nil
        hud.stop()
        pulse_stop()
        running = false
        mock = false
        history.removeAll()
        stage = 0
        error = 0
        detail = ""
        sample = pulse_snapshot()
    }

    func fail(_ code: Int32, _ reason: String = "") {
        let failedAt = stage
        stop()
        error = code
        detail = reason
        stage = max(1, failedAt)
    }

    func setMock(_ enabled: Bool) {
        stop()
        guard enabled else { return }
        let code = pulse_mock()
        guard code == 0 else { fail(code); return }
        mock = true
        running = true
        beginPolling()
        tab = 0
    }

    func connect() {
        stop()
        stage = 1
        let code = pulse_validate(record.path)
        guard code == 0 else { fail(code); return }
        stage = 2
        address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard IPv4Address(address) != nil || IPv6Address(address) != nil,
              let n = UInt16(port), n > 0, let endpoint = NWEndpoint.Port(rawValue: n) else {
            fail(200); return
        }
        UserDefaults.standard.set(address, forKey: "address")
        UserDefaults.standard.set(port, forKey: "port")
        running = true
        let test = NWConnection(host: NWEndpoint.Host(address), port: endpoint, using: .tcp)
        probe = test
        test.stateUpdateHandler = { [weak self, weak test] state in
            DispatchQueue.main.async {
                guard let self, let test, self.probe === test else { return }
                switch state {
                case .ready:
                    self.probe = nil
                    test.stateUpdateHandler = nil
                    test.cancel()
                    self.startCore(n)
                case .waiting(let reason), .failed(let reason):
                    if test.currentPath?.unsatisfiedReason == .localNetworkDenied {
                        self.fail(201)
                    } else if case .failed = state {
                        self.fail(203, reason.localizedDescription)
                    }
                default: break
                }
            }
        }
        test.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self, weak test] in
            guard let self, let test, self.probe === test else { return }
            self.fail(test.currentPath?.unsatisfiedReason == .localNetworkDenied ? 201 : 204)
        }
    }

    private func startCore(_ n: UInt16) {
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
                pulse_start(record.path, address, n, ptr.bindMemory(to: UInt8.self).baseAddress, ptr.count, scale)
            }
            guard code == 0 else { fail(code); return }
            beginPolling()
        } catch { fail(500) }
    }

    private func beginPolling() {
        let clock = Timer(timeInterval: 1.0 / 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        clock.tolerance = 0.025
        timer = clock
        RunLoop.main.add(clock, forMode: .common)
        poll()
    }

    private func poll() {
        let value = pulse_snapshot()
        if !mock { stage = max(stage, Int(value.stage)) }
        if value.error != 0 {
            fail(value.error, value.detail == 0 ? "" : "errno \(value.detail)")
            return
        }
        localReadings()
        if value.source != sample.source { history.removeAll() }
        if value.fps.isFinite && value.sequence != sample.sequence {
            history.append(Point(id: value.sequence, fps: value.fps, ms: value.frame_ms))
            if history.count > 90 { history.removeFirst() }
        }
        sample = value
        if (tab == 0 && foreground) || hud.presenting {
            hud.render(value, thermal: thermal)
        }
    }
}
