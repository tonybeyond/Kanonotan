import KanonotanKit
import SwiftUI

/// Each with its own color, sign and shape, whatever the accent color of the Mac.
enum Pacing {
    case reading, writing

    var title: LocalizedStringKey { self == .reading ? "Reading" : "Writing" }
    var note: LocalizedStringKey { self == .reading ? "What your agents send" : "What the model answers" }
    var symbol: String { self == .reading ? "arrow.down.doc.fill" : "square.and.pencil" }
    var color: Color { Color(nsColor: self == .reading ? Self.orange : Self.blue) }

    func speed(_ pace: RequestJournal.Pace) -> Double { self == .reading ? pace.reading : pace.writing }

    private static let orange = shade(light: 0xE8590C, dark: 0xE8762B), blue = shade(light: 0x0B7FD6, dark: 0x3B9CF0)

    private static func shade(light: Int, dark: Int) -> NSColor {
        NSColor(name: nil) { look in
            let hex = look.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: Double(hex >> 16) / 255, green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255, alpha: 1)
        }
    }
}

func whole(_ speed: Double) -> String { speed.formatted(.number.precision(.fractionLength(0))) }

struct PaceCard: View {
    let kind: Pacing
    /// One, or all of them: each then has its layer in the chart.
    let computers: [Computer]

    private var totals: RequestJournal.Totals { computers.reduce(.init()) { $0 + $1.now.totals } }
    /// Among those that tell it.
    private var cached: Double? {
        let known = computers.filter { $0.now.telling == .all || $0.now.totals.cached > 0 }.reduce(RequestJournal.Totals()) { $0 + $1.now.totals }
        return known.read > 0 ? Double(known.cached) / Double(known.read) : nil
    }
    private var isBusy: Bool { computers.contains { one in one.running.contains { $0.step == (kind == .reading ? .reading : .writing) } } }

    /// One a second: more would leave no room between the bars, nor show.
    private func seconds(_ paces: [RequestJournal.Pace]) -> [(second: Int, speed: Double)] {
        var kept: [(second: Int, speed: Double)] = []
        for pace in paces {
            let point = (second: Int(pace.date.timeIntervalSince1970), speed: kind.speed(pace))
            // The latest of a second counts, as in the large figure; and the clock may be set back.
            if let last = kept.last, last.second >= point.second { kept[kept.count - 1] = (last.second, point.speed); continue }
            // Measures fall a little more than a second apart: each stands for the time since the one before.
            if let last = kept.last, point.second - last.second == 2 { kept.append((last.second + 1, point.speed)) }
            kept.append(point)
        }
        return kept
    }

    private var points: [PacePoint] {
        let all = computers.map { seconds($0.now.paces) }
        // Nothing to draw, so nothing to draw again each second.
        guard all.contains(where: { $0.contains { $0.speed > 0 } }), let end = all.compactMap(\.last?.second).max() else { return [] }
        var layers: [Int: [Double]] = [:]
        for (place, one) in all.enumerated() {
            for point in one where end - point.second <= 60 { layers[point.second, default: Array(repeating: 0, count: all.count)][place] = point.speed }
            // The others are asked every two seconds: until they tell, they go on as they did.
            if let last = one.last, last.speed > 0, end - last.second <= 4 {
                for second in last.second..<end { layers[second + 1, default: Array(repeating: 0, count: all.count)][place] = last.speed }
            }
        }
        return layers.keys.sorted().map { PacePoint(second: $0, speeds: layers[$0] ?? []) }
    }

    /// Of a PC and of an older one, only the words that they write show here.
    private func tells(_ one: Computer) -> Bool {
        switch one.now.telling {
        case .all: true
        case .older, .passed: kind == .writing
        case .asked, .nothing: false
        }
    }

    /// Of the color of the card: the first computers stand out most.
    private static func shade(_ rank: Int) -> Double { [1, 0.62, 0.38, 0.22][min(rank, 3)] }

    var body: some View {
        let points = points, now = points.last?.speed ?? 0, active = points.map(\.speed).filter { $0 > 0 }, shades = computers.count == 1 ? [1] : computers.map(\.rank).map(Self.shade), isTold = computers.contains(where: tells)
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                HStack(spacing: 8) {
                    Image(systemName: kind.symbol).font(.body.weight(.semibold)).foregroundStyle(kind.color)
                        .frame(width: 30, height: 30).background(kind.color.opacity(0.16), in: .rect(cornerRadius: 8))
                    VStack(alignment: .leading, spacing: 0) {
                        Text(kind.title).font(.headline)
                        Text(kind.note).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    // Splash tells nothing before the first block is done: zero would be wrong.
                    Text(verbatim: !isTold || isBusy && now == 0 ? "–" : whole(now))
                        .font(.system(size: 32, weight: .semibold, design: .rounded)).monospacedDigit()
                    Text("tokens/s").font(.callout).foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            PaceChart(kind: kind, points: points, shades: shades, names: computers.map(\.name)).equatable()
            HStack(spacing: 14) {
                if computers.count > 1 {
                    ForEach(computers.filter(tells)) { one in
                        HStack(spacing: 4) {
                            RoundedRectangle(cornerRadius: 2).fill(kind.color.opacity(Self.shade(one.rank))).frame(width: 9, height: 9)
                            Text(verbatim: one.name).lineLimit(1)
                        }
                    }
                } else if isTold || computers[0].now.telling != .passed && computers[0].now.telling != .older { Text("Last minute") } else { Text("It does not tell how fast it reads") }
                if computers.count == 1, let peak = active.max() {
                    Text("Peak \(whole(peak))")
                    Text("Average \(whole(active.reduce(0, +) / Double(active.count)))").help("While it was at work, over the last minute.")
                }
            }
            .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            Divider()
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                let total = kind == .reading ? totals.read : totals.written
                Text(verbatim: total.formatted()).font(.system(.title3, design: .rounded).weight(.semibold)).monospacedDigit()
                Text(kind == .reading ? "tokens read" : "tokens written").foregroundStyle(.secondary)
                Spacer()
                if kind == .reading, let cached {
                    Text("\(cached.formatted(.percent.precision(.fractionLength(0)))) from the cache").foregroundStyle(.secondary)
                }
            }
            .font(.callout)
            .help(computers.count == 1 ? "Since the model started." : "Since the model of each computer started.")
            .accessibilityElement(children: .combine)
        }
        .padding(12)
        .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 12))
    }
}

private struct PacePoint: Equatable {
    /// Whole seconds.
    let second: Int
    /// Of each computer.
    let speeds: [Double]
    var speed: Double { speeds.reduce(0, +) }
}

/// Reading goes by blocks, so it shows as bars; writing flows, so it shows as a curve. Reading is many times faster: each has its own scale.
/// Drawn by hand, once a second at most: Swift Charts takes much more of the processor for two such simple shapes.
private struct PaceChart: View, Equatable {
    let kind: Pacing
    let points: [PacePoint]
    /// Of each computer, from the bottom up.
    let shades: [Double]
    let names: [String]

    static func == (a: PaceChart, b: PaceChart) -> Bool { a.kind == b.kind && a.points == b.points && a.shades == b.shades && a.names == b.names }

    private static let margin = 34.0

    var body: some View {
        Canvas { context, size in draw(in: context, CGSize(width: size.width - Self.margin, height: size.height)) }
            .frame(height: 80)
            .overlay { Pointer(kind: kind, points: points, names: names).padding(.trailing, Self.margin) }
            .accessibilityHidden(true)
    }

    private func draw(in context: GraphicsContext, _ size: CGSize) {
        guard size.width > 0 else { return }
        let highest = max(points.map(\.speed).max() ?? 0, 10), step = Self.step(highest), top = highest * 1.12
        func height(_ speed: Double) -> Double { size.height - 1 - (size.height - 8) * speed / top }
        for level in stride(from: 0, through: highest, by: step) {
            let y = height(level)
            context.stroke(Path { $0.move(to: CGPoint(x: 0, y: y)); $0.addLine(to: CGPoint(x: size.width, y: y)) }, with: .color(.secondary.opacity(0.25)), lineWidth: 0.5)
            context.draw(Text(verbatim: whole(level)).font(.caption2).foregroundStyle(.secondary), at: CGPoint(x: size.width + 6, y: min(y, size.height - 6)), anchor: .leading)
        }
        guard let end = points.last?.second else { return }
        let xs = points.map { size.width * Double(60 - (end - $0.second)) / 60 }
        // Each computer stands on those before it.
        var floor = points.map { _ in 0.0 }
        for (layer, shade) in shades.enumerated() {
            let roof = zip(floor, points).map { $0 + $1.speeds[layer] }
            defer { floor = roof }
            guard points.contains(where: { $0.speeds[layer] > 0 }) else { continue }
            let color = kind.color.opacity(shade)
            if kind == .reading {
                let width = Self.bar(in: size.width), fade = Self.fade(color, 0.55, size)
                var bars = Path()
                for (place, x) in xs.enumerated() where roof[place] > floor[place] {
                    // A thin gap between two computers.
                    let low = height(floor[place]) - (floor[place] > 0 ? 1 : 0), high = height(roof[place])
                    bars.addRoundedRect(in: CGRect(x: x - width, y: high, width: width, height: max(low - high, 0.5)), cornerSize: CGSize(width: 1.5, height: 1.5))
                }
                context.fill(bars, with: shades.count > 1 ? .color(color) : fade)
            } else {
                let line = Self.curve(zip(xs, roof).map { CGPoint(x: $0, y: height($1)) })
                var area = line
                let under = zip(xs, floor).map { CGPoint(x: $0, y: height($1)) }
                Self.curve(under.reversed(), onto: &area)
                area.closeSubpath()
                if shades.count > 1 { context.fill(area, with: .color(color.opacity(0.55))) } else {
                    var soft = context
                    soft.opacity = 0.45
                    soft.fill(area, with: Self.fade(color, 0, size))
                }
                context.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: shades.count > 1 ? 1.5 : 2, lineCap: .round, lineJoin: .round))
            }
        }
    }

    private static func fade(_ color: Color, _ end: Double, _ size: CGSize) -> GraphicsContext.Shading {
        .linearGradient(Gradient(colors: [color, color.opacity(end)]), startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height))
    }

    private static func curve(_ places: [CGPoint]) -> Path {
        var line = Path()
        curve(places, onto: &line)
        return line
    }

    private static func curve(_ places: [CGPoint], onto line: inout Path) {
        guard let first = places.first else { return }
        if line.isEmpty { line.move(to: first) } else { line.addLine(to: first) }
        for (a, b) in zip(places, places.dropFirst()) {
            let middle = (a.x + b.x) / 2
            line.addCurve(to: b, control1: CGPoint(x: middle, y: a.y), control2: CGPoint(x: middle, y: b.y))
        }
    }

    static func bar(in width: Double) -> Double { max(2, width / 60 - 2) }

    /// Two or three round levels.
    static func step(_ highest: Double) -> Double {
        let unit = pow(10, (log10(highest)).rounded(.down))
        return [0.25, 0.5, 1, 2.5, 5].map { $0 * unit }.first { highest / $0 < 4 } ?? unit
    }
}

/// Apart from the chart, which is not drawn again as the pointer moves.
private struct Pointer: View {
    let kind: Pacing
    let points: [PacePoint]
    let names: [String]
    @State private var second: Int?

    var body: some View {
        GeometryReader { space in
            let width = space.size.width
            Color.clear.contentShape(.rect)
                .onContinuousHover {
                    var new: Int?
                    if case .active(let place) = $0, let near = points.min(by: { abs(x($0, width) - place.x) < abs(x($1, width) - place.x) }), abs(x(near, width) - place.x) < 8 { new = near.second }
                    if new != second { second = new }
                }
            if let second, let point = points.first(where: { $0.second == second }) {
                let x = x(point, width)
                Rectangle().fill(.secondary.opacity(0.6)).frame(width: 1).offset(x: x)
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(whole(point.speed)) tokens/s").fontWeight(.medium)
                    if names.count > 1 {
                        ForEach(Array(zip(names, point.speeds).enumerated()), id: \.offset) { _, one in
                            if one.1 > 0 { Text(verbatim: "\(one.0) \(whole(one.1))").foregroundStyle(.secondary) }
                        }
                    }
                }
                .font(.caption).monospacedDigit().fixedSize()
                    .padding(.horizontal, 6).padding(.vertical, 3).background(.regularMaterial, in: .rect(cornerRadius: 6))
                    .position(x: min(max(x, 60), width - 60), y: 12 + 7 * Double(names.count > 1 ? point.speeds.count { $0 > 0 } : 0))
                    .allowsHitTesting(false)
            }
        }
    }

    /// The middle of its bar, or its place on the curve.
    private func x(_ point: PacePoint, _ width: Double) -> Double {
        width * Double(60 - ((points.last?.second ?? 0) - point.second)) / 60 - (kind == .reading ? PaceChart.bar(in: width) / 2 : 0)
    }
}
