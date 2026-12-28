import KanonotanKit
import SwiftUI

/// The same question to two models, one after the other.
struct ComparisonView: View {
    @Environment(AppModel.self) private var app
    @AppStorage("port") private var port = 8000
    @AppStorage("comparesTools") private var testsTools = true
    @State private var first: AppModel.Startable?
    @State private var second: AppModel.Startable?
    @State private var confirming = false

    private var comparison: Comparison { app.comparison }
    private var question: String { app.question }
    private var models: [AppModel.Startable] { app.startable }
    private var chosen: [AppModel.Startable] { [first, second].compactMap { $0 }.filter(models.contains) }
    private var canRun: Bool {
        app.runtime != nil && chosen.count == 2 && first != second && !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        @Bindable var app = app
        Form {
            if app.runtime == nil { Section { SplashMissing() } }
            Section {
                if models.count < 2 {
                    Text("Download two models to compare them.").foregroundStyle(.secondary)
                } else {
                    picker("First model", $first)
                    picker("Second model", $second)
                    VStack(alignment: .leading) {
                        Text("Question")
                        TextField("Question", text: $app.question, prompt: Text("A task like those you give your agents"), axis: .vertical)
                            .labelsHidden().lineLimit(3...10).multilineTextAlignment(.leading)
                    }
                    Toggle(isOn: $testsTools) {
                        Text("Test the tools too")
                        Text("Asks \(ServerController.toolQuestions) questions that need a tool, such as reading a file. No tool is run.")
                    }
                    .disabled(comparison.isRunning)
                    HStack {
                        Spacer()
                        if comparison.isRunning {
                            Button("Cancel") { comparison.cancel() }
                        } else {
                            Button("Compare") { if app.server.isRunning { confirming = true } else { run() } }.disabled(!canRun)
                        }
                    }
                }
            } footer: {
                Text("Each model starts in turn with its own settings, answers without reasoning first unless you impose an effort on it, then stops. The answers are not kept once you quit.")
            }
            if !comparison.entries.isEmpty {
                Section("Answers") {
                    if comparison.question != question { Text(verbatim: comparison.question).foregroundStyle(.secondary).lineLimit(3) }
                    HStack(alignment: .top, spacing: 16) {
                        ForEach(comparison.entries) { EntryView(entry: $0).frame(maxWidth: .infinity, alignment: .topLeading) }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Compare")
        .confirmationDialog("Stop the running model?", isPresented: $confirming) {
            Button("Stop It and Compare") { run() }
        } message: {
            Text("The agents connected to it lose their connection.")
        }
        .onAppear(perform: fill)
        .onChange(of: models) { fill() }
    }

    private func picker(_ title: LocalizedStringKey, _ choice: Binding<AppModel.Startable?>) -> some View {
        Picker(title, selection: choice) {
            ForEach(models, id: \.self) { Text(verbatim: $0.title).tag(AppModel.Startable?.some($0)) }
        }
        .disabled(comparison.isRunning)
    }

    private func fill() {
        if first.map(models.contains) != true { first = models.first { $0 != second } }
        if second.map(models.contains) != true { second = models.first { $0 != first } }
    }

    private func run() {
        guard canRun else { return }
        app.compare(question.trimmingCharacters(in: .whitespacesAndNewlines), chosen, testsTools: testsTools, port: port)
    }
}

private struct EntryView: View {
    let entry: Comparison.Entry

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: entry.model).font(.headline).lineLimit(2).truncationMode(.middle)
            switch entry.step {
            case .waiting: Text("Waiting its turn").foregroundStyle(.secondary)
            case .starting: progress("Starting")
            case .answering: progress("Answering")
            case .testing(let done):
                ProgressView(value: Double(done), total: Double(ServerController.toolQuestions)) { Text("Testing the tools").foregroundStyle(.secondary) }
            case .stopped: Text("Stopped").foregroundStyle(.secondary)
            case .failed(let reason): Label(reason, systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled)
            case .done: EmptyView()
            }
            if let tools = entry.tools { self.tools(tools) }
            if let answer = entry.answer { self.answer(answer) }
        }
    }

    private func progress(_ title: LocalizedStringKey) -> some View {
        HStack { ProgressView().controlSize(.small); Text(title).foregroundStyle(.secondary) }
    }

    @ViewBuilder private func tools(_ score: ToolScore) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Tool calls").foregroundStyle(.secondary)
            ToolLabel(score: score)
            if score.withoutTool > 0 { Text("Answers without a tool: \(score.withoutTool)").foregroundStyle(.secondary) }
        }
        .font(.callout)
    }

    @ViewBuilder private func answer(_ answer: ModelAnswer) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if let wait = answer.wait { Text("First word after \(wait.formatted(.number.precision(.fractionLength(1)))) s") }
            if let speed = answer.writingSpeed { Text("\(answer.tokensWritten) tokens at \(speed.formatted(.number.precision(.fractionLength(0)))) tokens/s") }
        }
        .font(.callout).foregroundStyle(.secondary).monospacedDigit()
        if answer.isCut { Label("Cut at \(answer.tokensWritten) tokens", systemImage: "scissors").font(.callout).foregroundStyle(.orange) }
        if answer.text.isEmpty { Text("No answer").foregroundStyle(.secondary) } else {
            Text(verbatim: answer.text).textSelection(.enabled)
            CopyButton(title: "Copy", text: answer.text)
        }
    }
}
