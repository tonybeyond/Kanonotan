import Foundation

/// A folder of models that another app, or the user, keeps.
public struct ModelPlace: Codable, Hashable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        case ollama, lmStudio, folder
        /// The Hugging Face cache, where Splash keeps its models.
        case splash
    }
    public let kind: Kind
    public let folder: URL

    public init(kind: Kind, folder: URL) { (self.kind, self.folder) = (kind, folder.standardizedFileURL) }

    public var id: String { kind.rawValue + ":" + folder.path }

    /// By path: the URLs of one folder can differ by a final slash.
    public static func == (one: Self, other: Self) -> Bool { one.id == other.id }
    public func hash(into hasher: inout Hasher) { hasher.combine(id) }

    public var exists: Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: folder.path, isDirectory: &isFolder) && isFolder.boolValue
    }

    /// The disk it is on, when that disk is not connected.
    public var missingDisk: String? {
        let parts = folder.pathComponents
        guard !exists, parts.count > 2, parts[1] == "Volumes" else { return nil }
        return FileManager.default.fileExists(atPath: "/Volumes/" + parts[2]) ? nil : parts[2]
    }

    /// Where Ollama and LM Studio keep their models. `ollama` is the folder the user's terminal gives.
    public static func usual(ollama told: String? = nil, home: URL = .homeDirectory, environment: [String: String] = ProcessInfo.processInfo.environment) -> [ModelPlace] {
        let ollama = (environment["OLLAMA_MODELS"] ?? told).flatMap { $0.isEmpty ? nil : URL(filePath: $0) } ?? home.appending(path: ".ollama/models")
        var studio = [home.appending(path: ".lmstudio/models"), home.appending(path: ".cache/lm-studio/models")]
        for settings in [".lmstudio/settings.json", ".cache/lm-studio/settings.json"] {
            guard let data = try? Data(contentsOf: home.appending(path: settings)),
                  let values = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let folder = values["downloadsFolder"] as? String, folder.hasPrefix("/") else { continue }
            studio = [URL(filePath: folder)]
            break
        }
        let hub = HubCache.standard(environment, home: home)
        let places = [ModelPlace(kind: .splash, folder: hub), ModelPlace(kind: .ollama, folder: ollama)] + studio.map { ModelPlace(kind: .lmStudio, folder: $0) }
        return places.filter { $0.exists || $0.missingDisk != nil }
    }
}

/// A model in one of these folders, which Splash can serve where it is.
public struct LocalModel: Codable, Hashable, Sendable, Identifiable {
    public let place: ModelPlace
    /// What Splash and its clients call it: `OWNER/REPO[:VARIANT]`.
    public let name: String
    /// All its files, the projector aside; the first is the one to give to Splash.
    public let files: [URL]
    /// The folder of an MLX model.
    public let folder: URL?
    public let projector: URL?
    public let size: Int64
    public let architecture: String?
    public let shape: ModelShape?
    /// Every file is there.
    public let isComplete: Bool
    /// Whether Splash reads the format of its weights. Nil when the files do not tell.
    public var isReadable: Bool?
    /// Whether it only speeds another model up. Nil when it does not say so.
    public var isSpeedUp: Bool?

    public var id: String { (folder ?? files.first)?.path ?? name }
    public var isMLX: Bool { folder != nil }
    public var repository: String { String(name.prefix { $0 != ":" }) }
    public var variant: String? { name.contains(":") ? String(name.drop { $0 != ":" }.dropFirst()) : nil }

    /// Nil when the files do not state the architecture.
    public var isSupported: Bool? { obstacle != nil ? false : architecture.map { _ in true } }

    public var obstacle: EngineSupport.Obstacle? {
        if isSpeedUp == true { return .speedUp }
        if isReadable == false { return files.first.flatMap { EngineSupport.obstacle(variant: $0.deletingPathExtension().lastPathComponent) } ?? .weights }
        if isMLX, let architecture, EngineSupport.hasOwnLayout(architecture) { return .layout }
        return architecture.flatMap { EngineSupport.obstacle(architecture: $0, shape: shape) }
    }

    /// Its page, where its folder is named after its repository.
    public var page: URL? { [.splash, .lmStudio].contains(place.kind) && !repository.hasPrefix("local/") ? HubClient.page(repository) : nil }
}

/// Reads folders of models, and changes nothing in them.
public actor LocalFinder {
    private struct Stamp: Hashable { let path: String; let size: Int64; let date: Date? }
    private var headers: [Stamp: GGUFHeader?] = [:]

    public init() {}

    public func models(in place: ModelPlace) -> [LocalModel] {
        guard place.exists else { return [] }
        let found = switch place.kind {
        case .ollama: ollama(place)
        case .splash: hub(place)
        case .lmStudio, .folder: folders(place.folder, place: place)
        }
        return found.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    // MARK: Folders of files

    /// `models--OWNER--REPO/snapshots/REVISION` holds links to the files; the last revision counts.
    private func hub(_ place: ModelPlace) -> [LocalModel] {
        let homes = (try? FileManager.default.contentsOfDirectory(at: place.folder, includingPropertiesForKeys: nil)) ?? []
        return homes.flatMap { home -> [LocalModel] in
            let parts = home.lastPathComponent.split(separator: "--", maxSplits: 2).map(String.init)
            guard parts.count == 3, parts[0] == "models" else { return [] }
            let snapshots = (try? FileManager.default.contentsOfDirectory(at: home.appending(path: "snapshots"), includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            func date(_ url: URL) -> Date { (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }
            return snapshots.max { date($0) < date($1) }.map { folders($0, name: parts[1] + "/" + parts[2], place: place) } ?? []
        }
    }

    private func folders(_ root: URL, name: String? = nil, place: ModelPlace) -> [LocalModel] {
        var found: [LocalModel] = [], pending = [(root, [String]())]
        while let (folder, path) = pending.popLast() {
            let entries = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
            let files = entries.compactMap { url in Self.stamp(url).map { (url, $0) } }
            let names = Set(entries.map(\.lastPathComponent))
            let (owner, repository) = path.count > 1 ? (path[path.count - 2], path[path.count - 1]) : ("local", path.last ?? root.lastPathComponent)
            let base = name ?? Self.word(owner, limit: 96) + "/" + Self.word(repository, limit: 96)
            if names.contains("config.json"), names.contains(where: { $0.hasSuffix(".safetensors") }) {
                if let model = mlx(folder, files: files, name: base, place: place) { found.append(model) }
                continue
            }
            found += ggufs(files, name: base, place: place)
            // Deep enough for PUBLISHER/MODEL/QUANTIZATION, and no walk through a whole disk.
            if path.count < 4 {
                pending += entries.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])).map { $0.isDirectory == true && $0.isPackage != true } ?? false }
                    .map { ($0, path + [$0.lastPathComponent]) }
            }
        }
        return found
    }

    private func mlx(_ folder: URL, files: [(URL, Stamp)], name: String, place: ModelPlace) -> LocalModel? {
        let configuration = try? Data(contentsOf: folder.appending(path: "config.json"))
        let values = configuration.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let weights = files.filter { $0.0.pathExtension == "safetensors" }
        let index = (try? Data(contentsOf: folder.appending(path: "model.safetensors.index.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["weight_map"] as? [String: String]
        let expected = Set((index ?? [:]).values), present = Set(weights.map { $0.0.lastPathComponent })
        return LocalModel(place: place, name: name, files: files.map(\.0), folder: folder, projector: nil,
                          size: weights.reduce(0) { $0 + $1.1.size }, architecture: values?["model_type"] as? String,
                          shape: configuration.flatMap { ModelShape(configuration: $0) }, isComplete: expected.isSubset(of: present),
                          isSpeedUp: (values?["architectures"] as? [String])?.contains { $0.contains("Draft") } == true ? true : nil)
    }

    private func ggufs(_ files: [(URL, Stamp)], name: String, place: ModelPlace) -> [LocalModel] {
        let ggufs = files.filter { $0.0.pathExtension.lowercased() == "gguf" }
        guard !ggufs.isEmpty else { return [] }
        let byName = Dictionary(ggufs.map { ($0.0.lastPathComponent, $0) }) { first, _ in first }
        let projector = Self.projector(ggufs.map(\.0))
        return HubDecoding.variants(ggufs.map { HubFile(path: $0.0.lastPathComponent, size: $0.1.size) }).compactMap { variant in
            let own = variant.files.compactMap { byName[$0.path] }
            guard let first = own.first else { return nil }
            let header = header(first.0, first.1)
            // A projector or a draft under another name.
            if header?.architecture == "clip" { return nil }
            let parts = own.first.flatMap { try? /-\d{5}-of-(\d{5})\.gguf$/.ignoresCase().firstMatch(in: $0.0.lastPathComponent) }.flatMap { Int($0.1) } ?? 1
            return LocalModel(place: place, name: name + (variant.selector.map { ":" + Self.word($0, limit: 64) } ?? ""), files: own.map(\.0), folder: nil,
                              projector: projector, size: variant.size, architecture: header?.architecture, shape: header?.shape,
                              isComplete: header != nil && own.count == parts,
                              isReadable: EngineSupport.reads(variant: variant.name) ? header?.isReadable : false)
        }
    }

    /// The 16-bit ones lose nothing.
    private static func projector(_ files: [URL]) -> URL? {
        let all = files.filter { $0.lastPathComponent.lowercased().contains("mmproj") }
        return all.first { $0.lastPathComponent.lowercased().contains("bf16") } ?? all.first { $0.lastPathComponent.lowercased().contains("f16") } ?? all.first
    }

    // MARK: Ollama

    private struct Manifest: Decodable {
        struct Layer: Decodable { let mediaType: String; let digest: String; let size: Int64 }
        let layers: [Layer]
    }

    /// `manifests/HOST/OWNER/MODEL/TAG` names the files, `blobs/sha256-…` holds them.
    private func ollama(_ place: ModelPlace) -> [LocalModel] {
        let root = place.folder.appending(path: "manifests").resolvingSymlinksInPath()
        guard let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) else { return [] }
        var found: [LocalModel] = []
        while let file = entries.nextObject() as? URL {
            let path = Array(file.resolvingSymlinksInPath().pathComponents.dropFirst(root.pathComponents.count))
            guard path.count == 4, let data = try? Data(contentsOf: file), let manifest = try? JSONDecoder().decode(Manifest.self, from: data) else { continue }
            func blob(_ kind: String) -> URL? {
                manifest.layers.first { $0.mediaType == "application/vnd.ollama.image." + kind }.flatMap { layer in
                    // Only a digest: the manifest must not lead out of the folder.
                    layer.digest.wholeMatch(of: /sha256:[0-9a-f]{64}/) == nil ? nil : place.folder.appending(path: "blobs/" + layer.digest.replacing(":", with: "-"))
                }
            }
            guard let weights = blob("model") else { continue }
            let stamp = Self.stamp(weights), header = stamp.flatMap { header(weights, $0) }
            let owner = path[1] == "library" ? "ollama" : path[1]
            found.append(LocalModel(place: place, name: Self.word(owner, limit: 96) + "/" + Self.word(path[2], limit: 96) + ":" + Self.word(path[3], limit: 64),
                                    files: [weights], folder: nil, projector: blob("projector").flatMap { Self.stamp($0) == nil ? nil : $0 },
                                    size: stamp?.size ?? 0, architecture: header?.architecture, shape: header?.shape, isComplete: header != nil, isReadable: header?.isReadable))
        }
        return found
    }

    // MARK: Files

    private func header(_ file: URL, _ stamp: Stamp) -> GGUFHeader? {
        if let known = headers[stamp] { return known }
        let header = try? GGUFHeader(contentsOf: file)
        headers[stamp] = .some(header)
        return header
    }

    private static func stamp(_ url: URL) -> Stamp? {
        let file = url.resolvingSymlinksInPath()
        guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]), values.isRegularFile == true else { return nil }
        return Stamp(path: file.path, size: Int64(values.fileSize ?? 0), date: values.contentModificationDate)
    }

    /// A part of a name as Splash takes it: letters, digits, dots, dashes and underscores.
    static func word(_ text: String, limit: Int) -> String {
        let clean = text.unicodeScalars.map { $0.isASCII && ($0.properties.isAlphabetic || $0.properties.numericType != nil || "._-".unicodeScalars.contains($0)) ? String($0) : "-" }.joined()
        let word = clean.replacing(/^[^A-Za-z0-9]+/, with: "").replacing(/\.\.+|--+/, with: "-").prefix(limit).replacing(/[^A-Za-z0-9]+$/, with: "")
        return word.isEmpty ? "model" : String(word)
    }
}

/// Splash takes a GGUF by its `.gguf` ending, which the files of Ollama do not have: it gets a link to them.
struct LocalLinks: Sendable {
    let folder: URL

    func target(of model: LocalModel, textOnly: Bool) throws -> (model: URL, projector: URL?) {
        if let folder = model.folder { return (folder, nil) }
        guard let first = model.files.first else { throw CocoaError(.fileNoSuchFile) }
        let projector = textOnly ? nil : model.projector
        guard model.place.kind == .ollama else { return (first, projector) }
        let home = folder.appending(path: first.lastPathComponent)
        return (try link(first, at: home.appending(path: "model.gguf")), try projector.map { try link($0, at: home.appending(path: "mmproj.gguf")) })
    }

    private func link(_ file: URL, at link: URL) throws -> URL {
        let files = FileManager.default
        if (try? files.destinationOfSymbolicLink(atPath: link.path)) == file.path { return link }
        try files.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        if (try? files.destinationOfSymbolicLink(atPath: link.path)) != nil { try files.removeItem(at: link) }
        try files.createSymbolicLink(at: link, withDestinationURL: file)
        return link
    }
}
