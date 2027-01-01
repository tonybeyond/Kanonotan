import KanonotanKit
import SwiftUI
import UniformTypeIdentifiers

/// What was asked and answered in one request.
struct RequestTextView: View {
    /// Nil where nothing was kept.
    let text: RequestText?
    /// Another computer.
    let origin: String?
    /// Those searched for, or none.
    let words: String
    @State private var problem: String?

    /// The new part: what follows the last words of the model.
    private var newStart: Int {
        guard let messages = text?.messages else { return 0 }
        return (messages.lastIndex { $0.role == "assistant" }.map { $0 + 1 } ?? messages.firstIndex { $0.role != "system" } ?? 0)
    }

    var body: some View {
        if let text {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    header(text)
                    if let failure = text.failure { Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled) }
                    if let problem { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                    Excerpts(text: text, words: words).id(words)
                    let start = min(newStart, text.messages.count)
                    if start > 0 {
                        DisclosureGroup("Earlier messages: \(start)") {
                            LazyVStack(alignment: .leading, spacing: 10) {
                                ForEach(0..<start, id: \.self) { MessageBlock(message: text.messages[$0], limit: 600) }
                            }
                            .padding(.top, 8)
                        }
                    }
                    ForEach(start..<text.messages.count, id: \.self) { MessageBlock(message: text.messages[$0], limit: 4000) }
                    Divider()
                    if !text.thinking.isEmpty {
                        DisclosureGroup("Thinking") { LongText(text: text.thinking, limit: 4000).foregroundStyle(.secondary).padding(.top, 6) }
                    }
                    if !text.answer.isEmpty { MessageBlock(message: .init(role: "assistant", text: text.answer), limit: 8000) }
                    ForEach(text.calls.indices, id: \.self) { index in
                        VStack(alignment: .leading, spacing: 4) {
                            Label { Text(verbatim: text.calls[index].role) } icon: { Image(systemName: "wrench.and.screwdriver") }.font(.callout.weight(.semibold))
                            LongText(text: text.calls[index].text, limit: 2000).font(.callout.monospaced())
                        }
                    }
                    if !text.isOver { ProgressView().controlSize(.small) }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(text.id)
        } else {
            ContentUnavailableView {
                Label("No text", systemImage: "text.page.slash")
            } description: {
                Text("This request came before the texts were kept, or from Kanonotan's own tests.")
            }
        }
    }

    private func header(_ text: RequestText) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(verbatim: text.sender ?? "–").font(.headline).lineLimit(1)
                Spacer()
                Button("Export…") { export(text) }.controlSize(.small).help("Saves the whole conversation as a Markdown file.")
            }
            HStack(spacing: 10) {
                Text("Messages: \(text.messages.count)")
                Text("Tools: \(text.tools)")
                if let origin { Text("From \(origin)").truncationMode(.middle) }
            }
            .lineLimit(1)
        }
        .foregroundStyle(.secondary)
    }

    private func export(_ text: RequestText) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = "\(text.sender ?? "Kanonotan") \(text.date.formatted(.verbatim("\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)).\(minute: .twoDigits)", timeZone: .current, calendar: .current))).md"
        panel.begin { answer in
            guard answer == .OK, let file = panel.url else { return }
            let heading = [text.sender, origin, text.date.formatted(date: .long, time: .shortened)].compactMap(\.self).joined(separator: " · ")
            do {
                try Data(text.markdown(heading: heading) { MessageBlock.title($0) }.utf8).write(to: file, options: .atomic)
                problem = nil
            } catch { problem = error.localizedDescription }
        }
    }
}

/// Where the words are: they may be deep in a part that is folded.
private struct Excerpts: View {
    let text: RequestText
    let words: String
    @State private var found: [RequestText.Message] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(found.indices, id: \.self) { index in
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: MessageBlock.title(found[index].role)).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Text(marked(found[index].text)).textSelection(.enabled)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(found.isEmpty ? 0 : 10)
        .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 8))
        .task(id: text.isOver) {
            let (text, words) = (text, words.trimmingCharacters(in: .whitespaces))
            found = await Task.detached { text.excerpts(of: words) }.value
        }
    }

    private func marked(_ line: String) -> AttributedString {
        var all = AttributedString(line)
        if let place = line.localizedStandardRange(of: words.trimmingCharacters(in: .whitespaces)), let range = Range(place, in: all) {
            all[range].backgroundColor = .yellow.opacity(0.45)
        }
        return all
    }
}

private struct MessageBlock: View {
    let message: RequestText.Message
    let limit: Int

    static func title(_ role: String) -> String {
        switch role {
        case "system", "developer": String(localized: "Instructions")
        case "user": String(localized: "Agent or you")
        case "assistant": String(localized: "Model")
        case "tool": String(localized: "Result of a tool")
        case "thinking": String(localized: "Thinking")
        case "call": String(localized: "Call of a tool")
        default: role
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(verbatim: Self.title(message.role)).font(.callout.weight(.semibold)).foregroundStyle(message.role == "assistant" ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                Spacer()
                CopyButton(title: "Copy", text: message.text).controlSize(.small)
            }
            LongText(text: message.text, limit: limit)
        }
    }
}

/// Only its beginning, until asked: an agent's instructions run over many pages.
private struct LongText: View {
    let text: String
    let limit: Int
    @State private var isWhole = false
    /// More would hold up the window; Copy gives all of it.
    private static let most = 60_000

    var body: some View {
        let shown = text.prefix(isWhole ? Self.most : limit)
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: shown.endIndex < text.endIndex ? shown + "…" : text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            if shown.endIndex < text.endIndex, !isWhole { Button("Show More") { isWhole = true }.buttonStyle(.link) }
        }
    }
}
