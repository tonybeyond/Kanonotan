import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import KanonotanKit

/// A small Hub with one repository, `a/b`, whose transfers can be cut, damaged or refused.
private final class FakeHub: Sendable {
    static let old = String(repeating: "1", count: 40), new = String(repeating: "2", count: 40)
    struct State {
        var files: [String: Data]
        /// Those of the first version, where it has others.
        var before: [String: Data] = [:]
        var digests: [String: String] = [:]
        /// How many bytes each transfer gives before the connection drops, in order.
        var cuts: [Int] = []
        var ignoresRanges = false
        var status: Int?
        var damage = false
        var asked: [String] = []
    }
    let state: Mutex<State>
    init(_ files: [String: Data]) { state = Mutex(State(files: files)) }

    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    private static func answer(_ request: URLRequest, _ code: Int, _ fields: [String: String] = [:]) -> HTTPURLResponse { HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: fields)! }

    var client: HubClient {
        HubClient(token: nil) { request in
            let path = request.url!.path
            return try self.state.withLock { state in
                if path.hasSuffix("/revision/main") { return (Data(#"{"sha":"\#(Self.new)"}"#.utf8), Self.answer(request, 200)) }
                let files = path.hasSuffix("/tree/" + Self.old) ? state.before : state.files
                let list = files.map { name, data in
                    ["type": "file", "path": name, "size": data.count, "lfs": ["oid": state.digests[name] ?? Self.digest(data), "size": data.count]] as [String: Any]
                }
                return (try JSONSerialization.data(withJSONObject: list), Self.answer(request, 200))
            }
        }
    }

    var transfer: HubFetch.Transfer {
        { request, answered, received in
            let (data, offset, cut) = try self.state.withLock { state -> (Data, Int, Int?) in
                let parts = request.url!.path.split(separator: "/", maxSplits: 4).map(String.init)
                let range = request.value(forHTTPHeaderField: "Range")
                state.asked.append(parts[4] + (range.map { " " + $0 } ?? ""))
                if let status = state.status { throw HubError.http(status) }
                let offset = state.ignoresRanges ? 0 : Int(range?.dropFirst(6).dropLast() ?? "0")!
                var data = (parts[3] == Self.old ? state.before : state.files)[parts[4]]!
                if state.damage { data[0] ^= 1 }
                return (data, offset, state.cuts.isEmpty ? nil : state.cuts.removeFirst())
            }
            try answered(Self.answer(request, offset > 0 ? 206 : 200, offset > 0 ? ["Content-Range": "bytes \(offset)-\(data.count - 1)/\(data.count)"] : [:]))
            let rest = data.dropFirst(offset)
            for piece in stride(from: 0, to: min(cut ?? .max, rest.count), by: 10) {
                try Task.checkCancellation()
                try received(Data(rest.dropFirst(piece).prefix(min(10, (cut ?? .max) - piece))))
            }
            if cut != nil { throw URLError(.networkConnectionLost) }
        }
    }
    var asked: [String] { state.withLock(\.asked) }
}

@Suite final class Fetch: Sendable {
    let root = FileManager.default.temporaryDirectory.appending(path: "fetch-" + UUID().uuidString).resolvingSymlinksInPath()
    private var home: URL { root.appending(path: "models--a--b") }
    private let weights = Data((0..<95).map { UInt8($0) }), other = Data(repeating: 9, count: 60), image = Data(repeating: 5, count: 30)

    init() throws { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: root) }

    private func hub() -> FakeHub { FakeHub(["M-Q4_K_M.gguf": weights, "M-Q8_0.gguf": other, "mmproj-BF16.gguf": image, "README.md": Data("x".utf8)]) }
    private func fetch(_ hub: FakeHub) -> HubFetch { HubFetch(hub: hub.client, cache: HubCache(folder: root), transfer: hub.transfer, pause: .zero) }
    private func read(_ name: String, at version: String = FakeHub.new) -> Data? { try? Data(contentsOf: home.appending(path: "snapshots/\(version)/\(name)")) }
    private func blobs() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: home.appending(path: "blobs").path)) ?? []).sorted() }

    @Test func putsAModelWhereTheToolsOfHuggingFaceWould() async throws {
        let hub = hub(), last = Mutex((Int64(0), Int64(0)))
        try await fetch(hub).run("a/b:Q4_K_M", textOnly: false, free: nil) { done, total in last.withLock { $0 = (done, total) } }
        #expect(read("M-Q4_K_M.gguf") == weights && read("mmproj-BF16.gguf") == image && read("M-Q8_0.gguf") == nil)
        #expect(blobs() == [FakeHub.digest(weights), FakeHub.digest(image)].sorted())
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: home.appending(path: "snapshots/\(FakeHub.new)/M-Q4_K_M.gguf").path) == "../../blobs/" + FakeHub.digest(weights))
        #expect(try String(contentsOf: home.appending(path: "refs/main"), encoding: .utf8) == FakeHub.new)
        #expect(last.withLock { $0 == (125, 125) })
        // All is there: nothing is asked again.
        try await fetch(hub).run("a/b:Q4_K_M", textOnly: false, free: 0) { _, _ in }
        #expect(hub.asked.count == 2)
    }

    @Test func leavesTheImagesOut() async throws {
        let hub = hub()
        try await fetch(hub).run("a/b:Q8_0", textOnly: true, free: nil) { _, _ in }
        #expect(hub.asked == ["M-Q8_0.gguf"])
    }

    @Test func goesOnAfterALostConnection() async throws {
        let hub = hub()
        hub.state.withLock { $0.cuts = [25, 30] }
        try await fetch(hub).run("a/b:Q4_K_M", textOnly: true, free: nil) { _, _ in }
        #expect(read("M-Q4_K_M.gguf") == weights)
        #expect(hub.asked == ["M-Q4_K_M.gguf", "M-Q4_K_M.gguf bytes=25-", "M-Q4_K_M.gguf bytes=55-"])
    }

    @Test func goesOnAtTheNextDownload() async throws {
        let hub = hub(), cache = HubCache(folder: root)
        hub.state.withLock { $0.cuts = [40, 0, 0, 0] }
        await #expect(throws: URLError.self) { try await self.fetch(hub).run("a/b:Q4_K_M", textOnly: true, free: nil) { _, _ in } }
        #expect(cache.partial(of: "a/b") == 40 && read("M-Q4_K_M.gguf") == nil)
        hub.state.withLock { $0.asked = []; $0.cuts = [] }
        try await fetch(hub).run("a/b:Q4_K_M", textOnly: true, free: nil) { _, _ in }
        #expect(hub.asked == ["M-Q4_K_M.gguf bytes=40-"] && read("M-Q4_K_M.gguf") == weights && cache.partial(of: "a/b") == 0)
    }

    @Test func startsOverWhereTheServerIgnoresTheRange() async throws {
        let hub = hub()
        hub.state.withLock { $0.cuts = [25]; $0.ignoresRanges = true }
        try await fetch(hub).run("a/b:Q4_K_M", textOnly: true, free: nil) { _, _ in }
        #expect(read("M-Q4_K_M.gguf") == weights)
    }

    @Test func refusesADamagedFile() async throws {
        let hub = hub()
        hub.state.withLock { $0.damage = true }
        let failure = await #expect(throws: ModelLibrary.Failure.self) { try await self.fetch(hub).run("a/b:Q4_K_M", textOnly: true, free: nil) { _, _ in } }
        #expect(failure?.kind == "damaged" && blobs().isEmpty && read("M-Q4_K_M.gguf") == nil)
    }

    @Test func refusesWhatDoesNotFitOrIsNotThere() async throws {
        let hub = hub()
        let failure = await #expect(throws: ModelLibrary.Failure.self) { try await self.fetch(hub).run("a/b:Q4_K_M", textOnly: true, free: 1000) { _, _ in } }
        #expect(failure?.kind == "disk")
        await #expect(throws: HubError.notFound) { try await self.fetch(hub).run("a/b:Q2_K", textOnly: true, free: nil) { _, _ in } }
        #expect(hub.asked.isEmpty)
        // A refusal is not asked again, as a lost connection is.
        hub.state.withLock { $0.status = 403 }
        await #expect(throws: HubError.http(403)) { try await self.fetch(hub).run("a/b:Q4_K_M", textOnly: true, free: nil) { _, _ in } }
        #expect(hub.asked.count == 1)
    }

    @Test func neverLeavesItsFolder() {
        let good = String(repeating: "a", count: 64)
        #expect(HubFetch.isSafe(HubFile(path: "Q4/m.gguf", size: 1, digest: good)))
        for path in ["../m.gguf", "/m.gguf", "a/../../m.gguf", "a//m.gguf", ".m.gguf", "m.sh"] { #expect(!HubFetch.isSafe(HubFile(path: path, size: 1, digest: good))) }
        for digest in [nil, "../../x", good + "a", good.uppercased()] { #expect(!HubFetch.isSafe(HubFile(path: "m.gguf", size: 1, digest: digest))) }
    }

    /// The app looks at the last snapshot only: a second variant must not hide the first.
    @Test func keepsToTheVersionItHas() async throws {
        let hub = hub(), links = home.appending(path: "snapshots/" + FakeHub.old), files = FileManager.default
        try files.createDirectory(at: links, withIntermediateDirectories: true)
        try files.createDirectory(at: home.appending(path: "refs"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: links.appending(path: "M-Q4_K_M.gguf"))
        try Data(FakeHub.old.utf8).write(to: home.appending(path: "refs/main"))
        hub.state.withLock { $0.before = ["M-Q8_0.gguf": Data(repeating: 8, count: 50)] }
        try await fetch(hub).run("a/b:Q8_0", textOnly: true, free: nil) { _, _ in }
        #expect(read("M-Q8_0.gguf", at: FakeHub.old) == Data(repeating: 8, count: 50))
        // That version lacks this one.
        try await fetch(hub).run("a/b:Q4_K_M", textOnly: true, free: nil) { _, _ in }
        #expect(read("M-Q4_K_M.gguf") == weights)
    }

    @Test func removesOneVariantThenAll() async throws {
        let hub = hub(), cache = HubCache(folder: root), snapshot = home.appending(path: "snapshots/" + FakeHub.new)
        for id in ["a/b:Q4_K_M", "a/b:Q8_0"] { try await fetch(hub).run(id, textOnly: false, free: nil) { _, _ in } }
        try cache.remove([snapshot.appending(path: "M-Q8_0.gguf")], of: "a/b")
        #expect(read("M-Q4_K_M.gguf") == weights && read("mmproj-BF16.gguf") == image)
        #expect(blobs() == [FakeHub.digest(weights), FakeHub.digest(image)].sorted())
        try cache.remove([snapshot.appending(path: "M-Q4_K_M.gguf")], of: "a/b")
        #expect(!FileManager.default.fileExists(atPath: home.path))
    }

    @Test func removesWhatDidNotEnd() async throws {
        let hub = hub(), cache = HubCache(folder: root)
        hub.state.withLock { $0.cuts = [40, 0, 0, 0] }
        try? await fetch(hub).run("a/b:Q4_K_M", textOnly: true, free: nil) { _, _ in }
        try cache.removePartials(of: "a/b")
        #expect(!FileManager.default.fileExists(atPath: home.path))
    }
}
