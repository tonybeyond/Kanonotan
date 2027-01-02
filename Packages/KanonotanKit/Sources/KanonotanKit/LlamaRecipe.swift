import Foundation

/// A llama.cpp made for one architecture, where the official one does not know it yet.
/// Kanonotan never takes another address or revision than those written here, each tried with a real model.
public struct LlamaRecipe: Hashable, Identifiable, Sendable {
    /// The architecture, as GGUF files name it.
    public let id: String
    public let title: String
    public let author: String
    public let repository: URL
    /// The whole name of a commit: git then checks that it gets these very sources.
    public let revision: String
    /// How many times the model may go through its looped layers, and what its author recommends.
    public let loops: ClosedRange<Int>
    public let usualLoops: Int
    /// Small requests, such as the title of a session, else think for minutes.
    public let usualThinking: Int

    public static let all = [
        LlamaRecipe(id: "dory2", title: "Dory 2", author: "NVIDIA", repository: URL(string: "https://github.com/shan18/llama.cpp")!,
                    revision: "c7a2009584dce855eb7dece379010e89f1ceb521", loops: 1...4, usualLoops: 2, usualThinking: 2048),
    ]

    public static func of(_ architecture: String?) -> LlamaRecipe? { all.first { $0.id == architecture } }

    public var page: URL { repository.appending(path: "tree").appending(path: revision) }

    private var name: String { "\(id)-\(revision.prefix(10))" }

    /// What was built of this revision, among the engines of the app.
    public func runtime(in engines: URL) -> LlamaRuntime? { LlamaRuntime(recipe: self, program: engines.appending(path: name).appending(path: "llama-server")) }

    public func remove(from engines: URL) throws {
        let folder = engines.appending(path: name)
        if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
    }

    /// A script for the user's terminal: it gets the sources, then builds them closed, without the network, without
    /// reading the user's folders and without writing outside its own.
    public func writeInstaller(in directory: URL, engines: URL, homebrew: URL?) throws -> URL {
        try Shell.write(installer(engines: engines, homebrew: homebrew), as: "llama.cpp for \(title).command", in: directory)
    }

    func installer(engines: URL, homebrew: URL?) -> String {
        """
        #!/bin/sh
        set -eu
        engines=\(Shell.quoted(engines.path))
        brew=\(homebrew.map { Shell.quoted($0.path) } ?? "")
        if ! xcrun --find clang >/dev/null 2>&1; then
          echo "The command line tools of Xcode are needed. macOS now offers to install them: run this again afterwards."
          xcode-select --install || true
          exit 1
        fi
        # One in the user's folders could not be read below.
        cmake=$(command -v cmake || true)
        case "$(realpath "$cmake" 2>/dev/null)" in ""|/Users/*) cmake= ;; esac
        if [ -z "$cmake" ] && [ -n "$brew" ]; then
          "$brew" install cmake
          cmake=$("$brew" --prefix cmake)/bin/cmake
        fi
        [ -x "$cmake" ] || { echo "cmake is needed: brew install cmake"; exit 1; }

        work=$(cd "$(mktemp -d)" && pwd -P)
        trap 'rm -rf "$work"' EXIT
        mkdir "$work/src" "$work/home" "$work/tmp"
        cd "$work/src"
        export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
        git init -q
        git fetch -q --depth 1 \(Shell.quoted(repository.absoluteString)) \(revision)
        git checkout -q --detach FETCH_HEAD
        [ "$(git rev-parse HEAD)" = \(revision) ] || { echo "These are not the expected sources."; exit 1; }

        cat > "$work/closed.sb" <<'END'
        (version 1)
        (allow default)
        (deny network*)
        (deny file-read* (subpath "/Users"))
        (deny file-write* (require-not (require-any (subpath (param "WORK")) (subpath "/private/var/folders") (subpath "/dev"))))
        END
        closed() { env -i HOME="$work/home" TMPDIR="$work/tmp" PATH=/usr/bin:/bin:/usr/sbin:/sbin sandbox-exec -D WORK="$work" -f "$work/closed.sb" "$@"; }
        closed "$cmake" -S "$work/src" -B "$work/build" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DGGML_METAL_EMBED_LIBRARY=ON \\
          -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_EXAMPLES=OFF -DLLAMA_BUILD_APP=OFF -DLLAMA_BUILD_UI=OFF -DLLAMA_USE_PREBUILT_UI=OFF -DLLAMA_OPENSSL=OFF
        closed "$cmake" --build "$work/build" --target llama-server --parallel "$(sysctl -n hw.perflevel0.physicalcpu)"
        closed "$work/build/bin/llama-server" --version

        mkdir -p "$engines/\(name)"
        cp "$work/build/bin/llama-server" "$engines/\(name)/llama-server.new"
        mv "$engines/\(name)/llama-server.new" "$engines/\(name)/llama-server"
        echo
        echo "Done: Kanonotan can now run \(title). You can close this window."

        """
    }

    /// What the model wants, as its author gives it; the user's own settings come first.
    func arguments(_ settings: ServeSettings) -> [String] {
        let invalid = settings.problems
        func isLeft(_ value: Any?, _ problem: ServeSettings.Problem) -> Bool { value == nil || invalid.contains(problem) }
        let chosen = settings.loops.flatMap { loops.contains($0) ? $0 : nil } ?? usualLoops
        var args = ["--override-kv", "\(id).num_loops=int:\(chosen),\(id).recurrent_kv_cache_mode=str:per_loop", "--flash-attn", "on", "--no-context-shift", "--batch-size", "512", "--ubatch-size", "512"]
        if isLeft(settings.concurrentRequests, .concurrentRequests) { args += ["--parallel", "1"] }
        if isLeft(settings.temperature, .temperature) { args += ["--temp", "1.0"] }
        if isLeft(settings.topP, .topP) { args += ["--top-p", "0.95"] }
        if isLeft(settings.topK, .topK) { args += ["--top-k", "0"] }
        if isLeft(settings.minP, .minP) { args += ["--min-p", "0"] }
        if settings.reasoningEffort != "none", isLeft(settings.thinkingBudget, .thinkingBudget) { args += ["--reasoning-budget", String(usualThinking)] }
        return args
    }
}

extension LlamaRuntime {
    /// Closed while it serves: it reaches no other computer, reads in the user's folders only itself and the model, and writes nothing there.
    static func closed(_ program: URL, _ files: [URL]) -> [String] {
        let real = Set(([program] + files).flatMap { [$0.path, $0.resolvingSymlinksInPath().path, realpath($0.path, nil).map { path in defer { free(path) }; return String(cString: path) } ?? $0.path] }).sorted()
        let allowed = real.indices.map { "(literal (param \"FILE\($0)\"))" }.joined(separator: " ")
        let profile = """
        (version 1)
        (allow default)
        (deny network-outbound)
        (deny file-read* (subpath "/Users"))
        (allow file-read-metadata (subpath "/Users"))
        (allow file-read* \(allowed))
        (deny file-write* (require-not (require-any (subpath "/private/var/folders") (subpath "/dev"))))
        """
        return ["/usr/bin/sandbox-exec"] + real.enumerated().flatMap { ["-D", "FILE\($0.offset)=\($0.element)"] } + ["-p", profile]
    }
}
