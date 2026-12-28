import Foundation
import KanonotanKit
import Observation

@Observable final class AppModel {
    enum Loading: Equatable { case idle, running, failed(String) }

    let mac = MacCapacity.current()
    let store = SettingsStore(file: .applicationSupportDirectory.appending(path: "Kanonotan/settings.json"))
    private let tokens = TokenStore(service: "Kanonotan")

    var query = ""
    private(set) var results: [HubModel] = []
    private(set) var searching = Loading.idle
    private(set) var hasToken = false
    private var token: String?

    init() {
        token = try? tokens.token()
        hasToken = token != nil
    }

    var hub: HubClient { HubClient(token: token) }

    func search() async {
        let text = query.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { (results, searching) = ([], .idle); return }
        searching = .running
        do {
            // Waits for a pause in the typing; the next keystroke cancels this task.
            try await Task.sleep(for: .milliseconds(350))
            let found = try await hub.search(text).filter { $0.format != .other }
            try Task.checkCancellation()
            (results, searching) = (found, .idle)
        } catch {
            if !Task.isCancelled { searching = .failed(Self.words(error)) }
        }
    }

    /// Checks the token with the Hub before keeping it; returns its account.
    func connect(_ new: String) async throws -> String {
        let new = new.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = try await HubClient(token: new).account()
        try tokens.save(new)
        (token, hasToken) = (new, true)
        return name
    }

    func disconnect() throws {
        try tokens.save(nil)
        (token, hasToken) = (nil, false)
    }

    static func words(_ error: any Error) -> String {
        switch error {
        case HubError.unauthorized: String(localized: "Hugging Face refused the token.")
        case HubError.gated: String(localized: "This model asks you to accept its terms first.")
        case HubError.notFound: String(localized: "Hugging Face does not have this model.")
        case HubError.rateLimited: String(localized: "Too many requests. Try again in a few minutes.")
        case HubError.http(let code): String(localized: "Hugging Face answered with error \(code).")
        case is TokenStore.Failure: String(localized: "The keychain refused the token.")
        default: error.localizedDescription
        }
    }
}
