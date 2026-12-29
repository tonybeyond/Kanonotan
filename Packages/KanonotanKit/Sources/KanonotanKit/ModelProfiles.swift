import Foundation

/// Several sets of settings for one model. The one in use lives with the model's settings, the others here.
public struct ModelProfiles: Codable, Hashable, Sendable {
    /// Nil for the usual settings, which have no name.
    public private(set) var active: String?
    /// The usual ones are under the empty name.
    private var others: [String: ServeSettings] = [:]

    public init() {}

    public var names: [String] {
        (others.keys.filter { !$0.isEmpty } + [active].compactMap(\.self)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    public var isEmpty: Bool { names.isEmpty }

    /// The name as it would be kept, or nil where it is empty or taken.
    public func usable(_ name: String) -> String? { usable(name, among: names) }

    /// The same for a new name of the profile in use, which may only change its capitals.
    public func usableForActive(_ name: String) -> String? { usable(name, among: names.filter { $0 != active }) }

    private func usable(_ name: String, among names: [String]) -> String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty || names.contains { $0.localizedCaseInsensitiveCompare(name) == .orderedSame } ? nil : name
    }

    /// A new profile that starts from the settings in use, and takes their place.
    public mutating func add(_ name: String, from current: ServeSettings) {
        guard let name = usable(name) else { return }
        others[active ?? ""] = current
        active = name
    }

    public mutating func renameActive(_ name: String) {
        if active != nil, let name = usableForActive(name) { active = name }
    }

    /// The settings of a profile that is not in use.
    public func settings(of name: String?) -> ServeSettings? { name == active ? nil : others[name ?? ""] }

    /// Keeps the settings in use under their name, and returns those of the other profile.
    public mutating func select(_ name: String?, leaving current: ServeSettings) -> ServeSettings {
        guard name != active, let chosen = others[name ?? ""] else { return current }
        others[active ?? ""] = current
        others[name ?? ""] = nil
        active = name
        return chosen
    }

    /// Forgets the profile in use and returns the usual settings.
    public mutating func removeActive(_ current: ServeSettings) -> ServeSettings {
        guard active != nil else { return current }
        active = nil
        return others.removeValue(forKey: "") ?? ServeSettings()
    }
}
