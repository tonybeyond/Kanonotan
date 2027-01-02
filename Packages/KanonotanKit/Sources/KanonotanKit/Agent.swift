import Foundation

/// The coding agents Kanonotan opens on the server, with the settings Splash gives them.
public enum Agent: String, CaseIterable, Identifiable, Sendable {
    case claude, opencode, codex, hermes, pi

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .claude: "Claude Code"
        case .opencode: "OpenCode"
        case .codex: "Codex"
        case .hermes: "Hermes"
        case .pi: "Pi"
        }
    }

    public func command(program: String = "splash", port: Int) -> String {
        Shell.quoted(program) + " \(rawValue) --port \(port)"
    }

    /// Adds Kanonotan's tools to the agent, for all the user's projects.
    public func toolsCommand(program: String) -> String {
        let scope = switch self {
        case .claude: "--scope user "
        case .opencode: "--global "
        case .codex, .hermes, .pi: ""
        }
        return "\(rawValue) mcp add \(scope)kanonotan -- \(Shell.quoted(program)) mcp"
    }

    /// For a server that is not Splash's. Nil for an agent that only Splash sets up.
    public func directCommand(port: Int, context: Int, others: [(name: String, context: Int?)] = []) -> String? {
        RemoteAgent(address: "http://127.0.0.1:\(port)", key: "kanonotan", context: context, others: others).command(for: self)
    }

    /// A script for the user's terminal. Their own shell runs it, as a login one, so that it finds the agent.
    public func script(program: URL, port: Int, folder: URL) -> String { script("exec " + command(program: program.path, port: port), folder: folder) }

    private func script(_ command: String, folder: URL) -> String {
        """
        #!/bin/sh
        cd \(Shell.quoted(folder.path)) || exit 1
        exec "${SHELL:-/bin/zsh}" -lic \(Shell.quoted(command))

        """
    }

    /// Nil as for `directCommand`.
    public func writeDirectScript(in directory: URL, port: Int, context: Int, folder: URL) throws -> URL? {
        try directCommand(port: port, context: context).map { try Shell.write(script($0, folder: folder), as: "\(title).command", in: directory) }
    }

    /// Writes the script where only this user can change it, and returns it.
    public func writeScript(in directory: URL, program: URL, port: Int, folder: URL) throws -> URL {
        try Shell.write(script(program: program, port: port, folder: folder), as: "\(title).command", in: directory)
    }
}

public enum Shell {
    /// What a variable is in the user's terminal, which an app opened from the Finder does not see.
    /// Their shell reads its own settings to tell; one that takes too long is stopped.
    @MainActor public static func value(of name: String, shell: URL = user, wait: Duration = .seconds(5)) async -> String? {
        let mark = "kanonotan:" + name + "="
        let ask = SplashCommand(program: shell, arguments: ["-ilc", "printf '\\n\(mark)%s\\n' \"$\(name)\""], environment: ProcessInfo.processInfo.environment, directory: .homeDirectory)
        guard let program = try? Program(ask) else { return nil }
        let answer = Task { () -> String? in
            for await line in program.lines where line.hasPrefix(mark) { return String(line.dropFirst(mark.count)) }
            return nil
        }
        let limit = Task {
            try await Task.sleep(for: wait)
            answer.cancel()
            program.kill()
        }
        let value = await answer.value
        limit.cancel()
        return value.flatMap { $0.isEmpty ? nil : $0 }
    }

    public static var user: URL { URL(filePath: getpwuid(getuid()).flatMap { $0.pointee.pw_shell }.map { String(cString: $0) } ?? "/bin/zsh") }

    /// Writes a script where only this user can change it, and returns it.
    static func write(_ script: String, as name: String, in directory: URL) throws -> URL {
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = directory.appending(path: name)
        try Data(script.utf8).write(to: file, options: .atomic)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        return file
    }

    public static func quoted(_ word: String) -> String {
        word.wholeMatch(of: /[A-Za-z0-9_.:\/=-]+/) != nil ? word : "'" + word.replacing("'", with: #"'\''"#) + "'"
    }
}
