import Foundation

/// A program to run, with all it needs.
public struct SplashCommand: Hashable, Sendable {
    public var program: URL
    public var arguments: [String]
    public var environment: [String: String]
    public var directory: URL
}

/// The Splash that Homebrew installed. It is only run, never changed.
public struct SplashRuntime: Hashable, Sendable {
    public static let installCommand = "brew install incoai/tap/splash"

    public let program: URL
    private let root: URL
    private let python: URL

    /// Homebrew's usual folders, or the one of `defaults write com.… HomebrewPrefix`.
    public static var prefixes: [String] {
        UserDefaults.standard.string(forKey: "HomebrewPrefix").map { [$0] } ?? ["/opt/homebrew", "/usr/local"]
    }

    /// Homebrew itself, which installs Splash.
    public static func homebrew(in prefixes: [String] = prefixes) -> URL? {
        prefixes.lazy.map { URL(filePath: $0).appending(path: "bin/brew") }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// Writes a script for the user's terminal, where Homebrew shows what it does and may ask for a password.
    public static func writeInstaller(in directory: URL, homebrew: URL) throws -> URL {
        try Shell.write("#!/bin/sh\nexec \(Shell.quoted(homebrew.path)) install incoai/tap/splash\n", as: "Splash.command", in: directory)
    }

    /// Homebrew's own list first: the formula may be newer than what it knows.
    public static func writeUpdater(in directory: URL, homebrew: URL) throws -> URL {
        let brew = Shell.quoted(homebrew.path)
        return try Shell.write("#!/bin/sh\n\(brew) update && exec \(brew) upgrade incoai/tap/splash\n", as: "Splash update.command", in: directory)
    }

    public static func find(in prefixes: [String] = prefixes) -> SplashRuntime? {
        prefixes.lazy.compactMap { SplashRuntime(prefix: URL(filePath: $0)) }.first
    }

    init?(prefix: URL) {
        program = prefix.appending(path: "bin/splash")
        root = prefix.appending(path: "opt/splash/libexec")
        python = root.appending(path: "python/bin/python3")
        let files = FileManager.default
        guard files.isExecutableFile(atPath: program.path), files.isExecutableFile(atPath: python.path),
              files.fileExists(atPath: root.appending(path: "install/models.py").path) else { return nil }
    }

    /// Homebrew links `opt/splash` to a folder named after the version.
    public var version: String? {
        let name = root.deletingLastPathComponent().resolvingSymlinksInPath().lastPathComponent
        return name.first?.isNumber == true ? name : nil
    }

    public func list() -> SplashCommand { command(program, ["list"]) }

    /// What Splash's own app runs to download: a model and its draft, with the progress as JSON lines.
    /// The token goes in the environment, where other users' `ps` does not show it.
    public func download(_ model: String, textOnly: Bool, token: String?) -> SplashCommand {
        var command = installer(["--model", model] + (textOnly ? ["--language-only"] : []) + ["prepare", "--json-progress"])
        if let token, !token.isEmpty { command.environment["HF_TOKEN"] = token }
        return command
    }

    public func remove(_ model: String) -> SplashCommand { installer(["--model", model, "remove"]) }

    /// Offline: a start never downloads. The server stops by itself once the process `owner` has ended.
    /// `files` are those of a model outside the Hugging Face cache: its GGUF or its folder, and its projector.
    /// `speedUp` is the folder of another small model than the family's: a folder needs no Hub, whatever the model.
    public func serve(_ model: String, files: (model: URL, projector: URL?)? = nil, speedUp: URL? = nil, port: Int, settings: ServeSettings, owner: Int32) -> SplashCommand {
        var arguments = settings.arguments(model: model, port: port) + ["--offline"]
        if let files {
            arguments += ["--model-dir", files.model.path]
            if let projector = files.projector, !settings.textOnly { arguments += ["--mmproj", projector.path] }
        }
        if let speedUp { arguments += ["--draft-model", speedUp.path] }
        var command = command(program, arguments)
        command.environment["SPLASH_APP_PID"] = String(owner)
        command.environment["HF_TOKEN"] = nil
        return command
    }

    /// Fetches the draft alone, which a local model needs and Splash never downloads at a start.
    public func fetchDraft(_ repository: String, token: String?) -> SplashCommand {
        var command = installer(["component", "--kind", "draft", "--repo", repository])
        if let token, !token.isEmpty { command.environment["HF_TOKEN"] = token }
        return command
    }

    private func installer(_ arguments: [String]) -> SplashCommand {
        command(python, ["-s", "-u", root.appending(path: "install/models.py").path] + arguments)
    }

    private func command(_ program: URL, _ arguments: [String]) -> SplashCommand {
        var environment = ProcessInfo.processInfo.environment
        // Bytecode would be written into Homebrew's folder.
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        environment["PYTHONNOUSERSITE"] = "1"
        return SplashCommand(program: program, arguments: arguments, environment: environment, directory: root)
    }
}
