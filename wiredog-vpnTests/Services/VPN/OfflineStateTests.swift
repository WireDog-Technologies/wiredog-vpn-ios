import Testing
import Foundation
@testable import wiredog_vpn

struct TunnelHealthTests {
    private let start = Date(timeIntervalSince1970: 1_000_000)
    private func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    @Test func noStatisticsYet_isUndecided() {
        #expect(TunnelHealth().isHealthy(at: start, inGracePeriod: false) == nil)
    }

    @Test func pausedOnce_isIgnored_pausedTwice_isUnhealthyEvenInGracePeriod() {
        var health = TunnelHealth()
        health.record(handshake: at(0), isPaused: false, at: at(0))
        health.record(handshake: nil, isPaused: true, at: at(2))
        #expect(health.isHealthy(at: at(2), inGracePeriod: false) == true)
        health.record(handshake: nil, isPaused: true, at: at(4))
        #expect(health.isHealthy(at: at(4), inGracePeriod: true) == false)
    }

    @Test func noHandshake_isMeasuredFromFirstReply() {
        var health = TunnelHealth()
        for second in stride(from: 0.0, through: 14, by: 2) {
            health.record(handshake: nil, isPaused: false, at: at(second))
        }
        #expect(health.isHealthy(at: at(14), inGracePeriod: false) == true)
        health.record(handshake: nil, isPaused: false, at: at(16))
        #expect(health.isHealthy(at: at(16), inGracePeriod: false) == false)
    }

    @Test func recoveryAfterPause_needsANewHandshake() {
        var health = TunnelHealth()
        health.record(handshake: at(0), isPaused: false, at: at(0))
        health.record(handshake: nil, isPaused: true, at: at(2))
        health.record(handshake: nil, isPaused: true, at: at(4))

        health.record(handshake: nil, isPaused: false, at: at(6))
        #expect(health.isHealthy(at: at(6), inGracePeriod: false) == false)
        health.record(handshake: at(0), isPaused: false, at: at(8))
        #expect(health.isHealthy(at: at(8), inGracePeriod: false) == false)
        health.record(handshake: at(9), isPaused: false, at: at(10))
        #expect(health.isHealthy(at: at(10), inGracePeriod: false) == true)
    }

    @Test func staleHandshake_isUnhealthy() {
        var health = TunnelHealth()
        health.record(handshake: at(0), isPaused: false, at: at(0))
        #expect(health.isHealthy(at: at(189), inGracePeriod: false) == true)
        #expect(health.isHealthy(at: at(191), inGracePeriod: false) == false)
    }
}

struct VPNStatusPresentationTests {
    private func label(_ healthy: Bool, killSwitch: Bool) -> String {
        VPNStatusPresentation(state: .connected, isHealthy: healthy, isKillSwitchActive: killSwitch).text
    }

    @Test func connectedLabels() {
        #expect(label(true, killSwitch: true) == "PROTECTED")
        #expect(label(true, killSwitch: false) == "PROTECTED")
        #expect(label(false, killSwitch: true) == "PROTECTED (NO VPN)")
        #expect(label(false, killSwitch: false) == "CONNECTION ISSUE")
    }

    @Test func onlyUnhealthyStatesExplainThemselves() {
        #expect(VPNStatusPresentation(state: .connected, isHealthy: true, isKillSwitchActive: true).detail == nil)
        #expect(VPNStatusPresentation(state: .disconnected, isHealthy: false, isKillSwitchActive: true).detail == nil)
        #expect(VPNStatusPresentation(state: .connected, isHealthy: false, isKillSwitchActive: false).detail != nil)
    }
}

@Suite(.serialized)
@MainActor
struct ServerListCacheTests {
    private func servers() throws -> [APIServer] {
        let json = #"[{"id":"NJ-1","state":"New Jersey","stateCode":"NJ","city":"Newark","load":3,"gatewayId":7,"gatewayName":"Office"}]"#
        return try JSONDecoder().decode([APIServer].self, from: Data(json.utf8))
    }

    @Test func roundTripAndClear() throws {
        let defaults = try #require(UserDefaults(suiteName: "ServerListCacheTests"))
        defaults.removePersistentDomain(forName: "ServerListCacheTests")

        ServerListCache.save(try servers(), to: defaults)
        let loaded = try #require(ServerListCache.load(from: defaults)?.first)
        #expect(loaded.id == "NJ-1")
        #expect(loaded.gatewayId == 7)
        #expect(loaded.gatewayName == "Office")

        ServerListCache.save([], to: defaults)
        #expect(ServerListCache.load(from: defaults)?.isEmpty == true)

        let before = ServerListCache.generation
        ServerListCache.clear(from: defaults)
        #expect(ServerListCache.load(from: defaults) == nil)
        #expect(ServerListCache.generation > before)
    }

    private func signedInService(status: Int) -> AuthService {
        AuthServiceMockURLProtocol.reset()
        AuthServiceMockURLProtocol.configure(data: Data("{}".utf8), statusCode: status)
        let keychain = MockKeychainService()
        _ = keychain.saveAuthToken("token")
        let client = APIClient(
            baseURL: URL(string: "https://api.example.com/api")!,
            session: makeAuthServiceMockSession(),
            keychainService: keychain
        )
        return AuthService(keychainService: keychain, apiClient: client, checkSession: false)
    }

    @Test func logoutClearsSavedList() async throws {
        ServerListCache.save(try servers())
        await signedInService(status: 200).logout()
        #expect(ServerListCache.load() == nil)
    }

    @Test func deleteAccountClearsSavedList() async throws {
        ServerListCache.save(try servers())
        try await signedInService(status: 200).deleteAccount()
        #expect(ServerListCache.load() == nil)
    }

    @Test func handleUnauthorizedClearsSavedList() throws {
        ServerListCache.save(try servers())
        signedInService(status: 200).handleUnauthorized()
        #expect(ServerListCache.load() == nil)
    }

    @Test func expiredSessionAtLaunchClearsSavedList() async throws {
        ServerListCache.save(try servers())
        AuthServiceMockURLProtocol.reset()
        AuthServiceMockURLProtocol.configure(data: Data("{}".utf8), statusCode: 401)
        let keychain = MockKeychainService()
        _ = keychain.saveAuthToken("token")
        let client = APIClient(
            baseURL: URL(string: "https://api.example.com/api")!,
            session: makeAuthServiceMockSession(),
            keychainService: keychain
        )
        let service = AuthService(keychainService: keychain, apiClient: client)

        for _ in 0..<200 where keychain.hasAuthToken {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(!keychain.hasAuthToken)
        #expect(!service.isAuthenticated)
        #expect(ServerListCache.load() == nil)
    }
}
