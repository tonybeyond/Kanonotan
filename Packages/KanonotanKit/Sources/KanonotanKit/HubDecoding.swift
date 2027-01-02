import Foundation

public struct HubModel: Identifiable, Hashable, Sendable {
    public enum Gate: String, Sendable { case open, automatic, manual }
    public enum Format: String, Sendable { case gguf, mlx, other }

    public let id: String
    public let gate: Gate
    public let format: Format
    public let downloads: Int
    public let likes: Int
    public let lastModified: Date?
    public let architecture: String?
    public let contextLength: Int?
    public let baseModels: [String]

    public init(
        id: String,
        gate: Gate,
        format: Format,
        downloads: Int,
        likes: Int,
        lastModified: Date?,
        architecture: String?,
        contextLength: Int?,
        baseModels: [String]
    ) {
        self.id = id
        self.gate = gate
        self.format = format
        self.downloads = downloads
        self.likes = likes
        self.lastModified = lastModified
        self.architecture = architecture
        self.contextLength = contextLength
        self.baseModels = baseModels
    }

    public var owner: String {
        guard let slash = id.firstIndex(of: "/") else { return "" }
        return String(id[..<slash])
    }

    public var name: String {
        guard let slash = id.firstIndex(of: "/") else { return id }
        return String(id[id.index(after: slash)...])
    }
}

public struct HubFile: Hashable, Sendable {
    public let path: String
    public let size: Int64
    /// The SHA-256 of a large file, as the Hub states it.
    public let digest: String?

    public init(path: String, size: Int64, digest: String? = nil) {
        self.path = path
        self.size = size
        self.digest = digest
    }
}

public struct HubVariant: Identifiable, Hashable, Sendable {
    public let name: String
    public let files: [HubFile]
    /// What names it to Splash after `OWNER/REPO:`. Nil for the only file of a repository, which takes no name.
    public let selector: String?

    public init(name: String, files: [HubFile], selector: String?) {
        self.name = name
        self.files = files
        self.selector = selector
    }

    public var id: String { name }

    /// With MTP heads, which make it larger and which Splash does not use.
    public var hasMTP: Bool { name.lowercased().split(separator: "-").contains("mtp") }

    public var size: Int64 {
        files.reduce(into: Int64(0)) { total, file in
            total += file.size
        }
    }
}

public enum HubDecoding: Sendable {
    public static func models(_ data: Data) throws -> [HubModel] {
        let rows = try JSONDecoder().decode([LossyDecodable<ModelDTO>].self, from: data)
        return rows.compactMap { $0.value?.toModel() }
    }

    public static func model(_ data: Data) throws -> HubModel {
        let dto = try JSONDecoder().decode(ModelDTO.self, from: data)
        return dto.toModel()
    }

    public static func files(_ data: Data) throws -> [HubFile] {
        let entries = try JSONDecoder().decode([LossyDecodable<TreeEntryDTO>].self, from: data)
        return entries.compactMap { wrapper in
            guard let entry = wrapper.value,
                  let type = entry.type,
                  type.caseInsensitiveCompare("file") == .orderedSame,
                  let path = entry.path
            else {
                return nil
            }
            let size = entry.lfsSize ?? entry.size ?? 0
            return HubFile(path: path, size: size, digest: entry.digest)
        }
    }

    public static func variants(_ files: [HubFile]) -> [HubVariant] {
        let stems = files.compactMap { file in NameParser.stem(of: file.path).map { (file, $0) } }
        // As Splash does: a file with no usual ending is named by the words the names do not share.
        let words = Set(stems.map(\.1)).map { $0.split(separator: "-") }
        let shared = words.dropFirst().reduce(words.first ?? []) { common, next in
            Array(zip(common, next).prefix { $0 == $1 }.map(\.0))
        }.count
        // Two models of one quantization in one folder: its name alone would take them for one.
        let owners = Dictionary(Set(stems.map(\.1)).compactMap { stem in NameParser.quantizationName(in: stem).map { ($0, 1) } }, uniquingKeysWith: +)
        var groups: [String: [HubFile]] = [:], unnamed: Set<String> = []

        for (file, stem) in stems {
            var name = stem
            if let quantization = NameParser.quantizationName(in: stem), owners[quantization] == 1 {
                name = quantization
            } else {
                let own = stem.split(separator: "-").dropFirst(shared).joined(separator: "-")
                if own.isEmpty || words.count == 1 { unnamed.insert(stem) } else { name = own }
            }
            groups[name, default: []].append(file)
        }

        let variants = groups.map { entry -> HubVariant in
            let sortedFiles = entry.value.sorted { $0.path < $1.path }
            return HubVariant(name: entry.key, files: sortedFiles, selector: unnamed.contains(entry.key) ? nil : entry.key)
        }

        return variants.sorted { lhs, rhs in
            if lhs.size != rhs.size { return lhs.size < rhs.size }
            return lhs.name < rhs.name
        }
    }

    public static func weightBytes(_ files: [HubFile]) -> Int64 {
        files.reduce(into: Int64(0)) { total, file in
            if file.path.lowercased().hasSuffix(".safetensors") {
                total += file.size
            }
        }
    }
}

private struct LossyDecodable<T: Decodable & Sendable>: Decodable, Sendable {
    let value: T?

    init(from decoder: Decoder) throws {
        value = try? T(from: decoder)
    }
}

private enum DecodingSupport: Sendable {
    static func string<K: CodingKey>(
        _ container: KeyedDecodingContainer<K>,
        _ key: K
    ) -> String? {
        try? container.decode(String.self, forKey: key)
    }

    static func int<K: CodingKey>(
        _ container: KeyedDecodingContainer<K>,
        _ key: K
    ) -> Int? {
        try? container.decode(Int.self, forKey: key)
    }

    static func date(from string: String?) -> Date? {
        guard let string else { return nil }

        if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(string) {
            return date
        }
        return try? Date.ISO8601FormatStyle().parse(string)
    }

    static func gate<K: CodingKey>(
        _ container: KeyedDecodingContainer<K>,
        _ key: K
    ) -> HubModel.Gate {
        if let value = try? container.decode(Bool.self, forKey: key) {
            return value ? .manual : .open
        }

        if let raw = try? container.decode(String.self, forKey: key) {
            switch raw {
            case "auto":
                return .automatic
            case "manual":
                return .manual
            default:
                return .manual
            }
        }

        return .open
    }

    static func format(from tags: [String]) -> HubModel.Format {
        if tags.contains(where: { $0.caseInsensitiveCompare("gguf") == .orderedSame }) {
            return .gguf
        }
        if tags.contains(where: { $0.caseInsensitiveCompare("mlx") == .orderedSame }) {
            return .mlx
        }
        return .other
    }
}

private struct ModelDTO: Decodable, Sendable {
    let id: String
    let gate: HubModel.Gate
    let format: HubModel.Format
    let downloads: Int
    let likes: Int
    let lastModified: Date?
    let architecture: String?
    let contextLength: Int?
    let baseModels: [String]

    private enum CodingKeys: String, CodingKey, Sendable {
        case id
        case gated
        case tags
        case downloads
        case likes
        case lastModified
        case config
        case gguf
        case cardData
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        self.id = try container.decode(String.self, forKey: .id)
        self.gate = DecodingSupport.gate(container, .gated)

        let tags = (try? container.decode([String].self, forKey: .tags)) ?? []
        self.format = DecodingSupport.format(from: tags)

        self.downloads = DecodingSupport.int(container, .downloads) ?? 0
        self.likes = DecodingSupport.int(container, .likes) ?? 0

        let modified = DecodingSupport.string(container, .lastModified)
        self.lastModified = DecodingSupport.date(from: modified)

        let config = try? container.decode(ConfigDTO.self, forKey: .config)
        let gguf = try? container.decode(GgufDTO.self, forKey: .gguf)

        self.architecture = config?.modelType ?? gguf?.architecture
        self.contextLength = gguf?.contextLength

        let cardData = try? container.decode(CardDataDTO.self, forKey: .cardData)
        self.baseModels = cardData?.baseModels ?? []
    }

    func toModel() -> HubModel {
        HubModel(
            id: id,
            gate: gate,
            format: format,
            downloads: downloads,
            likes: likes,
            lastModified: lastModified,
            architecture: architecture,
            contextLength: contextLength,
            baseModels: baseModels
        )
    }
}

private struct ConfigDTO: Decodable, Sendable {
    let modelType: String?

    private enum CodingKeys: String, CodingKey, Sendable {
        case modelType = "model_type"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.modelType = DecodingSupport.string(container, .modelType)
    }
}

private struct GgufDTO: Decodable, Sendable {
    let architecture: String?
    let contextLength: Int?

    private enum CodingKeys: String, CodingKey, Sendable {
        case architecture
        case contextLength = "context_length"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.architecture = DecodingSupport.string(container, .architecture)
        self.contextLength = DecodingSupport.int(container, .contextLength)
    }
}

private struct CardDataDTO: Decodable, Sendable {
    let baseModels: [String]

    private enum CodingKeys: String, CodingKey, Sendable {
        case baseModel = "base_model"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        if let value = try? container.decode(String.self, forKey: .baseModel) {
            self.baseModels = [value]
        } else if let values = try? container.decode([String].self, forKey: .baseModel) {
            self.baseModels = values
        } else {
            self.baseModels = []
        }
    }
}

private struct TreeEntryDTO: Decodable, Sendable {
    let type: String?
    let path: String?
    let size: Int64?
    let lfsSize: Int64?
    let digest: String?

    private enum CodingKeys: String, CodingKey, Sendable {
        case type
        case path
        case size
        case lfs
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        self.type = try? container.decode(String.self, forKey: .type)
        self.path = try? container.decode(String.self, forKey: .path)
        self.size = try? container.decode(Int64.self, forKey: .size)

        let lfs = try? container.decode(LfsDTO.self, forKey: .lfs)
        self.lfsSize = lfs?.size
        self.digest = lfs?.oid
    }
}

private struct LfsDTO: Decodable, Sendable {
    let size: Int64?
    let oid: String?

    private enum CodingKeys: String, CodingKey, Sendable {
        case size
        case oid
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.size = try? container.decode(Int64.self, forKey: .size)
        self.oid = try? container.decode(String.self, forKey: .oid)
    }
}

private enum NameParser: Sendable {
    /// Nil for a file that is no model.
    static func stem(of path: String) -> String? {
        guard path.lowercased().hasSuffix(".gguf") else { return nil }

        let components = path.split(separator: "/")
        guard let last = components.last else { return nil }

        let fileName = String(last)
        let lowerName = fileName.lowercased()

        if lowerName.contains("mmproj") || lowerName.contains("imatrix") {
            return nil
        }

        if components.dropLast().contains(where: { $0.lowercased() == "mtp" }) {
            return nil
        }

        let withoutExtension = String(fileName.dropLast(5))
        return strippingShardSuffix(withoutExtension)
    }

    static func quantizationName(in stem: String) -> String? {
        // Optional UD- plus a quantization suffix at the end.
        let pattern = #/(?i)(?:^|[-.])((?:UD-)?(?:IQ[0-9]_[A-Z0-9_]+|PQ[0-9]_[0-9]|Q[0-9]_[A-Z0-9_]+|BF16|F16|F32))$/#

        guard let match = stem.firstMatch(of: pattern) else { return nil }
        return String(match.output.1).uppercased()
    }

    private static func strippingShardSuffix(_ stem: String) -> String {
        let bytes = Array(stem.utf8)
        let count = bytes.count
        guard count >= 15 else { return stem }

        // Shard suffix: -ddddd-of-ddddd (15 ASCII bytes).
        let start = count - 15
        guard bytes[start] == 45,
              bytes[(start + 1)...(start + 5)].allSatisfy({ byte in
                  byte >= 48 && byte <= 57
              }),
              bytes[start + 6] == 45,
              bytes[start + 7] == 111, // "o"
              bytes[start + 8] == 102, // "f"
              bytes[start + 9] == 45,
              bytes[(start + 10)...(start + 14)].allSatisfy({ byte in
                  byte >= 48 && byte <= 57
              })
        else {
            return stem
        }

        return String(decoding: bytes[..<start], as: UTF8.self)
    }
}
