import CryptoKit
import Foundation

/// Downloads a GGUF model for llama.cpp, which Splash would refuse, to where the tools of Hugging Face would put it.
/// What came of a file stays beside the others under a name of its own, until all of it is there and is what the Hub announced.
struct HubFetch: Sendable {
    /// Asks, tells how the server answers, then gives the bytes as they come.
    typealias Transfer = @Sendable (URLRequest, _ answered: @escaping @Sendable (HTTPURLResponse) throws -> Void, _ received: @escaping @Sendable (Data) throws -> Void) async throws -> Void

    static let suffix = ".kanonotan-incomplete"
    let hub: HubClient
    let cache: HubCache
    var transfer: Transfer = Self.network
    /// Between two tries after a lost connection.
    var pause = Duration.seconds(3)

    /// `id` names the variant too, as Splash would.
    func run(_ id: String, textOnly: Bool, free: Int64?, progress: @escaping @Sendable (_ done: Int64, _ total: Int64) -> Void) async throws {
        let repository = String(id.prefix { $0 != ":" }), selector = id.contains(":") ? String(id.drop { $0 != ":" }.dropFirst()) : nil
        let (version, all, variant) = try await find(selector, in: repository)
        let files = variant.files + (textOnly ? [] : [Self.projector(all, for: variant)].compactMap(\.self))
        guard !files.isEmpty, files.allSatisfy(Self.isSafe) else { throw HubError.notFound }
        let home = cache.home(repository), blobs = home.appending(path: "blobs"), total = files.reduce(0) { $0 + $1.size }
        try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
        let missing = files.filter { !Self.isThere($0, in: blobs) }
        let needed = missing.reduce(Int64(0)) { $0 + $1.size - min(Self.size(blobs.appending(path: $1.digest! + Self.suffix)) ?? 0, $1.size) }
        // The system needs some too.
        if let free, needed > 0, needed + 1_000_000_000 > free { throw ModelLibrary.Failure(kind: "disk", message: "Not enough free space") }
        var before = total - missing.reduce(0) { $0 + $1.size }
        progress(before, total)
        for file in missing {
            let start = before
            try await fetch(file, of: repository, at: version, in: blobs) { progress(start + $0, total) }
            before += file.size
        }
        for file in files { try Self.link(file, in: home.appending(path: "snapshots/" + version)) }
        let refs = home.appending(path: "refs")
        try FileManager.default.createDirectory(at: refs, withIntermediateDirectories: true)
        try Data(version.utf8).write(to: refs.appending(path: "main"), options: .atomic)
    }

    /// One version for all the files. That of the models already there, where it has this one too: only the last snapshot is looked at.
    private func find(_ selector: String?, in repository: String) async throws -> (String, [HubFile], HubVariant) {
        func look(_ version: String) async throws -> (String, [HubFile], HubVariant)? {
            let all = try await hub.files(repository, at: version)
            return HubDecoding.variants(all).first { $0.selector == selector }.map { (version, all, $0) }
        }
        if let held = cache.snapshot(of: repository), held.lastPathComponent.wholeMatch(of: /[0-9a-f]{40}/) != nil,
           let names = try? FileManager.default.subpathsOfDirectory(atPath: held.path), names.contains(where: { $0.lowercased().hasSuffix(".gguf") }) {
            do { if let found = try await look(held.lastPathComponent) { return found } } catch HubError.notFound {}
        }
        guard let found = try await look(hub.version(repository)) else { throw HubError.notFound }
        return found
    }

    private func fetch(_ file: HubFile, of repository: String, at version: String, in blobs: URL, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let digest = file.digest!, partial = blobs.appending(path: digest + Self.suffix)
        let sink = try Sink(partial, size: file.size, progress: progress)
        defer { sink.close() }
        let request = try hub.request(file.path, of: repository, at: version)
        var tries = 0
        while sink.done < file.size {
            try Task.checkCancellation()
            let before = sink.done
            var request = request
            if before > 0 { request.setValue("bytes=\(before)-", forHTTPHeaderField: "Range") }
            do {
                try await transfer(request, { try sink.begin($0, at: before) }, { try sink.add($0) })
                // Cut short, without an error.
                if sink.done < file.size { throw URLError(.networkConnectionLost) }
            } catch {
                try Task.checkCancellation()
                let mayPass = switch error { case is URLError: true; case HubError.http(let code): code >= 500; default: false }
                tries = sink.done > before ? 1 : tries + 1
                guard mayPass, tries < 4 else { throw error }
                try await Task.sleep(for: pause)
            }
        }
        guard sink.digest == digest else {
            try? FileManager.default.removeItem(at: partial)
            throw ModelLibrary.Failure(kind: "damaged", message: "\(file.path) is not what the Hub announced")
        }
        try sink.finish()
        let blob = blobs.appending(path: digest)
        // Another tool may have brought it meanwhile.
        if Self.isThere(file, in: blobs) { try FileManager.default.removeItem(at: partial); return }
        try? FileManager.default.removeItem(at: blob)
        try FileManager.default.moveItem(at: partial, to: blob)
    }

    // MARK: Files

    /// The names come from the network, and become paths.
    static func isSafe(_ file: HubFile) -> Bool {
        let parts = file.path.split(separator: "/", omittingEmptySubsequences: false)
        return file.size > 0 && file.digest?.wholeMatch(of: /[0-9a-f]{64}/) != nil && !file.path.contains("\0") && file.path.lowercased().hasSuffix(".gguf")
            && parts.count <= 8 && parts.allSatisfy { !$0.isEmpty && !$0.hasPrefix(".") }
    }

    /// As `LocalFinder` chooses it among the files of a folder.
    static func projector(_ files: [HubFile], for variant: HubVariant) -> HubFile? {
        func folder(_ file: HubFile) -> String { (file.path as NSString).deletingLastPathComponent }
        let all = files.filter { $0.path != variant.files.first?.path && folder($0) == variant.files.first.map(folder) && $0.path.lowercased().hasSuffix(".gguf") && $0.path.lowercased().contains("mmproj") }
        return all.first { $0.path.lowercased().contains("bf16") } ?? all.first { $0.path.lowercased().contains("f16") } ?? all.first
    }

    private static func size(_ file: URL) -> Int64? {
        ((try? FileManager.default.attributesOfItem(atPath: file.resolvingSymlinksInPath().path))?[.size] as? NSNumber)?.int64Value
    }

    private static func isThere(_ file: HubFile, in blobs: URL) -> Bool { size(blobs.appending(path: file.digest!)) == file.size }

    private static func link(_ file: HubFile, in snapshot: URL) throws {
        let files = FileManager.default, place = snapshot.appending(path: file.path), depth = file.path.split(separator: "/").count
        let target = String(repeating: "../", count: depth + 1) + "blobs/" + file.digest!
        if (try? files.destinationOfSymbolicLink(atPath: place.path)) == target { return }
        try files.createDirectory(at: place.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? files.removeItem(at: place)
        try files.createSymbolicLink(atPath: place.path, withDestinationPath: target)
    }

    /// Where the bytes go. Its calls come one after the other, from the transfer under way.
    private final class Sink: @unchecked Sendable {
        private let file: FileHandle
        private let size: Int64
        private let progress: @Sendable (Int64) -> Void
        private var hash = SHA256()
        private var told = ContinuousClock.now
        private(set) var done: Int64 = 0

        init(_ place: URL, size: Int64, progress: @escaping @Sendable (Int64) -> Void) throws {
            let descriptor = open(place.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o644)
            guard descriptor >= 0 else { throw Self.problem() }
            (file, self.size, self.progress) = (FileHandle(fileDescriptor: descriptor, closeOnDealloc: true), size, progress)
            // Another copy of the app may be at it.
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw Self.problem() }
            if try file.seekToEnd() > UInt64(size) { try empty() }
            try file.seek(toOffset: 0)
            while let piece = try file.read(upToCount: 1 << 22), !piece.isEmpty {
                try Task.checkCancellation()
                hash.update(data: piece)
                done += Int64(piece.count)
                tell()
            }
        }

        var digest: String { hash.finalize().map { String(format: "%02x", $0) }.joined() }

        func begin(_ response: HTTPURLResponse, at offset: Int64) throws {
            switch response.statusCode {
            case 206:
                guard response.value(forHTTPHeaderField: "Content-Range")?.hasPrefix("bytes \(offset)-") == true else { throw URLError(.badServerResponse) }
            case 200: if offset > 0 { try empty() }
            default: throw HubClient.problem(response) ?? URLError(.badServerResponse)
            }
        }

        func add(_ piece: Data) throws {
            guard done + Int64(piece.count) <= size else { throw ModelLibrary.Failure(kind: "damaged", message: "More bytes than the Hub announced") }
            do { try file.write(contentsOf: piece) } catch { throw Self.isFull(error) ? ModelLibrary.Failure(kind: "disk", message: error.localizedDescription) : error }
            hash.update(data: piece)
            done += Int64(piece.count)
            tell()
        }

        func finish() throws { try file.synchronize(); progress(done) }
        func close() { try? file.close() }

        private func empty() throws { try file.truncate(atOffset: 0); try file.seek(toOffset: 0); (hash, done) = (SHA256(), 0) }

        private func tell() {
            guard told.duration(to: .now) > .milliseconds(250) else { return }
            told = .now
            progress(done)
        }

        private static func problem() -> any Error { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        private static func isFull(_ error: any Error) -> Bool {
            let error = error as NSError, inner = error.userInfo[NSUnderlyingErrorKey] as? NSError
            return error.code == NSFileWriteOutOfSpaceError || [error, inner].contains { $0?.domain == NSPOSIXErrorDomain && $0?.code == Int(ENOSPC) }
        }
    }

    // MARK: Network

    static let network: Transfer = { request, answered, received in
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 60
        let listener = Listener(answered, received), session = URLSession(configuration: settings, delegate: listener, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { listener.start(task, $0) }
        } onCancel: { task.cancel() }
    }

    /// The session calls it on one queue, a call at a time.
    private final class Listener: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let answered: @Sendable (HTTPURLResponse) throws -> Void, received: @Sendable (Data) throws -> Void
        private var continuation: CheckedContinuation<Void, any Error>?
        private var problem: (any Error)?

        init(_ answered: @escaping @Sendable (HTTPURLResponse) throws -> Void, _ received: @escaping @Sendable (Data) throws -> Void) { (self.answered, self.received) = (answered, received) }

        func start(_ task: URLSessionDataTask, _ continuation: CheckedContinuation<Void, any Error>) { self.continuation = continuation; task.resume() }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(HubClient.Redirects.cleaned(request))
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
            do {
                guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
                try answered(response)
                completionHandler(.allow)
            } catch { problem = error; completionHandler(.cancel) }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard problem == nil else { return }
            do { try received(data) } catch { problem = error; dataTask.cancel() }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            if let problem = problem ?? error { continuation?.resume(throwing: problem) } else { continuation?.resume() }
            continuation = nil
        }
    }
}
