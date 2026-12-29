import Foundation
import Observation

/// What a test or a comparison found, kept to be read again.
public struct Measure: Codable, Identifiable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case speed, tools, comparison }

    public var id = UUID()
    public var date = Date.now
    public let kind: Kind
    public let model: String
    /// Nil for the usual settings.
    public let profile: String?
    /// In tokens per second.
    public var reading: Double?
    public var writing: Double?
    /// Until the first word, in seconds.
    public var wait: Double?
    public var tools: ToolScore?
    public var question: String?
    public var answer: String?

    public init(kind: Kind, model: String, profile: String?) { (self.kind, self.model, self.profile) = (kind, model, profile) }

    /// Nil for one that has nothing to tell.
    public init?(_ entry: Comparison.Entry, question: String) {
        guard entry.answer != nil || entry.tools != nil else { return nil }
        self.init(kind: .comparison, model: entry.model, profile: entry.profile)
        (writing, wait, tools, self.question, answer) = (entry.answer?.writingSpeed, entry.answer?.wait, entry.tools, question, entry.answer?.text)
    }
}

@MainActor @Observable public final class MeasureHistory {
    /// The latest first.
    public private(set) var measures: [Measure] = []
    public private(set) var problem: String?
    private let file: URL
    static let limit = 300

    public init(file: URL) {
        self.file = file
        guard let data = try? Data(contentsOf: file) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do { measures = try decoder.decode([Measure].self, from: data) } catch {
            // Kept aside, not written over.
            let aside = file.appendingPathExtension("damaged")
            try? FileManager.default.removeItem(at: aside)
            try? FileManager.default.moveItem(at: file, to: aside)
        }
    }

    public func add(_ new: [Measure]) {
        guard !new.isEmpty else { return }
        measures = Array((new + measures).prefix(Self.limit))
        save()
    }

    public func remove(_ ids: Set<Measure.ID>) {
        measures.removeAll { ids.contains($0.id) }
        save()
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoder.encode(measures).write(to: file, options: .atomic)
            problem = nil
        } catch { problem = error.localizedDescription }
    }
}
