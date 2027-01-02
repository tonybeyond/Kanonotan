import KanonotanKit
import SwiftUI

/// What the model does at the moment, request by request.
struct RequestsView: View {
    static let window = "requests"

    @Environment(AppModel.self) private var app
    private var server: ServerController { app.server }
    @AppStorage("port") private var port = 8000
    @AppStorage(AppModel.textsKey) private var keepsTexts = false
    @State private var chosen: RequestRow.ID?
    /// The computer that is shown; nil for all.
    @State private var place: String?
    @AppStorage("showsResources") private var showsResources = true
    @State private var texts: [RequestText] = []
    @State private var visits: [RequestText] = []
    @State private var words = ""
    /// The texts where `words` are; nil without words.
    @State private var hits: Set<RequestText.ID>?
    private var isReading: Bool { server.recorder != nil && chosen?.computer == Fleet.Member.here }

    private var computers: [Computer] {
        let rows = app.computers
        return rows.enumerated().map { rank, row in
            var now = app.watch.all[row.id] ?? .init()
            if case .node(let node) = row { return Computer(id: row.id, name: node.name, rank: rank, now: now) }
            // Its own journal is fresher.
            let journal = server.requests
            (now.entries, now.paces, now.totals, now.model) = (journal.entries, journal.paces, journal.totals, server.isRunning ? server.model : nil)
            return Computer(id: row.id, name: String(localized: "This Mac"), rank: rank, now: now)
        } + app.watch.others.enumerated().map { rank, one in Computer(id: one.id, name: one.name, rank: rows.count + rank, now: app.watch.all[one.id] ?? .init()) }
    }

    var body: some View {
        let journal = server.requests, found = journal.texts(among: texts)
        let origins = journal.texts(among: visits).compactMapValues(\.origin).mapValues { app.network.names[$0] ?? $0 }
        let computers = computers, shown = computers.filter { place == nil || $0.id == place }, hasHere = shown.contains(where: \.isHere)
        let hits: Set<RequestText.ID>? = hasHere ? self.hits : nil
        let all: [RequestRow] = shown.flatMap { one in one.now.entries.map { RequestRow(computer: one.id, name: one.name, entry: $0) } }
        // Only the texts of this Mac are known.
        let rows: [RequestRow] = if let hits { all.filter { row in row.isHere && found[row.entry.id].map { hits.contains($0.id) } == true } } else { all }
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                PaceCard(kind: .reading, computers: shown)
                PaceCard(kind: .writing, computers: shown)
            }
            .padding(12)
            if showsResources { ResourceTiles(computers: computers, chosen: place) { place = $0 }.padding([.horizontal, .bottom], 12) }
            Divider()
            if server.recorder != nil, !texts.isEmpty, hasHere {
                field(hits?.count)
                Divider()
            }
            list(rows, shown, origins: hasHere ? origins : [:], isSearch: hits != nil)
            Divider()
            foot
        }
        .frame(minWidth: 760, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .inspector(isPresented: Binding { isReading } set: { if !$0 { chosen = nil } }) {
            RequestTextView(text: chosen.flatMap { found[$0.entry] }, origin: chosen.flatMap { origins[$0.entry] }, words: hits == nil ? "" : words).inspectorColumnWidth(min: 320, ideal: 400, max: 700)
        }
        // The window grows for the text, or its two sides would be cut.
        .frame(minWidth: isReading ? (origins.isEmpty ? 1170 : 1290) : 860, minHeight: showsResources ? 620 : 440)
        .task(id: [Followed(app.swarm.role)] + app.computers.map(Followed.init)) { await app.watch.follow(app.computers, of: app) }
        .onChange(of: computers.map(\.id)) { if let place, !$1.contains(place) { self.place = nil } }
        .onChange(of: place) { chosen = nil }
        .toolbar { tools(computers) }
        .task(id: server.recorder.map(ObjectIdentifier.init)) {
            // With each new model; once a second is enough to follow an answer.
            (texts, chosen, words, self.hits) = ([], nil, "", nil)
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
        .navigationSubtitle(computers.count == 1 && server.isRunning ? server.model ?? "" : "")
    }

    @ViewBuilder private func list(_ rows: [RequestRow], _ shown: [Computer], origins: [RequestJournal.Entry.ID: String], isSearch: Bool) -> some View {
        let isOne = shown.count == 1
        if isSearch, rows.isEmpty {
            ContentUnavailableView.search(text: words).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if rows.isEmpty {
            ContentUnavailableView {
                Label(server.state == .ready || !isOne || !(shown.first?.isHere ?? true) ? "No request yet" : "No model is running", systemImage: "text.line.first.and.arrowtriangle.forward")
            } description: {
                if let one = shown.first, isOne, !one.isHere, one.now.telling == .told {
                    Text("Only those that the primary Mac gives to this computer show here.")
                } else if let one = shown.first, isOne, !one.isHere, one.now.telling != .all {
                    Text("Only those that pass through the shared address of this Mac show for this computer.")
                } else { Text("The requests of your agents and apps show here as the model works on them.") }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            RequestTable(rows: isOne ? rows : rows.sorted { $0.entry.start < $1.entry.start }, origins: origins, showsComputer: !isOne, chosen: chosen) { chosen = $0 }.equatable()
        }
    }

    private func field(_ count: Int?) -> some View {
        HStack {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("Search the texts", text: $words).textFieldStyle(.plain)
            if let count {
                Text("Requests found: \(count)").foregroundStyle(.secondary).monospacedDigit()
                Button("Clear the Search", systemImage: "xmark.circle.fill") { words = "" }.labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
    }

    private var foot: some View {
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
            if let chosen, chosen.computer != Fleet.Member.here { Text("The text of this request stays on the computer that answers it.").foregroundStyle(.secondary) }
            Spacer()
            if server.model != nil { Button("Show Log") { NSWorkspace.shared.open(server.log) } }
        }
        .font(.callout)
        .padding(10)
    }

    @ToolbarContentBuilder private func tools(_ computers: [Computer]) -> some ToolbarContent {
        if computers.count > 1 {
            ToolbarItem(placement: .principal) {
                // Too many names side by side could not be read.
                if computers.count < 5 { picker(computers).pickerStyle(.segmented) } else { picker(computers).pickerStyle(.menu) }
            }
        }
        ToolbarItem { Toggle("Show the Resources", systemImage: "gauge.with.dots.needle.50percent", isOn: $showsResources).help("Show the Resources") }
    }

    private func picker(_ computers: [Computer]) -> some View {
        Picker("Computer", selection: $place) {
            Text("All").tag(String?.none)
            ForEach(computers) { Text(verbatim: $0.name).tag(String?.some($0.id)) }
        }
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

/// A request, and the computer that answers it.
struct RequestRow: Identifiable, Equatable {
    struct ID: Hashable { let computer: String; let entry: RequestJournal.Entry.ID }

    let computer: String
    let name: String
    let entry: RequestJournal.Entry

    var id: ID { ID(computer: computer, entry: entry.id) }
    var isHere: Bool { computer == Fleet.Member.here }
}

/// What makes a computer another one to ask: not its order nor its name.
private struct Followed: Hashable {
    let id: String
    let isPaired: Bool

    /// The PCs of the primary Mac come and go with it.
    init(_ role: SwarmControl.Role) { if case .secondary(let primary) = role { (id, isPaired) = ("primary " + primary.uuidString, true) } else { (id, isPaired) = ("none", false) } }

    init(_ row: Machines.Row) {
        id = row.id
        isPaired = if case .node(let node) = row { node.isPaired == true } else { false }
    }
}

/// Computed again only when a request changes.
private struct RequestTable: View, Equatable {
    /// The oldest first.
    let rows: [RequestRow]
    /// The computer, for those that came from another one.
    let origins: [RequestJournal.Entry.ID: String]
    let showsComputer: Bool
    let chosen: RequestRow.ID?
    let choose: (RequestRow.ID?) -> Void

    static func == (a: RequestTable, b: RequestTable) -> Bool { a.rows == b.rows && a.showsComputer == b.showsComputer && a.origins == b.origins && a.chosen == b.chosen }

    var body: some View {
        Table(rows.reversed(), selection: Binding { chosen } set: { choose($0) }) {
            TableColumn("Time") { Text($0.entry.start, format: .dateTime.hour(.defaultDigits(amPM: .omitted)).minute().second()).monospacedDigit() }.width(70)
            if showsComputer {
                TableColumn("Computer") { Text(verbatim: $0.name).help(Text(verbatim: $0.name)) }.width(min: 80, ideal: 110)
            }
            if !origins.isEmpty {
                TableColumn("From") { row in
                    if !row.isHere { Text(verbatim: "–").foregroundStyle(.secondary) } else if let origin = origins[row.entry.id] { Text(verbatim: origin).help(Text(verbatim: origin)) } else { Text("This Mac").foregroundStyle(.secondary) }
                }
                .width(min: 100, ideal: 110)
            }
            TableColumn("State") { StepCell(entry: $0.entry) }.width(min: 130, ideal: 170)
            TableColumn("Prompt") { row in
                let entry = row.entry
                // A PC tells it with the end of its answer, or never.
                Text(verbatim: entry.prompt > 0 ? entry.prompt.formatted() : "–").monospacedDigit()
                    .help("\((entry.cached ?? 0).formatted()) read from the cache")
            }
            .width(70)
            TableColumn("From the cache") { row in
                let entry = row.entry
                Text(verbatim: entry.cached.flatMap { entry.prompt > 0 ? (Double($0) / Double(entry.prompt)).formatted(.percent.precision(.fractionLength(0))) : nil } ?? "–").monospacedDigit()
            }
            .width(96)
            TableColumn("Reading") { SpeedCell(speed: $0.entry.readingSpeed ?? $0.entry.readSpeed, kind: .reading) }.width(70)
            TableColumn("Written") { Text(verbatim: $0.entry.written.formatted()).monospacedDigit() }.width(60)
            TableColumn("First word") { Text(verbatim: $0.entry.wait.map { $0.formatted(.number.precision(.fractionLength(1))) + " s" } ?? "–").monospacedDigit() }.width(80)
            TableColumn("Writing") { SpeedCell(speed: $0.entry.writingSpeed, kind: .writing) }.width(70)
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
        case .failed(let reason) where reason.isEmpty: Label("Failed", systemImage: "exclamationmark.triangle").foregroundStyle(.red)
        case .failed(let reason): Label(reason, systemImage: "exclamationmark.triangle").foregroundStyle(.red).help(Text(verbatim: reason))
        }
    }
}
