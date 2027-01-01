import Foundation

/// What to paste in the terminal of another computer to open an agent there, on the model of this Mac.
/// The settings are those Splash gives the agents of this Mac.
public struct RemoteAgent: Sendable {
    /// Those that take all their settings from the command; Hermes and Pi want files of their own.
    public static let agents: [Agent] = [.claude, .opencode, .codex]

    /// Without `/v1`.
    private let address: String
    private let key: String
    private let context: Int
    /// The authority the agent must trust, for an encrypted address.
    private let certificate: String?
    /// The computers that can be asked for alone, for the agents that take several models.
    private let others: [(name: String, context: Int?)]

    public init(address: String, key: String, context: Int, certificate: String? = nil, others: [(name: String, context: Int?)] = []) {
        (self.address, self.key, self.context, self.certificate, self.others) = (address, key, context, certificate, others)
    }

    /// For `sh`, `bash` and `zsh`. In parentheses: the terminal keeps nothing of it once the agent is closed.
    /// Nil for an agent that needs more.
    public func command(for agent: Agent) -> String? {
        let model = ServeSettings.clientName
        var lines: [String] = []
        func set(_ name: String, _ value: String) { lines.append("export \(name)=\(Shell.quoted(value))") }
        if let certificate {
            lines.append("mkdir -p \"$HOME/.kanonotan\" && printf '%s\\n' \(Shell.quoted(certificate)) > \"$HOME/.kanonotan/certificate.pem\" || exit 1")
            // Added to those the agent trusts already.
            lines.append("export \(agent == .codex ? "CODEX_CA_CERTIFICATE" : "NODE_EXTRA_CA_CERTS")=\"$HOME/.kanonotan/certificate.pem\"")
        }
        switch agent {
        case .claude:
            lines.append("unset ANTHROPIC_API_KEY")
            set("ANTHROPIC_BASE_URL", address)
            set("ANTHROPIC_AUTH_TOKEN", key)
            for name in ["ANTHROPIC_MODEL", "ANTHROPIC_DEFAULT_OPUS_MODEL", "ANTHROPIC_DEFAULT_SONNET_MODEL", "ANTHROPIC_DEFAULT_HAIKU_MODEL", "ANTHROPIC_SMALL_FAST_MODEL"] { set(name, model) }
            set("CLAUDE_CODE_MAX_CONTEXT_TOKENS", String(context))
            // Claude Code takes no window under 100,000. In a smaller context, what it sets aside for an answer
            // would leave so little that it sums up the conversation after a few steps.
            if context >= 100_000 { set("CLAUDE_CODE_AUTO_COMPACT_WINDOW", String(context)) } else { set("CLAUDE_CODE_MAX_OUTPUT_TOKENS", String(context / 5)) }
            for name in ["CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY", "CLAUDE_CODE_AUTO_MODE_SERVER"] { set(name, "0") }
            lines.append("claude --disallowedTools WebSearch --model \(model) --permission-mode default")
        case .opencode:
            set("OPENCODE_CONFIG_CONTENT", openCode(model))
            // OpenCode 2 would else ask a service that does not see these settings; OpenCode 1 does not know the word.
            lines.append("case \"$(opencode --version 2>/dev/null)\" in 0.*|1.*|v0.*|v1.*|*' v0.'*|*' v1.'*) opencode ;; *) opencode --standalone ;; esac")
        case .codex:
            set("KANONOTAN_KEY", key)
            let settings = [
                "model=\"\(model)\"", "web_search=\"disabled\"", "model_provider=\"kanonotan\"",
                "model_providers.kanonotan={name=\"Kanonotan\",base_url=\"\(address)/v1\",env_key=\"KANONOTAN_KEY\",wire_api=\"responses\"}",
                "model_context_window=\(context)", "model_auto_compact_token_limit=\(context * 9 / 10)",
            ]
            lines.append("codex " + settings.map { "-c " + Shell.quoted($0) }.joined(separator: " "))
        case .hermes, .pi: return nil
        }
        return "(\n" + lines.joined(separator: "\n") + "\n)"
    }

    private func openCode(_ model: String) -> String {
        let served = "kanonotan/\(model)"
        let agents = Dictionary(uniqueKeysWithValues: ["build", "plan", "general", "explore", "title", "compaction"].map { ($0, ["model": served]) })
        func settings(_ name: String, _ context: Int) -> [String: Any] {
            let output = min(32_000, max(1, context / 4))
            return ["name": name, "reasoning": true, "limit": ["context": context, "input": max(1, context - output), "output": output]]
        }
        let models = Dictionary(([(model, context)] + others.map { ($0.name, $0.context ?? context) }).map { ($0.0, settings($0.0, $0.1)) }) { first, _ in first }
        let provider: [String: Any] = [
            "npm": "@ai-sdk/openai-compatible", "name": "Kanonotan",
            "options": ["baseURL": address + "/v1", "apiKey": key],
            "models": models,
        ]
        let all: [String: Any] = ["model": served, "small_model": served, "agent": agents, "provider": ["kanonotan": provider]]
        let data = try? JSONSerialization.data(withJSONObject: all, options: [.sortedKeys, .withoutEscapingSlashes])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}
