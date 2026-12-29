import KanonotanKit
import SwiftUI

/// Opens the questions of the tool test.
struct EditToolsButton: View {
    @Environment(AppModel.self) private var app
    @State private var editing = false

    var body: some View {
        Button("Edit Questions…") { editing = true }
            .disabled(app.server.testing != nil || app.comparison.isRunning)
            .sheet(isPresented: $editing) { ToolQuestionsEditor(questions: app.server.toolQuestions) }
    }
}

private struct ToolQuestionsEditor: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State var questions: [ToolQuestion]
    @State private var selection: ToolQuestion.ID?
    @State private var problem: String?

    private var place: Int? { questions.firstIndex { $0.id == selection } }
    private var isStandard: Bool { ToolQuestion.same(questions.map(\.trimmed), ToolQuestion.standard) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    List(selection: $selection) {
                        ForEach(questions) { question in
                            HStack {
                                Text(verbatim: question.text.isEmpty ? "…" : question.text).lineLimit(2).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                                if !question.isUsable {
                                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).accessibilityLabel("Incomplete")
                                }
                            }
                        }
                        .onMove { questions.move(fromOffsets: $0, toOffset: $1) }
                    }
                    Divider()
                    HStack {
                        Button("Add a Question", systemImage: "plus") { add() }
                        Button("Remove This Question", systemImage: "minus") { remove() }.disabled(place == nil)
                        Spacer()
                        Text("\(questions.count) questions").font(.callout).foregroundStyle(.secondary)
                    }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).padding(8)
                }
                .frame(width: 290)
                Divider()
                if let place { QuestionForm(question: $questions[place]).id(questions[place].id) } else {
                    ContentUnavailableView("Choose a question", systemImage: "wrench.and.screwdriver", description: Text("Each one asks the model for something it can only know, or do, with a tool."))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            Divider()
            HStack {
                Button("Restore the Original Questions") { (questions, selection) = (ToolQuestion.standard, nil) }.disabled(isStandard)
                if let problem { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.red) } else if !isStandard {
                    Text("A score with your questions is not to be compared with the others.").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save() }.keyboardShortcut(.defaultAction).disabled(questions.isEmpty || !questions.allSatisfy(\.isUsable))
            }
            .padding(12)
        }
        .multilineTextAlignment(.leading)
        .frame(width: 820, height: 520)
        .onAppear { selection = questions.first?.id }
    }

    private func add() {
        let new = ToolQuestion()
        questions.insert(new, at: place.map { $0 + 1 } ?? questions.count)
        selection = new.id
    }

    private func remove() {
        guard let place else { return }
        questions.remove(at: place)
        selection = questions.isEmpty ? nil : questions[min(place, questions.count - 1)].id
    }

    private func save() {
        do { try app.saveToolQuestions(questions.map(\.trimmed)); dismiss() } catch { problem = AppModel.words(error) }
    }
}

private struct QuestionForm: View {
    @Binding var question: ToolQuestion

    /// One a line.
    private var words: Binding<String> {
        Binding { question.words.joined(separator: "\n") } set: { question.words = $0.components(separatedBy: "\n") }
    }

    var body: some View {
        Form {
            Section("Question") {
                TextEditor(text: $question.text).font(.body).frame(height: 64).accessibilityLabel("Question")
            }
            Section {
                ForEach(ToolQuestion.allTools, id: \.self) { tool in
                    Toggle(isOn: Binding { question.tools.contains(tool) } set: { if $0 { question.tools.insert(tool) } else { question.tools.remove(tool) } }) {
                        Text(verbatim: tool).monospaced()
                        Self.note(tool)
                    }
                }
            } header: {
                Text("Tools that are right")
            } footer: {
                Text("The model is always offered the six. One call to a tool you ticked is enough.")
            }
            Section {
                TextEditor(text: words).font(.body.monospaced()).frame(height: 64).accessibilityLabel("What the call must contain")
            } header: {
                Text("What the call must contain")
            } footer: {
                Text("One a line, such as a file name. All must be there; capitals do not matter. Empty: any call to a right tool counts.")
            }
        }
        .formStyle(.grouped)
    }

    private static func note(_ tool: String) -> Text {
        switch tool {
        case "read_file": Text("Reads a file")
        case "write_file": Text("Creates or replaces a file")
        case "list_folder": Text("Lists a folder")
        case "search_text": Text("Searches the files for a text")
        case "run_command": Text("Runs a command, which can do all the rest")
        default: Text("Reads a web page")
        }
    }
}
