import Foundation

/// The Hugging Face cache, where Splash leaves files behind.
///
/// Newer Hugging Face tools keep a file once for all models: a model's `blobs/NAME` is then a link to
/// `blobs/XX/HASH` beside the models, whose `HASH.refs` names the links to it, under the lock `HASH.lock`.
/// Splash 1.9 takes such a file for another tool's and never removes it.
struct HubCache: Sendable {
    let folder: URL

    init(folder: URL = Self.standard()) { self.folder = folder }

    static func standard(_ environment: [String: String] = ProcessInfo.processInfo.environment, home: URL = .homeDirectory) -> URL {
        if let hub = environment["HF_HUB_CACHE"], !hub.isEmpty { return URL(filePath: hub) }
        if let home = environment["HF_HOME"], !home.isEmpty { return URL(filePath: home).appending(path: "hub") }
        return home.appending(path: ".cache/huggingface/hub")
    }

    func home(_ repository: String) -> URL {
        folder.appending(path: "models--" + repository.replacing("/", with: "--"))
    }

    /// The files of the version last fetched.
    func snapshot(of repository: String) -> URL? {
        let home = home(repository)
        guard let version = try? String(contentsOf: home.appending(path: "refs/main"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              !version.isEmpty, !version.contains("/"), !version.hasPrefix(".") else { return nil }
        return home.appending(path: "snapshots/" + version)
    }

    /// The names of the blobs the snapshots of a model use.
    func used(by repository: String) -> Set<String> {
        let files = FileManager.default
        guard let entries = files.enumerator(at: home(repository).appending(path: "snapshots"), includingPropertiesForKeys: nil) else { return [] }
        return Set(entries.compactMap { entry in
            guard let entry = entry as? URL, let target = try? files.destinationOfSymbolicLink(atPath: entry.path) else { return nil }
            let url = URL(filePath: target)
            return url.deletingLastPathComponent().lastPathComponent == "blobs" ? url.lastPathComponent : nil
        })
    }

    /// Removes the shared files a model used `before`, and that neither it nor another model uses now.
    func release(_ before: Set<String>, of repository: String) {
        let files = FileManager.default, home = home(repository), store = folder.appending(path: "blobs")
        // The layout these rules are for.
        guard (try? String(contentsOf: store.appending(path: ".huggingface-shared-blobs"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) == "1" else { return }
        let shared = store.resolvingSymlinksInPath().path + "/"
        for name in before.subtracting(used(by: repository)) {
            let link = home.appending(path: "blobs/" + name)
            // A file of the model's own is Splash's to remove.
            guard (try? files.destinationOfSymbolicLink(atPath: link.path)) != nil else { continue }
            let file = link.resolvingSymlinksInPath()
            guard file.path.hasPrefix(shared) else { continue }
            Self.locked(URL(filePath: file.path + ".lock")) {
                guard (try? files.removeItem(at: link)) != nil else { return }
                let register = URL(filePath: file.path + ".refs")
                // Without its register, nothing tells who else uses the file: it stays.
                guard let links = try? String(contentsOf: register, encoding: .utf8) else { return }
                let isUsed = links.split(separator: "\n").contains { folder.appending(path: $0).resolvingSymlinksInPath().path == file.path }
                if !isUsed, (try? files.removeItem(at: file)) != nil { try? files.removeItem(at: register) }
            }
        }
        // What Splash does where it removed the last file itself.
        let isEmpty = ["snapshots", "blobs"].allSatisfy { (try? files.contentsOfDirectory(atPath: home.appending(path: $0).path))?.isEmpty ?? false }
        if !before.isEmpty, isEmpty { try? files.removeItem(at: home) }
    }

    /// Removes all there is of a repository, and the shared files only it used.
    func remove(_ repository: String) throws {
        guard HubClient.isID(repository) else { throw HubError.invalidID }
        let files = FileManager.default, home = home(repository), before = used(by: repository)
        guard files.fileExists(atPath: home.path) else { return }
        let snapshots = home.appending(path: "snapshots")
        if files.fileExists(atPath: snapshots.path) { try files.removeItem(at: snapshots) }
        release(before, of: repository)
        if files.fileExists(atPath: home.path) { try files.removeItem(at: home) }
    }

    /// Removes some of the models of a repository, which are links in its snapshots, and all of it with the last one.
    func remove(_ links: [URL], of repository: String) throws {
        guard HubClient.isID(repository) else { throw HubError.invalidID }
        let files = FileManager.default, home = home(repository), snapshots = home.appending(path: "snapshots"), before = used(by: repository)
        // By what they lead to: an older snapshot may use the same files.
        let targets = Set(links.compactMap { (try? files.destinationOfSymbolicLink(atPath: $0.path)).map { ($0 as NSString).lastPathComponent } })
        let entries = files.enumerator(at: snapshots, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        for entry in entries { if let target = try? files.destinationOfSymbolicLink(atPath: entry.path), targets.contains((target as NSString).lastPathComponent) { try files.removeItem(at: entry) } }
        let left = files.enumerator(at: snapshots, includingPropertiesForKeys: nil)?.contains { entry in
            guard let name = (entry as? URL)?.lastPathComponent.lowercased() else { return false }
            return name.hasSuffix(".gguf") && !name.contains("mmproj") || name.hasSuffix(".safetensors")
        } ?? false
        release(before, of: repository)
        guard left else { return try remove(repository) }
        for name in before.subtracting(used(by: repository)) {
            let blob = home.appending(path: "blobs/" + name)
            // `release` took care of the shared ones.
            if files.fileExists(atPath: blob.path), (try? files.destinationOfSymbolicLink(atPath: blob.path)) == nil { try files.removeItem(at: blob) }
        }
    }

    private func partials(of repository: String) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: home(repository).appending(path: "blobs"), includingPropertiesForKeys: [.fileSizeKey])) ?? []).filter { $0.lastPathComponent.hasSuffix(HubFetch.suffix) }
    }

    /// What came of the downloads of Kanonotan that did not end.
    func partial(of repository: String) -> Int64 { partials(of: repository).reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) } }

    func removePartials(of repository: String) throws {
        guard HubClient.isID(repository) else { throw HubError.invalidID }
        for file in partials(of: repository) { try FileManager.default.removeItem(at: file) }
        let home = home(repository)
        if (try? FileManager.default.contentsOfDirectory(atPath: home.appending(path: "blobs").path))?.isEmpty == true, !FileManager.default.fileExists(atPath: home.appending(path: "snapshots").path) { try FileManager.default.removeItem(at: home) }
    }

    /// Does nothing where another program holds the lock for long.
    private static func locked(_ lock: URL, _ work: () -> Void) {
        let file = open(lock.path, O_WRONLY | O_CREAT | O_NOFOLLOW, 0o666)
        guard file >= 0 else { return }
        defer { close(file) }
        for _ in 0..<50 {
            if flock(file, LOCK_EX | LOCK_NB) == 0 { return work() }
            usleep(100_000)
        }
    }
}
