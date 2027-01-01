import Foundation

public enum SplashEvent: Hashable, Sendable {
    case download(repository: String, done: Int64, total: Int64)
    case prepared
    case removed(bytes: Int64)
    case failure(kind: String?, message: String)

    public init?(line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let data = Data(trimmed.utf8)
        guard let object = jsonDictionary(data),
              let event = object["event"] as? String else { return nil }

        switch event {
        case "download":
            guard let repository = object["repo"] as? String,
                  let rawDone = jsonInt64(object["done"]),
                  let total = jsonInt64(object["total"]),
                  total > 0 else { return nil }
            let done = min(max(rawDone, 0), total)
            self = .download(repository: repository, done: done, total: total)

        case "prepared":
            self = .prepared

        case "removed":
            guard let bytes = jsonInt64(object["bytes"]) else { return nil }
            self = .removed(bytes: bytes)

        case "error":
            guard let message = object["message"] as? String else { return nil }
            let kind: String?
            if let rawKind = object["kind"], !(rawKind is NSNull) {
                guard let string = rawKind as? String else { return nil }
                kind = string
            } else {
                kind = nil
            }
            self = .failure(kind: kind, message: message)

        default:
            return nil
        }
    }
}

public struct InstalledModel: Identifiable, Hashable, Sendable {
    public let id: String
    public let size: Int64
    public let isComplete: Bool

    public init(id: String, size: Int64, isComplete: Bool) {
        self.id = id
        self.size = size
        self.isComplete = isComplete
    }

    public var repository: String {
        guard let colon = id.firstIndex(of: ":") else { return id }
        return String(id[..<colon])
    }

    public var variant: String? {
        guard let colon = id.firstIndex(of: ":") else { return nil }
        return String(id[id.index(after: colon)...])
    }

    public static func list(_ text: String) -> [InstalledModel] {
        var models: [InstalledModel] = []

        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }

            let columns = splitColumns(line)
            guard columns.count == 3 || columns.count == 4 else { continue }

            let id = columns[0]
            let idParts = id.split(separator: "/", omittingEmptySubsequences: false)
            guard idParts.count == 2,
                  !idParts[0].isEmpty,
                  !idParts[1].isEmpty,
                  id.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
                  isCommitList(columns[2]),
                  let size = parseGB(columns[1]) else { continue }

            let complete: Bool
            if columns.count == 4 {
                guard columns[3] == "files missing" else { continue }
                complete = false
            } else {
                complete = true
            }

            models.append(InstalledModel(id: id, size: size, isComplete: complete))
        }

        return models
    }
}

public struct ServeRecord: Hashable, Sendable {
    public enum Phase: String, Sendable {
        case starting, loading, warming, ready, recovering, failed
    }

    public let pid: Int32
    public let phase: Phase?
    public let progress: Double?
    public let failure: String?

    public init?(_ data: Data) {
        guard let object = jsonDictionary(data),
              let pidValue = jsonInt64(object["pid"]),
              pidValue > 0,
              let pid = Int32(exactly: pidValue),
              let phaseName = object["phase"] as? String else { return nil }

        let phase = Phase(rawValue: phaseName)
        self.pid = pid
        self.phase = phase

        if let phase, phase == .warming {
            self.progress = warmupProgress(object["warmup"])
        } else {
            self.progress = nil
        }

        if let phase, phase == .failed,
           let failureObject = object["failure"] as? [String: Any],
           let message = failureObject["message"] as? String {
            self.failure = message
        } else {
            self.failure = nil
        }
    }
}

public struct ServerStatus: Hashable, Sendable {
    /// The Neural Engine's part in reading prompts, all that Splash gives it to do.
    public enum NeuralEngine: Hashable, Sendable {
        case off, waiting, helping, stopped
    }

    /// Nil where the server does not tell.
    public let neuralEngine: NeuralEngine?
    /// Why, in Splash's words.
    public let neuralEngineReason: String?
    public let contextTokens: Int?
    public let memoryBytes: Int64?
    public let tokensPerSecond: Double?
    /// The speed at which prompts are read, without what the cache spares.
    public let readingTokensPerSecond: Double?
    public let tokensRead: Int64
    public let tokensWritten: Int64
    /// The share of the small model's proposals that the large one kept; nil before the first.
    public let keptProposals: Double?
    /// Tokens of all prompts, and those of them that the cache spared.
    public let promptTokens: Int64
    public let cachedTokens: Int64
    public let activeRequests: Int
    /// Those of them that have a number to follow them by.
    public let requests: [LiveRequest]
    /// How long ago the engine told all this, in seconds.
    public internal(set) var age: Double
    public let completedRequests: Int
    public let isReleased: Bool
    /// What stays on the SSD and is read when needed; nil where the server does not tell.
    public let bytesOnDisk: Int64?

    init(contextTokens: Int?, memoryBytes: Int64?, tokensPerSecond: Double?, readingTokensPerSecond: Double?, tokensRead: Int64, tokensWritten: Int64, keptProposals: Double?,
         promptTokens: Int64, cachedTokens: Int64, requests: [LiveRequest], completedRequests: Int, isReleased: Bool) {
        (neuralEngine, neuralEngineReason, bytesOnDisk, age) = (nil, nil, nil, 0)
        (self.contextTokens, self.memoryBytes, self.tokensPerSecond, self.readingTokensPerSecond) = (contextTokens, memoryBytes, tokensPerSecond, readingTokensPerSecond)
        (self.tokensRead, self.tokensWritten, self.keptProposals, self.promptTokens, self.cachedTokens) = (tokensRead, tokensWritten, keptProposals, promptTokens, cachedTokens)
        (self.requests, activeRequests, self.completedRequests, self.isReleased) = (requests, requests.count, completedRequests, isReleased)
    }

    /// Its age apart, which changes every time.
    func tellsTheSame(as other: ServerStatus?) -> Bool {
        guard var other else { return false }
        other.age = age
        return self == other
    }

    public init?(_ data: Data) {
        guard let object = jsonDictionary(data) else { return nil }

        let ane = object["ane_ffn"] as? [String: Any]
        self.neuralEngine = switch ane?["state"] as? String {
        case "off": .off
        case "stopped": .stopped
        case "split": (jsonInt64(ane?["split_commands"]) ?? 0) > 0 ? .helping : .waiting
        default: nil
        }
        self.neuralEngineReason = (ane?["reason"] as? String).flatMap { $0.isEmpty ? nil : $0 }

        let capabilities = object["capabilities"] as? [String: Any]
        let contextValue = capabilities.flatMap { jsonInt64($0["max_context_tokens"]) }
            ?? jsonInt64(object["maximum_context_tokens"])
        self.contextTokens = contextValue.flatMap { Int(exactly: $0) }

        let memoryActual = object["memory_actual"] as? [String: Any]
        self.memoryBytes = memoryActual.flatMap { jsonInt64($0["current_bytes"]) }

        let metrics = object["metrics"] as? [String: Any]
        let rawTokensPerSecond = metrics.flatMap { jsonDouble($0["decode_tokens_per_second"]) }
        if let rawTokensPerSecond, rawTokensPerSecond > 0 {
            self.tokensPerSecond = rawTokensPerSecond
        } else {
            self.tokensPerSecond = nil
        }

        let reading = metrics.flatMap { jsonDouble($0["prefill_tokens_per_second"]) } ?? 0
        self.readingTokensPerSecond = reading > 0 ? reading : nil
        self.tokensRead = metrics.flatMap { jsonInt64($0["prefill_input_tokens"]) } ?? 0
        self.tokensWritten = metrics.flatMap { jsonInt64($0["decode_output_tokens"]) } ?? 0
        let proposed = metrics.flatMap { jsonInt64($0["drafted_tokens"]) } ?? 0
        self.keptProposals = proposed > 0 ? metrics.flatMap { jsonDouble($0["draft_acceptance_rate"]) } : nil

        let cache = object["cache"] as? [String: Any]
        self.promptTokens = cache.flatMap { jsonInt64($0["prompt_tokens"]) } ?? 0
        self.cachedTokens = min(cache.flatMap { jsonInt64($0["reused_tokens"]) } ?? 0, promptTokens)

        let active = object["active_requests"] as? [Any] ?? []
        self.activeRequests = active.count
        self.requests = active.compactMap { item in
            guard let item = item as? [String: Any], let id = jsonInt64(item["id"]) else { return nil }
            func count(_ key: String) -> Int64 { max(jsonInt64(item[key]) ?? 0, 0) }
            let phase: LiveRequest.Phase = switch item["phase"] as? String {
            case "queued", "waiting_resources", "waiting_prefix": .waiting
            case "prefill": .reading
            default: .writing
            }
            return LiveRequest(id: id, phase: phase, prompt: count("prompt_tokens"), read: count("prompt_processed"), written: count("generated_tokens"),
                               age: max(jsonDouble(item["age_ms"]) ?? 0, 0) / 1000)
        }
        self.age = max((object["transport"] as? [String: Any]).flatMap { jsonDouble($0["status_age_ms"]) } ?? 0, 0) / 1000

        let requests = object["requests"] as? [String: Any]
        let completed = requests.flatMap { jsonInt64($0["completed"]) }
        self.completedRequests = completed.flatMap { Int(exactly: $0) } ?? 0

        let weights = object["weights"] as? [String: Any]
        self.isReleased = weights.flatMap { jsonBool($0["released"]) } ?? false

        // Each is null once it is in memory whole.
        if object["streamed_table"] == nil, object["streamed_experts"] == nil {
            self.bytesOnDisk = nil
        } else {
            let table = (object["streamed_table"] as? [String: Any]).flatMap { jsonInt64($0["table_bytes"]) } ?? 0
            let experts = object["streamed_experts"] as? [String: Any]
            func count(_ key: String) -> Int64 { experts.flatMap { jsonInt64($0[key]) } ?? 0 }
            let (away, overflow) = max(count("experts") - count("resident"), 0).multipliedReportingOverflow(by: max(count("slot_bytes"), 0))
            self.bytesOnDisk = overflow ? nil : max(table, 0).addingReportingOverflow(away).partialValue
        }
    }
}

private func jsonDictionary(_ data: Data) -> [String: Any]? {
    guard !data.isEmpty,
          let object = try? JSONSerialization.jsonObject(with: data, options: []),
          let dictionary = object as? [String: Any] else { return nil }
    return dictionary
}

// JSONSerialization represents booleans as NSNumber; the CF type check separates them.
private func isJSONBoolean(_ value: Any) -> Bool {
    guard let number = value as? NSNumber else { return false }
    return CFGetTypeID(number) == CFBooleanGetTypeID()
}

private func jsonInt64(_ value: Any?) -> Int64? {
    guard let value,
          !isJSONBoolean(value),
          let number = value as? NSNumber else { return nil }

    let type = String(cString: number.objCType)

    switch type {
    case "d", "f":
        let doubleValue = number.doubleValue
        guard doubleValue.isFinite,
              doubleValue.rounded(.towardZero) == doubleValue,
              doubleValue >= -9_223_372_036_854_775_808.0,
              doubleValue < 9_223_372_036_854_775_808.0 else { return nil }
        return Int64(doubleValue)

    case "C", "S", "I", "L", "Q":
        let unsigned = number.uint64Value
        return unsigned <= UInt64(Int64.max) ? Int64(unsigned) : nil

    default:
        return number.int64Value
    }
}

private func jsonDouble(_ value: Any?) -> Double? {
    guard let value,
          !isJSONBoolean(value),
          let number = value as? NSNumber else { return nil }
    let doubleValue = number.doubleValue
    return doubleValue.isFinite ? doubleValue : nil
}

private func jsonBool(_ value: Any?) -> Bool? {
    guard let value,
          isJSONBoolean(value),
          let number = value as? NSNumber else { return nil }
    return number.boolValue
}

private func warmupProgress(_ value: Any?) -> Double? {
    guard let warmup = value as? [String: Any],
          let steps = jsonInt64(warmup["steps"]),
          steps > 0 else { return nil }

    let done: Int64
    if let rawDone = warmup["steps_done"] {
        guard let parsedDone = jsonInt64(rawDone) else { return nil }
        done = parsedDone
    } else {
        done = 0
    }

    let ratio = Double(done) / Double(steps)
    return min(max(ratio, 0), 1)
}

// Two or more spaces delimit columns; single spaces stay inside a column.
private func splitColumns(_ line: String) -> [String] {
    var columns: [String] = []
    var current = ""
    var spaceRun = 0

    for character in line {
        if character == " " {
            spaceRun += 1
            continue
        }

        if spaceRun >= 2 {
            if !current.isEmpty { columns.append(current) }
            current = ""
        } else if spaceRun == 1, !current.isEmpty {
            current.append(" ")
        }

        spaceRun = 0
        current.append(character)
    }

    if !current.isEmpty { columns.append(current) }
    return columns
}

private func isCommitList(_ text: String) -> Bool {
    let commits = text.components(separatedBy: ", ")
    return commits.allSatisfy { commit in
        !commit.isEmpty && commit.allSatisfy { !$0.isWhitespace && $0 != "," }
    }
}

private func parseGB(_ column: String) -> Int64? {
    guard column.hasSuffix(" GB") else { return nil }
    let numberText = String(column.dropLast(3))
    guard isDecimal(numberText),
          let gigabytes = Double(numberText),
          gigabytes.isFinite else { return nil }

    let roundedBytes = (gigabytes * 1_000_000_000.0).rounded()
    guard roundedBytes.isFinite,
          roundedBytes >= 0,
          roundedBytes < 9_223_372_036_854_775_808.0 else { return nil }
    return Int64(roundedBytes)
}

private func isDecimal(_ text: String) -> Bool {
    let parts = text.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 1 || parts.count == 2 else { return false }
    return parts.allSatisfy { part in
        !part.isEmpty && part.allSatisfy { $0.isASCII && $0.isNumber }
    }
}
