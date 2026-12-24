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
    /// Own scale, for a line laid over a chart of another unit.
    var scale: ClosedRange<Double>?
    var unit = ""
    var places = 1
    var id: String { name }

    // First mark at or after t.
    private func index(_ t: Double) -> Int {
        var low = 0, high = marks.count
        while low < high {
            let middle = (low + high) / 2
            if marks[middle].t < t { low = middle + 1 } else { high = middle }
        }
        return low
    }

    func value(at t: Double) -> Double? {
        let next = index(t)
        let near = [next - 1, next].filter(marks.indices.contains)
            .min { abs(marks[$0].t - t) < abs(marks[$1].t - t) }
        guard let near, abs(marks[near].t - t) <= 1.5 else { return nil }
        return marks[near].v
    }

    /// Longest within half a second. One pixel holds many frames, and the spike is what matters.
    func longest(at t: Double) -> Double? {
        marks[index(t - 0.5)..<max(index(t - 0.5), index(t + 0.5))].compactMap(\.v).max()
    }
}

struct Chart: Identifiable {
    let title: String
    let lines: [PlotLine]
    let span: Double
    let range: ClosedRange<Double>
    var rightRange: ClosedRange<Double> = 0...1
    var guides = [Double]()
    var mean: Double?
    var peak: Mark?
    var singleFrames = false
    var height: CGFloat = 150
    var id: String { title }
}

/// The second under the finger, shared by all charts of a report.
@MainActor
final class Cursor: ObservableObject {
    @Published var t: Double?
}

private let gutter: CGFloat = 34

struct Plot: View {
    let chart: Chart
    /// nil draws a still picture.
    var cursor: Cursor?
    private var lines: [PlotLine] { chart.lines }
    private var range: ClosedRange<Double> { chart.range }
    private var rightRange: ClosedRange<Double> { chart.rightRange }
    private var hasRight: Bool { lines.contains(where: \.right) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(chart.title).font(.headline)
            HStack(spacing: 12) {
                if chart.singleFrames {
                    if let mean = chart.mean { Text("● Ort. " + mean.reading(2) + " ms").foregroundStyle(.yellow) }
                    if let peak = chart.peak?.v { Text("● Maks. " + peak.reading(2) + " ms").foregroundStyle(.orange) }
                } else {
                    ForEach(lines) { line in
                        Text("● " + line.name + (line.scale.map { " (0–" + $0.upperBound.reading() + ")" } ?? ""))
                            .foregroundStyle(line.color)
                    }
                }
                Spacer(minLength: 0)
            }
            .font(.caption.bold()).lineLimit(1).minimumScaleFactor(0.6)
            // Moving the finger redraws only the overlay, never the lines.
            Canvas { context, size in draw(context, size) }
                .overlay { if let cursor { CursorOverlay(chart: chart, hasRight: hasRight, cursor: cursor) } }
                .frame(height: chart.height)
        }
    }

    private func draw(_ context: GraphicsContext, _ size: CGSize) {
        let area = CGRect(x: gutter, y: 6, width: size.width - gutter - (hasRight ? gutter : 6), height: size.height - 26)
        guard area.width > 10, area.height > 10 else { return }
        let length = max(0.001, chart.span)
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
        for value in chart.guides where range.contains(value) {
            rule(CGPoint(x: area.minX, y: y(value, range)), CGPoint(x: area.maxX, y: y(value, range)),
                 .green.opacity(0.45), dash: [4, 5])
        }
        var inner = context
        inner.clip(to: Path(area.insetBy(dx: -1, dy: -2)))
        for line in lines.reversed() {
            let r = line.scale ?? (line.right ? rightRange : range)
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
        if let mean = chart.mean, range.contains(mean) {
            rule(CGPoint(x: area.minX, y: y(mean, range)), CGPoint(x: area.maxX, y: y(mean, range)), .yellow, dash: [6, 4])
        }
        if let peak = chart.peak, let v = peak.v {
            let dot = CGRect(x: x(peak.t) - 4, y: y(min(v, range.upperBound), range) - 4, width: 8, height: 8)
            context.fill(Path(ellipseIn: dot), with: .color(.orange))
        }
        if !lines.contains(where: { $0.marks.contains { $0.v != nil } }) {
            text("Veri yok", CGPoint(x: area.midX, y: area.midY), .center)
        }
    }
}

private struct CursorOverlay: View {
    let chart: Chart
    let hasRight: Bool
    @ObservedObject var cursor: Cursor

    var body: some View {
        GeometryReader { box in
            let width = max(1, box.size.width - gutter - (hasRight ? gutter : 6))
            ZStack(alignment: .topLeading) {
                if let t = cursor.t, t <= chart.span {
                    let x = gutter + width * CGFloat(t / max(0.001, chart.span))
                    Rectangle().fill(.white.opacity(0.7)).frame(width: 1, height: max(0, box.size.height - 26))
                        .offset(x: x, y: 6)
                    tip(t).fixedSize()
                        .frame(width: box.size.width, alignment: x > box.size.width / 2 ? .leading : .trailing)
                        .padding(.top, 8)
                        .offset(x: x > box.size.width / 2 ? gutter + 4 : hasRight ? -gutter - 4 : -10)
                }
                Scrubber { place in
                    cursor.t = Double(min(1, max(0, (place - gutter) / width))) * chart.span
                }
            }
        }
    }

    private func tip(_ t: Double) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(clock(t)).foregroundStyle(.white)
            ForEach(chart.lines) { line in
                Text(line.name + "  " + (line.value(at: t)?.reading(line.places) ?? "—") + line.unit)
                    .foregroundStyle(line.color)
                if chart.singleFrames, let worst = line.longest(at: t) {
                    Text("O saniyede en uzun  " + worst.reading(1) + " ms").foregroundStyle(.orange)
                }
            }
        }
        .font(.caption2.bold()).monospacedDigit().padding(7)
        .background(Color.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// Follows a tap, a hold and a sideways drag. A vertical drag still scrolls the page.
private struct Scrubber: UIViewRepresentable {
    let move: (CGFloat) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        let target = context.coordinator
        let hold = UILongPressGestureRecognizer(target: target, action: #selector(Coordinator.track))
        hold.minimumPressDuration = 0.12
        let pan = UIPanGestureRecognizer(target: target, action: #selector(Coordinator.track))
        pan.maximumNumberOfTouches = 1
        pan.delegate = target
        let tap = UITapGestureRecognizer(target: target, action: #selector(Coordinator.track))
        for gesture in [hold, pan, tap] { view.addGestureRecognizer(gesture) }
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { context.coordinator.move = move }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var move: (CGFloat) -> Void = { _ in }

        @objc func track(_ gesture: UIGestureRecognizer) {
            guard [.began, .changed, .ended].contains(gesture.state) else { return }
            move(gesture.location(in: gesture.view).x)
        }

        func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            guard let pan = gesture as? UIPanGestureRecognizer else { return true }
            let speed = pan.velocity(in: pan.view)
            return abs(speed.x) > abs(speed.y)
        }

        // Scrolling and the back swipe wait until this pan has turned out not to be sideways.
        func gestureRecognizer(_ gesture: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            other is UIPanGestureRecognizer && other.view !== gesture.view
        }
    }
}
