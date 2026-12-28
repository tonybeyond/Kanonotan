/// The architectures Splash 1.9 loads, by their GGUF name and their `model_type` on the Hub, each with the
/// widths of the sizes it knows: Splash takes Qwen3.8-27B and refuses a 4B of the same architecture.
/// A match is a good sign, not a promise: Splash checks the whole model before it downloads it.
public enum EngineSupport {
    private static let widths: [String: Set<Int>] = [
        "qwen35": [5120], "qwen3_5": [5120],
        "qwen35moe": [2048, 3072], "qwen3_5_moe": [2048, 3072],
        "qwen4exp": [2048, 2560], "qwen4_exp": [2048, 2560],
        "flint": [2048], "inkling2": [2304], "inkling2_loop": [2304],
        "muse-glimmer": [6656], "muse_glimmer": [6656],
        "nemochonk": [3072], "mistral_large5": [3072],
    ]

    /// Nil when the Hub does not state the architecture.
    public static func loads(_ model: HubModel, shape: ModelShape? = nil) -> Bool? {
        guard model.format != .other else { return false }
        return model.architecture.map { loads(architecture: $0, shape: shape) }
    }

    static func loads(architecture: String, shape: ModelShape?) -> Bool {
        guard let widths = widths[architecture.replacing(/_text$/, with: "")] else { return false }
        return shape?.width.map(widths.contains) ?? true
    }
}
