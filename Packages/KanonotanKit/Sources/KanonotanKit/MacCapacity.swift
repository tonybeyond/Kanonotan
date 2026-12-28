import Foundation
import Metal

/// What this Mac offers a model.
public struct MacCapacity: Hashable, Sendable {
    public let chip: String
    public let memory: Int64
    /// What Metal lets one program keep in memory, the limit Splash plans with.
    public let gpuLimit: Int64

    public init(chip: String, memory: Int64, gpuLimit: Int64) {
        self.chip = chip
        self.memory = memory
        self.gpuLimit = gpuLimit
    }

    public static func current() -> MacCapacity {
        let device = MTLCreateSystemDefaultDevice()
        return MacCapacity(chip: device?.name ?? "Mac", memory: Int64(clamping: ProcessInfo.processInfo.physicalMemory),
                           gpuLimit: Int64(clamping: device?.recommendedMaxWorkingSetSize ?? 0))
    }
}
