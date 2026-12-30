import KanonotanKit
import SwiftUI

/// What was asked and answered in one request.
struct RequestTextView: View {
    /// Nil where nothing was kept.
    let text: RequestText?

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
        HStack(spacing: 10) {
            Text(verbatim: text.sender ?? "–").font(.headline)
            Text("Messages: \(text.messages.count)")
            Text("Tools: \(text.tools)")
        }
        .foregroundStyle(.secondary)
    }
}

private struct MessageBlock: View {
    let message: RequestText.Message
    let limit: Int

    private var title: Text {
        switch message.role {
        case "system", "developer": Text("Instructions")
        case "user": Text("Agent or you")
        case "assistant": Text("Model")
        case "tool": Text("Result of a tool")
        default: Text(verbatim: message.role)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                title.font(.callout.weight(.semibold)).foregroundStyle(message.role == "assistant" ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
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
