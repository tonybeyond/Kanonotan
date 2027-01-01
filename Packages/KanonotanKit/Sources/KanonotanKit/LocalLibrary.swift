import Foundation
import Observation

/// The models other apps and the user's folders hold, and the copy of one of them at a time.
@MainActor @Observable public final class LocalLibrary {
    public struct Copy: Hashable, Sendable {
        public let model: LocalModel
        /// The original goes to the Trash at the end.
        public let isMove: Bool
        public let total: Int64
        public fileprivate(set) var done: Int64 = 0
        public var fraction: Double { total > 0 ? Double(done) / Double(total) : 0 }
    }

    private struct Memory: Codable {
        var chosen: [ModelPlace] = []
        var destination: URL?
        /// The last models seen in each folder, for when its disk is away.
        var seen: [String: [LocalModel]] = [:]
    }

    public private(set) var places: [ModelPlace] = []
    public private(set) var models: [LocalModel] = []
    /// Folders that cannot be reached now.
    private var away: Set<ModelPlace.ID> = []
    public private(set) var copy: Copy?
    public private(set) var failures: [LocalModel.ID: any Error] = [:]
    private var memory: Memory
    private var copying: Task<Void, Never>?
    private let file: URL
    private let usual: @Sendable (_ ollama: String?) -> [ModelPlace]
    /// Ollama's folder in the user's terminal, asked once.
    private let asking: Task<String?, Never>
    private var ollama: String?
    private let trash: @Sendable (URL) throws -> Void
    private let finder = LocalFinder()
    private var searches = 0

    public init(file: URL, usual: @escaping @Sendable (_ ollama: String?) -> [ModelPlace] = { ModelPlace.usual(ollama: $0) },
                ollama: @escaping @MainActor @Sendable () async -> String? = { await Shell.value(of: "OLLAMA_MODELS") },
                trash: @escaping @Sendable (URL) throws -> Void = ModelCopy.trash) {
        (self.file, self.usual, self.trash) = (file, usual, trash)
        asking = Task { await ollama() }
        memory = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Memory.self, from: $0) } ?? Memory()
        places = allPlaces()
        models = places.flatMap { memory.seen[$0.id] ?? [] }
        findAway()
    }

    /// Where copies go.
    public var destination: URL? { memory.destination?.standardizedFileURL }

    public func isChosen(_ place: ModelPlace) -> Bool { memory.chosen.contains(place) }

    public func isAway(_ model: LocalModel) -> Bool { away.contains(model.place.id) }

    public func refresh() async {
        ollama = await asking.value
        searches += 1
        let search = searches
        places = allPlaces()
        findAway()
        var found: [LocalModel] = []
        for place in places {
            let new = place.exists ? await finder.models(in: place) : memory.seen[place.id] ?? []
            // A newer search has begun, or a folder was removed meanwhile.
            guard search == searches else { return }
            // The disk may have left during the search: what was seen before stays.
            if place.exists { memory.seen[place.id] = new }
            found += memory.seen[place.id] ?? []
        }
        memory.seen = memory.seen.filter { id, _ in places.contains { $0.id == id } }
        if models != found { models = found }
        save()
    }

    public func add(_ folder: URL) async {
        let files = FileManager.default
        let isOllama = ["manifests", "blobs"].allSatisfy { files.fileExists(atPath: folder.appending(path: $0).path) }
        let place = ModelPlace(kind: isOllama ? .ollama : .folder, folder: folder)
        if !places.contains(where: { $0.folder.path == place.folder.path }) { memory.chosen.append(place) }
        await refresh()
    }

    public func remove(_ place: ModelPlace) async {
        memory.chosen.removeAll { $0 == place }
        await refresh()
    }

    /// Without one, models can no longer be copied; those already there stay.
    public func setDestination(_ folder: URL?) async {
        memory.destination = folder?.standardizedFileURL
        await refresh()
    }

    /// The same file elsewhere: two models of one size to the byte are one model.
    public func twins(of model: LocalModel) -> [LocalModel] {
        models.filter { $0.id != model.id && $0.size == model.size && $0.size > 0 && $0.isMLX == model.isMLX }
    }

    /// `finished` gets the copy, whose name can differ.
    public func start(_ model: LocalModel, isMove: Bool, finished: @escaping (LocalModel) -> Void) {
        guard copy == nil, let destination else { return }
        failures[model.id] = nil
        // Ollama's files can serve several of its models: only Ollama removes them.
        // Those of Splash go through Splash, which is up to the caller once `finished` is called.
        let isMove = isMove && model.place.kind != .ollama, trashes = isMove && model.place.kind != .splash
        let plan: ModelCopy
        do { plan = try ModelCopy(model, to: destination, others: models) } catch { failures[model.id] = error; return }
        copy = Copy(model: model, isMove: isMove, total: plan.bytes)
        let (steps, step) = AsyncStream<Int64>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let work = Task.detached { [trash] in
            defer { step.finish() }
            try plan.run { step.yield($0) }
            try Task.checkCancellation()
            if trashes { try plan.removeOriginals(trash) }
        }
        copying = Task {
            var isDone = false
            await withTaskCancellationHandler {
                for await done in steps { copy?.done = done }
                do { try await work.value; isDone = true } catch is CancellationError {} catch { failures[model.id] = error }
            } onCancel: { work.cancel() }
            await refresh()
            copy = nil
            // Once the original is in the Trash, a cancellation comes too late; before Splash deletes it, it does not.
            if !trashes, Task.isCancelled { isDone = false }
            let targets = Set(plan.files.map { $0.target.resolvingSymlinksInPath().path })
            if isDone, let new = models.first(where: { $0.files.first.map { targets.contains($0.resolvingSymlinksInPath().path) } ?? false }) { finished(new) }
        }
    }

    /// To the Trash. Never from Ollama, whose models share files, nor from Splash's cache, which has rules of its own.
    public func delete(_ model: LocalModel) async {
        guard model.place.kind != .ollama, model.place.kind != .splash, copy?.model.id != model.id, !isAway(model) else { return }
        failures[model.id] = nil
        do {
            for file in try ModelCopy.originals(of: model, others: models) { try trash(file) }
        } catch { failures[model.id] = error }
        await refresh()
    }

    /// What is copied stays, and the next copy goes on from there.
    public func cancel() { copying?.cancel() }

    private func findAway() { away = Set(places.filter { !$0.exists }.map(\.id)) }

    private func allPlaces() -> [ModelPlace] {
        var all: [ModelPlace] = []
        for place in memory.chosen + usual(ollama) + [memory.destination.map { ModelPlace(kind: .folder, folder: $0) }].compactMap(\.self)
        where !all.contains(where: { $0.folder.path == place.folder.path }) { all.append(place) }
        return all
    }

    private func save() {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(memory).write(to: file, options: .atomic)
    }
}
