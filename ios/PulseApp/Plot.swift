import SwiftUI

func clock(_ seconds: Double) -> String {
    let n = Int(max(0, seconds))
    let tail = String(format: "%02d:%02d", n / 60 % 60, n % 60)
    return n >= 3600 ? "\(n / 3600):" + tail : tail
}

struct PlotLine: Identifiable {
    let name: String
    let color: Color
    let marks: [Mark]
    var right = false
    var id: String { name }

    func value(at t: Double) -> Double? {
        var low = 0, high = marks.count
        while low < high {
            let middle = (low + high) / 2
            if marks[middle].t < t { low = middle + 1 } else { high = middle }
        }
        let near = [low - 1, low].filter(marks.indices.contains)
            .min { abs(marks[$0].t - t) < abs(marks[$1].t - t) }
        guard let near, abs(marks[near].t - t) <= 1.5 else { return nil }
        return marks[near].v
    }
}

struct Plot: View {
    let title: String
    let lines: [PlotLine]
    let span: Double
    let range: ClosedRange<Double>
    var rightRange: ClosedRange<Double> = 0...1
    var guides = [Double]()
    var mean: Double?
    var height: CGFloat = 150
    @Binding var cursor: Double?

    private let gutter: CGFloat = 34
    private var hasRight: Bool { lines.contains(where: \.right) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            HStack(spacing: 12) {
                ForEach(lines) { line in
                    let value = cursor.flatMap { line.value(at: $0) }
                    Text("● " + line.name + (value.map { "  " + $0.reading(1) } ?? ""))
                        .foregroundStyle(line.color)
                }
                Spacer(minLength: 0)
                if let cursor { Text(clock(cursor)).foregroundStyle(.secondary) }
            }
            .font(.caption.bold()).lineLimit(1).minimumScaleFactor(0.6)
            GeometryReader { box in
                Canvas { context, size in draw(context, size) }
                    .contentShape(Rectangle())
                    .gesture(SpatialTapGesture().onEnded { tap in
                        let width = box.size.width - gutter - (hasRight ? gutter : 6)
                        let share = min(1, max(0, (tap.location.x - gutter) / max(1, width)))
                        cursor = Double(share) * span
                    })
            }
            .frame(height: height)
        }
    }

    private func draw(_ context: GraphicsContext, _ size: CGSize) {
        let area = CGRect(x: gutter, y: 6, width: size.width - gutter - (hasRight ? gutter : 6), height: size.height - 26)
        guard area.width > 10, area.height > 10 else { return }
        let length = max(0.001, span)
        func x(_ t: Double) -> CGFloat { area.minX + area.width * CGFloat(t / length) }
        func y(_ v: Double, _ r: ClosedRange<Double>) -> CGFloat {
            area.maxY - area.height * CGFloat((v - r.lowerBound) / (r.upperBound - r.lowerBound))
        }
        func rule(_ a: CGPoint, _ b: CGPoint, _ color: Color, dash: [CGFloat] = []) {
            var path = Path()
            path.move(to: a)
            path.addLine(to: b)
            context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 1, dash: dash))
        }
        func text(_ string: String, _ point: CGPoint, _ anchor: UnitPoint, _ color: Color = .gray) {
            context.draw(Text(string).font(.system(size: 10)).foregroundColor(color), at: point, anchor: anchor)
        }
        func axis(_ r: ClosedRange<Double>, _ share: Double) -> String {
            (r.lowerBound + (r.upperBound - r.lowerBound) * share).reading(r.upperBound - r.lowerBound < 20 ? 1 : 0)
        }
        let grid = Color.white.opacity(0.1)
        for n in 0...3 {
            let t = length * Double(n) / 3
            rule(CGPoint(x: x(t), y: area.minY), CGPoint(x: x(t), y: area.maxY), grid)
            text(clock(t), CGPoint(x: x(t), y: size.height), n == 3 ? .bottomTrailing : n == 0 ? .bottomLeading : .bottom)
        }
        for n in 0...4 {
            let share = Double(n) / 4
            let line = area.maxY - area.height * CGFloat(share)
            rule(CGPoint(x: area.minX, y: line), CGPoint(x: area.maxX, y: line), grid)
            text(axis(range, share), CGPoint(x: area.minX - 5, y: line), .trailing)
            if hasRight { text(axis(rightRange, share), CGPoint(x: area.maxX + 5, y: line), .leading, .orange) }
        }
        for value in guides where range.contains(value) {
            rule(CGPoint(x: area.minX, y: y(value, range)), CGPoint(x: area.maxX, y: y(value, range)),
                 .green.opacity(0.45), dash: [4, 5])
        }
        var inner = context
        inner.clip(to: Path(area.insetBy(dx: -1, dy: -2)))
        for line in lines.reversed() {
            let r = line.right ? rightRange : range
            var path = Path()
            var last: Double?
            // Many frames share one pixel column. Draw its extremes and keep every spike.
            var column = -1, least = 0.0, most = 0.0
            func flush() {
                guard column >= 0 else { return }
                let at = area.minX + CGFloat(column) / 2
                path.addLine(to: CGPoint(x: at, y: y(least, r)))
                if most != least { path.addLine(to: CGPoint(x: at, y: y(most, r))) }
            }
            for mark in line.marks {
                guard let v = mark.v, v.isFinite else {
                    flush()
                    column = -1
                    last = nil
                    continue
                }
                let place = Int((x(mark.t) - area.minX) * 2)
                if last == nil || mark.t - last! > 2.5 {
                    flush()
                    path.move(to: CGPoint(x: area.minX + CGFloat(place) / 2, y: y(v, r)))
                    (column, least, most) = (place, v, v)
                } else if place == column {
                    least = min(least, v)
                    most = max(most, v)
                } else {
                    flush()
                    (column, least, most) = (place, v, v)
                }
                last = mark.t
            }
            flush()
            inner.stroke(path, with: .color(line.color), style: StrokeStyle(lineWidth: 1.5, lineJoin: .round))
        }
        if let mean, range.contains(mean) {
            rule(CGPoint(x: area.minX, y: y(mean, range)), CGPoint(x: area.maxX, y: y(mean, range)), .yellow, dash: [6, 4])
        }
        if let cursor, cursor <= length {
            rule(CGPoint(x: x(cursor), y: area.minY), CGPoint(x: x(cursor), y: area.maxY), .white.opacity(0.6))
        }
        if !lines.contains(where: { $0.marks.contains { $0.v != nil } }) {
            text("Veri yok", CGPoint(x: area.midX, y: area.midY), .center)
        }
    }
}
