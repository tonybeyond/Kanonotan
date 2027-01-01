import KanonotanKit
import SwiftUI

/// What the model does at the moment, request by request.
struct RequestsView: View {
    static let window = "requests"

    @Environment(AppModel.self) private var app
    private var server: ServerController { app.server }
    @AppStorage("port") private var port = 8000
    @AppStorage(AppModel.textsKey) private var keepsTexts = false
    @State private var chosen: RequestJournal.Entry.ID?
    @State private var texts: [RequestText] = []
    @State private var visits: [RequestText] = []
    @State private var words = ""
    /// The texts where `words` are; nil without words.
    @State private var hits: Set<RequestText.ID>?
    private var isReading: Bool { server.recorder != nil && chosen != nil }

    var body: some View {
        let journal = server.requests, found = journal.texts(among: texts)
        let origins = journal.texts(among: visits).compactMapValues(\.origin).mapValues { app.network.names[$0] ?? $0 }
        let entries = hits.map { hits in journal.entries.filter { found[$0.id].map { hits.contains($0.id) } ?? false } } ?? journal.entries
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                PaceCard(kind: .reading, paces: journal.paces, totals: journal.totals, isBusy: journal.running.contains { $0.step == .reading })
                PaceCard(kind: .writing, paces: journal.paces, totals: journal.totals, isBusy: journal.running.contains { $0.step == .writing })
            }
            .padding(12)
            Divider()
            if server.recorder != nil, !texts.isEmpty {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField("Search the texts", text: $words).textFieldStyle(.plain)
                    if let hits {
                        Text("Requests found: \(hits.count)").foregroundStyle(.secondary).monospacedDigit()
                        Button("Clear the Search", systemImage: "xmark.circle.fill") { words = "" }.labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 7)
                Divider()
            }
            if hits != nil, entries.isEmpty {
                ContentUnavailableView.search(text: words).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if journal.entries.isEmpty {
                ContentUnavailableView {
                    Label(server.state == .ready ? "No request yet" : "No model is running", systemImage: "text.line.first.and.arrowtriangle.forward")
                } description: {
                    Text("The requests of your agents and apps show here as the model works on them.")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                RequestTable(entries: entries, origins: origins, chosen: chosen) { chosen = $0 }.equatable()
            }
            Divider()
            HStack {
                Toggle("Keep the text of requests", isOn: $keepsTexts).toggleStyle(.checkbox)
                    .help("In memory only, for the last 50. The requests then pass through Kanonotan on their way to Splash.")
                if server.isRunning, (server.recorder != nil) != keepsTexts {
                    Text("From the next start.").foregroundStyle(.secondary)
                    Button("Restart the Model") { app.restart(port: port) }.disabled(app.isChanging || app.comparison.isRunning)
                } else if server.recorder != nil {
                    Text(texts.isEmpty ? "Nothing yet" : "Choose a request to read it.").foregroundStyle(.secondary)
                    if !texts.isEmpty { Button("Forget the Texts") { server.recorder?.clear(); texts = server.recorder?.texts ?? [] } }
                }
                Spacer()
                if server.model != nil { Button("Show Log") { NSWorkspace.shared.open(server.log) } }
            }
            .font(.callout)
            .padding(10)
        }
        .frame(minWidth: 760, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .inspector(isPresented: Binding { isReading } set: { if !$0 { chosen = nil } }) {
            RequestTextView(text: chosen.flatMap { found[$0] }, origin: chosen.flatMap { origins[$0] }, words: hits == nil ? "" : words).inspectorColumnWidth(min: 320, ideal: 400, max: 700)
        }
        // The window grows for the text, or its two sides would be cut.
        .frame(minWidth: isReading ? (origins.isEmpty ? 1170 : 1290) : 860, minHeight: 440)
        .task(id: server.recorder.map(ObjectIdentifier.init)) {
            // With each new model; once a second is enough to follow an answer.
            (texts, chosen, words, hits) = ([], nil, "", nil)
            guard let recorder = server.recorder else { return }
            while !Task.isCancelled {
                let new = recorder.texts
                if new != texts { texts = new }
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .task(id: app.network.isOpen) {
            while !Task.isCancelled {
                let new = app.network.visitors.texts
                if new != visits { visits = new }
                for origin in Set(new.compactMap(\.origin)) { app.network.name(origin) }
                guard app.network.isOpen else { return }
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .task(id: words) { await search() }
        .navigationTitle("Requests")
        .navigationSubtitle(server.isRunning ? server.model ?? "" : "")
    }
}

extension RequestsView {
    /// Away from the window: long conversations take a moment. Goes on while answers are written.
    private func search() async {
        let words = words.trimmingCharacters(in: .whitespaces)
        guard !words.isEmpty else { hits = nil; return }
        // While the user types.
        try? await Task.sleep(for: .milliseconds(200))
        var known: [RequestText.ID: Bool] = [:]
        while !Task.isCancelled {
            let all = texts, sure = known
            let new = await Task.detached { all.filter { sure[$0.id] == nil }.map { ($0.id, $0.isOver, $0.contains(words)) } }.value
            guard !Task.isCancelled else { return }
            for (id, isOver, isHit) in new where isOver { known[id] = isHit }
            let found = Set(new.filter(\.2).map(\.0) + all.map(\.id).filter { sure[$0] == true })
            if found != hits { hits = found }
            try? await Task.sleep(for: .seconds(1))
        }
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

    /// One a second: more would leave no room between the bars, nor show.
    private var points: [PacePoint] {
        // Nothing to draw, so nothing to draw again each second.
        guard paces.contains(where: { kind.speed($0) > 0 }) else { return [] }
        var kept: [PacePoint] = []
        for pace in paces {
            let point = PacePoint(second: Int(pace.date.timeIntervalSince1970), speed: kind.speed(pace))
            // The latest of a second counts, as in the large figure; and the clock may be set back.
            if let last = kept.last, last.second >= point.second { kept[kept.count - 1] = PacePoint(second: last.second, speed: point.speed); continue }
            // Measures fall a little more than a second apart: each stands for the time since the one before.
            if let last = kept.last, point.second - last.second == 2 { kept.append(PacePoint(second: last.second + 1, speed: point.speed)) }
            kept.append(point)
        }
        return kept
    }

    var body: some View {
        let speeds = paces.map(kind.speed), now = speeds.last ?? 0, active = speeds.filter { $0 > 0 }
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
                    Text(verbatim: isBusy && now == 0 ? "–" : whole(now))
                        .font(.system(size: 32, weight: .semibold, design: .rounded)).monospacedDigit()
                    Text("tokens/s").font(.callout).foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            PaceChart(kind: kind, points: points).equatable()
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
                Text(verbatim: total.formatted()).font(.system(.title3, design: .rounded).weight(.semibold)).monospacedDigit()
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

private struct PacePoint: Equatable {
    /// Whole seconds.
    let second: Int
    let speed: Double
}

/// Reading goes by blocks, so it shows as bars; writing flows, so it shows as a curve. Reading is many times faster: each has its own scale.
/// Drawn by hand, once a second at most: Swift Charts takes much more of the processor for two such simple shapes.
private struct PaceChart: View, Equatable {
    let kind: Pacing
    let points: [PacePoint]

    static func == (a: PaceChart, b: PaceChart) -> Bool { a.kind == b.kind && a.points == b.points }

    private static let margin = 34.0

    var body: some View {
        Canvas { context, size in draw(in: context, CGSize(width: size.width - Self.margin, height: size.height)) }
            .frame(height: 96)
            .overlay { Pointer(kind: kind, points: points).padding(.trailing, Self.margin) }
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
        let places = points.map { CGPoint(x: size.width * Double(60 - (end - $0.second)) / 60, y: height($0.speed)) }
        let fade = GraphicsContext.Shading.linearGradient(Gradient(colors: [kind.color, kind.color.opacity(kind == .reading ? 0.55 : 0)]), startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height))
        if kind == .reading {
            let width = Self.bar(in: size.width)
            var bars = Path()
            for (place, point) in zip(places, points) where point.speed > 0 {
                bars.addRoundedRect(in: CGRect(x: place.x - width, y: place.y, width: width, height: size.height - 1 - place.y), cornerSize: CGSize(width: 1.5, height: 1.5))
            }
            context.fill(bars, with: fade)
        } else if let first = places.first, let last = places.last {
            var line = Path()
            line.move(to: first)
            for (a, b) in zip(places, places.dropFirst()) {
                let middle = (a.x + b.x) / 2
                line.addCurve(to: b, control1: CGPoint(x: middle, y: a.y), control2: CGPoint(x: middle, y: b.y))
            }
            var area = line
            area.addLine(to: CGPoint(x: last.x, y: size.height - 1))
            area.addLine(to: CGPoint(x: first.x, y: size.height - 1))
            area.closeSubpath()
            var under = context
            under.opacity = 0.45
            under.fill(area, with: fade)
            context.stroke(line, with: .color(kind.color), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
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
                Text("\(whole(point.speed)) tokens/s").font(.caption.weight(.medium)).monospacedDigit().fixedSize()
                    .padding(.horizontal, 6).padding(.vertical, 3).background(.regularMaterial, in: .rect(cornerRadius: 6))
                    .position(x: min(max(x, 45), width - 45), y: 10)
                    .allowsHitTesting(false)
            }
        }
    }

    /// The middle of its bar, or its place on the curve.
    private func x(_ point: PacePoint, _ width: Double) -> Double {
        width * Double(60 - ((points.last?.second ?? 0) - point.second)) / 60 - (kind == .reading ? PaceChart.bar(in: width) / 2 : 0)
    }
}

/// Computed again only when a request changes.
private struct RequestTable: View, Equatable {
    /// The oldest first.
    let entries: [RequestJournal.Entry]
    /// The computer, for those that came from another one.
    let origins: [RequestJournal.Entry.ID: String]
    let chosen: RequestJournal.Entry.ID?
    let choose: (RequestJournal.Entry.ID?) -> Void

    static func == (a: RequestTable, b: RequestTable) -> Bool { a.entries == b.entries && a.origins == b.origins && a.chosen == b.chosen }

    var body: some View {
        Table(entries.reversed(), selection: Binding { chosen } set: { choose($0) }) {
            TableColumn("Time") { Text($0.start, format: .dateTime.hour().minute().second()).monospacedDigit() }.width(70)
            if !origins.isEmpty {
                TableColumn("From") { entry in
                    if let origin = origins[entry.id] { Text(verbatim: origin).help(Text(verbatim: origin)) } else { Text("This Mac").foregroundStyle(.secondary) }
                }
                .width(min: 100, ideal: 110)
            }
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
                if entry.read > entry.cached ?? 0 {
                    ProgressView(value: Double(min(entry.read, entry.prompt)), total: Double(max(entry.prompt, 1))).tint(Pacing.reading.color)
                }
            }
        case .writing:
            Label("Writes", systemImage: Pacing.writing.symbol).foregroundStyle(Pacing.writing.color)
        case .done: Label { Text("Done").foregroundStyle(.secondary) } icon: { Image(systemName: "checkmark.circle").foregroundStyle(.green) }
        case .cancelled: Label("Cancelled", systemImage: "xmark.circle").foregroundStyle(.secondary)
        case .failed(let reason): Label(reason, systemImage: "exclamationmark.triangle").foregroundStyle(.red).help(Text(verbatim: reason))
        }
    }
}
