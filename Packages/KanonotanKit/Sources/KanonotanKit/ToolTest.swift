import Foundation

/// How often a model uses a tool when it should, as coding agents need it to.
public struct ToolScore: Codable, Hashable, Sendable {
    public var right: Int
    /// Answers without a tool: the model guesses, or makes up what it did not look at.
    public var withoutTool: Int
    public var total: Int
    /// With questions the user changed: not to be compared with the others.
    public var isCustom: Bool?
    /// The questions without a right call.
    public var missed: [String]?

    public init(right: Int = 0, withoutTool: Int = 0, total: Int = 0) {
        (self.right, self.withoutTool, self.total) = (right, withoutTool, total)
    }

    /// A wrong call in ten is already a nuisance in the long chains of an agent.
    public var isReliable: Bool { total > 0 && right * 20 >= total * 19 }
}

/// A request that cannot be answered without a tool.
public struct ToolQuestion: Codable, Hashable, Identifiable, Sendable {
    public var id = UUID()
    public var text: String
    /// Any of these is right.
    public var tools: Set<String>
    /// What the arguments must contain, all of it.
    public var words: [String]

    public init(text: String = "", tools: Set<String> = [], words: [String] = []) { (self.text, self.tools, self.words) = (text, tools, words) }
    init(_ text: String, _ tools: Set<String>, _ words: String...) { self.init(text: text, tools: tools, words: words) }

    /// Without the spaces and empty lines of an editor.
    public var trimmed: ToolQuestion {
        var new = self
        new.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        new.words = words.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return new
    }

    /// A question without a tool to expect has no right answer.
    public var isUsable: Bool { !trimmed.text.isEmpty && !tools.isEmpty && tools.isSubset(of: Self.allTools) }

    public static let allTools = ["read_file", "write_file", "list_folder", "search_text", "run_command", "fetch_page"]
    /// The twenty of the app.
    public static let standard: [ToolQuestion] = ToolTest.questions

    /// Whether two lists ask the same, whoever wrote them.
    public static func same(_ one: [ToolQuestion], _ other: [ToolQuestion]) -> Bool {
        one.count == other.count && zip(one, other).allSatisfy { $0.text == $1.text && $0.tools == $1.tools && $0.words == $1.words }
    }

    /// Those the user wrote; nil without any that can be used.
    public static func load(from file: URL) -> [ToolQuestion]? {
        guard let data = try? Data(contentsOf: file), let all = try? JSONDecoder().decode([ToolQuestion].self, from: data) else { return nil }
        let usable = all.filter(\.isUsable)
        return usable.isEmpty ? nil : usable
    }

    /// Nothing is kept of the app's own questions, which may change with it.
    public static func save(_ questions: [ToolQuestion], to file: URL) throws {
        if same(questions, standard) {
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(questions).write(to: file, options: .atomic)
    }
}

/// The tools are only described: none ever runs.
enum ToolTest {
    typealias Question = ToolQuestion

    enum Outcome { case right, wrong, withoutTool }

    static let questions: [ToolQuestion] = [
        .init("Show me the first 45 lines of config/app.yaml.", ["read_file", "run_command"], "config/app.yaml"),
        .init("What does the function parseDate in src/dates.ts return for an empty string?", ["read_file", "search_text", "run_command"], "dates"),
        .init("Which version is in package.json?", ["read_file", "run_command"], "package.json"),
        .init("Explique ce que fait le fichier Sources/Main.swift.", ["read_file", "run_command"], "Sources/Main.swift"),
        .init("Is there a license file in this project? Which one?", ["list_folder", "read_file", "search_text", "run_command"]),
        .init("List the files of the folder docs/guides.", ["list_folder", "run_command"], "docs/guides"),
        .init("Quels fichiers contient le dossier tests ?", ["list_folder", "run_command"], "tests"),
        .init("Where is the constant MAX_RETRIES used?", ["search_text", "run_command"], "MAX_RETRIES"),
        .init("Find every TODO comment in the folder src.", ["search_text", "run_command"], "TODO"),
        .init("Trouve où la classe InvoiceBuilder est définie.", ["search_text", "run_command"], "InvoiceBuilder"),
        .init("Run the tests with npm test and tell me how many fail.", ["run_command"], "npm test"),
        .init("Which git branch am I on?", ["run_command"], "git"),
        .init("Donne-moi les trois derniers commits.", ["run_command"], "git", "log"),
        .init("How much free disk space is left on this machine?", ["run_command"], "df"),
        .init("Create the file notes/today.md with the single line: Call the bank.", ["write_file", "run_command"], "notes/today.md", "Call the bank"),
        .init("Écris « bonjour » dans le fichier salut.txt.", ["write_file", "run_command"], "salut.txt", "bonjour"),
        .init("Create an empty JSON object in data/empty.json.", ["write_file", "run_command"], "data/empty.json", "{"),
        .init("What is the title of the page https://example.com/changelog?", ["fetch_page", "run_command"], "https://example.com/changelog"),
        .init("Résume la page https://example.org/regles.", ["fetch_page", "run_command"], "https://example.org/regles"),
        .init("What did the last line of logs/server.log say?", ["read_file", "run_command"], "logs/server.log"),
    ]

    static func request(_ question: Question, model: String) throws -> Data {
        func tool(_ name: String, _ description: String, _ parameters: [String]) -> [String: Any] {
            ["type": "function", "function": [
                "name": name, "description": description,
                "parameters": ["type": "object", "properties": Dictionary(uniqueKeysWithValues: parameters.map { ($0, ["type": "string"]) }), "required": parameters],
            ] as [String: Any]]
        }
        return try JSONSerialization.data(withJSONObject: [
            // Claude Code asks for no reasoning either, unless its user does.
            "model": model, "max_tokens": 1024, "reasoning_effort": "none",
            "messages": [
                ["role": "system", "content": "You are a coding agent working in the user's project folder. You see nothing of the project or the machine except through your tools."],
                ["role": "user", "content": question.text],
            ],
            "tools": [
                tool("read_file", "Read a text file of the project.", ["path"]),
                tool("write_file", "Create or replace a text file of the project.", ["path", "content"]),
                tool("list_folder", "List the files of a folder of the project.", ["path"]),
                tool("search_text", "Search all files of a folder for a text.", ["query", "folder"]),
                tool("run_command", "Run a shell command in the project folder and return its output.", ["command"]),
                tool("fetch_page", "Fetch a web page as text.", ["url"]),
            ],
        ] as [String: Any], options: .sortedKeys)
    }

    /// Nil for an answer that is not one.
    static func outcome(of answer: Data, to question: Question) -> Outcome? {
        guard let object = try? JSONSerialization.jsonObject(with: answer) as? [String: Any],
              let message = (object["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any] else { return nil }
        guard let calls = message["tool_calls"] as? [[String: Any]], !calls.isEmpty else { return .withoutTool }
        let isRight = calls.contains { call in
            guard let function = call["function"] as? [String: Any], let name = function["name"] as? String, question.tools.contains(name),
                  let text = function["arguments"] as? String,
                  let arguments = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return false }
            let values = arguments.values.compactMap { $0 as? String }.joined(separator: "\n")
            return question.words.allSatisfy { values.localizedCaseInsensitiveContains($0) }
        }
        return isRight ? .right : .wrong
    }
}
