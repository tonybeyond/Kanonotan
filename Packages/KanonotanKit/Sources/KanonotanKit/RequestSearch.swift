import Foundation

extension RequestText {
    /// Everything that was said, in order, each with its role. The model's tools have the role `call`.
    private var parts: [Message] {
        messages + [Message(role: "thinking", text: thinking), Message(role: "assistant", text: answer)].filter { !$0.text.isEmpty }
            + calls.map { Message(role: "call", text: $0.role + "\n" + $0.text) }
    }

    /// Whatever the case and the accents.
    public func contains(_ words: String) -> Bool { parts.contains { $0.text.localizedStandardContains(words) } }

    /// The places where the words are, the latest first, with a little of what is around.
    public func excerpts(of words: String, limit: Int = 5, around: Int = 60) -> [Message] {
        guard !words.isEmpty else { return [] }
        var found: [Message] = []
        for part in parts.reversed() {
            var rest = part.text[...]
            while found.count < limit, let place = rest.localizedStandardRange(of: words) {
                let start = part.text.index(place.lowerBound, offsetBy: -around, limitedBy: part.text.startIndex) ?? part.text.startIndex
                let end = part.text.index(place.upperBound, offsetBy: around, limitedBy: part.text.endIndex) ?? part.text.endIndex
                let line = part.text[start..<end].split(whereSeparator: \.isWhitespace).joined(separator: " ")
                found.append(Message(role: part.role, text: (start > part.text.startIndex ? "…" : "") + line + (end < part.text.endIndex ? "…" : "")))
                rest = part.text[end...]
            }
            if found.count == limit { break }
        }
        return found
    }

    /// The whole conversation as Markdown. `title` names a role.
    public func markdown(heading: String, title: (String) -> String) -> String {
        var all = ["# " + heading]
        if let failure { all.append("> " + failure) }
        for part in parts {
            // A call and the result of a tool are code more often than not, and may hold fences of their own.
            let isCode = ["call", "tool"].contains(part.role)
            let fence = String(repeating: "`", count: max(3, (part.text.matches(of: /`+/).map(\.output.count).max() ?? 0) + 1))
            all.append("## " + title(part.role))
            all.append(isCode ? "\(fence)\n\(part.text)\n\(fence)" : part.text)
        }
        return all.joined(separator: "\n\n") + "\n"
    }
}
