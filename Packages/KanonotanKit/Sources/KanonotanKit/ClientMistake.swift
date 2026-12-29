import Foundation

/// What an app that uses the server has wrong in its settings, as the server's log shows it.
public enum ClientMistake: Hashable, Sendable {
    /// It asked for a model by another name.
    case model
    /// It asked at an address without `/v1`, or with one too many.
    case address(String)

    /// A line such as `2026-12-29 12:58:11 Error · model_not_found · POST /v1/chat/completions`.
    init?(line: some StringProtocol) {
        let parts = line.components(separatedBy: " · ")
        guard parts.count >= 3, parts[0].hasSuffix("Error"), let request = parts.last, request.hasPrefix("POST /") else { return nil }
        let code = parts[parts.count - 2], path = String(request.dropFirst(5))
        switch code {
        case "model_not_found": self = .model
        // The Messages API has one word for both, and only the model can be wrong at its own address.
        case "not_found_error" where path.hasPrefix("/v1/messages"): self = .model
        case "not_found", "not_found_error":
            guard ["/chat/completions", "/completions", "/responses", "/messages"].contains(where: path.hasSuffix) else { return nil }
            self = .address(path)
        default: return nil
        }
    }
}

/// The lines a growing file gained since the last look.
struct NewLines {
    let file: URL
    private var offset: UInt64 = 0

    init(of file: URL) { self.file = file }

    mutating func read() -> [Substring] {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return [] }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: offset)) != nil, let data = try? handle.readToEnd(),
              // The rest of an unfinished line comes with the next look.
              let end = data.lastIndex(of: UInt8(ascii: "\n")) else { return [] }
        let whole = data[...end]
        offset += UInt64(whole.count)
        return String(decoding: whole, as: UTF8.self).split(separator: "\n")
    }
}
