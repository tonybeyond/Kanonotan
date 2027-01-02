import Foundation

private func saturatingAdd(_ lhs: Int64, _ rhs: Int64) -> Int64 {
    let (result, overflow) = lhs.addingReportingOverflow(rhs)
    return overflow ? Int64.max : result
}

private func saturatingMultiply(_ lhs: Int64, _ rhs: Int64) -> Int64 {
    let (result, overflow) = lhs.multipliedReportingOverflow(by: rhs)
    return overflow ? Int64.max : result
}

private func saturatingSubtract(_ lhs: Int64, _ rhs: Int64) -> Int64 {
    let (result, overflow) = lhs.subtractingReportingOverflow(rhs)
    return overflow ? Int64.max : result
}

private func integerValue(_ value: Any?) -> Int? {
    // `is Bool` also holds for the numbers 0 and 1, so the type is asked of Core Foundation.
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
    let double = number.doubleValue
    guard double.isFinite, double.rounded(.towardZero) == double else { return nil }
    return Int(exactly: double)
}

public struct ModelShape: Codable, Hashable, Sendable {
    public var attentionLayers: Int
    public var keyValueHeads: Int
    public var headDimension: Int
    public var maximumContext: Int?
    /// The size of its hidden state, by which the sizes of an architecture differ.
    public var width: Int?
    /// The parameters that work for each token: all of a dense model, a small part of one with experts.
    public var activeParameters: Int64?
    /// Of a model that goes several times through its middle layers. `attentionLayers` then counts the usual number of passes.
    public var passes: Passes?
    public struct Passes: Codable, Hashable, Sendable {
        /// How many layers keep a cache of their own at each pass.
        let layers: Int
        let usual: Int
    }

    public init(attentionLayers: Int, keyValueHeads: Int, headDimension: Int, maximumContext: Int?, width: Int? = nil, activeParameters: Int64? = nil) {
        self.width = width
        self.activeParameters = activeParameters
        self.attentionLayers = attentionLayers
        self.keyValueHeads = keyValueHeads
        self.headDimension = headDimension
        self.maximumContext = maximumContext
    }

    public init?(configuration data: Data) {
        guard let json = try? JSONSerialization.jsonObject(with: data, options: []),
              let root = json as? [String: Any] else {
            return nil
        }

        let object: [String: Any]
        if let textConfig = root["text_config"] as? [String: Any] {
            object = textConfig
        } else {
            object = root
        }

        guard let layers = integerValue(object["num_hidden_layers"]), layers > 0 else {
            return nil
        }

        let keyValueHeads: Int
        if let rawKeyValueHeads = integerValue(object["num_key_value_heads"]) {
            guard rawKeyValueHeads > 0 else { return nil }
            keyValueHeads = rawKeyValueHeads
        } else if let rawAttentionHeads = integerValue(object["num_attention_heads"]) {
            guard rawAttentionHeads > 0 else { return nil }
            keyValueHeads = rawAttentionHeads
        } else {
            return nil
        }

        let headDimension: Int
        if let rawHeadDimension = integerValue(object["head_dim"]) {
            guard rawHeadDimension > 0 else { return nil }
            headDimension = rawHeadDimension
        } else if let hiddenSize = integerValue(object["hidden_size"]),
                  let attentionHeads = integerValue(object["num_attention_heads"]) {
            guard hiddenSize > 0, attentionHeads > 0 else { return nil }
            let computed = hiddenSize / attentionHeads
            guard computed > 0 else { return nil }
            headDimension = computed
        } else {
            return nil
        }

        let attentionLayers: Int
        if let layerTypes = object["layer_types"] as? [String] {
            attentionLayers = layerTypes.reduce(into: 0) { count, type in
                if type == "full_attention" || type == "sliding_attention" || type == "attention" {
                    count += 1
                }
            }
        } else {
            attentionLayers = layers
        }

        var maximumContext: Int?
        if let rawMaximum = object["max_position_embeddings"], !(rawMaximum is NSNull) {
            guard let value = integerValue(rawMaximum), value > 0 else { return nil }
            maximumContext = value
        }

        self.init(
            attentionLayers: attentionLayers,
            keyValueHeads: keyValueHeads,
            headDimension: headDimension,
            maximumContext: maximumContext,
            width: integerValue(object["hidden_size"]),
            activeParameters: Self.active(
                layers: layers, width: integerValue(object["hidden_size"]), heads: integerValue(object["num_attention_heads"]),
                keyValueHeads: keyValueHeads, headDimension: headDimension, feedForward: integerValue(object["intermediate_size"]),
                experts: ["num_experts", "num_local_experts", "n_routed_experts"].lazy.compactMap { integerValue(object[$0]) }.first,
                expertsUsed: integerValue(object["num_experts_per_tok"]), expertWidth: integerValue(object["moe_intermediate_size"]),
                sharedWidth: integerValue(object["shared_expert_intermediate_size"]))
        )
    }

    /// The attention and the feed-forward part of each layer, near enough to compare speeds.
    static func active(layers: Int, width: Int?, heads: Int?, keyValueHeads: Int, headDimension: Int, feedForward: Int?,
                       experts: Int?, expertsUsed: Int?, expertWidth: Int?, sharedWidth: Int?) -> Int64? {
        guard let width, let heads else { return nil }
        let inner: Double
        if let experts, experts > 0 {
            guard let expertsUsed, let expertWidth else { return nil }
            inner = Double(expertsUsed) * Double(expertWidth) + Double(sharedWidth ?? 0)
        } else {
            guard let feedForward else { return nil }
            inner = Double(feedForward)
        }
        let attention = 2 * Double(headDimension) * (Double(heads) + Double(keyValueHeads))
        return Int64(exactly: (Double(layers) * Double(width) * (attention + 3 * inner)).rounded())
    }

    /// With that many passes, where the user chose.
    public func passing(_ loops: Int?) -> ModelShape {
        guard let passes, let loops else { return self }
        var new = self
        new.attentionLayers = max(attentionLayers + (loops - passes.usual) * passes.layers, 1)
        return new
    }

    public func cacheBytesPerToken(_ precision: CachePrecision) -> Int64 {
        let bytesPerElement: Int64 = precision == .int8 ? 1 : 2
        var result = Int64(clamping: attentionLayers)
        result = saturatingMultiply(result, 2)
        result = saturatingMultiply(result, Int64(clamping: keyValueHeads))
        result = saturatingMultiply(result, Int64(clamping: headDimension))
        result = saturatingMultiply(result, bytesPerElement)
        return result
    }
}

public enum CachePrecision: String, CaseIterable, Codable, Sendable {
    case int8
    case bf16
}

public struct MemoryFit: Hashable, Sendable {
    public enum Verdict: String, Sendable {
        case comfortable
        case tight
        case tooLarge
        case unknown
    }

    public let verdict: Verdict
    public let weights: Int64
    public let cache: Int64?
    public let required: Int64
    public let limit: Int64
    public let largestContext: Int?

    public static let overhead: Int64 = 2 * 1024 * 1024 * 1024

    private init(
        verdict: Verdict,
        weights: Int64,
        cache: Int64?,
        required: Int64,
        limit: Int64,
        largestContext: Int?
    ) {
        self.verdict = verdict
        self.weights = weights
        self.cache = cache
        self.required = required
        self.limit = limit
        self.largestContext = largestContext
    }

    public static func evaluate(
        weights: Int64,
        shape: ModelShape?,
        context: Int,
        precision: CachePrecision,
        limit: Int64
    ) -> MemoryFit {
        let safeContext = max(context, 0)
        let contextValue = Int64(clamping: safeContext)

        let cache: Int64?
        if let shape {
            cache = saturatingMultiply(shape.cacheBytesPerToken(precision), contextValue)
        } else {
            cache = nil
        }

        var required = saturatingAdd(weights, cache ?? 0)
        required = saturatingAdd(required, Self.overhead)

        let verdict: Verdict
        if weights <= 0 || limit <= 0 {
            verdict = .unknown
        } else {
            let requiredValue = Double(required)
            let limitValue = Double(limit)

            if requiredValue > limitValue {
                verdict = .tooLarge
            } else if shape == nil {
                verdict = requiredValue > limitValue * 0.70 ? .tight : .comfortable
            } else {
                verdict = requiredValue > limitValue * 0.85 ? .tight : .comfortable
            }
        }

        let largestContext: Int?
        if let shape {
            let perToken = shape.cacheBytesPerToken(precision)
            let base = saturatingAdd(weights, Self.overhead)

            if perToken <= 0 {
                largestContext = base <= limit ? shape.maximumContext : 0
            } else if base > limit {
                largestContext = 0
            } else {
                let available = saturatingSubtract(limit, base)
                var tokens = available / perToken

                if let maximumContext = shape.maximumContext {
                    let cap = Int64(clamping: max(0, maximumContext))
                    tokens = min(tokens, cap)
                }

                let rounded = (tokens / 1024) * 1024
                largestContext = Int(clamping: rounded)
            }
        } else {
            largestContext = nil
        }

        return MemoryFit(
            verdict: verdict,
            weights: weights,
            cache: cache,
            required: required,
            limit: limit,
            largestContext: largestContext
        )
    }
}
