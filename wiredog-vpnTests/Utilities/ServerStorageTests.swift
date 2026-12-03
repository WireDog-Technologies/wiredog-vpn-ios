import Testing
import Foundation
@testable import wiredog_vpn

/// What the app remembers about servers in the App Group. The tunnel extension reads the last
/// server and the tunnel options when iOS starts the VPN without the app.
@Suite(.serialized)
struct ServerStorageTests {

    private var shared: UserDefaults { UserDefaults(suiteName: Config.appGroupIdentifier) ?? .standard }

    private func reset() {
        for key in ["recentServers", "favoriteServers", ServerStorage.lastConnectedServerKey,
                    ServerStorage.lastConnectedGatewayKey, "tunnelIPv6Enabled", "tunnelBlockAds", "tunnelBlockMalware"] {
            shared.removeObject(forKey: key)
        }
    }

    @Test func lastServer_withAndWithoutGateway() {
        reset(); defer { reset() }
        #expect(ServerStorage.lastConnectedServer == nil)

        ServerStorage.setLastConnectedServer("il-chi-1", gatewayId: 7)
        #expect(ServerStorage.lastConnectedServer?.serverId == "il-chi-1")
        #expect(ServerStorage.lastConnectedServer?.gatewayId == 7)

        // A later connect to the shared network must not keep the old gateway.
        ServerStorage.setLastConnectedServer("nj-ewr-1")
        #expect(ServerStorage.lastConnectedServer?.serverId == "nj-ewr-1")
        #expect(ServerStorage.lastConnectedServer?.gatewayId == nil)
    }

    @Test func tunnelOptions_defaultOn_andRoundTrip() {
        reset(); defer { reset() }
        let defaults = ServerStorage.tunnelOptions
        #expect(defaults.ipv6Enabled && defaults.blockAds && defaults.blockMalware)

        ServerStorage.saveTunnelOptions(.init(ipv6Enabled: false, blockAds: false, blockMalware: true))
        let saved = ServerStorage.tunnelOptions
        #expect(saved.ipv6Enabled == false)
        #expect(saved.blockAds == false)
        #expect(saved.blockMalware == true)
    }

    @Test func recentServers_newestFirst_noDuplicates_atMostFive() throws {
        reset(); defer { reset() }
        let servers = MockData.servers
        try #require(servers.count >= 6)
        for server in servers.prefix(6) { ServerStorage.addRecentServer(server.id) }
        ServerStorage.addRecentServer(servers[3].id)

        let recent = ServerStorage.getRecentServers(from: servers).map(\.id)
        #expect(recent.count == 5)
        #expect(recent.first == servers[3].id)
        #expect(Set(recent).count == recent.count)
        #expect(!recent.contains(servers[0].id))
    }

    @Test func favorites_toggleOnAndOff() {
        reset(); defer { reset() }
        let id = MockData.servers[0].id
        #expect(!ServerStorage.isFavorite(id))
        ServerStorage.toggleFavorite(id)
        #expect(ServerStorage.isFavorite(id))
        #expect(ServerStorage.getFavoriteServers(from: MockData.servers).map(\.id) == [id])
        ServerStorage.toggleFavorite(id)
        #expect(!ServerStorage.isFavorite(id))
    }
}

/// The connection timer under the power button.
struct DurationFormatTests {
    @Test func formatsAsHoursMinutesSeconds() {
        #expect(TimeInterval(0).formattedHMS == "00:00:00")
        #expect(TimeInterval(59.9).formattedHMS == "00:00:59")
        #expect(TimeInterval(3661).formattedHMS == "01:01:01")
        #expect(TimeInterval(36_000 + 59 * 60).formattedHMS == "10:59:00")
    }
}
