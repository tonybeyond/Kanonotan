import KanonotanKit
import SwiftUI

/// What each computer uses, over the last minute.
struct ResourceTiles: View {
    let computers: [Computer]
    /// Nil for all of them.
    let chosen: String?
    let choose: (String?) -> Void

    var body: some View {
        if computers.count == 1 || chosen != nil {
            if let one = computers.first(where: { $0.id == chosen }) ?? computers.first {
                ResourceTile(computer: one, isWide: true, isAlone: computers.count == 1)
            }
        } else {
            // Side by side as long as each can be read.
            ViewThatFits(in: .horizontal) {
                tiles
                ScrollView(.horizontal) { tiles }
            }
        }
    }

    private var tiles: some View {
        HStack(alignment: .top, spacing: 12) {
            ForEach(computers) { one in
                Button { choose(one.id) } label: { ResourceTile(computer: one, isWide: false, isAlone: false) }
                    .buttonStyle(.plain)
                    .help("Show this computer only")
                    // Whatever the length of its names.
                    .frame(minWidth: 215, idealWidth: 215, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct ResourceTile: View {
    let computer: Computer
    let isWide: Bool
    let isAlone: Bool

    private var load: MacLoad? { isFresh ? computer.now.samples.last?.load : nil }
    /// What was told long ago is no longer what it uses.
    private var isFresh: Bool { computer.now.samples.last.map { computer.now.end.timeIntervalSince($0.date) < 12 } ?? false }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: computer.now.telling == .nothing ? "circle.dashed" : computer.running.isEmpty ? "circle" : "circle.fill")
                    .font(.system(size: 8)).foregroundStyle(computer.running.isEmpty ? Color.secondary : .green)
                    .accessibilityLabel(computer.running.isEmpty ? Text("At rest") : Text("At work"))
                Text(verbatim: computer.name).fontWeight(.semibold).lineLimit(1).layoutPriority(1)
                Spacer(minLength: 4)
                if let model = computer.now.model { Text(verbatim: model).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(Text(verbatim: model)) }
            }
            .accessibilityElement(children: .combine)
            if computer.now.samples.isEmpty {
                Text(note ?? "Asking it…").font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: isWide ? nil : 66, alignment: .topLeading)
            } else if isWide {
                HStack(spacing: 16) { ForEach(Resource.allCases, id: \.self) { curve($0) } }
                if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
            } else {
                VStack(spacing: 5) { ForEach(Resource.allCases, id: \.self) { curve($0) } }
                if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: isWide ? nil : .infinity, alignment: .topLeading)
        .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 12))
        .contentShape(.rect)
    }

    private var note: LocalizedStringKey? {
        switch computer.now.telling {
        case .nothing: "It does not answer"
        case .older: "It tells its requests from version 0.20 on"
        case .passed where computer.now.samples.isEmpty: "To see what it uses, choose Edit, then “Count what this PC uses”"
        case .told where computer.now.samples.isEmpty: "The primary Mac does not know what it uses"
        default: nil
        }
    }

    @ViewBuilder private func curve(_ resource: Resource) -> some View {
        let chart = ResourceChart(points: points(resource), color: resource.color(load))
        Group {
            if isWide {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(resource.title).foregroundStyle(.secondary)
                        Spacer(minLength: 2)
                        pressure(resource)
                        Text(verbatim: load.map(resource.figure) ?? "–").font(.system(.callout, design: .rounded).weight(.semibold)).monospacedDigit().lineLimit(1)
                    }
                    chart.equatable().frame(height: 40)
                }
            } else {
                HStack(spacing: 8) {
                    Text(resource.title).foregroundStyle(.secondary).frame(width: 66, alignment: .leading).lineLimit(1).minimumScaleFactor(0.8)
                    chart.equatable().frame(height: 18)
                    pressure(resource)
                    Text(verbatim: load.map(resource.short) ?? "–").monospacedDigit().lineLimit(1).frame(width: 64, alignment: .trailing)
                }
            }
        }
        .font(.caption)
        .help(resource == .memory ? load.map { Text(verbatim: resource.figure($0)) } ?? Text(verbatim: "–") : Text(resource.title))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(resource.title))
        .accessibilityValue(spoken(resource))
    }

    private func spoken(_ resource: Resource) -> Text {
        let figure = load.map(resource.figure) ?? "–"
        guard resource == .memory, let word = load?.pressure.word else { return Text(verbatim: figure) }
        return Text("\(figure). \(Text(word))")
    }

    /// In words too, not by the color alone.
    @ViewBuilder private func pressure(_ resource: Resource) -> some View {
        if resource == .memory, let load, let word = load.pressure.word {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(load.pressure.color).help(Text(word))
        }
    }

    private func points(_ resource: Resource) -> [ResourceChart.Point] {
        computer.now.samples.compactMap { sample in
            resource.share(sample.load).map { ResourceChart.Point(age: (computer.now.end.timeIntervalSince(sample.date) * 2).rounded() / 2, share: ($0 * 200).rounded() / 200) }
        }
    }
}

extension MacLoad.Pressure {
    var word: LocalizedStringKey? {
        switch self {
        case .normal: nil
        case .high: "It runs short of memory"
        case .critical: "It is out of memory, and everything slows down"
        }
    }
}

private enum Resource: CaseIterable {
    case memory, graphics, processor

    var title: LocalizedStringKey {
        switch self {
        case .memory: "Memory"
        case .graphics: "Graphics"
        case .processor: "Processor"
        }
    }

    func share(_ load: MacLoad) -> Double? {
        switch self {
        case .memory: load.memory > 0 ? Double(load.used) / Double(load.memory) : nil
        case .graphics: load.graphics
        case .processor: load.processor
        }
    }

    /// As in the sidebar, the memory has the color of its pressure.
    func color(_ load: MacLoad?) -> Color {
        switch self {
        case .memory: load?.pressure.color ?? .green
        case .graphics: .indigo
        case .processor: .teal
        }
    }

    func figure(_ load: MacLoad) -> String {
        guard self == .memory else { return share(load)?.formatted(.percent.precision(.fractionLength(0))) ?? "–" }
        return String(localized: "\(load.used.formatted(.byteCount(style: .memory))) of \(load.memory.formatted(.byteCount(style: .memory)))")
    }

    func short(_ load: MacLoad) -> String { self == .memory ? load.used.formatted(.byteCount(style: .memory)) : figure(load) }
}

/// A minute of one figure, from nothing to all of it. Drawn by hand, as the charts of the requests.
private struct ResourceChart: View, Equatable {
    struct Point: Hashable { let age: Double; let share: Double }

    let points: [Point]
    let color: Color

    var body: some View {
        Canvas { context, size in
            func place(_ point: Point) -> CGPoint { CGPoint(x: size.width * (1 - point.age / ComputerWatch.span), y: size.height - 1 - (size.height - 2) * min(max(point.share, 0), 1)) }
            context.fill(Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 4), with: .color(.secondary.opacity(0.1)))
            context.clip(to: Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 4))
            // A computer that did not tell for a time leaves a gap, not a line through it.
            var runs: [[Point]] = []
            for point in points {
                if let last = runs.last?.last, last.age - point.age < 12 { runs[runs.count - 1].append(point) } else { runs.append([point]) }
            }
            for run in runs {
                var line = Path()
                line.addLines(run.count == 1 ? [place(run[0]), CGPoint(x: place(run[0]).x + 2, y: place(run[0]).y)] : run.map(place))
                var area = line
                area.addLine(to: CGPoint(x: line.currentPoint?.x ?? 0, y: size.height))
                area.addLine(to: CGPoint(x: place(run[0]).x, y: size.height))
                area.closeSubpath()
                context.fill(area, with: .color(color.opacity(0.28)))
                context.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            }
        }
        .accessibilityHidden(true)
    }
}
