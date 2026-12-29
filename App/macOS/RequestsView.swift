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
            HStack(alignment: .top, spacing: 28) {
                counter("Writing", known(journal.paces.last?.writing, journal.running.contains { $0.step == .writing }), .accentColor)
                counter("Reading", known(journal.paces.last?.reading, journal.running.contains { $0.step == .reading }), .orange)
                PaceChart(paces: journal.paces)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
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

    /// Nil until the first block is done: Splash tells nothing before.
    private func known(_ speed: Double?, _ isBusy: Bool) -> Double? {
        let speed = speed ?? 0
        return isBusy && speed == 0 ? nil : speed
    }

    private func counter(_ title: LocalizedStringKey, _ speed: Double?, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Label { Text(title) } icon: { Circle().fill(color).frame(width: 8, height: 8) }.foregroundStyle(.secondary)
            Text(verbatim: speed.map { $0.formatted(.number.precision(.fractionLength(0))) } ?? "–")
                .font(.system(size: 38, weight: .semibold, design: .rounded)).monospacedDigit().contentTransition(.numericText())
            Text("tokens/s").font(.callout).foregroundStyle(.secondary)
        }
        .frame(minWidth: 96, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// Reading is many times faster than writing, so each has its own scale.
private struct PaceChart: View {
    let paces: [RequestJournal.Pace]

    var body: some View {
        let reading = max(paces.map(\.reading).max() ?? 0, 1), writing = max(paces.map(\.writing).max() ?? 0, 1)
        let end = paces.last?.date ?? .now
        Chart(paces) { pace in
            LineMark(x: .value("Time", pace.date), y: .value("Speed", pace.reading / reading), series: .value(Text(verbatim: "Kind"), "reading")).foregroundStyle(.orange)
            LineMark(x: .value("Time", pace.date), y: .value("Speed", pace.writing / writing), series: .value(Text(verbatim: "Kind"), "writing")).foregroundStyle(Color.accentColor)
        }
        .chartXScale(domain: end.addingTimeInterval(-60)...end)
        .chartYScale(domain: 0...1.05)
        .chartXAxis(.hidden).chartYAxis(.hidden)
        .frame(maxWidth: .infinity).frame(height: 84)
        .help("The last minute. Each line has its own scale.")
        .accessibilityHidden(true)
    }
}

private struct RequestTable: View {
    let entries: [RequestJournal.Entry]

    var body: some View {
        Table(entries) {
            TableColumn("Time") { Text($0.start, format: .dateTime.hour().minute().second()).monospacedDigit() }.width(70)
            TableColumn("State") { StepCell(entry: $0) }.width(min: 150, ideal: 200)
            TableColumn("Prompt") { entry in
                Text(verbatim: entry.prompt.formatted()).monospacedDigit()
                    .help("\((entry.cached ?? 0).formatted()) read from the cache")
            }
            .width(70)
            TableColumn("From the cache") { entry in
                Text(verbatim: entry.cached.flatMap { entry.prompt > 0 ? (Double($0) / Double(entry.prompt)).formatted(.percent.precision(.fractionLength(0))) : nil } ?? "–").monospacedDigit()
            }
            .width(90)
            TableColumn("Written") { Text(verbatim: $0.written.formatted()).monospacedDigit() }.width(60)
            TableColumn("First word") { Text(verbatim: $0.wait.map { $0.formatted(.number.precision(.fractionLength(1))) + " s" } ?? "–").monospacedDigit() }.width(80)
            TableColumn("Tokens/s") { entry in
                Text(verbatim: (entry.writingSpeed ?? entry.readingSpeed).map { $0.formatted(.number.precision(.fractionLength(0))) } ?? "–").monospacedDigit()
            }
            .width(70)
        }
    }
}

private struct StepCell: View {
    let entry: RequestJournal.Entry

    var body: some View {
        switch entry.step {
        case .waiting: Label("Waiting", systemImage: "hourglass").foregroundStyle(.secondary)
        case .reading:
            // A block may take half a minute, and shows only once it is done.
            if entry.read <= entry.cached ?? 0 { HStack { ProgressView().controlSize(.mini); Text("Reads the prompt") } } else {
                ProgressView(value: Double(min(entry.read, entry.prompt)), total: Double(max(entry.prompt, 1))) { Text("Reads the prompt") }.tint(.orange)
            }
        case .writing: HStack { ProgressView().controlSize(.mini); Text("Writes") }
        case .done: Label("Done", systemImage: "checkmark.circle").foregroundStyle(.green)
        case .cancelled: Label("Cancelled", systemImage: "xmark.circle").foregroundStyle(.secondary)
        case .failed(let reason): Label(reason, systemImage: "exclamationmark.triangle").foregroundStyle(.red).help(Text(verbatim: reason))
        }
    }
}
