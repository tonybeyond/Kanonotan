import Foundation

public enum HubError: Error, Hashable, Sendable {
    case invalidID
    /// The token is missing, wrong or expired.
    case unauthorized
    /// The model's terms must be accepted on its page first.
    case gated
    case notFound
    case rateLimited
    case http(Int)
}

/// Reads the Hugging Face Hub. The token goes to huggingface.co over HTTPS only.
public struct HubClient: Sendable {
    public typealias Load = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    static let host = "huggingface.co"
    private let token: String?
    private let load: Load

    public init(token: String?, load: @escaping Load = HubClient.network) {
        self.token = token
        self.load = load
    }

    public func search(_ text: String, limit: Int = 40) async throws -> [HubModel] {
        try await HubDecoding.models(get("/api/models", [
            ("search", text), ("sort", "downloads"), ("direction", "-1"), ("limit", String(limit)),
        ] + Self.fields))
    }

    public func model(_ id: String) async throws -> HubModel {
        try await HubDecoding.model(get("/api/models/" + checked(id), Self.fields))
    }

    public func files(_ id: String) async throws -> [HubFile] {
        try await HubDecoding.files(get("/api/models/" + checked(id) + "/tree/main", [("recursive", "1")]))
    }

    /// The name of the commit that `main` is at.
    func version(_ id: String) async throws -> String {
        struct Revision: Decodable { let sha: String }
        let sha = try await JSONDecoder().decode(Revision.self, from: get("/api/models/" + checked(id) + "/revision/main")).sha
        guard sha.wholeMatch(of: /[0-9a-f]{40}/) != nil else { throw HubError.notFound }
        return sha
    }

    func files(_ id: String, at version: String) async throws -> [HubFile] {
        try await HubDecoding.files(get("/api/models/" + checked(id) + "/tree/" + version, [("recursive", "1")]))
    }

    /// For a file too large to be held in memory.
    func request(_ path: String, of id: String, at version: String) throws -> URLRequest { try request("/" + checked(id) + "/resolve/" + version + "/" + path) }

    /// The model's own config.json, else that of the first model it derives from: GGUF repositories often have none.
    public func shape(of model: HubModel) async throws -> ModelShape? {
        for id in [model.id] + model.baseModels.prefix(1) {
            do {
                if let shape = try await ModelShape(configuration: get("/" + checked(id) + "/resolve/main/config.json")) { return shape }
            } catch is HubError {}
        }
        return nil
    }

    /// Whether a GGUF says that its weights are rotated, as the Bonsai ones are. It does before its vocabulary, so its start is enough.
    public func isRotated(_ file: HubFile, of id: String) async throws -> Bool {
        try await get("/" + checked(id) + "/resolve/main/" + file.path, first: 1 << 18).range(of: Data(EngineSupport.rotatedTableKey.utf8)) != nil
    }

    /// Throws `gated` or `unauthorized` where the token may not download the model.
    public func checkAccess(_ id: String) async throws {
        _ = try await get("/api/models/" + checked(id) + "/auth-check")
    }

    /// The name of the token's account.
    public func account() async throws -> String {
        struct Account: Decodable { let name: String }
        return try await JSONDecoder().decode(Account.self, from: get("/api/whoami-v2")).name
    }

    public static func page(_ id: String) -> URL? {
        isID(id) ? URL(string: "https://\(host)/\(id)") : nil
    }

    static func isID(_ id: String) -> Bool {
        id.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._-]*\/[A-Za-z0-9][A-Za-z0-9._-]*/) != nil && !id.contains("..")
    }

    private static let fields = ["gated", "downloads", "likes", "lastModified", "tags", "config", "gguf", "cardData"].map { ("expand[]", $0) }

    private func checked(_ id: String) throws -> String {
        guard Self.isID(id) else { throw HubError.invalidID }
        return id
    }

    private func request(_ path: String, _ query: [(String, String)] = []) throws -> URLRequest {
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = Self.host
        parts.path = path
        if !query.isEmpty { parts.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) } }
        guard let url = parts.url else { throw HubError.invalidID }
        var request = URLRequest(url: url, timeoutInterval: 30)
        if let token, !token.isEmpty { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        return request
    }

    private func get(_ path: String, _ query: [(String, String)] = [], first bytes: Int? = nil) async throws -> Data {
        var request = try request(path, query)
        if let bytes { request.setValue("bytes=0-\(bytes - 1)", forHTTPHeaderField: "Range") }
        let (data, response) = try await load(request)
        if let problem = Self.problem(response) { throw problem }
        return data
    }

    static func problem(_ response: HTTPURLResponse) -> HubError? {
        switch response.statusCode {
        case 200..<300: nil
        case _ where response.value(forHTTPHeaderField: "X-Error-Code") == "GatedRepo": .gated
        case 401: .unauthorized
        case 403: .gated
        case 404: .notFound
        case 429: .rateLimited
        default: .http(response.statusCode)
        }
    }

    public static let network: Load = { request in
        if request.value(forHTTPHeaderField: "Range") != nil {
            // Stopped at once if the server sends the whole model instead of its start.
            let (bytes, response) = try await session.bytes(for: request, delegate: Redirects())
            guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            guard response.statusCode != 200 else { bytes.task.cancel(); throw URLError(.dataLengthExceedsMaximum) }
            return (try await bytes.reduce(into: Data()) { $0.append($1) }, response)
        }
        let (data, response) = try await session.data(for: request, delegate: Redirects())
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, response)
    }

    /// Nothing kept on disk: responses to a token stay private.
    private static let session = URLSession(configuration: .ephemeral)

    /// Files are served by other hosts, which must not see the token.
    final class Redirects: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            Self.cleaned(request)
        }

        static func cleaned(_ request: URLRequest) -> URLRequest? {
            guard request.url?.scheme == "https" else { return nil }
            var request = request
            if request.url?.host() != HubClient.host { request.setValue(nil, forHTTPHeaderField: "Authorization") }
            return request
        }
    }
}
