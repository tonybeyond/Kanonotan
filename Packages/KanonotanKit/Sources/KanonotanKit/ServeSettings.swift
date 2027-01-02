import Foundation

public struct ServeSettings: Codable, Hashable, Sendable {
    public var context: Int?
    public var memoryLimitGB: Int?
    public var cachePrecision: String?
    public var concurrentRequests: Int?
    public var textOnly: Bool
    /// Nil: where this Mac has the room.
    public var wholeInMemory: Bool?
    public var neuralEngine: Bool
    public var idleReleaseMinutes: Int?
    public var diskCacheGB: Int?
    /// What the model read stays on the SSD from one start to the next.
    public var keepsCache: Bool
    public var temperature: Double?
    public var topP: Double?
    public var topK: Int?
    public var minP: Double?
    public var reasoningEffort: String?
    /// The effort goes for every request, whatever it asks.
    public var effortForAll: Bool
    public var thinkingBudget: Int?
    /// A repository or a folder, as `SpeedUpModel` reads it; nil for the one Splash has for the family.
    public var speedUpModel: String?
    /// Nil: Splash where it runs the model, else llama.cpp.
    public var engine: Engine?
    /// How many times a looped model goes through its layers. Nil: what its author recommends.
    public var loops: Int?

    public init() {
        context = nil
        memoryLimitGB = nil
        cachePrecision = nil
        concurrentRequests = nil
        textOnly = false
        wholeInMemory = nil
        neuralEngine = true
        idleReleaseMinutes = nil
        diskCacheGB = nil
        keepsCache = false
        temperature = nil
        topP = nil
        topK = nil
        minP = nil
        reasoningEffort = nil
        effortForAll = false
        thinkingBudget = nil
        speedUpModel = nil
        engine = nil
        loops = nil
    }

    private enum CodingKeys: String, CodingKey, Sendable {
        case context
        case memoryLimitGB
        case cachePrecision
        case concurrentRequests
        case textOnly
        case wholeInMemory
        case neuralEngine
        case idleReleaseMinutes
        case diskCacheGB
        case keepsCache
        case temperature
        case topP
        case topK
        case minP
        case reasoningEffort
        case effortForAll
        case thinkingBudget
        case speedUpModel
        case engine
        case loops
    }

    /// Until 0.6, a yes or nothing.
    private enum OldKeys: String, CodingKey { case expertsInMemory }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        context = try container.decodeIfPresent(Int.self, forKey: .context)
        memoryLimitGB = try container.decodeIfPresent(Int.self, forKey: .memoryLimitGB)
        cachePrecision = try container.decodeIfPresent(String.self, forKey: .cachePrecision)
        concurrentRequests = try container.decodeIfPresent(Int.self, forKey: .concurrentRequests)
        textOnly = try container.decodeIfPresent(Bool.self, forKey: .textOnly) ?? false
        wholeInMemory = try container.decodeIfPresent(Bool.self, forKey: .wholeInMemory)
            ?? (decoder.container(keyedBy: OldKeys.self).decodeIfPresent(Bool.self, forKey: .expertsInMemory) == true ? true : nil)
        neuralEngine = try container.decodeIfPresent(Bool.self, forKey: .neuralEngine) ?? true
        idleReleaseMinutes = try container.decodeIfPresent(Int.self, forKey: .idleReleaseMinutes)
        diskCacheGB = try container.decodeIfPresent(Int.self, forKey: .diskCacheGB)
        keepsCache = try container.decodeIfPresent(Bool.self, forKey: .keepsCache) ?? false
        temperature = try container.decodeIfPresent(Double.self, forKey: .temperature)
        topP = try container.decodeIfPresent(Double.self, forKey: .topP)
        topK = try container.decodeIfPresent(Int.self, forKey: .topK)
        minP = try container.decodeIfPresent(Double.self, forKey: .minP)
        reasoningEffort = try container.decodeIfPresent(String.self, forKey: .reasoningEffort)
        effortForAll = try container.decodeIfPresent(Bool.self, forKey: .effortForAll) ?? false
        thinkingBudget = try container.decodeIfPresent(Int.self, forKey: .thinkingBudget)
        speedUpModel = try container.decodeIfPresent(String.self, forKey: .speedUpModel)
        // One that a later version may know does not spoil the rest.
        engine = try container.decodeIfPresent(String.self, forKey: .engine).flatMap(Engine.init)
        loops = try container.decodeIfPresent(Int.self, forKey: .loops)
    }

    public enum Problem: String, Hashable, Sendable, CaseIterable {
        case context
        case memoryLimit
        case cachePrecision
        case concurrentRequests
        case idleRelease
        case diskCache
        case temperature
        case topP
        case topK
        case minP
        case reasoningEffort
        case thinkingBudget
        case speedUpModel
    }

    public var problems: Set<Problem> {
        var result: Set<Problem> = []

        if let context, !(1024...4_194_304).contains(context) {
            result.insert(.context)
        }
        if let memoryLimitGB, !(4...1024).contains(memoryLimitGB) {
            result.insert(.memoryLimit)
        }
        if let cachePrecision, cachePrecision != "int8", cachePrecision != "bf16" {
            result.insert(.cachePrecision)
        }
        if let concurrentRequests, !(1...64).contains(concurrentRequests) {
            result.insert(.concurrentRequests)
        }
        if let idleReleaseMinutes, !(0...1440).contains(idleReleaseMinutes) {
            result.insert(.idleRelease)
        }
        if let diskCacheGB, !(0...2048).contains(diskCacheGB) {
            result.insert(.diskCache)
        }
        if let temperature {
            if !temperature.isFinite || temperature < 0 || temperature > 2 {
                result.insert(.temperature)
            }
        }
        if let topP {
            if !topP.isFinite || topP <= 0 || topP > 1 {
                result.insert(.topP)
            }
        }
        if let topK, !(0...1000).contains(topK) {
            result.insert(.topK)
        }
        if let minP {
            if !minP.isFinite || minP < 0 || minP > 1 {
                result.insert(.minP)
            }
        }
        if let reasoningEffort {
            if reasoningEffort != "none", !Reasoning.all.contains(reasoningEffort) { result.insert(.reasoningEffort) }
        }
        if let thinkingBudget, !(0...1_000_000).contains(thinkingBudget) {
            result.insert(.thinkingBudget)
        }
        if let speedUpModel, SpeedUpModel(speedUpModel) == nil {
            result.insert(.speedUpModel)
        }

        return result
    }

    /// Without an effort the model does not know: Splash refuses to start a Flint with one.
    public func suiting(_ reasoning: Reasoning?) -> ServeSettings {
        guard let reasoning, let reasoningEffort, !reasoning.choices.contains(reasoningEffort) else { return self }
        var settings = self
        (settings.reasoningEffort, settings.effortForAll) = (nil, false)
        return settings
    }

    /// The name every model answers to, so that a client keeps its settings when the model changes. The model's own works too.
    public static let clientName = "kanonotan"

    /// The name a Lima virtual machine gives this Mac. Splash refuses the names it is not told, and stays closed to the network.
    public static let virtualMachineHost = "host.lima.internal"

    /// Apart from Splash's own, so that the app can tell its size and delete it.
    public static let keptCache = URL.cachesDirectory.appending(path: "Kanonotan/kept-cache")

    public func arguments(model: String, port: Int) -> [String] {
        var args = ["serve", "--model", model, "--port", String(port), "--no-webui", "--allowed-host", Self.virtualMachineHost]
        args += ["--served-model-name", Self.clientName, "--announce-served-name"]
        let invalid = problems

        if let context, !invalid.contains(.context) {
            args.append("--max-context")
            args.append(String(context))
        }
        if let memoryLimitGB, !invalid.contains(.memoryLimit) {
            args.append("--max-memory")
            args.append("\(memoryLimitGB)G")
        }
        if let cachePrecision, !invalid.contains(.cachePrecision) {
            args.append("--kv-format")
            args.append(cachePrecision)
        }
        if let concurrentRequests, !invalid.contains(.concurrentRequests) {
            args.append("--max-concurrent-requests")
            args.append(String(concurrentRequests))
        }
        if textOnly {
            args.append("--language-only")
        }
        if wholeInMemory == true {
            // Splash can leave two parts on the SSD: the experts, and the large token table of a few models, such as Qwen4-35B-A3B.
            args += ["--expert-memory", "off", "--ple-memory", "off"]
        }
        if !neuralEngine {
            args.append("--disable-ane")
        }
        if let idleReleaseMinutes, !invalid.contains(.idleRelease) {
            args.append("--idle-release")
            args.append(idleReleaseMinutes == 0 ? "off" : "\(idleReleaseMinutes)m")
        }
        if let diskCacheGB, !invalid.contains(.diskCache) {
            args.append("--max-cache-disk")
            args.append(diskCacheGB == 0 ? "0" : "\(diskCacheGB)G")
        }
        // Splash refuses to keep a cache that is turned off.
        if keepsCache, diskCacheGB != 0 { args += ["--persistent-cache", "--cache-dir", Self.keptCache.path] }
        if let temperature, !invalid.contains(.temperature) {
            args.append("--sampling-default")
            args.append("temperature=\(Self.formatDouble(temperature))")
        }
        if let topP, !invalid.contains(.topP) {
            args.append("--sampling-default")
            args.append("top_p=\(Self.formatDouble(topP))")
        }
        if let topK, !invalid.contains(.topK) {
            args.append("--sampling-default")
            args.append("top_k=\(topK)")
        }
        if let minP, !invalid.contains(.minP) {
            args.append("--sampling-default")
            args.append("min_p=\(Self.formatDouble(minP))")
        }
        if let reasoningEffort, !invalid.contains(.reasoningEffort) {
            args.append(effortForAll ? "--reasoning-effort" : "--default-reasoning-effort")
            args.append(reasoningEffort)
        }
        if let thinkingBudget, !invalid.contains(.thinkingBudget) {
            args.append("--thinking-token-budget")
            args.append(String(thinkingBudget))
        }

        return args
    }

    private static func formatDouble(_ value: Double) -> String {
        if value == 0 {
            return "0"
        }

        let text = String(value)
        guard let exponentIndex = text.firstIndex(where: { $0 == "e" || $0 == "E" }) else {
            return text.hasSuffix(".0") ? String(text.dropLast(2)) : text
        }

        let mantissa = String(text[..<exponentIndex])
        var exponentText = String(text[text.index(after: exponentIndex)...])
        if exponentText.hasPrefix("+") {
            exponentText.removeFirst()
        }
        guard let exponent = Int(exponentText) else {
            return text
        }

        var body = mantissa
        var sign = ""
        if body.hasPrefix("-") {
            sign = "-"
            body.removeFirst()
        } else if body.hasPrefix("+") {
            body.removeFirst()
        }

        let parts = body.split(separator: ".", omittingEmptySubsequences: false)
        guard let first = parts.first, parts.count <= 2 else {
            return text
        }

        let integerPart = String(first)
        let fractionalPart = parts.count == 2 ? String(parts[1]) : ""
        let digits = integerPart + fractionalPart
        let position = integerPart.count + exponent

        let raw: String
        if position <= 0 {
            raw = "0." + String(repeating: "0", count: -position) + digits
        } else if position >= digits.count {
            raw = digits + String(repeating: "0", count: position - digits.count)
        } else {
            let splitIndex = digits.index(digits.startIndex, offsetBy: position)
            raw = String(digits[..<splitIndex]) + "." + String(digits[splitIndex...])
        }

        let normalized = Self.trimmingFractionZeros(raw)
        return normalized == "0" ? "0" : sign + normalized
    }

    private static func trimmingFractionZeros(_ text: String) -> String {
        guard let dotIndex = text.firstIndex(of: ".") else {
            return text
        }

        let fractionStart = text.index(after: dotIndex)
        var end = text.endIndex
        while end > fractionStart {
            let previous = text.index(before: end)
            if text[previous] == "0" {
                end = previous
            } else {
                break
            }
        }

        var result = String(text[..<end])
        if result.hasSuffix(".") {
            result.removeLast()
        }
        return result
    }
}

private struct StoreFile: Codable, Sendable {
    var version: Int
    var models: [String: ServeSettings]
    /// Since 0.8, for the models that have some.
    var profiles: [String: ModelProfiles]?
}

public actor SettingsStore {
    private let file: URL
    private var loaded = false
    private var settingsByModel: [String: ServeSettings] = [:]
    private var profilesByModel: [String: ModelProfiles] = [:]
    private var damagedFilePending = false

    public init(file: URL) {
        self.file = file
    }

    public func settings(for model: String) -> ServeSettings {
        loadIfNeeded()
        return settingsByModel[model] ?? ServeSettings()
    }

    public func profiles(for model: String) -> ModelProfiles {
        loadIfNeeded()
        return profilesByModel[model] ?? ModelProfiles()
    }

    /// Without `profiles`, those of the model stay.
    public func save(_ settings: ServeSettings, profiles: ModelProfiles? = nil, for model: String) throws {
        loadIfNeeded()

        var updatedProfiles = profilesByModel
        if let profiles { updatedProfiles[model] = profiles.isEmpty ? nil : profiles }

        var updated = settingsByModel
        if settings == ServeSettings() {
            updated.removeValue(forKey: model)
        } else {
            updated[model] = settings
        }

        try persist(updated, updatedProfiles)
        (settingsByModel, profilesByModel) = (updated, updatedProfiles)
    }

    public func reset(_ model: String) throws {
        loadIfNeeded()

        var updated = settingsByModel
        updated.removeValue(forKey: model)
        var updatedProfiles = profilesByModel
        updatedProfiles.removeValue(forKey: model)

        try persist(updated, updatedProfiles)
        (settingsByModel, profilesByModel) = (updated, updatedProfiles)
    }

    public func models() -> [String] {
        loadIfNeeded()
        return Set(settingsByModel.keys).union(profilesByModel.keys).sorted()
    }

    private func loadIfNeeded() {
        guard !loaded else {
            return
        }
        loaded = true

        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: file.path) else {
            settingsByModel = [:]
            return
        }

        do {
            let data = try Data(contentsOf: file)
            let decoded = try JSONDecoder().decode(StoreFile.self, from: data)
            guard decoded.version == 1 else {
                settingsByModel = [:]
                damagedFilePending = true
                return
            }
            settingsByModel = decoded.models.filter { $0.value != ServeSettings() }
            profilesByModel = (decoded.profiles ?? [:]).filter { !$0.value.isEmpty }
        } catch {
            settingsByModel = [:]
            damagedFilePending = true
        }
    }

    private func persist(_ updated: [String: ServeSettings], _ profiles: [String: ModelProfiles]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(StoreFile(version: 1, models: updated, profiles: profiles.isEmpty ? nil : profiles))

        if damagedFilePending {
            try archiveDamagedFile()
        }

        let folder = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)

        if damagedFilePending {
            damagedFilePending = false
        }
    }

    private func archiveDamagedFile() throws {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: file.path) else {
            return
        }

        let damagedURL = URL(fileURLWithPath: file.path + ".damaged")
        if fileManager.fileExists(atPath: damagedURL.path) {
            try fileManager.removeItem(at: damagedURL)
        }
        try fileManager.moveItem(at: file, to: damagedURL)
    }
}
