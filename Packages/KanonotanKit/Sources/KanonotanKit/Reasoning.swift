import Foundation

/// What a reasoning effort changes for a model.
public struct Reasoning: Codable, Hashable, Sendable {
    /// The efforts that make a difference, least first, without `none`.
    public var efforts: [String]
    /// Whether `none` turns the reasoning off.
    public var canTurnOff: Bool
    /// What a request without an effort gets.
    public var usual: String?

    public static let all = ["minimal", "low", "medium", "high", "xhigh", "max"]

    public init(efforts: [String], canTurnOff: Bool, usual: String? = nil) {
        (self.efforts, self.canTurnOff, self.usual) = (efforts, canTurnOff, usual)
    }

    /// From Splash's `/v1/models`, the word that counts.
    public init?(models data: Data) {
        guard let answer = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let reasoning = (answer["data"] as? [[String: Any]])?.first?["reasoning"] as? [String: Any],
              let efforts = reasoning["efforts"] as? [String] else { return nil }
        self.init(efforts: efforts.filter(Self.all.contains), canTurnOff: reasoning["off"] as? Bool ?? false, usual: reasoning["default"] as? String)
    }

    /// Before the first start, from Splash's documentation; nil where the family does not tell.
    public init?(architecture: String?, name: String) {
        switch architecture?.replacing(/_text$/, with: "").replacing("-", with: "_") {
        case "qwen4exp", "qwen4_exp": self.init(efforts: ["low", "high", "xhigh"], canTurnOff: true, usual: "high")
        case "muse_glimmer": self.init(efforts: ["low", "medium", "high", "xhigh"], canTurnOff: false, usual: "xhigh")
        case "nemochonk", "mistral_large5": self.init(efforts: ["low", "high", "max"], canTurnOff: false, usual: "high")
        case "inkling2", "inkling2_loop": self.init(efforts: Self.all, canTurnOff: false)
        case "dory2": self.init(efforts: [], canTurnOff: true)
        case "flint": self.init(efforts: [], canTurnOff: false)
        // One architecture for two generations.
        case .some where name.contains("Qwen3.8"): self.init(efforts: ["low", "medium", "xhigh"], canTurnOff: true, usual: "xhigh")
        case .some where name.contains("Qwen3.6"): self.init(efforts: [], canTurnOff: true)
        default: return nil
        }
    }

    /// Empty where the model decides by itself.
    public var choices: [String] { (canTurnOff ? ["none"] : []) + efforts }
}

/// What the app learned of a model while it ran on this Mac.
public struct ModelFacts: Codable, Hashable, Sendable {
    public var reasoning: Reasoning?
    /// Tokens read and written a second.
    public var reading: Double?
    public var writing: Double?
    /// From the test of its tool calls.
    public var tools: ToolScore?

    public init(reasoning: Reasoning? = nil, reading: Double? = nil, writing: Double? = nil, tools: ToolScore? = nil) {
        (self.reasoning, self.reading, self.writing, self.tools) = (reasoning, reading, writing, tools)
    }
}
