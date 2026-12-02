import Testing
import Foundation
import UIKit
import NetworkExtension
@testable import wiredog_vpn

/// Verifies VPNService's device-counter accounting: every connect attempt that fails, or drops
/// before proving itself stable, must fire a matching /disconnect so the backend's per-account
/// device counter never leaks. See the VPN counter-leak fix plan for full background.
@Suite(.serialized)
@MainActor
struct VPNServiceTests {

    // MARK: - Helpers

    private func makeAuthenticatedAuthService(
        subscriptionExpiresAt: String = "2030-01-01T00:00:00Z"
    ) -> AuthService {
        VPNServiceAuthMockURLProtocol.reset()
        VPNServiceAuthMockURLProtocol.configure(data: TestFixtures.userProfileJSON(subscriptionExpiresAt: subscriptionExpiresAt))
        let session = makeVPNServiceAuthMockSession()
        let authApiClient = APIClient(
            baseURL: URL(string: "https://api.example.com/api")!,
            session: session,
            keychainService: MockKeychainService()
        )
        let authService = AuthService(keychainService: MockKeychainService(), apiClient: authApiClient, checkSession: false)
        authService.isAuthenticated = true
        return authService
    }

    private func connectResponseJSON(sessionId: String) -> Data {
        """
        {
          "sessionId": "\(sessionId)",
          "config": {
            "privateKey": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
            "address": "10.0.0.1/32",
            "dns": "8.8.8.8",
            "peer": {
              "publicKey": "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=",
              "endpoint": "192.0.2.1:51820",
              "allowedIPs": "0.0.0.0/0,::/0",
              "persistentKeepalive": 25
            },
            "awg": {"Jc": 4, "Jmin": 40, "Jmax": 70, "S1": 0, "S2": 0, "H1": 1, "H2": 2, "H3": 3, "H4": 4}
          }
        }
        """.data(using: .utf8)!
    }

    /// Builds a VPNService wired to fully-controllable fakes: a mock APIClient (captures every
    /// /vpn/connect + /vpn/disconnect request), a fake tunnel manager (controllable status,
    /// force-throwing startVPNTunnel), and a pre-authenticated AuthService.
    private func makeService(
        connectSessionId: String = "sess-1",
        authService: AuthService? = nil,
        seedPendingDisconnectIds: [String] = []
    ) async -> (service: VPNService, tunnel: FakeVPNTunnelManager, auth: AuthService) {
        UserDefaults.standard.removeObject(forKey: "vpn_session_id")
        // VPNService keeps the live session id in the App Group suite, not .standard. A session
        // left there by an earlier test would be "recovered" by this test's loadVPNManager() and
        // fire a stray /disconnect.
        UserDefaults(suiteName: Config.appGroupIdentifier)?.removeObject(forKey: VPNService.sessionIdKey)
        UserDefaults(suiteName: Config.appGroupIdentifier)?.removeObject(forKey: "vpn_extension_unreleased")
        UserDefaults(suiteName: Config.appGroupIdentifier)?.removeObject(forKey: "vpn_user_stopped")
        UserDefaults.standard.removeObject(forKey: "last_account_id")
        UserDefaults(suiteName: Config.appGroupIdentifier)?.removeObject(forKey: "vpn_start_error")
        UserDefaults(suiteName: Config.appGroupIdentifier)?.removeObject(forKey: "vpn_applied_session")
        UserDefaults.standard.removeObject(forKey: "vpn_pending_disconnect_accounts")
        if seedPendingDisconnectIds.isEmpty {
            UserDefaults.standard.removeObject(forKey: "vpn_pending_disconnect_ids")
        } else {
            UserDefaults.standard.set(seedPendingDisconnectIds, forKey: "vpn_pending_disconnect_ids")
        }

        VPNServiceMockURLProtocol.reset()
        VPNServiceMockURLProtocol.configure(data: connectResponseJSON(sessionId: connectSessionId))
        VPNServiceMockURLProtocol.mockDisconnectData = #"{"success": true}"#.data(using: .utf8)
        let session = makeVPNServiceMockSession()
        let apiClient = APIClient(
            baseURL: URL(string: "https://api.example.com/api")!,
            session: session,
            keychainService: MockKeychainService()
        )

        let auth = authService ?? makeAuthenticatedAuthService()
        let provider = FakeVPNTunnelManagerProvider()
        let service = VPNService(
            apiClient: apiClient,
            authService: auth,
            tunnelManagerProvider: provider,
            autoLoadOnInit: false
        )
        service.disconnectNotifyDelayNanoseconds = 0
        // Scale reconnect timing way down so tests never wait on real 1s-15s backoff.
        service.reconnectBaseDelay = 0.001
        service.reconnectMaxDelay = 0.005

        // Wires vpnManager to our fake (no existing manager "in preferences", so
        // createNewVPNManager() resolves via the fake provider).
        await service.loadVPNManager()

        return (service, provider.manager, auth)
    }

    private func connectRequests() -> [URLRequest] {
        VPNServiceMockURLProtocol.capturedRequests.filter { $0.url?.path.hasSuffix("/vpn/connect") == true }
    }

    private func disconnectRequests() -> [URLRequest] {
        VPNServiceMockURLProtocol.capturedRequests.filter { $0.url?.path.hasSuffix("/vpn/disconnect") == true }
    }

    /// `URLSession.data(for:)` moves the request body into `httpBodyStream` rather than keeping it
    /// as `httpBody` `Data`, so captured requests must be read back via the stream.
    private func bodyData(from request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 4096
        var buffer = [UInt8](repeating: 0, count: bufferSize)
        while stream.hasBytesAvailable {
            let bytesRead = stream.read(&buffer, maxLength: bufferSize)
            guard bytesRead > 0 else { break }
            data.append(buffer, count: bytesRead)
        }
        return data
    }

    private func disconnectSessionIds() -> [String] {
        disconnectRequests().compactMap { request -> String? in
            guard let body = bodyData(from: request),
                  let dict = try? JSONSerialization.jsonObject(with: body) as? [String: String] else { return nil }
            return dict["sessionId"]
        }
    }

    // MARK: - a. Successful connect

    @Test func connect_success_oneConnectZeroDisconnect() async throws {
        let (service, tunnel, _) = await makeService()

        try await service.connect(serverId: "us-east-1", killSwitchEnabled: false)

        #expect(connectRequests().count == 1)
        #expect(disconnectRequests().count == 0)
        #expect(service.sessionId == "sess-1")
        #expect(tunnel.connection.startVPNTunnelCallCount == 1)
    }

    /// First install: saving the new VPN profile makes iOS report "disconnected" before the
    /// tunnel has been started. That is not a drop, so the session must survive it.
    @Test func connect_disconnectedStatusWhileSavingProfile_keepsSession() async throws {
        let (service, tunnel, _) = await makeService(connectSessionId: "sess-first")
        tunnel.onSaveToPreferences = { @MainActor in
            tunnel.connection.status = .disconnected
            service.updateConnectionState()
        }

        try await service.connect(serverId: "us-east-1", killSwitchEnabled: false)
        await service.lastCleanupTask?.value

        #expect(service.sessionId == "sess-first")
        #expect(disconnectRequests().count == 0)
        #expect(service.isReconnecting == false)
        #expect(service.connectionState == .connecting)
        await service.disconnect()
        await service.lastCleanupTask?.value
    }

    // MARK: - b. Guard-clause failures never leak a call

    @Test func connect_notAuthenticated_noNetworkCalls() async {
        let unauthenticated = AuthService(keychainService: MockKeychainService(), checkSession: false)
        unauthenticated.isAuthenticated = false
        let (service, _, _) = await makeService(authService: unauthenticated)

        await #expect(throws: VPNError.self) {
            try await service.connect(serverId: "us-east-1", killSwitchEnabled: false)
        }

        #expect(connectRequests().isEmpty)
        #expect(disconnectRequests().isEmpty)
        #expect(service.sessionId == nil)
    }

    @Test func connect_subscriptionExpired_noBackendCallsLeaked() async {
        let expiredAuth = makeAuthenticatedAuthService(subscriptionExpiresAt: "2020-01-01T00:00:00Z")
        let (service, _, _) = await makeService(authService: expiredAuth)

        await #expect(throws: VPNError.self) {
            try await service.connect(serverId: "us-east-1", killSwitchEnabled: false)
        }

        #expect(connectRequests().isEmpty)
        #expect(disconnectRequests().isEmpty)
        #expect(service.sessionId == nil)
    }

    // MARK: - b2. Two overlapping connects -> exactly one /vpn/connect

    @Test func connect_twoOverlappingCalls_onlyOneBackendConnect() async throws {
        let (service, _, _) = await makeService(connectSessionId: "sess-race")

        // Both calls start before either has reached `.connecting` (that happens after several
        // awaits), which is exactly how two triggers raced in the field. The loser must be turned
        // away before it can call /vpn/connect and orphan the winner's counter increment.
        async let first: Void = service.connect(serverId: "us-east-1", killSwitchEnabled: false)
        async let second: Void = service.connect(serverId: "us-east-1", killSwitchEnabled: false)

        var failures: [Error] = []
        do { try await first } catch { failures.append(error) }
        do { try await second } catch { failures.append(error) }
        await service.lastCleanupTask?.value

        #expect(connectRequests().count == 1)
        #expect(failures.count == 1)
        #expect((failures.first as? VPNError).map { if case .alreadyConnecting = $0 { return true } else { return false } } == true)
        #expect(disconnectRequests().isEmpty)
        #expect(service.sessionId == "sess-race")

        // Leave no stored session behind: it lives in shared defaults and the next test's
        // loadVPNManager() would otherwise "recover" it and fire an unrelated /disconnect.
        UserDefaults(suiteName: Config.appGroupIdentifier)?.removeObject(forKey: VPNService.sessionIdKey)
        UserDefaults.standard.removeObject(forKey: VPNService.sessionIdKey)
    }

    // MARK: - c. startVPNTunnel throws after sessionId obtained -> net zero

    @Test func connect_startVPNTunnelThrows_netZero() async throws {
        let (service, tunnel, _) = await makeService(connectSessionId: "sess-c")
        tunnel.connection.startVPNTunnelError = FakeError("simulated tunnel start failure")

        await #expect(throws: VPNError.self) {
            try await service.connect(serverId: "us-east-1", killSwitchEnabled: false)
        }
        await service.lastCleanupTask?.value

        #expect(connectRequests().count == 1)
        #expect(disconnectRequests().count == 1)
        #expect(disconnectSessionIds() == ["sess-c"])
        #expect(service.sessionId == nil)
    }

    // MARK: - d. Drop with the session still saved -> released before reconnecting

    @Test func updateConnectionState_dropWithSessionStillSaved_releasesIt() async throws {
        let (service, tunnel, _) = await makeService(connectSessionId: "sess-d")

        try await service.connect(serverId: "us-east-1", killSwitchEnabled: false)

        tunnel.connection.status = .connected
        service.updateConnectionState()
        #expect(service.connectionState == .connected)

        tunnel.connection.status = .disconnected
        service.updateConnectionState()
        await service.lastCleanupTask?.value

        #expect(disconnectSessionIds().contains("sess-d"))
        #expect(service.isReconnecting == true)

        // Stop the retry loop this test triggered — otherwise its backoff-scheduled reconnect
        // Task keeps running in the background after this test returns and can leak a stray
        // cleanup call into whichever test runs next.
        service.cancelConnect()
    }

    // MARK: - e. Drop after the extension released the session -> no second release

    @Test func updateConnectionState_dropAfterExtensionReleased_noSecondDisconnect() async throws {
        let (service, tunnel, _) = await makeService(connectSessionId: "sess-e")

        try await service.connect(serverId: "us-east-1", killSwitchEnabled: false)

        tunnel.connection.status = .connected
        service.updateConnectionState()

        // The extension released it on the way down and removed the saved id.
        UserDefaults(suiteName: Config.appGroupIdentifier)?.removeObject(forKey: VPNService.sessionIdKey)

        tunnel.connection.status = .disconnected
        service.updateConnectionState()
        // sessionId is cleared synchronously inside updateConnectionState() itself — check it
        // immediately, before the async auto-reconnect retry (scheduled by this same call) has a
        // chance to complete and repopulate it with a fresh session from the mock.
        #expect(service.sessionId == nil)

        // Give any (incorrect) cleanup Task a chance to run before asserting its absence.
        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(disconnectSessionIds().isEmpty)
        service.cancelConnect()
        await service.lastCleanupTask?.value
    }

    // MARK: - f. Reconnect exhaustion -> final cleanup, state cleared

    @Test func attemptReconnect_exhaustsAttempts_finalDisconnectAndStateCleared() async throws {
        let (service, _, _) = await makeService(connectSessionId: "sess-f")

        try await service.connect(serverId: "us-east-1", killSwitchEnabled: false)
        #expect(service.sessionId == "sess-f")
        #expect(service.currentServerId == "us-east-1")

        // Force immediate exhaustion rather than looping through real reconnect attempts.
        service.maxReconnectAttempts = 0
        service.attemptReconnect()
        await service.lastCleanupTask?.value

        #expect(disconnectSessionIds().contains("sess-f"))
        #expect(service.currentServerId == nil)
        #expect(service.sessionId == nil)
    }

    // MARK: - g. Normal user-initiated disconnect

    @Test func disconnect_userInitiated_oneDisconnectCorrectSessionId() async throws {
        let (service, _, _) = await makeService(connectSessionId: "sess-g")

        try await service.connect(serverId: "us-east-1", killSwitchEnabled: false)
        await service.disconnect()
        await service.lastCleanupTask?.value

        #expect(disconnectRequests().count == 1)
        #expect(disconnectSessionIds() == ["sess-g"])
        #expect(service.sessionId == nil)
    }

    // MARK: - h. Disconnect fails while offline -> survives in the pending-retry list

    @Test func cleanupOrphanedSession_networkFailure_retriedViaPendingList() async throws {
        let (service, _, _) = await makeService(connectSessionId: "sess-h")
        try await service.connect(serverId: "us-east-1", killSwitchEnabled: false)

        // Simulate no connectivity for the disconnect call.
        VPNServiceMockURLProtocol.mockError = URLError(.notConnectedToInternet)

        await service.disconnect()
        await service.lastCleanupTask?.value

        // The failed call must have been attempted...
        #expect(disconnectRequests().count == 1)
        // ...but since it never succeeded, the durable record must survive for a future retry.
        #expect(VPNService.pendingDisconnectIds().contains("sess-h"))

        // Restore connectivity and retry, as loadVPNManager() would do on next app launch.
        VPNServiceMockURLProtocol.mockError = nil
        service.retryPendingDisconnects()
        await service.lastCleanupTask?.value

        #expect(disconnectRequests().count == 2)
        #expect(!VPNService.pendingDisconnectIds().contains("sess-h"))
    }

    // The tunnel extension couldn't release a session itself and left its id in shared storage.
    @Test func retryPendingDisconnects_releasesSessionsLeftByExtension() async throws {
        let (service, _, _) = await makeService()
        let shared = UserDefaults(suiteName: Config.appGroupIdentifier)
        shared?.set(["sess-left"], forKey: "vpn_extension_unreleased")

        service.retryPendingDisconnects()
        await service.lastCleanupTask?.value

        #expect(disconnectSessionIds() == ["sess-left"])
        #expect(shared?.stringArray(forKey: "vpn_extension_unreleased") == nil)
        #expect(!VPNService.pendingDisconnectIds().contains("sess-left"))
    }

    // MARK: - i. loadVPNManager() retries stale pending disconnects on launch

    @Test func loadVPNManager_retriesPendingDisconnectsFromPreviousLaunch() async throws {
        let (service, _, _) = await makeService(seedPendingDisconnectIds: ["stale-session-1"])

        await service.lastCleanupTask?.value

        #expect(disconnectSessionIds().contains("stale-session-1"))
        #expect(!VPNService.pendingDisconnectIds().contains("stale-session-1"))
    }

    // MARK: - j. Returning to foreground retries stale pending disconnects

    @Test func foregroundNotification_retriesPendingDisconnects() async throws {
        let (service, _, _) = await makeService()

        // Seed a stale pending id *after* construction — loadVPNManager() already ran its
        // (empty) retry pass during makeService(), so this simulates a disconnect that failed
        // sometime after launch, while the app was backgrounded.
        UserDefaults.standard.set(["stale-fg-session"], forKey: "vpn_pending_disconnect_ids")

        // The first willEnterForeground in a process's life is deliberately skipped (it coincides
        // with the cold-start retry), so post one to consume that and a second for the real return
        // from the background.
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        // The observer is registered with queue: .main, which enqueues asynchronously — give it
        // a beat to run before checking, then await the cleanup Task it schedules.
        try? await Task.sleep(nanoseconds: 50_000_000)
        await service.lastCleanupTask?.value

        #expect(disconnectSessionIds().contains("stale-fg-session"))
        #expect(!VPNService.pendingDisconnectIds().contains("stale-fg-session"))
    }

    // MARK: - k. Cancel lands right after the tunnel starts

    @Test func connect_cancelledAfterTunnelStarts_stopsTunnelAndDisconnects() async throws {
        let (service, tunnel, _) = await makeService(connectSessionId: "sess-cancel-1")

        var capturedTask: Task<Void, Error>?
        // Fires synchronously inside connect(), exactly at the checkpoint we added right after
        // startVPNTunnel() succeeds — deterministic, unlike racing real async cancellation timing.
        tunnel.connection.onStartVPNTunnel = {
            capturedTask?.cancel()
        }

        let task = Task {
            try await service.connect(serverId: "us-east-1", killSwitchEnabled: false)
        }
        capturedTask = task

        await #expect(throws: VPNError.self) {
            try await task.value
        }
        await service.lastCleanupTask?.value

        #expect(tunnel.connection.stopVPNTunnelCallCount == 1)
        #expect(disconnectSessionIds().contains("sess-cancel-1"))
        #expect(service.sessionId == nil)
        // A user-initiated cancel shouldn't surface as an error alert.
        #expect(service.error == nil)
    }

    // MARK: - l. Cancel during the auto-reconnect backoff wait

    @Test func cancelConnect_duringReconnectBackoff_stopsRetrying() async throws {
        let (service, tunnel, _) = await makeService(connectSessionId: "sess-cancel-2")

        try await service.connect(serverId: "us-east-1", killSwitchEnabled: false)

        tunnel.connection.status = .connected
        service.updateConnectionState()

        tunnel.connection.status = .disconnected
        service.updateConnectionState() // releases the session + attemptReconnect() schedules a retry
        #expect(service.isReconnecting == true)

        let connectCallsBeforeCancel = connectRequests().count
        service.cancelConnect()
        await service.lastCleanupTask?.value

        #expect(service.isReconnecting == false)

        // Give a (wrongly) still-scheduled retry a chance to fire before asserting its absence.
        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(connectRequests().count == connectCallsBeforeCancel)
    }

    // MARK: - n. The extension started a newer session -> disconnect releases that one

    @Test func disconnect_releasesSessionTheExtensionStarted() async throws {
        let (service, tunnel, _) = await makeService(connectSessionId: "sess-old")
        try await service.connect(serverId: "us-east-1", killSwitchEnabled: false)
        UserDefaults(suiteName: Config.appGroupIdentifier)?.set("sess-ext", forKey: VPNService.sessionIdKey)
        tunnel.connection.status = .connected
        service.updateConnectionState()

        await service.disconnect()
        await service.lastCleanupTask?.value

        #expect(disconnectSessionIds() == ["sess-ext"])
    }

    // MARK: - o. Cancel while blocked and reconnecting -> kill switch lifted

    @Test func cancelConnect_duringReconnect_liftsKillSwitch() async throws {
        let (service, tunnel, _) = await makeService(connectSessionId: "sess-o")
        service.reconnectBaseDelay = 5
        service.reconnectMaxDelay = 5
        try await service.connect(serverId: "us-east-1", killSwitchEnabled: true)
        tunnel.connection.status = .connected
        service.updateConnectionState()
        tunnel.connection.status = .disconnected
        service.updateConnectionState()
        #expect(service.isReconnecting == true)

        service.cancelConnect()
        try? await Task.sleep(nanoseconds: 100_000_000)
        await service.lastCleanupTask?.value

        #expect(tunnel.isOnDemandEnabled == false)
        #expect(service.isProfileBlocking == false)
        #expect(disconnectSessionIds() == ["sess-o"])
    }

    // MARK: - p. Disconnect while blocked with no tunnel -> kill switch lifted

    @Test func disconnect_whileBlockedWithNoTunnel_liftsKillSwitch() async throws {
        let (service, tunnel, _) = await makeService()
        tunnel.isOnDemandEnabled = true

        await service.disconnect()

        #expect(tunnel.isOnDemandEnabled == false)
    }

    // MARK: - q. A release owed by one account is not sent by another

    @Test func retryPendingDisconnects_skipsAnotherAccountsSession() async throws {
        let (service, _, _) = await makeService()
        UserDefaults.standard.set(["sess-other"], forKey: "vpn_pending_disconnect_ids")
        UserDefaults.standard.set(["sess-other": -1], forKey: "vpn_pending_disconnect_accounts")

        service.retryPendingDisconnects()
        await service.lastCleanupTask?.value

        #expect(disconnectRequests().isEmpty)
        #expect(VPNService.pendingDisconnectIds().contains("sess-other"))
        UserDefaults.standard.removeObject(forKey: "vpn_pending_disconnect_ids")
        UserDefaults.standard.removeObject(forKey: "vpn_pending_disconnect_accounts")
    }

    // MARK: - r. Switching inside the tunnel releases the old session and never stops the tunnel

    @Test func switchInsideTunnel_keepsTunnelAndReleasesOldSession() async throws {
        let (service, tunnel, _) = await makeService(connectSessionId: "sess-first-server")
        try await service.connect(serverId: "us-east-1", killSwitchEnabled: false)
        tunnel.connection.status = .connected
        service.updateConnectionState()
        VPNServiceMockURLProtocol.configure(data: connectResponseJSON(sessionId: "sess-second-server"))

        try await service.switchInsideTunnel(serverId: "us-west-1", gatewayId: nil, ipv6Enabled: true, blockAdsEnabled: true, blockMalwareEnabled: true)
        await service.lastCleanupTask?.value

        #expect(tunnel.connection.stopVPNTunnelCallCount == 0)
        #expect(tunnel.connection.updatedConfigurations.count == 1)
        #expect(service.sessionId == "sess-second-server")
        #expect(disconnectSessionIds() == ["sess-first-server"])
    }

    @Test func switchInsideTunnel_rejectedConfig_keepsOldSession() async throws {
        let (service, tunnel, _) = await makeService(connectSessionId: "sess-keep")
        try await service.connect(serverId: "us-east-1", killSwitchEnabled: false)
        tunnel.connection.status = .connected
        service.updateConnectionState()
        tunnel.connection.acceptsNewConfiguration = false
        VPNServiceMockURLProtocol.configure(data: connectResponseJSON(sessionId: "sess-rejected"))

        await #expect(throws: VPNError.self) {
            try await service.switchInsideTunnel(serverId: "us-west-1", gatewayId: nil, ipv6Enabled: true, blockAdsEnabled: true, blockMalwareEnabled: true)
        }
        await service.lastCleanupTask?.value

        #expect(service.sessionId == "sess-keep")
        #expect(disconnectSessionIds() == ["sess-rejected"])
    }

    // MARK: - s. At the device limit, a switch is retried once, flagged as a switch

    @Test func switchInsideTunnel_atDeviceLimit_retriesAsSwitch() async throws {
        let (service, tunnel, _) = await makeService(connectSessionId: "sess-s")
        try await service.connect(serverId: "us-east-1", killSwitchEnabled: false)
        tunnel.connection.status = .connected
        service.updateConnectionState()
        VPNServiceMockURLProtocol.configure(data: connectResponseJSON(sessionId: "sess-s2"))
        let limit = #"{"error": "Connection limit exceeded. Maximum 5 concurrent connections."}"#.data(using: .utf8)!
        VPNServiceMockURLProtocol.connectFailures = [(status: 429, body: limit)]

        try await service.switchInsideTunnel(serverId: "us-west-1", gatewayId: nil, ipv6Enabled: true, blockAdsEnabled: true, blockMalwareEnabled: true)
        await service.lastCleanupTask?.value

        // The first connect, the refused switch, then the flagged retry.
        let flags = connectRequests().map { request -> Bool in
            guard let body = bodyData(from: request),
                  let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return false }
            return json["isSwitch"] as? Bool ?? false
        }
        #expect(flags == [false, false, true])
        #expect(service.sessionId == "sess-s2")
        #expect(disconnectSessionIds() == ["sess-s"])
    }

    // MARK: - t. Signing out ends the VPN and releases the session

    @Test func disconnectForSignOut_releasesSessionAndLiftsKillSwitch() async throws {
        let (service, tunnel, _) = await makeService(connectSessionId: "sess-t")
        try await service.connect(serverId: "us-east-1", killSwitchEnabled: true)
        tunnel.connection.status = .connected
        service.updateConnectionState()

        await service.disconnectForSignOut()

        #expect(disconnectSessionIds() == ["sess-t"])
        #expect(tunnel.isOnDemandEnabled == false)
        #expect(tunnel.connection.stopVPNTunnelCallCount == 1)
    }

    // MARK: - u. A start the backend refused is reported, not retried

    @Test func blockedStartRefused_showsReasonAndStopsRetrying() async throws {
        let (service, tunnel, _) = await makeService()
        tunnel.isOnDemandEnabled = true
        try await service.startBlockedTunnel(serverId: "us-east-1", gatewayId: nil, lanAccessEnabled: nil, userRequested: true)

        UserDefaults(suiteName: Config.appGroupIdentifier)?.set("Device limit", forKey: "vpn_start_error")
        tunnel.connection.status = .disconnected
        service.updateConnectionState()

        #expect(service.isReconnecting == false)
        if case .refused(let reason) = service.error {
            #expect(reason == "Device limit")
        } else {
            Issue.record("Expected .refused, got \(String(describing: service.error))")
        }
        await service.disconnect()
    }

    // MARK: - v. A switch whose reply is lost still counts if the extension recorded it

    @Test func switchInsideTunnel_replyLostButApplied_keepsNewSession() async throws {
        let (service, tunnel, _) = await makeService(connectSessionId: "sess-v")
        try await service.connect(serverId: "us-east-1", killSwitchEnabled: false)
        tunnel.connection.status = .connected
        service.updateConnectionState()
        tunnel.connection.acceptsNewConfiguration = false
        UserDefaults(suiteName: Config.appGroupIdentifier)?.set("sess-v2", forKey: "vpn_applied_session")
        VPNServiceMockURLProtocol.configure(data: connectResponseJSON(sessionId: "sess-v2"))

        try await service.switchInsideTunnel(serverId: "us-west-1", gatewayId: nil, ipv6Enabled: true, blockAdsEnabled: true, blockMalwareEnabled: true)
        await service.lastCleanupTask?.value

        #expect(service.sessionId == "sess-v2")
        #expect(disconnectSessionIds() == ["sess-v"])
    }

    // MARK: - w. Turning off during a held restart is not undone by the restart

    @Test func restartKeepingBlock_turnedOffWhileWaiting_staysOff() async throws {
        let (service, tunnel, _) = await makeService()
        tunnel.isOnDemandEnabled = true
        tunnel.connection.status = .connected // still stopping, so the restart waits

        let restart = Task {
            try await service.restartKeepingBlock(serverId: "us-west-1", gatewayId: nil, lanAccessEnabled: true)
        }
        try? await Task.sleep(nanoseconds: 200_000_000)
        await service.disconnect()
        tunnel.connection.status = .disconnected

        await #expect(throws: VPNError.self) {
            try await restart.value
        }
        #expect(tunnel.connection.startedWithoutOptionsCount == 0)
        #expect(tunnel.isOnDemandEnabled == false)
    }

    // MARK: - x. A drop during a switch still reconnects afterwards

    @Test func dropDuringSwitch_reconnectIsScheduledAgain() async throws {
        let (service, tunnel, _) = await makeService(connectSessionId: "sess-x")
        try await service.connect(serverId: "us-east-1", killSwitchEnabled: false)
        tunnel.connection.status = .connected
        service.updateConnectionState()
        service.reconnectBaseDelay = 0.02
        service.reconnectMaxDelay = 0.02
        tunnel.connection.acceptsNewConfiguration = false
        tunnel.connection.onUpdateConfiguration = {
            tunnel.connection.status = .disconnected
            service.updateConnectionState()
            // Long enough for a reconnect attempt to be turned away while the switch is running.
            try? await Task.sleep(nanoseconds: 60_000_000)
        }

        await #expect(throws: VPNError.self) {
            try await service.switchInsideTunnel(serverId: "us-west-1", gatewayId: nil, ipv6Enabled: true, blockAdsEnabled: true, blockMalwareEnabled: true)
        }
        try? await Task.sleep(nanoseconds: 200_000_000)

        // The first connect, the switch, then at least one reconnect.
        #expect(connectRequests().count >= 3)
        service.cancelConnect()
        await service.lastCleanupTask?.value
    }

    // MARK: - m. Reconnect against a system VPN slot another app owns must not loop

    /// Reproduces: user is connected to WireDog, switches to another VPN app (e.g. Proton) which
    /// takes over the system's single VPN slot, then switches back. iOS reports our tunnel as
    /// dropped, so auto-reconnect kicks in — but every retry hits NEVPNError.configurationDisabled
    /// (mapped to .anotherVPNActive) for as long as the other VPN stays active. Retrying is never
    /// going to succeed, so this must surface the error and stop, not burn through every attempt.
    @Test func attemptReconnect_anotherVPNActive_stopsInsteadOfLooping() async throws {
        let (service, tunnel, _) = await makeService(connectSessionId: "sess-m")
        service.maxReconnectAttempts = 10

        try await service.connect(serverId: "us-east-1", killSwitchEnabled: false)
        tunnel.connection.status = .connected
        service.updateConnectionState()

        // Every subsequent startVPNTunnel call fails as it would while another VPN app holds
        // the system's VPN slot.
        tunnel.connection.startVPNTunnelError = NSError(
            domain: NEVPNErrorDomain,
            code: NEVPNError.Code.configurationDisabled.rawValue
        )

        tunnel.connection.status = .disconnected
        service.updateConnectionState() // schedules the first auto-reconnect attempt
        #expect(service.isReconnecting == true)

        // Let the (near-instant, test-scaled) backoff and the failed retry run to completion.
        try? await Task.sleep(nanoseconds: 50_000_000)
        await service.lastCleanupTask?.value

        #expect(service.isReconnecting == false)
        #expect(service.currentServerId == nil)
        if case .anotherVPNActive = service.error {
            // expected
        } else {
            Issue.record("Expected service.error == .anotherVPNActive, got \(String(describing: service.error))")
        }

        // Must have given up after the single doomed retry, not burned through all 10 attempts.
        #expect(connectRequests().count == 2)
    }
}
