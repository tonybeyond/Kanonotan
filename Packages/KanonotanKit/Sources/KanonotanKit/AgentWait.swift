import Foundation
import IOKit

/// How long a coding agent waits for its first answer, while the model reads the agent's instructions.
/// The next questions start at once: Splash keeps what it has read.
public struct AgentWait: Hashable, Sendable {
    public enum Level: Sendable { case fast, fair, slow }

    /// What the agents send before the first question, measured in December 2026.
    public static let claudeCode = 26_500, others = 10_000

    public let tokensPerSecond: Double
    public let isMeasured: Bool

    public init?(measured: Double) { self.init(told: measured, isMeasured: true) }

    /// As another Mac tells it.
    init?(told: Double, isMeasured: Bool) {
        guard told.isFinite, told > 0 else { return nil }
        (tokensPerSecond, self.isMeasured) = (told, isMeasured)
    }

    /// A rough estimate, drawn through two models measured on the 14 GPU cores of an M3 Pro: a dense 27B,
    /// 80 tokens/s, and Qwen3.6-35B-A3B, 600 tokens/s. Newer chips do better for each core.
    public init?(shape: ModelShape?, gpuCores: Int?) {
        guard let active = shape?.activeParameters, active > 0, let gpuCores, gpuCores > 0 else { return nil }
        let milliseconds = 0.7 + Double(active) / 1e9 * 0.46
        (tokensPerSecond, isMeasured) = (1000 / milliseconds * Double(gpuCores) / 14, false)
    }

    public func seconds(for tokens: Int) -> Double { Double(tokens) / tokensPerSecond }

    public var level: Level {
        switch seconds(for: Self.claudeCode) {
        case ..<75: .fast
        case ..<180: .fair
        default: .slow
        }
    }
}

extension MacCapacity {
    /// Nil where the Mac does not tell.
    public static func gpuCores() -> Int? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AGXAccelerator"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        return IORegistryEntryCreateCFProperty(service, "gpu-core-count" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Int
    }
}
