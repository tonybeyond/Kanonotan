import AppKit
import KanonotanKit
import SwiftUI

/// Why a model runs with llama.cpp, and what it then does without.
struct LlamaNote: View {
    let obstacle: EngineSupport.Obstacle
    var recipe: LlamaRecipe?

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Label("This model runs with llama.cpp", systemImage: "arrow.triangle.branch")
                if let recipe { Text("It is the version that \(recipe.author) made for \(recipe.title), built on this Mac. It is experimental: llama.cpp itself has not accepted it yet.").foregroundStyle(.secondary) }
                Text("Splash does not run it (\(obstacle.brief)). With llama.cpp, it has neither the Neural Engine, nor a speed-up model, nor a cache kept on the SSD. Hermes and Pi do not open on it.")
                    .foregroundStyle(.secondary)
                if recipe == nil { Text("Only its first start tells whether llama.cpp knows it.").foregroundStyle(.secondary) }
            }
        }
    }
}

/// Offered where it would run a model that Splash does not.
struct LlamaMissing: View {
    @Environment(AppModel.self) private var app
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("llama.cpp may run this model.", systemImage: "arrow.triangle.branch")
            Text("It is another engine, which knows more models than Splash. It is free, and installed with this command.").foregroundStyle(.secondary)
            Text(verbatim: LlamaRuntime.installCommand).font(.callout.monospaced()).textSelection(.enabled)
        }
        HStack {
            if let homebrew = SplashRuntime.homebrew() { Button("Install in Terminal") { problem = openScript { try app.llamaInstaller(homebrew) } } }
            CopyButton(title: "Copy Command", text: LlamaRuntime.installCommand)
            Button("Check Again") { Task { await app.refresh() } }
        }
        if let problem { Label(problem, systemImage: "exclamationmark.triangle") }
    }
}

/// Offered where a model only runs with a llama.cpp made for it.
struct RecipeMissing: View {
    @Environment(AppModel.self) private var app
    let recipe: LlamaRecipe
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("\(recipe.title) needs its own version of llama.cpp", systemImage: "hammer")
            Text("\(recipe.author) made it, and llama.cpp itself has not accepted it yet. Your Mac builds it in about a minute, from sources that Kanonotan names exactly. While it is built and when it runs, it cannot read your folders, apart from the model, nor reach other computers. It needs Xcode or its command line tools, and cmake, which Homebrew installs if it is missing.")
                .foregroundStyle(.secondary)
        }
        HStack {
            Button("Build in Terminal") { problem = openScript { try app.installer(recipe) } }
            Button("Check Again") { Task { await app.refresh() } }
            Link("See the Sources", destination: recipe.page)
        }
        if let problem { Label(problem, systemImage: "exclamationmark.triangle") }
    }
}

struct LlamaSettings: View {
    @Environment(AppModel.self) private var app
    @State private var problem: String?

    private var busy: Bool { app.server.isRunning && app.server.engine == .llama || app.comparison.isRunning }

    var body: some View {
        Section {
            LabeledContent("Installed version") {
                if let llama = app.llama { Text(verbatim: llama.version ?? "–") } else { Text("Not installed").foregroundStyle(.secondary) }
                if let homebrew = SplashRuntime.homebrew() {
                    if app.llama == nil {
                        Button("Install in Terminal") { problem = openScript { try app.llamaInstaller(homebrew) } }
                    } else {
                        Button("Update in Terminal") { problem = openScript { try app.llamaUpdater(homebrew) } }.disabled(busy)
                    }
                }
            }
            ForEach(LlamaRecipe.all.filter { app.recipes[$0.id] != nil }) { recipe in
                LabeledContent("Version for \(recipe.title)") {
                    Text(verbatim: app.recipes[recipe.id]?.version ?? "–")
                    Button("Remove") { do { try app.remove(recipe); problem = nil } catch { problem = AppModel.words(error) } }.disabled(busy)
                }
            }
            if let problem { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
        } header: {
            Text(verbatim: Engine.llama.title)
        } footer: {
            Text("A second engine, for the GGUF models on this Mac that Splash does not run. Kanonotan was tried with llama.cpp \(LlamaRuntime.tried).")
        }
    }
}

/// Opens it in the user's terminal; returns what went wrong.
@MainActor private func openScript(_ write: () throws -> URL) -> String? {
    do { return NSWorkspace.shared.open(try write()) ? nil : String(localized: "No app opens terminal scripts on this Mac.") } catch { return AppModel.words(error) }
}
