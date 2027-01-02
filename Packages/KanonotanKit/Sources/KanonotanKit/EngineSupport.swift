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

    /// Why Splash does not run a model.
    public enum Obstacle: Hashable, Sendable {
        /// Neither GGUF nor MLX.
        case files
        case architecture(String)
        /// It knows the architecture, in other widths.
        case size(architecture: String, width: Int, known: [Int])
        /// The format its name tells.
        case format(String)
        /// Rotated weights, which it reads as PQ2_0 only.
        case rotated
        /// The name tells nothing, the file does.
        case weights
        /// MLX files in an order of their own, for the program of those who made them.
        case layout
        /// A model that only speeds another one up.
        case speedUp
    }

    /// Those it loads, by their GGUF names.
    public static let architectures = widths.keys.filter { !$0.contains("_") }.sorted()

    /// Nil where nothing known stands in the way.
    public static func obstacle(_ model: HubModel, shape: ModelShape? = nil) -> Obstacle? {
        if model.format == .mlx, let name = model.architecture, hasOwnLayout(name) { return .layout }
        return model.format == .other ? .files : model.architecture.flatMap { obstacle(architecture: $0, shape: shape) }
    }

    /// The MLX files of NemoChonk that Splash reads go by the name of its own family, `mistral_large5`. With that of the GGUF ones,
    /// they lack the part of the configuration that it looks for.
    static func hasOwnLayout(_ architecture: String) -> Bool { architecture == "nemochonk" }

    static func obstacle(architecture: String, shape: ModelShape?) -> Obstacle? {
        guard let known = widths[architecture.replacing(/_text$/, with: "")] else { return .architecture(architecture) }
        guard let width = shape?.width, !known.contains(width) else { return nil }
        return .size(architecture: architecture, width: width, known: known.sorted())
    }

    public static func obstacle(variant name: String, isRotated: Bool = false) -> Obstacle? {
        if let unread = unread(in: name) { return .format(unread) }
        return reads(variant: name, isRotated: isRotated) ? nil : .rotated
    }

    /// Nil when the Hub does not state the architecture.
    public static func loads(_ model: HubModel, shape: ModelShape? = nil) -> Bool? {
        guard model.format != .other, obstacle(model) != .layout else { return false }
        return model.architecture.map { loads(architecture: $0, shape: shape) }
    }

    static func loads(architecture: String, shape: ModelShape?) -> Bool {
        obstacle(architecture: architecture, shape: shape) == nil
    }

    // MARK: Formats

    /// The GGUF tensor types the engine of Splash 1.9 knows, asked with `splash model-check`; it refuses a file with any other.
    static let tensorTypes: Set<UInt32> = [0, 1, 2, 3, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 39, 40, 42, 142]
    /// PQ2_0, the only type it takes for the token table of a model with rotated weights, as the Bonsai ones are.
    static let rotatedTableType: UInt32 = 142
    /// The metadata of such a model.
    static let rotatedTableKey = "prism.hadamard.inverse_weight_names"

    /// Whether Splash reads the format a variant is named after. `isRotated` is what `HubClient.isRotated` tells.
    public static func reads(variant name: String, isRotated: Bool = false) -> Bool {
        let words = name.uppercased().split { $0 == "-" || $0 == "." }
        if isRotated, !words.contains("PQ2_0") { return false }
        return unread(in: name) == nil
    }

    /// The format in a name that Splash does not read.
    private static func unread(in name: String) -> String? {
        name.uppercased().split { $0 == "-" || $0 == "." }.first { $0.wholeMatch(of: /F32|P?TQ\d.*|I?Q4_(?:0|NL)_\d+_\d+/) != nil }.map(String.init)
    }

    /// Whether the name leaves a doubt that the start of the file settles: rotated or not, Q2_0 is called the same.
    public static func mayBeRotated(variant name: String) -> Bool {
        name.uppercased().split { $0 == "-" || $0 == "." }.contains("Q2_0")
    }
}
