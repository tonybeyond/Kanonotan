import Foundation
@testable import KanonotanKit
import Testing

@Suite struct Journal {
    private let start = Date(timeIntervalSince1970: 1_000_000)

    private func status(_ requests: String, age: Int = 0) throws -> ServerStatus {
        try #require(ServerStatus(Data(#"{"active_requests":[\#(requests)],"transport":{"status_age_ms":\#(age)}}"#.utf8)))
    }

    @Test func readsTheRequestsOfTheStatus() throws {
        let status = try status(#"{"id":3,"phase":"prefill","prompt_tokens":40,"prompt_processed":16,"age_ms":500},{"phase":"decode"},{"id":4,"phase":"waiting_resources"},{"id":5,"phase":"waiting_mask","generated_tokens":7}"#, age: 250)
        #expect(status.activeRequests == 4 && status.age == 0.25)
        #expect(status.requests.map(\.phase) == [.reading, .waiting, .writing])
        #expect(status.requests[0] == LiveRequest(id: 3, phase: .reading, prompt: 40, read: 16, written: 0, age: 0.5))
        #expect(status.requests[2].written == 7)
    }

    @Test func measuresTheSpeedOfTheMoment() throws {
        var journal = RequestJournal()
        journal.take(try status(#"{"id":1,"phase":"queued","prompt_tokens":2000,"age_ms":1000}"#), at: start)
        #expect(journal.entries[0].step == .waiting && journal.entries[0].start == start - 1)
        // What the cache spared is there at once, and is not a speed.
        journal.take(try status(#"{"id":1,"phase":"prefill","prompt_tokens":2000,"prompt_processed":1000}"#), at: start + 1)
        #expect(journal.entries[0].readingSpeed == nil)
        journal.take(try status(#"{"id":1,"phase":"prefill","prompt_tokens":2000,"prompt_processed":1200}"#), at: start + 2)
        #expect(journal.entries[0].readingSpeed == 200 && journal.paces.last?.reading == 200)
        journal.take(try status(#"{"id":1,"phase":"decode","prompt_tokens":2000,"prompt_processed":2000,"generated_tokens":10}"#), at: start + 3)
        #expect(journal.entries[0].writingSpeed == nil && journal.entries[0].readingSpeed == nil)
        let two = #"{"id":1,"phase":"decode","generated_tokens":40},{"id":2,"phase":"decode","generated_tokens":5}"#
        journal.take(try status(two), at: start + 4)
        #expect(journal.entries[0].writingSpeed == 30)
        // The same status again, one second old.
        journal.take(try status(two, age: 1000), at: start + 5)
        #expect(journal.entries[0].writingSpeed == 30)
        journal.take(try status(#"{"id":1,"phase":"decode","generated_tokens":70},{"id":2,"phase":"decode","generated_tokens":25}"#), at: start + 5)
        #expect(journal.paces.last?.writing == 50 && journal.running.count == 2)
        // Only the last seconds count.
        journal.take(try status(#"{"id":1,"phase":"decode","generated_tokens":70}"#), at: start + 8.5)
        journal.take(try status(#"{"id":1,"phase":"decode","generated_tokens":70}"#), at: start + 11)
        #expect(journal.entries[0].writingSpeed == 0)
        journal.take(try status(""), at: start + 100)
        #expect(journal.paces.count == 1)
    }

    /// Blocks of 512 tokens, eight seconds each: no drop to zero between them.
    @Test func readsInBlocks() throws {
        var journal = RequestJournal()
        for second in 0...20 {
            journal.take(try status(#"{"id":1,"phase":"prefill","prompt_tokens":3000,"prompt_processed":\#(second / 8 * 512)}"#), at: start + Double(second))
            #expect(journal.entries[0].readingSpeed == (second < 8 ? nil : 64))
        }
    }

    @Test func addsUpTheTokens() throws {
        var journal = RequestJournal()
        let now = Date.now
        for second in -5...0 { journal.take(try status(#"{"id":1,"phase":"prefill","prompt_tokens":1000,"prompt_processed":0}"#), at: now + Double(second)) }
        #expect(journal.totals == .init())
        journal.take(line: "2026-12-29 16:11:24 Started · request 1 · input 1,000 · cached 200")
        journal.take(line: "2026-12-29 16:11:26 TTFT of request 1: 2100.0 ms: own prefill 2000.0, claim wait 0")
        // Read in one block: its speed goes to the moments it took.
        #expect(journal.entries[0].readSpeed == 400 && journal.paces.map(\.reading) == [0, 0, 0, 400, 400, 400])
        journal.take(try status(#"{"id":1,"phase":"decode","prompt_tokens":1000,"prompt_processed":1000,"generated_tokens":40}"#), at: now + 1)
        #expect(journal.totals == .init(read: 1000, cached: 200, written: 40))
        journal.take(line: "2026-12-29 16:11:30 Done · request 1 · input 1,000 · cached 200 · output 50 · TTFT 2.1s · 22.0 tok/s")
        #expect(journal.totals == .init(read: 1000, cached: 200, written: 50))
        // Cancelled half read; and the total outlives the list.
        journal.take(try status(#"{"id":2,"phase":"prefill","prompt_tokens":900,"prompt_processed":512}"#), at: now + 2)
        journal.take(line: "2026-12-29 16:11:31 Cancelled · request 2 · input 900 · cached 0 · output 0")
        #expect(journal.totals == .init(read: 1512, cached: 200, written: 50))
        for id in 3...300 { journal.take(line: "2026-12-29 16:12:00 Done · request \(id) · input 10 · cached 0 · output 1") }
        #expect(journal.entries.count == 200 && journal.totals == .init(read: 1512 + 2980, cached: 200, written: 50 + 298))
        journal.end()
        #expect(journal.totals.written == 348)
    }

    @Test func followsTheLog() throws {
        var journal = RequestJournal()
        for line in ["2026-12-29 16:11:24 Ready · a/b:Q4 · context 256K · http://127.0.0.1:8000",
                     "2026-12-29 16:11:24 Started · request 1 · input 26,500 · cached 1,024 · reuse ended: nothing matched · effort absent · thinking on",
                     "2026-12-29 16:11:25 TTFT of request 1: 657.162 ms: own prefill 656.208, claim wait 0"] { journal.take(line: line) }
        #expect(journal.entries.count == 1 && journal.entries[0].prompt == 26_500 && journal.entries[0].cached == 1024 && journal.entries[0].isRunning && journal.entries[0].wait == 0.657162)
        let parts = Calendar(identifier: .gregorian).dateComponents([.day, .hour, .second], from: journal.entries[0].start)
        #expect(parts.day == 29 && parts.hour == 16 && parts.second == 24)
        journal.take(line: "2026-12-29 16:11:26 Done · request 1 · input 26,500 · cached 1,024 · output 1,022 · tools 2·ab · TTFT 0.7s · 22.0 tok/s · 2.6 tok/cycle")
        let done = journal.entries[0]
        #expect(done.step == .done && done.written == 1022 && done.wait == 0.657162 && done.writingSpeed == 22)
        #expect(done.readSpeed.map { Int($0) } == 38_823 && done.readingSpeed == nil)
        // An older status does not bring it back.
        journal.take(try status(#"{"id":1,"phase":"decode","generated_tokens":900}"#))
        #expect(journal.entries.count == 1 && journal.entries[0].written == 1022 && journal.running.isEmpty)
        journal.take(line: "2026-12-29 16:12:00 Error · request 2 · context_length_exceeded · too long")
        #expect(journal.entries.last?.step == .failed("context_length_exceeded · too long"))
        // Too few new tokens to tell a speed.
        journal.take(line: "2026-12-29 16:12:01 Started · request 3 · input 634 · cached 608")
        journal.take(line: "2026-12-29 16:12:02 TTFT of request 3: 434.791 ms: own prefill 434.616, claim wait 0")
        #expect(journal.entries.last?.readSpeed == nil && journal.entries.last?.wait == 0.434791)
        // Not a request that ran.
        journal.take(line: "2026-12-29 16:12:00 Error · model_not_found · POST /v1/chat/completions")
        #expect(journal.entries.count == 3 && journal.count == 3)
    }

    @Test func startsAgainWithTheEngine() throws {
        var journal = RequestJournal()
        journal.take(line: "2026-12-29 16:11:26 Done · request 1 · input 5 · cached 0 · output 2")
        journal.take(try status(#"{"id":2,"phase":"decode"}"#))
        journal.restart()
        #expect(journal.entries.map(\.number) == [1])
        journal.take(try status(#"{"id":1,"phase":"decode"}"#))
        #expect(journal.entries.map(\.number) == [1, 1] && journal.running.count == 1 && Set(journal.entries.map(\.id)).count == 2)
        for _ in 0..<11 { journal.take(try status("")) }
        #expect(journal.running.isEmpty)
        for number in 10..<300 { journal.take(try status(#"{"id":\#(number),"phase":"queued"}"#)) }
        #expect(journal.entries.count == RequestJournal.limit)
        journal.end()
        #expect(journal.running.isEmpty && journal.paces.isEmpty && journal.entries.last?.step == .cancelled)
    }
}

@MainActor @Suite struct History {
    @Test func keepsMeasures() throws {
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString).appending(path: "history.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let history = MeasureHistory(file: file)
        var speed = Measure(kind: .speed, model: "a/b", profile: "Agents")
        (speed.reading, speed.writing) = (601.5, 28)
        var tools = Measure(kind: .tools, model: "a/b", profile: nil)
        tools.tools = ToolScore(right: 19, withoutTool: 1, total: 20)
        history.add([speed])
        history.add([tools])
        let again = MeasureHistory(file: file)
        #expect(again.measures.map(\.id) == [tools.id, speed.id] && again.measures[1].profile == "Agents" && again.measures[0].tools?.right == 19)
        again.remove([tools.id])
        #expect(MeasureHistory(file: file).measures.map(\.id) == [speed.id])
        again.add((0..<400).map { _ in Measure(kind: .speed, model: "c/d", profile: nil) })
        #expect(again.measures.count == MeasureHistory.limit)
        // What cannot be read is set aside, not lost.
        try Data("nonsense".utf8).write(to: file)
        #expect(MeasureHistory(file: file).measures.isEmpty)
        #expect(try String(contentsOf: file.appendingPathExtension("damaged"), encoding: .utf8) == "nonsense")
    }

    @Test func renamesAndReadsProfiles() {
        var profiles = ModelProfiles(), usual = ServeSettings(), agents = ServeSettings()
        (usual.context, agents.context) = (1024, 2048)
        profiles.renameActive("Nobody")
        #expect(profiles.isEmpty)
        profiles.add("agents", from: usual)
        #expect(profiles.settings(of: nil) == usual && profiles.settings(of: "agents") == nil && profiles.settings(of: "x") == nil)
        #expect(profiles.usable("Agents") == nil && profiles.usableForActive(" Agents ") == "Agents")
        profiles.renameActive("Agents")
        #expect(profiles.active == "Agents" && profiles.names == ["Agents"])
        profiles.add("Long", from: agents)
        profiles.renameActive("AGENTS")
        #expect(profiles.active == "Long" && profiles.settings(of: "Agents") == agents)
    }
}
