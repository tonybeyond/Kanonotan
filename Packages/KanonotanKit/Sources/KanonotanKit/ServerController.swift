import Foundation
import Observation

/// Starts, follows and stops one Splash server.
@MainActor @Observable public final class ServerController {
    public enum State: Hashable, Sendable {
        case stopped
        /// With the share of the warm-up done, once it runs.
        case starting(Double?)
        case ready
        case recovering
        case stopping
        case failed(String)
    }

    public private(set) var state = State.stopped
    /// The model served, or the last one that was.
    public private(set) var model: String?
    /// That model, when it is another app's or in a folder of the user's.
    public private(set) var local: LocalModel?
    public private(set) var port = 8000
    public private(set) var status: ServerStatus?
    public let log: URL
    private let records: URL
    private let links: LocalLinks
    private var program: Program?

    /// `records` is where Splash keeps the state of each server, whatever its settings.
    public init(log: URL, records: URL = .applicationSupportDirectory.appending(path: "Splash/runtime"),
                links: URL = .applicationSupportDirectory.appending(path: "Kanonotan/links")) {
        self.links = LocalLinks(folder: links)
        self.log = log
        self.records = records
    }

    public var isRunning: Bool { program != nil }
    public var address: String { "http://127.0.0.1:\(port)" }

    /// The draft to download when Splash refused a local model for want of it.
    public var missingDraft: String? {
        guard case .failed(let reason) = state, local != nil else { return nil }
        return reason.firstMatch(of: /run 'hf download ([\w.-]+\/[\w.-]+)'/).map { String($0.1) }
    }

    public func start(_ model: String, port: Int, settings: ServeSettings, runtime: SplashRuntime) {
        start(model, local: nil, port: port, settings: settings, runtime: runtime)
    }

    public func start(_ model: LocalModel, port: Int, settings: ServeSettings, runtime: SplashRuntime) {
        start(model.name, local: model, port: port, settings: settings, runtime: runtime)
    }

    private func start(_ model: String, local: LocalModel?, port: Int, settings: ServeSettings, runtime: SplashRuntime) {
        guard program == nil else { return }
        (self.model, self.local, self.port, status, state) = (model, local, port, nil, .starting(nil))
        do {
            let files = try local.map { try links.target(of: $0, textOnly: settings.textOnly) }
            try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: log)
            let output = try FileHandle(forWritingTo: log)
            defer { try? output.close() }
            let command = runtime.serve(model, files: files, port: port, settings: settings, owner: ProcessInfo.processInfo.processIdentifier)
            let program = try Program(command, log: output)
            self.program = program
            let following = Task { await follow(program.pid) }
            Task {
                _ = await program.exit.value
                following.cancel()
                ended(program.pid)
            }
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    /// Splash lets running requests finish for a few seconds, and asks for 30 s before it is killed.
    public func stop() async {
        guard let program else { return }
        state = .stopping
        program.stop()
        let overdue = Task {
            try await Task.sleep(for: .seconds(30))
            program.kill()
        }
        _ = await program.exit.value
        overdue.cancel()
    }

    private func ended(_ pid: Int32) {
        // A failure is recorded under the server's own pid; a refusal before that only in the log.
        state = state == .stopping ? .stopped : .failed(record(of: pid)?.failure ?? Self.lastError(in: log))
        (program, status) = (nil, nil)
    }

    private func follow(_ pid: Int32) async {
        while !Task.isCancelled {
            if let record = record(of: pid), state != .stopping {
                switch record.phase {
                case .starting, .loading: state = .starting(nil)
                case .warming: state = .starting(record.progress)
                case .ready: state = .ready
                case .recovering: state = .recovering
                case .failed, nil: break
                }
            }
            if state == .ready, let latest = await fetchStatus(), !Task.isCancelled { status = latest }
            try? await Task.sleep(for: state == .ready ? .seconds(2) : .milliseconds(400))
        }
    }

    private func record(of pid: Int32) -> ServeRecord? {
        guard let data = try? Data(contentsOf: records.appending(path: "serve-\(port).json")),
              let record = ServeRecord(data), record.pid == pid else { return nil }
        return record
    }

    private func fetchStatus() async -> ServerStatus? {
        guard let url = URL(string: address + "/status") else { return nil }
        let answer = try? await Self.session.data(for: URLRequest(url: url, timeoutInterval: 3))
        return answer.flatMap { ServerStatus($0.0) }
    }

    /// No proxy: the server is on this Mac.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        return URLSession(configuration: configuration)
    }()

    static func lastError(in log: URL) -> String {
        let lines = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n")
        return String(lines.last { $0.contains("error:") } ?? lines.last ?? "")
    }
}
