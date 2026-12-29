import Foundation
@testable import KanonotanKit
import Testing

@Suite struct Profiles {
    private func settings(_ context: Int?) -> ServeSettings { var s = ServeSettings(); s.context = context; return s }

    @Test func eachProfileKeepsItsOwnSettings() {
        var profiles = ModelProfiles(), current = settings(1024)
        #expect(profiles.isEmpty && profiles.active == nil)
        profiles.add("  Agents ", from: current)
        #expect(profiles.active == "Agents" && profiles.names == ["Agents"])
        current = settings(65536)
        profiles.add("Long documents", from: current)
        current = settings(262_144)
        current = profiles.select("Agents", leaving: current)
        #expect(current == settings(65536) && profiles.names == ["Agents", "Long documents"])
        current = profiles.select(nil, leaving: current)
        #expect(current == settings(1024) && profiles.active == nil)
        current = profiles.select("Long documents", leaving: current)
        #expect(current == settings(262_144))
        // Unknown, or already in use: nothing moves.
        let before = profiles
        #expect(profiles.select("Nobody", leaving: current) == current && profiles.select("Long documents", leaving: current) == current && profiles == before)
        current = profiles.removeActive(current)
        #expect(current == settings(1024) && profiles.names == ["Agents"] && profiles.active == nil)
        #expect(profiles.removeActive(current) == current)
    }

    @Test func refusesAnEmptyOrTakenName() {
        var profiles = ModelProfiles()
        #expect(profiles.usable("  ") == nil)
        profiles.add("", from: settings(1024))
        #expect(profiles.isEmpty)
        profiles.add("Agents", from: settings(1024))
        #expect(profiles.usable("agents") == nil && profiles.usable("Agent") == "Agent")
    }

    @Test func areStoredWithTheSettings() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "settings.json")
        var profiles = ModelProfiles()
        profiles.add("Agents", from: settings(1024))
        // The profile in use may have the defaults, and must not be lost for it.
        try await SettingsStore(file: file).save(ServeSettings(), profiles: profiles, for: "a/b")
        let store = SettingsStore(file: file)
        #expect(await store.models() == ["a/b"])
        #expect(await store.profiles(for: "a/b") == profiles)
        try await store.save(settings(2048), for: "a/b")
        #expect(await SettingsStore(file: file).profiles(for: "a/b") == profiles)
        try await store.save(settings(2048), profiles: ModelProfiles(), for: "a/b")
        #expect(try !String(contentsOf: file, encoding: .utf8).contains("profiles"))
        // A file from before the profiles.
        try Data(#"{"version":1,"models":{"o/ld":{"context":2048}}}"#.utf8).write(to: file)
        #expect(await SettingsStore(file: file).profiles(for: "o/ld").isEmpty)
    }
}

@Suite struct Releases {
    private let formula = #"  url "https://github.com/incoai/splash/releases/download/1.10.0/splash-1.10.0-arm64-macos26.tar.gz""#

    @Test func readsTheVersionOfTheFormula() async throws {
        #expect(SplashRelease.version(in: formula) == "1.10.0")
        #expect(SplashRelease.version(in: "url \"https://example.com/releases/download/9.9/x\"") == nil)
        let text = formula
        let latest = try await SplashRelease.latest { request in
            #expect(request.url?.host() == SplashRelease.host && request.value(forHTTPHeaderField: "Authorization") == nil)
            return (Data(text.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        #expect(latest == "1.10.0")
        await #expect(throws: URLError.self) {
            try await SplashRelease.latest { (Data(), HTTPURLResponse(url: $0.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!) }
        }
    }

    @Test func comparesNumbersNotText() {
        #expect(SplashRelease.isNewer("1.10.0", than: "1.9.3") && !SplashRelease.isNewer("1.9.3", than: "1.10"))
        #expect(!SplashRelease.isNewer("1.9", than: "1.9.0") && !SplashRelease.isNewer("1.9.0", than: "1.9"))
        // Homebrew adds the revision of a formula after an underscore.
        #expect(!SplashRelease.isNewer("1.9.3", than: "1.9.3_1") && SplashRelease.isNewer("1.9.4", than: "1.9.3_1"))
    }

    @Test func findsTheInstalledVersion() throws {
        let prefix = URL.temporaryDirectory.appending(path: UUID().uuidString), files = FileManager.default
        defer { try? files.removeItem(at: prefix) }
        let root = prefix.appending(path: "Cellar/splash/1.9.3/libexec")
        for folder in ["bin", "opt"] { try files.createDirectory(at: prefix.appending(path: folder), withIntermediateDirectories: true) }
        for folder in ["python/bin", "install"] { try files.createDirectory(at: root.appending(path: folder), withIntermediateDirectories: true) }
        for program in [prefix.appending(path: "bin/splash"), root.appending(path: "python/bin/python3"), root.appending(path: "install/models.py")] {
            #expect(files.createFile(atPath: program.path, contents: Data(), attributes: [.posixPermissions: 0o755]))
        }
        try files.createSymbolicLink(atPath: prefix.appending(path: "opt/splash").path, withDestinationPath: "../Cellar/splash/1.9.3")
        #expect(SplashRuntime(prefix: prefix)?.version == "1.9.3")
        let script = try SplashRuntime.writeUpdater(in: prefix, homebrew: URL(filePath: "/opt/home brew/bin/brew"))
        #expect(try String(contentsOf: script, encoding: .utf8) == "#!/bin/sh\n'/opt/home brew/bin/brew' update && exec '/opt/home brew/bin/brew' upgrade incoai/tap/splash\n")
    }
}
