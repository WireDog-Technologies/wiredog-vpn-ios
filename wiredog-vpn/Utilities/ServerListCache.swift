import Foundation

/// The last server list the backend returned, so the app has one to show without a network.
/// An organization's list names its own gateways, so it is cleared whenever the account signs out.
@MainActor
enum ServerListCache {
    private static let key = "savedServerList"

    /// Changes on every clear, so a response requested before a sign-out can be recognized and
    /// thrown away.
    private(set) static var generation = 0

    static func save(_ servers: [APIServer], to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(servers) {
            defaults.set(data, forKey: key)
        }
    }

    static func load(from defaults: UserDefaults = .standard) -> [APIServer]? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode([APIServer].self, from: data)
    }

    static func clear(from defaults: UserDefaults = .standard) {
        generation += 1
        defaults.removeObject(forKey: key)
    }
}
