import AppKit
import KanonotanKit
import SwiftUI

/// The results of the tests and comparisons, to read again.
struct HistoryView: View {
    @Environment(AppModel.self) private var app
    @State private var selection: Set<Measure.ID> = []
    @State private var clearing = false

    private var measures: [Measure] { app.history.measures }
    private var chosen: [Measure] { selection.isEmpty ? measures : measures.filter { selection.contains($0.id) } }

    var body: some View {
        Group {
            if measures.isEmpty {
                ContentUnavailableView("No results yet", systemImage: "clock.arrow.circlepath", description: Text("Speed tests, tool tests and comparisons are kept here, on this Mac only."))
            } else {
                VStack(spacing: 0) {
                    table
                    if selection.count == 1, let one = chosen.first, one.question != nil || one.tools?.missed != nil {
                        Divider()
                        ScrollView {
                            VStack(alignment: .leading, spacing: 8) {
                                if let question = one.question {
                                    Text(verbatim: question).foregroundStyle(.secondary)
                                    if let answer = one.answer, !answer.isEmpty { Text(verbatim: answer) } else { Text("No answer").foregroundStyle(.secondary) }
                                }
                                if let missed = one.tools?.missed {
                                    Text("Missed questions").font(.headline)
                                    ForEach(Array(missed.enumerated()), id: \.offset) { Text(verbatim: $0.element) }
                                }
                            }
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding()
                        }
                        .frame(height: 240)
                    }
                }
            }
        }
        .navigationTitle("History")
        .toolbar {
            Button("Copy as a Table", systemImage: "doc.on.doc") { copy() }.disabled(measures.isEmpty).help("Copies the selected results, or all of them.")
            Button("Delete…", systemImage: "trash") { clearing = true }.disabled(measures.isEmpty)
                .confirmationDialog(selection.isEmpty ? "Delete all results?" : "Delete the selected results?", isPresented: $clearing) {
                    Button("Delete", role: .destructive) { app.history.remove(Set(chosen.map(\.id))); selection = [] }
                } message: { Text("They cannot be brought back.") }
        }
        .safeAreaInset(edge: .bottom) {
            if let problem = app.history.problem { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.red).padding(8) }
        }
    }

    private var table: some View {
        Table(measures, selection: $selection) {
            TableColumn("Date") { Text($0.date, format: .dateTime.day().month().hour().minute()) }.width(min: 90, ideal: 110)
            TableColumn("Test") { Text(verbatim: $0.title) }.width(min: 80, ideal: 95)
            TableColumn("Model") { measure in
                VStack(alignment: .leading) {
                    Text(verbatim: measure.model).lineLimit(1).truncationMode(.middle).help(Text(verbatim: measure.model))
                    if let profile = measure.profile { Text(verbatim: profile).font(.caption).foregroundStyle(.secondary) }
                }
            }
            .width(min: 140, ideal: 240)
            TableColumn("Reading") { Text(verbatim: $0.readingText).monospacedDigit() }.width(60)
            TableColumn("Writing") { Text(verbatim: $0.writingText).monospacedDigit() }.width(60)
            TableColumn("First word") { Text(verbatim: $0.waitText).monospacedDigit() }.width(80)
            TableColumn("Tools") { Text(verbatim: $0.toolsText).monospacedDigit() }.width(min: 60, ideal: 90)
        }
    }

    /// In Markdown, which notes, GitHub and agents read.
    private func copy() {
        let heads = [String(localized: "Date"), String(localized: "Test"), String(localized: "Model"), String(localized: "Profile"), String(localized: "Reading (tokens/s)"),
                     String(localized: "Writing (tokens/s)"), String(localized: "First word"), String(localized: "Tools")]
        let rows = chosen.map { [$0.date.formatted(date: .numeric, time: .shortened), $0.title, $0.model, $0.profile ?? "–", $0.readingText, $0.writingText, $0.waitText, $0.toolsText] }
        let lines = [heads, heads.map { _ in "---" }] + rows
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.map { "| " + $0.map { $0.replacing("|", with: "\\|") }.joined(separator: " | ") + " |" }.joined(separator: "\n"), forType: .string)
    }
}

private extension Measure {
    var title: String {
        switch kind {
        case .speed: String(localized: "Speed")
        case .tools: String(localized: "Tools")
        case .comparison: String(localized: "Comparison")
        }
    }

    private static func whole(_ value: Double?) -> String { value?.formatted(.number.precision(.fractionLength(0))) ?? "–" }
    var readingText: String { Self.whole(reading) }
    var writingText: String { Self.whole(writing) }
    var waitText: String { wait.map { $0.formatted(.number.precision(.fractionLength(1))) + " s" } ?? "–" }
    var toolsText: String { tools.map { $0.isCustom == true ? String(localized: "\("\($0.right)/\($0.total)") (yours)") : "\($0.right)/\($0.total)" } ?? "–" }
}
