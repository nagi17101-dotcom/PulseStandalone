import Foundation

/// One second of a recording. Names match the PC version, so its report opens these files too.
struct Row: Codable {
    var t = 0.0
    var time: String?
    var fps: Double?
    var ms: Double?
    var tapStatus: String?
    /// "game" when the opened game reported these frames itself. nil means all screen events.
    var frameSource: String?
    var tapMs: [Double]?
    var tapOffset: Double?
    var temp: Double?
    var w: Double?
    var mv: Double?
    var est_live_w: Double?
    var est_error_w: Double?
    var cpu: Double?
    var systemCpu: Double?
    var ram: Double?
    var cores: [Double]?
    var coreTypes: [String]?
    var gpu: Double?
    var renderer: Double?
    var tiler: Double?
    var est_e_mhz: Double?
    var est_p_mhz: Double?
    var est_gpu_mhz: Double?
    var est_e_cluster_w: Double?
    var est_p_cluster_w: Double?
    var cpuW: Double?
    var gpuW: Double?
    var est_cpu_temp_c: Double?
    var est_gpu_temp_c: Double?
    var external: Bool?
    /// Drawn from the charger.
    var chargeW: Double?
    var pulseCpu: Double?
}

struct Brief: Codable {
    var fps: Double?
    var low: Double?
    var w: Double?
    var cpu: Double?
    var gpu: Double?
}

struct Session: Codable, Identifiable {
    var id: String
    var name: String
    var date: Date
    var schema = 6
    var duration = 0.0
    var reason: String?
    var reportDevice: String?
    var note: String?
    var deleted: Bool?
    var reportRange: [Int]?
    var stats: Brief?
    var rows = [Row]()

    enum CodingKeys: String, CodingKey {
        case id, name, date, schema, duration, reason, reportDevice, note, deleted, reportRange, stats, rows
    }

    init(id: String, name: String, date: Date) {
        self.id = id
        self.name = name
        self.date = date
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        date = try c.decode(Date.self, forKey: .date)
        schema = try c.decodeIfPresent(Int.self, forKey: .schema) ?? 6
        duration = try c.decodeIfPresent(Double.self, forKey: .duration) ?? 0
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
        reportDevice = try c.decodeIfPresent(String.self, forKey: .reportDevice)
        note = try c.decodeIfPresent(String.self, forKey: .note)
        deleted = try c.decodeIfPresent(Bool.self, forKey: .deleted)
        reportRange = try c.decodeIfPresent([Int].self, forKey: .reportRange)
        stats = try c.decodeIfPresent(Brief.self, forKey: .stats)
        rows = try c.decodeIfPresent([Row].self, forKey: .rows) ?? []
    }
}

extension Session {
    /// Once a game reports its own frames, screen events of other seconds do not count.
    var onlyGame: Session {
        guard rows.contains(where: { $0.frameSource == "game" }) else { return self }
        var s = self
        for i in s.rows.indices where s.rows[i].frameSource != "game" {
            s.rows[i].fps = nil
            s.rows[i].ms = nil
            s.rows[i].tapMs = nil
            s.rows[i].tapStatus = "ok"
        }
        return s
    }
}

struct Mark {
    let t: Double
    let v: Double? // nil separates disconnected stretches
}

struct Extent {
    var mean: Double?
    var peak: Double?
    var least: Double?

    init(_ values: [Double]) {
        guard !values.isEmpty else { return }
        mean = values.reduce(0, +) / Double(values.count)
        peak = values.max()
        least = values.min()
    }
}

/// Port of the PC report's calculation, checked against it in scripts/ReportTests.swift.
struct Report {
    let rows: [Row]
    let from: Double
    let to: Double
    let trimmed: Bool
    let perFrame: Bool
    let gameOnly: Bool
    let frames: [Mark]
    var duration: Double { to - from }

    var fps = Extent([])
    var ms: Double?
    var maxMs: Double?
    var low: Double?
    var low5: Double?
    var jitter: Double?
    var watts: Double?
    var peakWatts: Double?
    var wattHours: Double?
    var coverage = 0.0
    var liveWatts: Double?
    var livePeak: Double?
    var efficiency: Double?
    var startTemp: Double?
    var bins: [Double?] = [nil, nil, nil, nil]
    /// The same measures for whole refresh slots, as Android counts them. See onScreen.
    var screenLow: Double?
    var screenLow5: Double?
    var screenJitter: Double?
    var janks = 0
    var bigJanks = 0
    var stutter: Double?
    var slowest: Mark?
    var over33 = 0
    var over50 = 0

    init(_ recorded: Session, range: Range<Int>? = nil) {
        let session = recorded.onlyGame
        gameOnly = session.rows.contains { $0.frameSource == "game" }
        let all = session.rows
        let range = (range ?? 0..<all.count).clamped(to: 0..<all.count)
        let start = range.lowerBound, end = range.upperBound
        let from = start < all.count ? all[start].t : 0
        let to = end < all.count ? all[end].t : session.duration
        self.from = from
        self.to = to
        trimmed = start > 0 || end < all.count
        var kept = Array(all[range])
        for i in kept.indices { kept[i].t -= from }
        rows = kept

        let timeline = Self.timeline(session)
        perFrame = timeline.perFrame
        frames = timeline.marks.filter { (start == 0 || $0.t >= from) && (end == all.count || $0.t < to) }
            .map { Mark(t: $0.t - from, v: $0.v) }

        var times = frames.compactMap(\.v)
        var change = 0.0, pairs = 0.0
        for (a, b) in zip(frames, frames.dropFirst()) {
            if let x = a.v, let y = b.v {
                change += abs(y - x)
                pairs += 1
            }
        }
        slowest = frames.max { ($0.v ?? 0) < ($1.v ?? 0) }
        if perFrame && !times.isEmpty { measureScreen() }
        if !times.isEmpty {
            let mean = times.reduce(0, +) / Double(times.count)
            ms = mean
            if pairs > 0 { jitter = 100 * change / pairs / mean }
            over33 = times.filter { $0 > 33 }.count
            over50 = times.filter { $0 > 50 }.count
            times.sort(by: >)
            maxMs = times[0]
            func low(_ percent: Double) -> Double {
                let n = Int((Double(times.count) * percent / 100).rounded(.up))
                return 1000 * Double(n) / times[..<n].reduce(0, +)
            }
            self.low = low(1)
            low5 = low(5)
        }

        let length = to - from
        var energy = 0.0, live = 0.0, estimated = 0.0, pairedFps = 0.0, pairedW = 0.0
        var band = [0.0, 0, 0, 0], valid = 0.0
        for (i, r) in kept.enumerated() {
            let next = i + 1 < kept.count ? kept[i + 1].t : length
            let dt = min(2, max(0, next - r.t))
            if let fps = r.fps {
                band[fps >= 55 ? 0 : fps >= 45 ? 1 : fps >= 30 ? 2 : 3] += dt
                valid += dt
            }
            if let w = r.w {
                energy += w * dt
                coverage += dt
                peakWatts = max(peakWatts ?? w, w)
                let now = r.est_live_w ?? w
                live += now * dt
                livePeak = max(livePeak ?? now, now)
                if r.est_live_w != nil { estimated += dt }
                if let fps = r.fps {
                    pairedFps += fps
                    pairedW += w
                }
            }
        }
        if coverage > 0 {
            watts = energy / coverage
            wattHours = energy / 3600
            if estimated > 0 { liveWatts = live / coverage }
        }
        if estimated == 0 { livePeak = nil }
        if pairedW > 0 { efficiency = pairedFps / pairedW }
        if valid > 0 { bins = band.map { $0 * 100 / valid } }
        fps = extent { $0.fps }
        startTemp = kept.lazy.compactMap(\.temp).first
    }

    /// The panel shows a frame for whole refresh slots. Event times carry about 0.2 ms of noise around
    /// them, which Android's present times do not have. 240 Hz slots cover every ProMotion rate.
    static func onScreen(_ ms: Double) -> Double {
        let slot = 1000.0 / 240
        return max(1, (ms / slot).rounded()) * slot
    }

    private mutating func measureScreen() {
        var times = [Double](), change = 0.0, pairs = 0.0, stuck = 0.0
        var run = [Double]() // up to three frames before this one, without a gap
        for mark in frames {
            guard let raw = mark.v else { run = []; continue }
            let ms = Self.onScreen(raw)
            if let last = run.last {
                change += abs(ms - last)
                pairs += 1
            }
            // PerfDog and GameBench: twice the mean of the last three, and longer than two film frames.
            if run.count == 3, ms > 2 * run.reduce(0, +) / 3, ms > 1000.0 / 12 {
                janks += 1
                if ms > 125 { bigJanks += 1 }
                stuck += ms
            }
            run.append(ms)
            if run.count > 3 { run.removeFirst() }
            times.append(ms)
        }
        let total = times.reduce(0, +)
        if pairs > 0 { screenJitter = 100 * change / pairs / (total / Double(times.count)) }
        stutter = 100 * stuck / total
        times.sort(by: >)
        func low(_ percent: Double) -> Double {
            let n = Int((Double(times.count) * percent / 100).rounded(.up))
            return 1000 * Double(n) / times[..<n].reduce(0, +)
        }
        screenLow = low(1)
        screenLow5 = low(5)
    }

    /// Median time between voltage changes.
    var voltageCadence: Double? {
        var gaps = [Double](), before: (t: Double, mv: Double)?, last: Double?
        for r in rows {
            guard let mv = r.mv else { before = nil; last = nil; continue }
            if let p = before, r.t - p.t > 2.5 { before = nil; last = nil }
            if let p = before, p.mv != mv {
                if let last { gaps.append(r.t - last) }
                last = r.t
            }
            before = (r.t, mv)
        }
        gaps.sort()
        return gaps.isEmpty ? nil : (gaps[(gaps.count - 1) / 2] + gaps[gaps.count / 2]) / 2
    }

    /// A core's share of its cluster's estimated power, by load.
    func coreWatts(_ index: Int) -> Double? {
        extent { r in
            guard let cores = r.cores, cores.count == 6,
                  let power = index < 4 ? r.est_e_cluster_w : r.est_p_cluster_w else { return nil }
            let sum = (index < 4 ? cores[0..<4] : cores[4..<6]).reduce(0, +)
            return sum > 0 ? power * cores[index] / sum : nil
        }.mean
    }

    func extent(_ pick: (Row) -> Double?) -> Extent { Extent(rows.compactMap(pick)) }

    func core(_ index: Int) -> Extent {
        extent { ($0.cores?.count ?? 0) > index ? $0.cores?[index] : nil }
    }

    var brief: Brief {
        Brief(fps: fps.mean, low: screenLow ?? low, w: watts, cpu: extent { $0.systemCpu }.mean, gpu: extent { $0.gpu }.mean)
    }

    // Single frames only when the whole recording has them. Otherwise one mean per second.
    static func timeline(_ s: Session) -> (perFrame: Bool, marks: [Mark]) {
        let tap = s.rows.contains { $0.tapStatus != nil }
            && !s.rows.contains { $0.tapStatus == "fallback" || ($0.tapMs?.contains { !($0 > 0) } ?? false) }
        let game = s.rows.contains { $0.frameSource == "game" }
        var seconds = [Mark](), frames = [Mark]()
        var last: Double?
        for r in s.rows {
            if let last, !(r.t > last) || r.t - last > 2 { seconds.append(Mark(t: r.t, v: nil)) }
            last = r.t
            var ms: Double?
            if (r.fps ?? 1) > 0 {
                if let own = r.ms, own > 0 { ms = own } else if let fps = r.fps { ms = 1000 / fps }
            }
            seconds.append(Mark(t: r.t, v: ms))
            guard tap else { continue }
            // Away from the game. Do not compare the frames on both sides.
            if game && r.frameSource == nil && !frames.isEmpty { frames.append(Mark(t: r.t, v: nil)) }
            guard let batch = r.tapMs else { continue }
            var t = r.t + (r.tapOffset ?? 0)
            var part = [Mark]()
            for value in batch.reversed() {
                part.append(Mark(t: min(s.duration, max(0, t)), v: value))
                t -= value / 1000
            }
            frames.append(contentsOf: part.reversed())
        }
        return frames.isEmpty ? (false, seconds) : (true, frames)
    }
}
