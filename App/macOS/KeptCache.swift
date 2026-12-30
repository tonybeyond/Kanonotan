import KanonotanKit
import SwiftUI

/// The size of what the models read and kept on the SSD, and a way to delete it.
struct KeptCacheSettings: View {
    @Environment(AppModel.self) private var app
    @State private var size: Int64?
    @State private var problem: String?

    var body: some View {
        Section {
            LabeledContent("Size") {
                Text(verbatim: size?.formatted(.byteCount(style: .file, spellsOutZero: false)) ?? "–")
                Button("Delete") {
                    do { try FileManager.default.removeItem(at: ServeSettings.keptCache); problem = nil } catch { problem = error.localizedDescription }
                    Task { await measure() }
                }
                .disabled(size ?? 0 == 0 || app.server.isRunning || app.comparison.isRunning)
                .help("Stop the model first.")
            }
            if let problem { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
        } header: {
            Text("Kept cache")
        } footer: {
            Text("What your models read and keep from one start to the next, where their settings ask for it. Splash encrypts it, and deletes what was not used for 14 days.")
        }
        .task(id: app.server.isRunning) { await measure() }
    }

    private func measure() async { size = await Self.size(of: ServeSettings.keptCache) }

    @concurrent private static func size(of folder: URL) async -> Int64 {
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.totalFileAllocatedSizeKey])
        var total: Int64 = 0
        while let file = files?.nextObject() as? URL { total += Int64((try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0) }
        return total
    }
}
