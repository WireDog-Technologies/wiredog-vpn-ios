import Foundation

class ServerStorage {
    private static let recentServersKey = "recentServers"
    private static let favoriteServersKey = "favoriteServers"
    private static let maxRecentServers = 5

    // Read by the WireDogTunnel extension when it needs to originate its own connect (e.g. the
    // tunnel started standalone from iOS Settings > VPN rather than through the app).
    static let lastConnectedServerKey = "lastConnectedServerId"

    // Use App Group for sharing with Network Extension
    private static var userDefaults: UserDefaults {
        UserDefaults(suiteName: Config.appGroupIdentifier) ?? .standard
    }

    // Read by the extension next to lastConnectedServerKey: which of the organization's named
    // Dedicated IP gateways the last connection used (absent = shared network).
    static let lastConnectedGatewayKey = "lastConnectedGatewayId"

    static func setLastConnectedServer(_ serverId: String, gatewayId: Int? = nil) {
        userDefaults.set(serverId, forKey: lastConnectedServerKey)
        if let gatewayId {
            userDefaults.set(gatewayId, forKey: lastConnectedGatewayKey)
        } else {
            userDefaults.removeObject(forKey: lastConnectedGatewayKey)
        }
    }

    /// The server the last connect used, which a start without the app reconnects to.
    static var lastConnectedServer: (serverId: String, gatewayId: Int?)? {
        guard let serverId = userDefaults.string(forKey: lastConnectedServerKey) else { return nil }
        let gatewayId = userDefaults.integer(forKey: lastConnectedGatewayKey)
        return (serverId, gatewayId > 0 ? gatewayId : nil)
    }

    /// Tunnel toggles shared with the extension, which reads the same key names (TunnelStorage).
    struct TunnelOptions {
        var ipv6Enabled = true
        var blockAds = true
        var blockMalware = true
    }

    static var tunnelOptions: TunnelOptions {
        func read(_ key: String) -> Bool { userDefaults.object(forKey: key) as? Bool ?? true }
        return TunnelOptions(
            ipv6Enabled: read("tunnelIPv6Enabled"),
            blockAds: read("tunnelBlockAds"),
            blockMalware: read("tunnelBlockMalware")
        )
    }

    static func saveTunnelOptions(_ options: TunnelOptions) {
        userDefaults.set(options.ipv6Enabled, forKey: "tunnelIPv6Enabled")
        userDefaults.set(options.blockAds, forKey: "tunnelBlockAds")
        userDefaults.set(options.blockMalware, forKey: "tunnelBlockMalware")
    }

    static func addRecentServer(_ serverId: String) {
        var recentIds = getRecentServerIds()

        // Remove if already exists (to move it to front)
        recentIds.removeAll { $0 == serverId }

        // Add to front (FIFO)
        recentIds.insert(serverId, at: 0)

        // Keep only last 5
        if recentIds.count > maxRecentServers {
            recentIds = Array(recentIds.prefix(maxRecentServers))
        }

        saveRecentServerIds(recentIds)
    }

    static func getRecentServers(from servers: [Server]) -> [Server] {
        let recentIds = getRecentServerIds()
        return recentIds.compactMap { id in
            servers.first { $0.id == id }
        }
    }

    private static func getRecentServerIds() -> [String] {
        guard let data = userDefaults.data(forKey: recentServersKey) else {
            return []
        }

        if let ids = try? JSONDecoder().decode([String].self, from: data) {
            return ids
        }
        return []
    }

    private static func saveRecentServerIds(_ ids: [String]) {
        if let data = try? JSONEncoder().encode(ids) {
            userDefaults.set(data, forKey: recentServersKey)
        }
    }

    static func toggleFavorite(_ serverId: String) {
        var favorites = getFavoriteIds()

        if favorites.contains(serverId) {
            favorites.removeAll { $0 == serverId }
        } else {
            favorites.append(serverId)
        }

        saveFavoriteIds(favorites)
    }

    static func isFavorite(_ serverId: String) -> Bool {
        return getFavoriteIds().contains(serverId)
    }

    static func getFavoriteServers(from servers: [Server]) -> [Server] {
        let favoriteIds = getFavoriteIds()
        return servers.filter { favoriteIds.contains($0.id) }
    }

    private static func getFavoriteIds() -> [String] {
        guard let data = userDefaults.data(forKey: favoriteServersKey) else {
            return []
        }

        if let ids = try? JSONDecoder().decode([String].self, from: data) {
            return ids
        }
        return []
    }

    private static func saveFavoriteIds(_ ids: [String]) {
        if let data = try? JSONEncoder().encode(ids) {
            userDefaults.set(data, forKey: favoriteServersKey)
        }
    }
}
