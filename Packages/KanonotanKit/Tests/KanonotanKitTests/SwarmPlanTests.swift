import Foundation
import Testing
@testable import KanonotanKit

@Suite struct SwarmPlanTests {
    private let large = UUID(), small = UUID()

    private func model(_ name: String, _ gigabytes: Double, _ reading: Double?, reliable: Bool? = nil, context: Int? = 131_072, engine: Engine = .splash) -> SwarmShelf.Model {
        SwarmShelf.Model(key: name, title: name, size: Int64(gigabytes * 1e9), verdict: context == nil ? .tight : .comfortable, ways: [.init(engine, verdict: context == nil ? .tight : .comfortable, context: context, suitsAgents: context != nil)],
                         wait: reading.flatMap(AgentWait.init(measured:)), isReliable: reliable)
    }
    private func shelf(_ models: [SwarmShelf.Model], step: SwarmShelf.Step = .stopped, key: String? = nil, engine: Engine? = nil, context: Int? = nil) -> SwarmShelf {
        SwarmShelf(models: models, step: step, key: key, engine: engine, context: context, update: SwarmUpdate(version: "0.21", build: 23, isAllowed: false, hasFeed: true))
    }

    @Test func givesOneTheLargestAndTheOthersWhatIsQuick() {
        let plan = SwarmPlan([large: shelf([model("huge", 60, nil, context: nil), model("big", 40, 90), model("mid", 20, 900)]), small: shelf([model("mid", 20, 360), model("slow", 24, 80), model("tiny", 3, 3_000)])])
        // What does not fit with ease is no choice; a slow one may be the big one, not one of the quick ones.
        #expect(plan.picks[large]?.model.key == "big" && plan.picks[large]?.part == .big)
        #expect(plan.picks[small]?.model.key == "mid" && plan.picks[small]?.part == .quick)
    }

    @Test func putsAModelThatBothHoldWhereItIsQuicker() {
        let plan = SwarmPlan([small: shelf([model("same", 21, 200), model("other", 12, 100)]), large: shelf([model("same", 21.5, 700), model("other", 12, 300)])])
        #expect(plan.picks[large]?.part == .big && plan.picks[large]?.model.key == "same")
        // Nothing is quick on the other: the quickest it has, and it says so.
        #expect(plan.picks[small]?.part == .quickest && plan.picks[small]?.model.key == "same")
    }

    @Test func avoidsThoseThatFailTheCallsOfTools() {
        let bad = model("bad", 40, 500, reliable: false), good = model("good", 20, 500, reliable: true), untried = model("untried", 15, 500)
        #expect(SwarmPlan([large: shelf([bad, good, untried])]).picks[large]?.model.key == "good")
        #expect(SwarmPlan([large: shelf([bad])]).picks[large]?.model.key == "bad")
    }

    @Test func prefersRoomForTheWork() {
        // Seen on two real Macs: the largest model had 32K, of which Claude Code takes 26,500 at once.
        let cramped = model("cramped", 43, 900, context: 32_768), ample = model("ample", 21, 900, context: 65_536)
        #expect(SwarmPlan([large: shelf([cramped, ample])]).picks[large]?.model.key == "ample")
        #expect(SwarmPlan([large: shelf([cramped])]).picks[large]?.model.key == "cramped")
        // The context that the engine chooses is no lack of room, and nothing to change.
        let own = SwarmShelf.Model(key: "own", title: "own", size: 30_000_000_000, verdict: .comfortable, ways: [.init(.splash, verdict: .comfortable, suitsAgents: true)])
        let pick = SwarmPlan([large: shelf([ample, own])]).picks[large]
        #expect(pick?.model.key == "own" && pick?.isDone(on: shelf([], step: .ready, key: "own", engine: .splash)) == true)
    }

    @Test func leavesOutAMacWithNothingToPropose() {
        // One of 0.20 tells no engine.
        let old = SwarmShelf.Model(key: "k", title: "t", size: 9, verdict: .comfortable)
        #expect(Set(SwarmPlan([large: shelf([model("a", 9, 500)]), small: shelf([old])]).picks.keys) == [large])
        #expect(SwarmPlan([small: shelf([old]), large: shelf([])]).picks.isEmpty && SwarmPlan([:]).picks.isEmpty)
    }

    @Test func knowsWhatIsDone() throws {
        let pick = try #require(SwarmPlan([large: shelf([model("a", 9, 500)])]).picks[large])
        #expect(pick.isDone(on: shelf([], step: .ready, key: "a", engine: .splash, context: 131_072)))
        #expect(!pick.isDone(on: shelf([], step: .ready, key: "a", engine: .llama, context: 131_072)) && !pick.isDone(on: shelf([], step: .ready, key: "a", engine: .splash, context: 65_536)))
        #expect(!pick.isDone(on: shelf([], step: .stopped, key: "a", engine: .splash, context: 131_072)))
    }

    @Test func advisesAContext() {
        #expect(SwarmPlan.context(now: 100_000, maximum: nil) { _ in true } == 100_000)
        #expect(SwarmPlan.context(now: 262_144, maximum: nil) { $0 <= 70_000 } == 65_536)
        #expect(SwarmPlan.context(now: 65_536, maximum: nil) { $0 < 65_536 } == 32_768)
        // Too short for an agent: more, where it fits.
        #expect(SwarmPlan.context(now: 8_192, maximum: nil) { _ in true } == 131_072)
        #expect(SwarmPlan.context(now: 131_072, maximum: 40_960) { _ in true } == 40_960)
        #expect(SwarmPlan.context(now: 131_072, maximum: 16_384) { _ in true } == nil && SwarmPlan.context(now: 131_072, maximum: nil) { _ in false } == nil)
    }

    private func model(_ name: String, _ gigabytes: Double, ways: [SwarmShelf.Way]) -> SwarmShelf.Model { .init(key: name, title: name, size: Int64(gigabytes * 1e9), verdict: .comfortable, ways: ways) }

    @Test func takesTheEngineThatLeavesRoom() {
        let both = model("both", 30, ways: [.init(.splash, verdict: .comfortable, context: 32_768, suitsAgents: true), .init(.llama, verdict: .comfortable, context: 65_536, suitsAgents: true)])
        let pick = SwarmPlan([large: shelf([both, model("small", 5, 900)])]).picks[large]
        #expect(pick?.model.key == "both" && pick?.way.engine == .llama)
        // The usual one where it has the room too.
        let usual = model("usual", 30, ways: [.init(.splash, verdict: .comfortable, suitsAgents: true), .init(.llama, verdict: .comfortable, context: 131_072, suitsAgents: true)])
        #expect(SwarmPlan([large: shelf([usual])]).picks[large]?.way.engine == .splash)
    }

    @Test func wantsWorkingToolsBeforeRoom() {
        let bad = model("bad", 40, 500, reliable: false), short = model("short", 20, 500, reliable: true, context: 32_768)
        #expect(SwarmPlan([large: shelf([bad, short])]).picks[large]?.model.key == "short")
    }

    /// What one Mac has nothing better than is no reason to make it the large one of all.
    @Test func comparesTheLargeOnesOfAllTheMacs() {
        for worst in [model("huge", 70, 500, reliable: false), model("huge", 70, 500, context: 32_768)] {
            let plan = SwarmPlan([large: shelf([worst]), small: shelf([model("good", 30, 500)])])
            #expect(plan.picks[small]?.part == .big && plan.picks[small]?.model.key == "good" && plan.picks[large]?.part == .quick)
        }
    }

    @Test func choosesWithoutKnowingTheSpeed() {
        for models in [[model("a", 91, nil), model("b", 100, nil)], [model("b", 100, nil), model("a", 91, nil)]] {
            #expect(SwarmPlan([large: shelf(models)]).picks[large]?.model.key == "b")
            let plan = SwarmPlan([large: shelf([model("big", 200, nil)]), small: shelf(models)])
            #expect(plan.picks[small]?.model.key == "a" && plan.picks[small]?.part == .quickest)
        }
    }

    /// A model that goes no further than 40,960 has all it can: nothing to change there, yet little room for an agent.
    @Test func knowsTheContextOfAShortModel() throws {
        func start(_ chosen: Int?, _ maximum: Int?, isOpen: Bool = true) -> Int? { SwarmPlan.start(chosen: chosen, usual: 65_536, maximum: maximum, isOpen: isOpen) }
        #expect(start(nil, nil) == nil && start(nil, 200_000) == nil && start(nil, 40_960) == 40_960 && start(nil, 65_536) == 65_536)
        #expect(start(100_000, 40_960) == 40_960 && start(8_192, nil) == 8_192 && start(nil, nil, isOpen: false) == 65_536 && start(nil, 40_960, isOpen: false) == 40_960)
        let now = start(nil, 40_960), advice = SwarmPlan.advice(chosen: now, usual: 65_536, maximum: 40_960) { _ in true }
        #expect(advice == (40_960, true))
        let short = model("short", 30, 500, context: advice.context), pick = try #require(SwarmPlan([large: shelf([short])]).picks[large])
        #expect(pick.isDone(on: shelf([], step: .ready, key: "short", engine: .splash, context: now)))
        #expect(SwarmPlan([large: shelf([short, model("ample", 9, 500)])]).picks[large]?.model.key == "ample")
    }

    @Test func isNotDoneWhileItStops() throws {
        let pick = try #require(SwarmPlan([large: shelf([model("a", 9, 500)])]).picks[large])
        #expect(!pick.isDone(on: shelf([], step: .stopping, key: "a", engine: .splash, context: 131_072)) && pick.isDone(on: shelf([], step: .starting(nil), key: "a", engine: .splash, context: 131_072)))
    }

    @Test func leavesTheContextToTheEngineWhereItSuits() {
        func advice(_ chosen: Int?, _ maximum: Int?, upTo most: Int = .max) -> (context: Int?, suitsAgents: Bool) { SwarmPlan.advice(chosen: chosen, usual: 65_536, maximum: maximum) { $0 <= most } }
        #expect(advice(nil, nil) == (nil, true) && advice(nil, nil, upTo: 40_000) == (32_768, true) && advice(nil, nil, upTo: 9) == (nil, false))
        #expect(advice(nil, 16_384) == (nil, false))
        #expect(advice(100_000, nil) == (100_000, true) && advice(8_192, nil) == (131_072, true))
    }
}
