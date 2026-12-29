import Foundation

/// The version of Splash that Homebrew would install now, read from its formula. Asked only where the user wants it.
public enum SplashRelease {
    public static let host = "raw.githubusercontent.com"
    static let formula = "https://\(host)/incoai/homebrew-tap/HEAD/Formula/splash.rb"
    /// The one Kanonotan was tried with.
    public static let tried = "1.9.3"

    public static func latest(load: HubClient.Load = HubClient.network) async throws -> String {
        guard let url = URL(string: formula) else { throw URLError(.badURL) }
        let (data, response) = try await load(URLRequest(url: url, timeoutInterval: 20))
        guard response.statusCode == 200, let version = version(in: String(decoding: data, as: UTF8.self)) else { throw URLError(.badServerResponse) }
        return version
    }

    static func version(in formula: String) -> String? {
        formula.firstMatch(of: /url "https:\/\/github\.com\/incoai\/splash\/releases\/download\/v?(\d+(?:\.\d+)*)\//).map { String($0.1) }
    }

    /// 1.10 comes after 1.9.
    public static func isNewer(_ one: String, than other: String) -> Bool {
        func numbers(_ version: String) -> [Int] {
            var all = version.split(separator: ".").map { Int($0.prefix(while: \.isNumber)) ?? 0 }
            while all.last == 0 { all.removeLast() }
            return all
        }
        return numbers(other).lexicographicallyPrecedes(numbers(one))
    }
}
