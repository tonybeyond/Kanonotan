import Darwin
import Foundation
import IOKit

/// What this Mac uses at one moment, as Activity Monitor counts it.
public struct MacLoad: Hashable, Sendable {
    public enum Pressure: Int, Codable, Sendable { case normal = 1, high = 2, critical = 4 }

    public let memory: Int64
    public let used: Int64
    /// How hard macOS works to find memory.
    public let pressure: Pressure
    /// From 0 to 1. Nil for the first reading, which has nothing to compare with.
    public let processor: Double?
    public let graphics: Double?

    /// Free, or held by files that macOS drops when a program needs the room.
    public var available: Int64 { max(memory - used, 0) }

    public init(memory: Int64, used: Int64, pressure: Pressure = .normal, processor: Double? = nil, graphics: Double? = nil) {
        (self.memory, self.used, self.pressure, self.processor, self.graphics) = (memory, min(max(used, 0), memory), pressure, processor, graphics)
    }

    /// How many times longer a model takes here than on the same Mac at rest: a guess. While a model works, the processor and the
    /// graphics chip tell of nothing but that work.
    func slowdown(isWorking: Bool) -> Double {
        let memory = switch pressure { case .normal: 1.0; case .high: 2.0; case .critical: 5.0 }
        guard !isWorking else { return memory }
        // Both share the chip with what is there already; the processor only prepares the work.
        return memory * max(1 / (1 - min(graphics ?? 0, 0.8)), 1 / (1.5 - max(min(processor ?? 0, 1), 0.5)))
    }

    /// The room a model finds. `running` is what the model that runs now holds, which its stop gives back.
    public func room(for required: Int64, running: Int64 = 0) -> Room {
        let others = max(used - max(running, 0), 0)
        return Room(others: others, model: required, left: memory - others - required)
    }

    public struct Room: Hashable, Sendable {
        public let others: Int64
        public let model: Int64
        /// Below zero, what is missing.
        public let left: Int64
    }
}

/// As another Mac tells it: nothing in it is taken for granted.
extension MacLoad: Codable {
    private enum Key: String, CodingKey { case memory, used, pressure, processor, graphics }

    public init(from decoder: any Decoder) throws {
        let all = try decoder.container(keyedBy: Key.self)
        func share(_ key: Key) throws -> Double? { try all.decodeIfPresent(Double.self, forKey: key).map { min(max($0, 0), 1) } }
        self.init(memory: max(try all.decode(Int64.self, forKey: .memory), 0), used: try all.decode(Int64.self, forKey: .used),
                  pressure: try all.decode(Pressure.self, forKey: .pressure), processor: try share(.processor), graphics: try share(.graphics))
    }

    public func encode(to encoder: any Encoder) throws {
        var all = encoder.container(keyedBy: Key.self)
        try all.encode(memory, forKey: .memory)
        try all.encode(used, forKey: .used)
        try all.encode(pressure, forKey: .pressure)
        try all.encodeIfPresent(processor, forKey: .processor)
        try all.encodeIfPresent(graphics, forKey: .graphics)
    }
}

/// Reads the load of this Mac, each time since the time before.
public struct MacMeter: Sendable {
    struct Ticks: Hashable, Sendable { let busy: UInt64; let all: UInt64 }

    private static let host = mach_host_self()
    private var last: Ticks?

    public init() {}

    public mutating func read() -> MacLoad {
        let now = Self.ticks(), share = last.flatMap { old in now.flatMap { Self.share(from: old, to: $0) } }
        last = now
        return MacLoad(memory: Int64(clamping: ProcessInfo.processInfo.physicalMemory), used: Self.used() ?? 0, pressure: Self.pressure(), processor: share, graphics: Self.graphics())
    }

    static func share(from old: Ticks, to new: Ticks) -> Double? {
        // The counters start again from zero now and then.
        guard new.all > old.all, new.busy >= old.busy else { return nil }
        return min(Double(new.busy - old.busy) / Double(new.all - old.all), 1)
    }

    /// The memory of the programs, what the system keeps in place, and what is compressed.
    private static func used() -> Int64? {
        var values = vm_statistics64(), count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &values) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(host, HOST_VM_INFO64, $0, &count) }
        }
        guard result == KERN_SUCCESS else { return nil }
        let pages = Int64(values.internal_page_count) - Int64(values.purgeable_count) + Int64(values.wire_count) + Int64(values.compressor_page_count)
        return max(pages, 0) * Int64(getpagesize())
    }

    private static func ticks() -> Ticks? {
        var values = host_cpu_load_info(), count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &values) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count) }
        }
        guard result == KERN_SUCCESS else { return nil }
        // In this order: user, system, idle, nice.
        let (user, system, idle, nice) = values.cpu_ticks
        let busy = UInt64(user) + UInt64(system) + UInt64(nice)
        return Ticks(busy: busy, all: busy + UInt64(idle))
    }

    private static func pressure() -> MacLoad.Pressure {
        var level: Int32 = 0, size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else { return .normal }
        return MacLoad.Pressure(rawValue: Int(level)) ?? .normal
    }

    private static func graphics() -> Double? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AGXAccelerator"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        let values = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any]
        return (values?["Device Utilization %"] as? Int).map { min(max(Double($0) / 100, 0), 1) }
    }
}
