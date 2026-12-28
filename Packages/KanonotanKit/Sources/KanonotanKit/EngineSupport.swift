/// The architectures Splash 1.9 loads, by their GGUF name and their `model_type` on the Hub.
/// A match is a good sign, not a promise: Splash also checks the sizes of the model's layers.
public enum EngineSupport {
    private static let architectures: Set<String> = [
        "qwen35", "qwen35moe", "qwen4exp", "flint", "inkling2", "inkling2_loop", "muse-glimmer", "nemochonk",
        "qwen3_5", "qwen3_5_moe", "qwen4_exp", "muse_glimmer", "mistral_large5",
    ]

    /// Nil when the Hub does not state the architecture.
    public static func loads(_ model: HubModel) -> Bool? {
        guard model.format != .other else { return false }
        return model.architecture.map { architectures.contains($0.replacing(/_text$/, with: "")) }
    }
}
