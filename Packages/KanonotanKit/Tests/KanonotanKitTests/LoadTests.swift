import Foundation
import Testing
@testable import KanonotanKit

struct LoadTests {
    @Test func readsThisMac() async throws {
        var meter = MacMeter()
        let first = meter.read()
        #expect(first.processor == nil && first.memory == Int64(ProcessInfo.processInfo.physicalMemory))
        #expect(first.used > 1 << 30 && first.used < first.memory && first.used + first.available == first.memory)
        try await Task.sleep(for: .milliseconds(300))
        let share = try #require(meter.read().processor)
        #expect((0...1).contains(share))
    }

    @Test func comparesTwoReadings() {
        #expect(MacMeter.share(from: .init(busy: 10, all: 100), to: .init(busy: 35, all: 200)) == 0.25)
        #expect(MacMeter.share(from: .init(busy: 10, all: 100), to: .init(busy: 10, all: 100)) == nil)
        #expect(MacMeter.share(from: .init(busy: 10, all: 100), to: .init(busy: 1, all: 5)) == nil)
    }

    @Test func tellsTheRoomForAModel() {
        let load = MacLoad(memory: 36, used: 20)
        #expect(load.room(for: 10) == .init(others: 20, model: 10, left: 6))
        #expect(load.room(for: 20).left == -4)
        // The running model leaves first, and never more than all there is.
        #expect(load.room(for: 20, running: 8) == .init(others: 12, model: 20, left: 4))
        #expect(load.room(for: 20, running: 50).others == 0)
        #expect(MacLoad(memory: 36, used: 50).available == 0)
    }
}
