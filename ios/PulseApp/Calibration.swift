import SwiftUI
import Metal
import os

/// Loads one part of the chip at a time and lets the core compare the battery gauge's readings.
@MainActor
final class Calibrator: ObservableObject {
    enum Step: Int32, CaseIterable {
        case idle = 1, cpu, gpu
        var name: String {
            switch self {
            case .idle: return "Boşta ölçülüyor"
            case .cpu: return "CPU ölçülüyor"
            case .gpu: return "GPU ölçülüyor"
            }
        }
    }

    /// Watts: everything else, all six cores at full load, the GPU at full load.
    struct Result: Codable {
        var base, cpu, gpu: Double
        var date: Date
    }

    private struct Stop: Error { let reason: String }
    private static let key = "powerCalibration"
    @Published private(set) var step: Step?
    @Published private(set) var progress = 0.0
    @Published private(set) var issue = ""
    @Published private(set) var result: Result?
    private var task: Task<Void, Never>?

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.key) {
            result = try? JSONDecoder().decode(Result.self, from: data)
        }
        apply()
    }

    private func apply() {
        if let result { pulse_set_powers([result.base, result.cpu, result.gpu]) } else { pulse_set_powers(nil) }
    }

    func reset() {
        result = nil
        UserDefaults.standard.removeObject(forKey: Self.key)
        apply()
    }

    func cancel() { task?.cancel() }

    private func problem(_ model: Telemetry) -> String? {
        let s = model.sample
        if !model.running || model.mock || s.source == 0 { return "Pulse bağlı olmalı ve açık kalmalı." }
        if s.power == 3 { return "Telefonu şarjdan çıkar." }
        if s.power != 1 { return "Güç verisi yok." }
        if s.coreLoads.count != 6 { return "Bu test yalnızca altı çekirdekli A19 Pro için hazırlandı." }
        if model.recorder.seconds != nil { return "Önce kaydı bitir." }
        if model.hud.presenting { return "Önce PiP’i kapat." }
        let heat = ProcessInfo.processInfo.thermalState
        if heat == .serious || heat == .critical { return "Telefon çok ısındı. Soğuyunca yeniden dene." }
        return nil
    }

    func start(_ model: Telemetry) {
        guard task == nil else { return }
        issue = ""
        if let reason = problem(model) { issue = reason; return }
        task = Task { @MainActor in
            UIApplication.shared.isIdleTimerDisabled = true
            do { try await measure(model) }
            catch let stop as Stop { issue = stop.reason }
            catch { issue = "Test durduruldu." }
            pulse_calibrate(0)
            UIApplication.shared.isIdleTimerDisabled = false
            step = nil
            progress = 0
            task = nil
        }
    }

    private func measure(_ model: Telemetry) async throws {
        for (index, part) in Step.allCases.enumerated() {
            step = part
            var cores: CoreLoad?, graphics: GraphicsLoad?
            if part == .cpu { cores = CoreLoad() }
            if part == .gpu {
                graphics = GraphicsLoad()
                if graphics == nil { throw Stop(reason: "GPU testi başlatılamadı.") }
            }
            defer {
                cores?.stop()
                graphics?.stop()
            }
            pulse_calibrate(part.rawValue)
            let began = CACurrentMediaTime()
            // The gauge refreshes about every 20 s. Three settled readings take about 95 s.
            while pulse_calibration_count() < 3 {
                try await Task.sleep(nanoseconds: 500_000_000)
                if let reason = problem(model) { throw Stop(reason: reason) }
                if graphics?.failed == true { throw Stop(reason: "GPU testi yarıda kaldı.") }
                let elapsed = CACurrentMediaTime() - began
                progress = (Double(index) + min(0.97, elapsed / 95)) / 3
                if elapsed > 160 {
                    if pulse_calibration_count() >= 2 { break }
                    throw Stop(reason: "Pil ölçümü zamanında yenilenmedi. Yeniden dene.")
                }
            }
        }
        var watts = [0.0, 0, 0]
        guard pulse_calibration(&watts) == 1 else {
            throw Stop(reason: "Ölçümler tutarsız çıktı, eski değerler korundu. Ekrana dokunmadan yeniden dene.")
        }
        let found = Result(base: watts[0], cpu: watts[1], gpu: watts[2], date: Date())
        result = found
        if let data = try? JSONEncoder().encode(found) { UserDefaults.standard.set(data, forKey: Self.key) }
        apply()
    }
}

/// One busy thread per core.
private final class CoreLoad: @unchecked Sendable {
    private let on = OSAllocatedUnfairLock(initialState: true)
    private let sink = OSAllocatedUnfairLock(initialState: 0.0)

    init() {
        for _ in 0..<ProcessInfo.processInfo.activeProcessorCount {
            let thread = Thread { [self] in
                var data = (0..<16_384).map { Double($0 % 97) + 0.5 }
                while on.withLock({ $0 }) {
                    data.withUnsafeMutableBufferPointer { values in
                        for _ in 0..<40 {
                            for i in values.indices { values[i] = values[i] * 0.999_9 + 0.01 }
                        }
                    }
                    let last = data[data.count - 1]
                    sink.withLock { $0 = last }
                }
            }
            thread.qualityOfService = .userInitiated
            thread.start()
        }
    }

    func stop() { on.withLock { $0 = false } }
}

/// Short compute batches, about 8 ms each, so that the screen keeps responding.
private final class GraphicsLoad: @unchecked Sendable {
    private struct State {
        var on = true
        var failed = false
        var width = 65_536
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let buffer: MTLBuffer
    var failed: Bool { state.withLock { $0.failed } }

    init?() {
        let source = """
        #include <metal_stdlib>
        using namespace metal;
        kernel void burn(device float4 *data [[buffer(0)]], uint id [[thread_position_in_grid]]) {
            float4 v = data[id & 65535u];
            for (uint i = 0; i < 512u; i++) {
                v = fma(v, float4(0.9999f, 0.9998f, 0.9997f, 0.9996f), v.yzwx * 0.0001f);
                if ((i & 63u) == 0u) { v += data[(id * 17u + i * 31u) & 65535u]; }
            }
            data[id & 65535u] = fract(v);
        }
        """
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: source, options: nil),
              let function = library.makeFunction(name: "burn"),
              let pipeline = try? device.makeComputePipelineState(function: function),
              let buffer = device.makeBuffer(length: 65_536 * 16, options: .storageModeShared) else { return nil }
        self.queue = queue
        self.pipeline = pipeline
        self.buffer = buffer
        submit()
        submit()
    }

    private func submit() {
        let now = state.withLock { $0 }
        guard now.on else { return }
        guard let commands = queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder() else {
            state.withLock { $0.failed = true }
            return
        }
        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(buffer, offset: 0, index: 0)
        encoder.dispatchThreads(MTLSize(width: now.width, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: pipeline.maxTotalThreadsPerThreadgroup, height: 1, depth: 1))
        encoder.endEncoding()
        commands.addCompletedHandler { [self] done in
            guard done.status == .completed else {
                state.withLock { $0.failed = true }
                return
            }
            let seconds = max(0.000_1, done.gpuEndTime - done.gpuStartTime)
            state.withLock { $0.width = min(8_388_608, max(4_096, Int(Double($0.width) * min(2, 0.008 / seconds)))) }
            submit()
        }
        commands.commit()
    }

    func stop() { state.withLock { $0.on = false } }
}

struct CalibrationSection: View {
    let model: Telemetry
    @ObservedObject var calibrator: Calibrator

    var body: some View {
        Section {
            if let step = calibrator.step {
                VStack(alignment: .leading, spacing: 8) {
                    Text("\(step.rawValue)/3 · \(step.name)").bold()
                    ProgressView(value: calibrator.progress)
                    Text("Pulse’u açık tut, ekrana dokunma ve parlaklığı değiştirme.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Button("Testi durdur", role: .destructive) { calibrator.cancel() }
            } else {
                if let result = calibrator.result {
                    row("Ekran ve diğer", result.base)
                    row("CPU tam yük", result.cpu)
                    row("GPU tam yük", result.gpu)
                    LabeledContent("Tarih", value: result.date.formatted(date: .abbreviated, time: .shortened))
                    Button("Kalibrasyonu sil", role: .destructive) { calibrator.reset() }
                }
                Button { calibrator.start(model) } label: {
                    Label(calibrator.result == nil ? "Kalibrasyonu başlat" : "Yeniden kalibre et", systemImage: "bolt.badge.clock")
                }
                if !calibrator.issue.isEmpty {
                    Text(calibrator.issue).font(.callout).foregroundStyle(.orange)
                }
            }
        } header: { Text("Güç kalibrasyonu") } footer: {
            Text("Bir kez yapman yeterli, yaklaşık 5 dakika sürer. Şarjdan çıkar, parlaklığı oyundaki gibi ayarla. CPU ve GPU sırayla tam yükte çalışır, telefon ısınır. CPU ve GPU wattı yine tahmindir, ama payları bu telefonun ölçümünden gelir.")
        }
    }

    private func row(_ name: String, _ watts: Double) -> some View {
        LabeledContent(name, value: "≈" + watts.reading(1) + " W")
    }
}
