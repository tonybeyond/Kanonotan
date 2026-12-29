import Charts
import KanonotanKit
import SwiftUI

/// What the model does at the moment, request by request.
struct RequestsView: View {
    static let window = "requests"

    @Environment(AppModel.self) private var app
    private var server: ServerController { app.server }

    var body: some View {
        let journal = server.requests
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                PaceCard(kind: .reading, paces: journal.paces, totals: journal.totals, isBusy: journal.running.contains { $0.step == .reading })
                PaceCard(kind: .writing, paces: journal.paces, totals: journal.totals, isBusy: journal.running.contains { $0.step == .writing })
            }
            .padding(12)
            Divider()
            if journal.entries.isEmpty {
                ContentUnavailableView {
                    Label(server.state == .ready ? "No request yet" : "No model is running", systemImage: "text.line.first.and.arrowtriangle.forward")
                } description: {
                    Text("The requests of your agents and apps show here as the model works on them.")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                RequestTable(entries: journal.entries.reversed())
            }
            Divider()
            HStack {
                Text("Splash gives the size and the progress of each request, not its text.").foregroundStyle(.secondary)
                Spacer()
                if server.model != nil { Button("Show Log") { NSWorkspace.shared.open(server.log) } }
            }
            .font(.callout)
            .padding(10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .navigationTitle("Requests")
        .navigationSubtitle(server.isRunning ? server.model ?? "" : "")
        .onAppear { server.isWatched = true }
        .onDisappear { server.isWatched = false }
    }
}

/// Each with its own color, sign and shape, whatever the accent color of the Mac.
private enum Pacing {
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

private func whole(_ speed: Double) -> String { speed.formatted(.number.precision(.fractionLength(0))) }

private struct PaceCard: View {
    let kind: Pacing
    let paces: [RequestJournal.Pace]
    let totals: RequestJournal.Totals
    let isBusy: Bool

    var body: some View {
        let speeds = paces.map(kind.speed), now = speeds.last ?? 0, active = speeds.filter { $0 > 0 }
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                HStack(spacing: 8) {
                    Image(systemName: kind.symbol).font(.body.weight(.semibold)).foregroundStyle(kind.color)
                        .frame(width: 30, height: 30).background(kind.color.opacity(0.16), in: .rect(cornerRadius: 8))
                        .symbolEffect(.pulse, isActive: isBusy)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(kind.title).font(.headline)
                        Text(kind.note).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    // Splash tells nothing before the first block is done: zero would be wrong.
                    Text(verbatim: isBusy && now == 0 ? "–" : whole(now))
                        .font(.system(size: 32, weight: .semibold, design: .rounded)).monospacedDigit().contentTransition(.numericText())
                    Text("tokens/s").font(.callout).foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            PaceChart(kind: kind, paces: paces)
            HStack(spacing: 14) {
                Text("Last minute")
                if let peak = active.max() {
                    Text("Peak \(whole(peak))")
                    Text("Average \(whole(active.reduce(0, +) / Double(active.count)))").help("While it was at work, over the last minute.")
                }
            }
            .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            Divider()
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                let total = kind == .reading ? totals.read : totals.written
                Text(verbatim: total.formatted()).font(.system(.title3, design: .rounded).weight(.semibold)).monospacedDigit().contentTransition(.numericText())
                Text(kind == .reading ? "tokens read" : "tokens written").foregroundStyle(.secondary)
                Spacer()
                if kind == .reading, totals.read > 0 {
                    Text("\((Double(totals.cached) / Double(totals.read)).formatted(.percent.precision(.fractionLength(0)))) from the cache").foregroundStyle(.secondary)
                }
            }
            .font(.callout)
            .help("Since the model started.")
            .accessibilityElement(children: .combine)
        }
        .padding(12)
        .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 12))
    }
}

/// Reading goes by blocks, so it shows as bars; writing flows, so it shows as a curve. Reading is many times faster: each has its own scale.
private struct PaceChart: View {
    let kind: Pacing
    let paces: [RequestJournal.Pace]
    @State private var pointed: Date?

    private struct Point: Identifiable {
        let date: Date
        var speed: Double
        var id: Date { date }
    }

    /// One a second, at even distances: several would leave no room between the bars.
    private var points: [Point] {
        var kept: [Point] = []
        for pace in paces {
            let point = Point(date: Date(timeIntervalSince1970: pace.date.timeIntervalSince1970.rounded(.down)), speed: kind.speed(pace))
            if kept.last?.date == point.date { kept[kept.count - 1].speed = point.speed } else { kept.append(point) }
        }
        return kept
    }

    var body: some View {
        let points = points, end = points.last?.date ?? .now, top = max(points.map(\.speed).max() ?? 0, 10)
        let chosen = pointed.flatMap { date in points.min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) } }
        Chart {
            ForEach(points) { point in
                let time = PlottableValue.value("Time", point.date), speed = PlottableValue.value("Speed", point.speed)
                if kind == .reading {
                    BarMark(x: time, y: speed, width: .fixed(3)).foregroundStyle(kind.color.gradient).cornerRadius(1.5)
                } else {
                    AreaMark(x: time, y: speed).interpolationMethod(.monotone)
                        .foregroundStyle(.linearGradient(colors: [kind.color.opacity(0.45), kind.color.opacity(0.03)], startPoint: .top, endPoint: .bottom))
                    LineMark(x: time, y: speed).interpolationMethod(.monotone).foregroundStyle(kind.color)
                        .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                }
            }
            if let chosen {
                RuleMark(x: .value("Time", chosen.date)).foregroundStyle(Color.secondary.opacity(0.6)).lineStyle(StrokeStyle(lineWidth: 1))
                    .annotation(position: .top, spacing: 0, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                        Text("\(whole(chosen.speed)) tokens/s").font(.caption.weight(.medium)).monospacedDigit()
                            .padding(.horizontal, 6).padding(.vertical, 3).background(.regularMaterial, in: .rect(cornerRadius: 6))
                    }
            }
        }
        .chartXSelection(value: $pointed)
        .chartXScale(domain: end.addingTimeInterval(-60)...end.addingTimeInterval(0.5))
        .chartYScale(domain: 0...top * 1.08)
        .chartXAxis(.hidden)
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) {
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(Color.secondary.opacity(0.25))
                AxisValueLabel().font(.caption2).foregroundStyle(Color.secondary)
            }
        }
        .frame(height: 96)
        .accessibilityHidden(true)
    }
}

private struct RequestTable: View {
    let entries: [RequestJournal.Entry]

    var body: some View {
        Table(entries) {
            TableColumn("Time") { Text($0.start, format: .dateTime.hour().minute().second()).monospacedDigit() }.width(70)
            TableColumn("State") { StepCell(entry: $0) }.width(min: 130, ideal: 170)
            TableColumn("Prompt") { entry in
                Text(verbatim: entry.prompt.formatted()).monospacedDigit()
                    .help("\((entry.cached ?? 0).formatted()) read from the cache")
            }
            .width(70)
            TableColumn("From the cache") { entry in
                Text(verbatim: entry.cached.flatMap { entry.prompt > 0 ? (Double($0) / Double(entry.prompt)).formatted(.percent.precision(.fractionLength(0))) : nil } ?? "–").monospacedDigit()
            }
            .width(96)
            TableColumn("Reading") { SpeedCell(speed: $0.readingSpeed ?? $0.readSpeed, kind: .reading) }.width(70)
            TableColumn("Written") { Text(verbatim: $0.written.formatted()).monospacedDigit() }.width(60)
            TableColumn("First word") { Text(verbatim: $0.wait.map { $0.formatted(.number.precision(.fractionLength(1))) + " s" } ?? "–").monospacedDigit() }.width(80)
            TableColumn("Writing") { SpeedCell(speed: $0.writingSpeed, kind: .writing) }.width(70)
        }
    }
}

/// In tokens per second.
private struct SpeedCell: View {
    let speed: Double?
    let kind: Pacing

    var body: some View {
        if let speed {
            HStack(spacing: 5) {
                Image(systemName: kind.symbol).font(.caption2).foregroundStyle(kind.color)
                Text(verbatim: whole(speed)).monospacedDigit()
            }
            .help("\(whole(speed)) tokens/s").accessibilityElement(children: .combine)
        } else { Text(verbatim: "–").foregroundStyle(.secondary) }
    }
}

private struct StepCell: View {
    let entry: RequestJournal.Entry

    var body: some View {
        switch entry.step {
        case .waiting: Label("Waiting", systemImage: "hourglass").foregroundStyle(.secondary)
        case .reading:
            // A block may take half a minute, and shows only once it is done.
            HStack {
                Label("Reads", systemImage: Pacing.reading.symbol).foregroundStyle(Pacing.reading.color)
                if entry.read <= entry.cached ?? 0 { ProgressView().controlSize(.mini) } else {
                    ProgressView(value: Double(min(entry.read, entry.prompt)), total: Double(max(entry.prompt, 1))).tint(Pacing.reading.color)
                }
            }
        case .writing:
            HStack {
                Label("Writes", systemImage: Pacing.writing.symbol).foregroundStyle(Pacing.writing.color)
                ProgressView().controlSize(.mini)
            }
        case .done: Label { Text("Done").foregroundStyle(.secondary) } icon: { Image(systemName: "checkmark.circle").foregroundStyle(.green) }
        case .cancelled: Label("Cancelled", systemImage: "xmark.circle").foregroundStyle(.secondary)
        case .failed(let reason): Label(reason, systemImage: "exclamationmark.triangle").foregroundStyle(.red).help(Text(verbatim: reason))
        }
    }
}
