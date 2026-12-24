import Foundation

// Expected numbers come from web/report.js of the PC version for the same synthetic rows.
@main
enum ReportTests {
    static func session(mixed: Bool) -> Session {
        var s = Session(id: "x", name: "Test", date: Date(timeIntervalSince1970: 0))
        for i in 0..<120 {
            var row = Row()
            row.t = Double(i < 70 ? i : i + 5)
            row.fps = i % 50 == 7 ? nil : Double(i < 20 ? 28 + i : 60 - (i % 9) * 3)
            row.temp = 25 + Double(i) * 0.05
            row.w = i % 13 == 0 ? nil : Double(4 + i % 5)
            row.est_live_w = i < 15 ? nil : 4.5 + Double(i % 7) * 0.5
            row.tapStatus = mixed && i == 40 ? "fallback" : "ok"
            if row.fps != nil {
                row.tapMs = (0..<30).map { $0 == 3 && i % 11 == 0 ? 52.5 : $0 % 7 == 0 ? 18.25 : 16.5 }
            }
            s.rows.append(row)
        }
        s.duration = s.rows[119].t + 1
        return s
    }

    static func main() throws {
        let expected: [(Bool, Range<Int>, [Double])] = [
            (false, 0..<120, [1, 3510, 46.44444444444444, 28, 60, 16.90448717948718, 52.5, 34.82466747279323, 49.04214559386973, 4.783973482965881, 6.018018018018018, 8, 0.18555555555555556, 111, 6.013513513513513, 8, 7.758566978193146, 25, 18.64406779661017, 39.83050847457627, 39.83050847457627, 1.694915254237288, 11, 11, 125]),
            (false, 10..<100, [1, 2670, 47.247191011235955, 36, 60, 16.91301498127341, 52.5, 33.70786516853932, 48.66091693145711, 4.8819431521205, 6.023809523809524, 8, 0.14055555555555554, 84, 6.011904761904762, 8, 7.896341463414634, 25.5, 18.88888888888889, 42.22222222222222, 38.888888888888886, 0, 9, 9, 95]),
            (true, 0..<120, [0, 121, 46.44444444444444, 28, 60, 22.289718254877467, 35.714285714285715, 28.49122807017544, 30.40415136448839, 9.71828780794315, 6.018018018018018, 8, 0.18555555555555556, 111, 6.013513513513513, 8, 7.758566978193146, 25, 18.64406779661017, 39.83050847457627, 39.83050847457627, 1.694915254237288, 3, 0, 125]),
            (true, 10..<100, [0, 91, 47.247191011235955, 36, 60, 21.71699833619947, 27.77777777777778, 36, 36, 10.804905701213386, 6.023809523809524, 8, 0.14055555555555554, 84, 6.011904761904762, 8, 7.896341463414634, 25.5, 18.88888888888889, 42.22222222222222, 38.888888888888886, 0, 0, 0, 95])
        ]
        for (mixed, range, numbers) in expected {
            let r = Report(session(mixed: mixed), range: range)
            let values: [Double?] = [r.perFrame ? 1 : 0, Double(r.frames.count), r.fps.mean, r.fps.least, r.fps.peak,
                r.ms, r.maxMs, r.low, r.low5, r.jitter, r.watts, r.peakWatts, r.wattHours, r.coverage,
                r.liveWatts, r.livePeak, r.efficiency, r.startTemp] + r.bins
                + [Double(r.over33), Double(r.over50), r.duration]
            precondition(values.count == numbers.count)
            for (i, (value, number)) in zip(values, numbers).enumerated() {
                precondition(value != nil && abs(value! - number) < 1e-6, "\(mixed) \(range) #\(i): \(String(describing: value)) != \(number)")
            }
        }
        let empty = Report(Session(id: "y", name: "", date: Date()))
        precondition(empty.ms == nil && empty.fps.mean == nil && empty.duration == 0)

        // Noise around the refresh slots is not jitter. A long frame is one jank.
        var steady = Session(id: "z", name: "", date: Date())
        for i in 0..<100 {
            var row = Row()
            row.t = Double(i)
            row.fps = 60
            row.tapStatus = "ok"
            row.tapMs = (0..<60).map { $0 % 2 == 0 ? 16.4 : 16.9 }
            steady.rows.append(row)
        }
        steady.duration = 100
        var r = Report(steady)
        precondition(r.screenJitter! < 1e-9 && r.jitter! > 2 && abs(r.screenLow! - 60) < 1e-9 && r.janks == 0)
        steady.rows[50].tapMs![10] = 100.3
        r = Report(steady)
        precondition(r.janks == 1 && r.bigJanks == 0 && r.slowest?.v == 100.3)
        steady.rows[50].tapMs![10] = 133.1
        r = Report(steady)
        precondition(r.bigJanks == 1 && r.stutter! > 0.1 && r.stutter! < 0.2)

        // Frames of other apps before, between and after the game's own do not count.
        var own = Session(id: "g", name: "", date: Date())
        for i in 0..<60 {
            var row = Row()
            row.t = Double(i)
            row.fps = 60
            row.tapStatus = i == 30 ? "fallback" : "ok"
            row.tapMs = Array(repeating: 16.67, count: 60)
            row.frameSource = "game"
            if i < 5 || i == 30 || i > 55 {
                row.frameSource = nil
                row.fps = 120
                row.tapMs = Array(repeating: 8.33, count: 120)
            }
            own.rows.append(row)
        }
        own.duration = 60
        r = Report(own)
        precondition(r.gameOnly && r.perFrame && r.fps.peak == 60 && r.screenJitter! < 1e-9)
        precondition(r.frames.filter { $0.v != nil }.count == 50 * 60)
        precondition(!Report(steady).gameOnly)

        // A file must survive a round trip, also without optional keys.
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
        let copy = try decoder.decode(Session.self, from: encoder.encode(session(mixed: false)))
        precondition(copy.rows.count == 120 && Report(copy).low == Report(session(mixed: false)).low)
        let small = #"{"id":"a","name":"b","date":"2026-12-14T00:54:14+03:00"}"#
        let bare = try decoder.decode(Session.self, from: Data(small.utf8))
        precondition(bare.rows.isEmpty)
        print("Report tests passed")
    }
}
