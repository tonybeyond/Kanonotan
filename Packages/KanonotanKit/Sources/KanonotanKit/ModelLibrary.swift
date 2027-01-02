import Foundation
import Observation

/// The models Splash has on this Mac, and their downloads, one at a time.
@MainActor @Observable public final class ModelLibrary {
    public struct Download: Hashable, Sendable {
        public let id: String
        /// The repository being fetched: the model's, then its draft's.
        public fileprivate(set) var repository: String
        public fileprivate(set) var done: Int64 = 0
        public fileprivate(set) var total: Int64 = 0

        public var fraction: Double? { total > 0 ? Double(done) / Double(total) : nil }
    }

    public struct Failure: Error, Hashable, Sendable {
        /// Splash's word for it: auth, not_found, offline, interrupted, disk, or nil. Also damaged, which is ours.
        public let kind: String?
        public let message: String
    }

    private struct Request { let id: String; let textOnly: Bool; let token: String?; var isDraft = false; var hub: HubClient?; var finished: () -> Void = {} }

    public private(set) var installed: [InstalledModel] = []
    public private(set) var current: Download?
    public private(set) var failures: [String: Failure] = [:]
    public private(set) var removing: Set<String> = []
    private var queue: [Request] = []
    private var program: Program?
    /// A download that Kanonotan makes itself, for llama.cpp.
    private var fetch: Task<Void, any Error>?
    /// What came of such downloads that did not end, by repository.
    public private(set) var partials: [String: Int64] = [:]
    private var cancelled = false
    private var isWorking = false
    private var refreshes = 0
    @ObservationIgnored public var runtime: SplashRuntime?
    /// Called at the end of each download that was not cancelled.
    @ObservationIgnored public var ended: (String, Failure?) -> Void = { _, _ in }

    private let cache: HubCache

    public convenience init(runtime: SplashRuntime?) { self.init(runtime: runtime, cache: HubCache()) }

    init(runtime: SplashRuntime?, cache: HubCache) { (self.runtime, self.cache) = (runtime, cache) }

    public var waiting: [String] { queue.map(\.id) }

    /// On the disk where the models go; nil where the system does not tell.
    public var freeSpace: Int64? {
        // The folder comes with the first model.
        let folders = sequence(first: cache.folder) { $0.path == "/" ? nil : $0.deletingLastPathComponent() }
        guard let there = folders.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else { return nil }
        return (try? there.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
    }

    public func refresh() async {
        guard let runtime, let program = try? Program(runtime.list()) else { return }
        refreshes += 1
        let refresh = refreshes
        var text = ""
        for await line in program.lines { text += line + "\n" }
        // A list asked for later is already there, or on its way.
        if await program.exit.value == 0, refresh == refreshes { installed = InstalledModel.list(text) }
    }

    public func download(_ id: String, textOnly: Bool, token: String?) {
        guard current?.id != id, !waiting.contains(id) else { return }
        failures[id] = nil
        queue.append(Request(id: id, textOnly: textOnly, token: token))
        if current == nil { Task { await work() } }
    }

    /// A GGUF model that Splash refuses: Kanonotan downloads it itself, for llama.cpp.
    public func fetch(_ id: String, textOnly: Bool, hub: HubClient) {
        guard current?.id != id, !waiting.contains(id) else { return }
        failures[id] = nil
        queue.append(Request(id: id, textOnly: textOnly, token: nil, hub: hub))
        if current == nil { Task { await work() } }
    }

    public func findPartial(of repository: String) { let size = cache.partial(of: repository); partials[repository] = size > 0 ? size : nil }

    public func removePartial(of repository: String) {
        guard !isFetching(repository) else { return }
        do { try cache.removePartials(of: repository) } catch { failures[repository] = Self.failure(error) }
        findPartial(of: repository)
    }

    /// The speed-up model that a local model asks for. `finished` is called once it is there.
    public func downloadDraft(_ repository: String, token: String?, finished: @escaping () -> Void) {
        guard current?.id != repository, !waiting.contains(repository) else { return }
        failures[repository] = nil
        queue.append(Request(id: repository, textOnly: false, token: token, isDraft: true, finished: finished))
        if current == nil { Task { await work() } }
    }

    /// What came stays in the cache: the next download goes on from there.
    public func cancel(_ id: String) {
        queue.removeAll { $0.id == id }
        if current?.id == id { cancelled = true; program?.stop(); fetch?.cancel() }
    }

    /// For the end of the app.
    public func stopAll() {
        queue = []
        cancelled = true
        program?.stop()
        fetch?.cancel()
    }

    /// Whether a download is under way in the repository of a model, whose variants share files.
    public func isFetching(_ id: String) -> Bool {
        current.map { [Self.repository($0.id), $0.repository].contains(Self.repository(id)) } ?? false
    }

    private static func repository(_ id: String) -> String { String(id.prefix { $0 != ":" }) }

    /// Waits for a download in the same repository, as downloads wait for a removal there.
    public func remove(_ id: String) async {
        guard let runtime, removing.insert(id).inserted else { return }
        failures[id] = nil
        while isFetching(id) { try? await Task.sleep(for: .milliseconds(200)) }
        let cache = cache, repository = Self.repository(id)
        let before = cache.used(by: repository)
        do {
            try await run(runtime.remove(id))
            await Task.detached { cache.release(before, of: repository) }.value
        } catch { failures[id] = Self.failure(error) }
        await refresh()
        removing.remove(id)
    }

    /// Removes a repository of the cache that Splash does not list: a speed-up model, or one of another app.
    /// With `links`, only those of its models.
    public func removeUnlisted(_ repository: String, only links: [URL]? = nil) async {
        guard !installed.contains(where: { $0.repository == repository }), removing.insert(repository).inserted else { return }
        failures[repository] = nil
        while isFetching(repository) { try? await Task.sleep(for: .milliseconds(200)) }
        let cache = cache
        // A download that ended meanwhile may have listed it.
        if !installed.contains(where: { $0.repository == repository }) {
            do { try await Task.detached { if let links { try cache.remove(links, of: repository) } else { try cache.remove(repository) } }.value } catch { failures[repository] = Self.failure(error) }
        }
        await refresh()
        removing.remove(repository)
    }

    private func work() async {
        // Checked before each await, so that two calls never work at once.
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        while let next = queue.first(where: { $0.hub != nil || runtime != nil }) {
            // It may be cancelled during the wait, so the queue is read again.
            if removing.contains(where: { Self.repository($0) == Self.repository(next.id) }) {
                try? await Task.sleep(for: .milliseconds(200))
                continue
            }
            let request = next
            queue.removeAll { $0.id == next.id }
            cancelled = false
            current = Download(id: request.id, repository: request.hub == nil ? request.id : Self.repository(request.id))
            if let hub = request.hub {
                do { try await fetch(request, hub) } catch { if !cancelled { failures[request.id] = Self.failure(error) } }
            } else if let runtime { do {
                let command = request.isDraft ? runtime.fetchDraft(request.id, token: request.token)
                    : runtime.download(request.id, textOnly: request.textOnly, token: request.token)
                try await run(command) { self.program = $0 }
            } catch {
                if !cancelled { failures[request.id] = Self.failure(error) }
            } }
            (program, fetch) = (nil, nil)
            await refresh()
            current = nil
            if !cancelled {
                ended(request.id, failures[request.id])
                if failures[request.id] == nil { request.finished() }
            }
        }
    }

    private func fetch(_ request: Request, _ hub: HubClient) async throws {
        let fetch = HubFetch(hub: hub, cache: cache), free = freeSpace, id = request.id, textOnly = request.textOnly
        let task = Task.detached { [weak self] in
            try await fetch.run(id, textOnly: textOnly, free: free) { done, total in Task { @MainActor in self?.follow(id, done, total) } }
        }
        self.fetch = task
        defer { findPartial(of: Self.repository(id)) }
        try await task.value
    }

    /// The news may come in another order.
    private func follow(_ id: String, _ done: Int64, _ total: Int64) {
        guard var now = current, now.id == id, now.total != total || done > now.done else { return }
        (now.done, now.total) = (done, total)
        current = now
    }

    private func run(_ command: SplashCommand, started: (Program) -> Void = { _ in }) async throws {
        let program = try Program(command)
        started(program)
        var failure: Failure?, last = ""
        for await line in program.lines {
            switch SplashEvent(line: line) {
            case .download(let repository, let done, let total):
                current?.repository = repository
                current?.done = done
                current?.total = total
            case .failure(let kind, let message): failure = Failure(kind: kind, message: message)
            case .prepared, .removed: break
            case nil: last = line
            }
        }
        if await program.exit.value != 0 { throw failure ?? Failure(kind: nil, message: last) }
    }

    private static func failure(_ error: any Error) -> Failure {
        if let failure = error as? Failure { return failure }
        let kind: String? = switch error {
        case HubError.unauthorized, HubError.gated: "auth"
        case HubError.notFound, HubError.invalidID: "not_found"
        case is URLError, is HubError: "offline"
        default: nil
        }
        return Failure(kind: kind, message: error.localizedDescription)
    }
}
