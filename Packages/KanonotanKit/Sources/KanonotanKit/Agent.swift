import Foundation

/// The coding agents Kanonotan opens on the server, with the settings Splash gives them.
public enum Agent: String, CaseIterable, Identifiable, Sendable {
    case claude, opencode, hermes

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .claude: "Claude Code"
        case .opencode: "OpenCode"
        case .hermes: "Hermes"
        }
    }

    public func command(program: String = "splash", port: Int) -> String {
        Shell.quoted(program) + " \(rawValue) --port \(port)"
    }

    /// A script for the user's terminal. Their own shell runs it, as a login one, so that it finds the agent.
    public func script(program: URL, port: Int, folder: URL) -> String {
        """
        #!/bin/sh
        cd \(Shell.quoted(folder.path)) || exit 1
        exec "${SHELL:-/bin/zsh}" -lic \(Shell.quoted("exec " + command(program: program.path, port: port)))

        """
    }

    /// Writes the script where only this user can change it, and returns it.
    public func writeScript(in directory: URL, program: URL, port: Int, folder: URL) throws -> URL {
        try Shell.write(script(program: program, port: port, folder: folder), as: "\(title).command", in: directory)
    }
}

public enum Shell {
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
