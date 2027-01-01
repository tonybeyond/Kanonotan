import CryptoKit
import Foundation

/// Copies a model into the user's own folder, as `OWNER/REPO/files`, and checks every byte before a file gets its name.
public struct ModelCopy: Sendable {
    public enum Failure: Error, Hashable, Sendable {
        case space(needed: Int64, free: Int64)
        /// Another file already has that name.
        case taken(String)
        /// The copy is not the original.
        case damaged(String)
        case changed(String)
        case sameFolder
    }

    struct Item: Hashable, Sendable { let source: URL; let target: URL; let size: Int64 }

    public let items: Int
    public let bytes: Int64
    let files: [Item]
    /// What goes to the Trash after a move.
    let originals: [URL]

    public init(_ model: LocalModel, to root: URL, others: [LocalModel] = []) throws {
        let parts = model.repository.split(separator: "/").map(String.init)
        guard parts.count == 2 else { throw CocoaError(.fileNoSuchFile) }
        let home = root.appending(path: parts[0]).appending(path: parts[1]).standardizedFileURL
        var pairs: [(URL, URL)]
        if let folder = model.folder {
            guard folder.resolvingSymlinksInPath() != home.resolvingSymlinksInPath() else { throw Failure.sameFolder }
            // The configuration last: without it, a folder half copied is no model.
            pairs = model.files.sorted { ($0.lastPathComponent == "config.json" ? 1 : 0, $0.path) < ($1.lastPathComponent == "config.json" ? 1 : 0, $1.path) }
                .map { ($0, home.appending(path: $0.lastPathComponent)) }
        } else {
            let stem = parts[1] + (model.variant.map { "-" + $0 } ?? "")
            pairs = model.place.kind == .ollama ? model.files.map { ($0, home.appending(path: stem + ".gguf")) }
                : model.files.map { ($0, home.appending(path: $0.lastPathComponent)) }
            if let projector = model.projector {
                pairs.insert((projector, home.appending(path: model.place.kind == .ollama ? "mmproj-" + stem + ".gguf" : projector.lastPathComponent)), at: 0)
            }
            guard pairs.allSatisfy({ $0.0.resolvingSymlinksInPath() != $0.1.resolvingSymlinksInPath() }) else { throw Failure.sameFolder }
        }
        originals = try Self.originals(of: model, others: others)
        files = try pairs.map { source, target in
            Item(source: source, target: target, size: Int64(try source.resolvingSymlinksInPath().resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0))
        }
        items = files.count
        bytes = files.reduce(0) { $0 + $1.size }
    }

    /// The files that are this model's alone.
    static func originals(of model: LocalModel, others: [LocalModel]) throws -> [URL] {
        if let folder = model.folder {
            // Something else in the folder stays where it is.
            let others = Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)).subtracting(model.files.map(\.lastPathComponent) + [".DS_Store"])
            return others.isEmpty ? [folder] : model.files
        }
        // The other variants beside it still need the projector.
        let shared = others.contains { $0.id != model.id && $0.projector == model.projector }
        return model.files + (shared ? [] : [model.projector].compactMap(\.self))
    }

    /// Runs off the main thread; a cancelled copy goes on from where it stopped.
    public func run(progress: @Sendable (Int64) -> Void) throws {
        let manager = FileManager.default
        guard let first = files.first else { return }
        let home = first.target.deletingLastPathComponent()
        try manager.createDirectory(at: home, withIntermediateDirectories: true)
        var done: Int64 = 0
        for file in files {
            try Task.checkCancellation()
            let base = done
            try copy(file) { progress(base + $0) }
            done += file.size
            progress(done)
        }
    }

    /// Only after `run`: every copy is there and was checked.
    public func removeOriginals(_ remove: (URL) throws -> Void = trash) throws {
        for file in files where Self.size(file.target) != file.size { throw Failure.damaged(file.target.lastPathComponent) }
        for original in originals { try remove(original) }
    }

    public static func trash(_ file: URL) throws { try FileManager.default.trashItem(at: file, resultingItemURL: nil) }

    private func copy(_ file: Item, progress: (Int64) -> Void) throws {
        let manager = FileManager.default, source = file.source.resolvingSymlinksInPath(), name = file.target.lastPathComponent
        if manager.fileExists(atPath: file.target.path) {
            // From a copy that was stopped, or something else of that name.
            guard Self.size(file.target) == file.size, try Self.digest(of: file.target) == Self.digest(of: source) else { throw Failure.taken(name) }
            return
        }
        let partial = file.target.deletingLastPathComponent().appending(path: "." + name + ".kanonotan-partial")
        // On one APFS disk the copy shares the blocks of the original: nothing to read, no space taken.
        if !manager.fileExists(atPath: partial.path), clonefile(source.path, partial.path, 0) == 0 {
            guard Self.size(partial) == file.size else { try? manager.removeItem(at: partial); throw Failure.damaged(name) }
            return try manager.moveItem(at: partial, to: file.target)
        }
        let before = try source.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        if !manager.fileExists(atPath: partial.path) { manager.createFile(atPath: partial.path, contents: nil) }
        let input = try FileHandle(forReadingFrom: source), output = try FileHandle(forUpdating: partial)
        defer { try? input.close(); try? output.close() }
        var kept = Int64(try output.seekToEnd())
        if kept > file.size { try output.truncate(atOffset: 0); kept = 0 }
        let free = try partial.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        let available = max(free.volumeAvailableCapacityForImportantUsage ?? 0, Int64(free.volumeAvailableCapacity ?? 0)), needed = file.size - kept
        guard available > needed + 1 << 30 else { throw Failure.space(needed: needed + 1 << 30, free: available) }

        // The whole original is read for its digest, also the part already copied.
        var hash = SHA256(), position: Int64 = 0
        while let chunk = try autoreleasepool(invoking: { try input.read(upToCount: 8 << 20) }), !chunk.isEmpty {
            try Task.checkCancellation()
            hash.update(data: chunk)
            let start = position
            position += Int64(chunk.count)
            if position > kept { try output.write(contentsOf: chunk.dropFirst(Int(max(kept - start, 0)))) }
            // Half the work: the copy is then read back.
            progress(position / 2)
        }
        try output.synchronize()
        let digest = hash.finalize()
        let after = try URL(filePath: source.path).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        guard position == file.size, before == after else { try? manager.removeItem(at: partial); throw Failure.changed(name) }
        guard try Self.digest(of: partial, progress: { progress((position + $0) / 2) }) == digest else { try? manager.removeItem(at: partial); throw Failure.damaged(name) }
        try manager.moveItem(at: partial, to: file.target)
    }

    private static func size(_ file: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int64
    }

    private static func digest(of file: URL, progress: (Int64) -> Void = { _ in }) throws -> SHA256.Digest {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        // From the disk, not from memory: this is what checks the copy.
        _ = fcntl(input.fileDescriptor, F_NOCACHE, 1)
        var hash = SHA256(), position: Int64 = 0
        while let chunk = try autoreleasepool(invoking: { try input.read(upToCount: 8 << 20) }), !chunk.isEmpty {
            try Task.checkCancellation()
            hash.update(data: chunk)
            position += Int64(chunk.count)
            progress(position)
        }
        return hash.finalize()
    }
}
