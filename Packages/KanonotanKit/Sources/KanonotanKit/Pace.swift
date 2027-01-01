import Foundation

/// How fast a model works on its computer, in seconds for each token.
public struct Pace: Hashable, Sendable {
    public let read: Double
    public let write: Double

    public init(read: Double, write: Double) { (self.read, self.write) = (read, write) }

    /// For a computer that has not been measured, or did not answer in time: about what one that is out of memory does.
    static let feared = Pace(read: 0.05, write: 0.5)

    /// Asks it to read a text it has never seen, then to write a little. Nil where one of the two says nothing.
    static func measure(_ member: Fleet.Member, _ health: NodeHealth) -> Pace? {
        let mark = UUID().uuidString.prefix(8)
        let text = (0..<60).map { "Note \(mark)-\($0): task \($0 * 7 % 13) is done." }.joined(separator: " ")
        // A server frees the memory of a model that nobody uses: this one brings it back, and its time says nothing.
        guard time("Answer OK.", 1, "prompt_tokens", member, health) != nil else { return nil }
        guard let read = time(text + " Answer OK.", 1, "prompt_tokens", member, health), let write = time("Describe a harbour in the rain.", 48, "completion_tokens", member, health) else { return nil }
        return Pace(read: read, write: write)
    }

    /// The seconds for each token of the kind that `count` names.
    private static func time(_ text: String, _ limit: Int, _ count: String, _ member: Fleet.Member, _ health: NodeHealth) -> Double? {
        let body: [String: Any] = ["model": health.model, "max_tokens": limit, "temperature": 0, "stream": false, "messages": [["role": "user", "content": text]]]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        let start = ContinuousClock.now
        guard let (status, answer) = Wire.ask("/v1/chat/completions", data, of: member, seconds: 60), status == 200 else { return nil }
        let taken = (ContinuousClock.now - start) / .seconds(1)
        let usage = (try? JSONSerialization.jsonObject(with: answer) as? [String: Any])?["usage"] as? [String: Any]
        guard let tokens = (usage?[count] as? NSNumber)?.doubleValue, tokens >= 1 else { return nil }
        return taken / tokens
    }
}
