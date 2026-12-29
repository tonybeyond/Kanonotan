import Foundation

/// The small model that proposes the next words, when the user chooses it: a repository of the Hub, or a folder.
public enum SpeedUpModel: Hashable, Sendable {
    case repository(String)
    case folder(URL)

    /// Nil for what is neither `owner/name` nor an absolute path.
    public init?(_ text: String) {
        if text.hasPrefix("/") {
            self = .folder(URL(filePath: text))
        } else if text.wholeMatch(of: /[A-Za-z0-9][\w.\-]*\/[A-Za-z0-9][\w.\-]*/) != nil, !text.contains("..") {
            self = .repository(text)
        } else {
            return nil
        }
    }

    /// Where its files are on this Mac; nil when they are not all there.
    public var files: URL? { files(in: HubCache()) }

    func files(in cache: HubCache) -> URL? {
        let folder: URL? = switch self {
        case .repository(let name): cache.snapshot(of: name)
        case .folder(let url): url
        }
        guard let folder, ["config.json", "model.safetensors"].allSatisfy({ FileManager.default.fileExists(atPath: folder.appending(path: $0).path) }) else { return nil }
        return folder
    }
}
