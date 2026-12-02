import Foundation
import NetworkExtension
import UIKit

enum VPNError: LocalizedError {
    case alreadyConnecting
    case managerNotAvailable
    case invalidConfiguration
    case connectionFailed(String)
    case tunnelStartFailed(Error)
    case notConnected
    case subscriptionExpired
    case notAuthenticated
    case anotherVPNActive
    case cancelled
    case deviceLimitReached
    case accessEnded(String)
    case refused(String)

    var errorDescription: String? {
        switch self {
        case .alreadyConnecting:
            return "VPN is already connecting"
        case .managerNotAvailable:
            return "VPN manager not available"
        case .invalidConfiguration:
            return "Invalid VPN configuration"
        case .connectionFailed(let reason):
            return "Connection failed: \(reason)"
        case .tunnelStartFailed(let error):
            return "Failed to start VPN tunnel: \(error.localizedDescription)"
        case .notConnected:
            return "VPN is not connected"
        case .subscriptionExpired:
            return "Your subscription has expired. Please renew your subscription to continue using the VPN."
        case .notAuthenticated:
            return "You are not authenticated. Please log in to use the VPN."
        case .anotherVPNActive:
            return "Another VPN configuration is selected. Go to Settings > VPN, and select WireDog VPN."
        case .cancelled:
            return "Connection cancelled"
        case .deviceLimitReached:
            return "You've reached your 5-device limit. Disconnect another device to continue."
        case .accessEnded(let message):
            return message
        case .refused(let message):
            return message
        }
    }
}

@MainActor
class VPNService: ObservableObject {
    static let shared = VPNService()

    @Published var connectionState: ConnectionState = .disconnected
    @Published var currentServerId: String?
    // The organization gateway (named Dedicated IP) the current connection uses, if any. Kept so
    // auto-reconnect goes back through the same gateway instead of the shared network.
    private(set) var currentGatewayId: Int?
    @Published var sessionId: String?
    @Published var statistics: TunnelStatistics?
    @Published var error: VPNError?
    @Published var isReconnecting = false
    @Published var isConnectionHealthy = true
    /// Whether the saved VPN profile blocks traffic that can't use the tunnel. Read from the profile,
    /// not the setting, which can differ until the next connect. Always false on tvOS.
    @Published private(set) var isKillSwitchActive = false

    private var vpnManager: VPNTunnelManaging?
    // True from the start of connect() until it returns or throws. See the guard in connect().
    private var connectInFlight = false
    /// True from the start of a connect until startVPNTunnel has been called.
    private var isPreparingTunnel = false
    // Guards against firing two concurrent /disconnect calls for the same session — e.g.
    // loadVPNManager()'s cold-start retry and the willEnterForeground retry can both fire within
    // the same launch (SwiftUI's scene lifecycle posts willEnterForeground even on a cold start).
    // Without this, each would independently decrement the backend's (non-idempotent) counter.
    private var sessionsPendingCleanup: Set<String> = []
    // Tracks whether the willEnterForeground handler has fired at least once — its first firing
    // always coincides with cold launch (see init()), so it's skipped there in favor of
    // loadVPNManager()'s own retry.
    private var hasHandledFirstForegroundEvent = false
    private var statusObserver: NSObjectProtocol?
    private var statisticsTimer: Timer?
    private var userInitiatedDisconnect = false
    // Counts disconnect() calls, so a server switch can tell one happened while it was waiting.
    private var disconnectGeneration = 0
    private var isSwitchingInsideTunnel = false
    private var reconnectAttempts = 0
    var maxReconnectAttempts = 10
    private var reconnectTask: Task<Void, Never>?
    private var lastKillSwitchEnabled = false
    private var lastIPv6Enabled = true
    private var lastLANAccessEnabled = true
    private var lastBlockAdsEnabled = true
    private var lastBlockMalwareEnabled = true
    private var health = TunnelHealth()
    private var foregroundedAt: Date?
    // WireGuard renegotiates session keys every 120s (REKEY_AFTER_TIME). last_handshake_time_sec is only
    // updated on a full cryptographic handshake — NOT on keepalive packets. A healthy connection can
    // legitimately have a handshake up to ~180s old, so the threshold must exceed that.
    private static let foregroundGracePeriod: TimeInterval = 8
    // Exponential backoff base/cap for auto-reconnect: 1s, 2s, 4s, 8s, 15s max by default.
    var reconnectBaseDelay: TimeInterval = 1.0
    var reconnectMaxDelay: TimeInterval = 15.0
    // Delay before notifying the backend of an orphaned/dead session, to give the tunnel time to
    // fully stop. Overridable so tests don't have to wait on it.
    var disconnectNotifyDelayNanoseconds: UInt64 = 1_500_000_000
    private(set) var lastCleanupTask: Task<Void, Never>?

    private let apiClient: APIClient
    private let authService: AuthService
    private let tunnelManagerProvider: VPNTunnelManagerProviding

    /// The real system tunnel, except in a Debug build on the tvOS simulator, where it is a fake that
    /// reports a successful connect (see SimulatedVPNTunnel.swift).
    nonisolated static func defaultTunnelManagerProvider() -> VPNTunnelManagerProviding {
        #if DEBUG && targetEnvironment(simulator) && os(tvOS)
        return SimulatedVPNTunnelManagerProvider()
        #else
        return SystemVPNTunnelManagerProvider()
        #endif
    }

    init(
        apiClient: APIClient = .shared,
        authService: AuthService = .shared,
        tunnelManagerProvider: VPNTunnelManagerProviding = VPNService.defaultTunnelManagerProvider(),
        autoLoadOnInit: Bool = true
    ) {
        self.apiClient = apiClient
        self.authService = authService
        self.tunnelManagerProvider = tunnelManagerProvider

        if autoLoadOnInit {
            initialLoad = Task {
                await loadVPNManager()
            }
        }

        // Fires before the run loop resumes timers — guarantees isConnectionHealthy = true
        // is set before any health check can run, giving benefit of the doubt on foreground.
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }

            // SwiftUI's scene lifecycle posts willEnterForeground once even on a cold launch, not
            // just when returning from the background — so this handler's very first firing in the
            // process's life always coincides with loadVPNManager()'s own cold-start retry (below).
            // Skip that one redundant call; every firing after that is a genuine background→foreground
            // return, where this retry is still needed (e.g. the app lost connectivity mid-cleanup and
            // the user reopened it instead of relaunching, so loadVPNManager() never ran again).
            if self.hasHandledFirstForegroundEvent {
                self.retryPendingDisconnects()
            } else {
                self.hasHandledFirstForegroundEvent = true
            }

            Task { @MainActor in await self.releaseBlockIfAccessEnded() }

            guard self.connectionState == .connected else { return }
            if !self.health.isAwaitingNewHandshake {
                self.isConnectionHealthy = true
            }
            self.foregroundedAt = Date()
        }
    }

    // MARK: - Connection Counter Diagnostics

    /// First 8 chars of a sessionId — enough to correlate log lines (and the backend's records)
    /// without writing the full token into a log users may export.
    private nonisolated static func short(_ sessionId: String?) -> String {
        guard let sessionId else { return "none" }
        return String(sessionId.prefix(8))
    }

    /// Asks the backend what its active_connection_counter currently says and logs it next to what this device
    /// believes it holds. A counter that rises with no matching local event shows up here as a
    /// `local=0 backend>0` mismatch (another device, the extension, or a leaked session). Purely
    /// diagnostic: never throws, never blocks the caller, and skipped when signed out.
    func logConnectionCounter(_ context: String) {
        guard authService.isAuthenticated, !VPNSimulation.isEnabled else { return }
        let local = Self.short(sessionId)
        let pending = Self.pendingDisconnectIds().map(Self.short).joined(separator: ",")
        let state = "\(connectionState)"
        let client = apiClient
        Task.detached {
            do {
                let status: VPNStatusResponse = try await client.request(endpoint: .vpnStatus)
                LogService.shared.logService("CONN_COUNTER [\(context)]: backend=\(status.activeConnections)/\(status.maxConnections) localSession=\(local) state=\(state) pendingDisconnects=[\(pending)]")
            } catch {
                LogService.shared.logService("CONN_COUNTER [\(context)]: status check failed: \(error.localizedDescription)", level: .warning)
            }
        }
    }

    // MARK: - Tunnel State

    private var initialLoad: Task<Void, Never>?

    /// Returns once the system VPN profile has been read at launch. Until then the connection
    /// state is only its default, which says "disconnected" even over a live tunnel.
    func waitUntilLoaded() async {
        await initialLoad?.value
    }

    /// True only when nothing is up or coming up: the system reports no tunnel, and no connect or
    /// reconnect is under way. False when the profile could not be read.
    var isTunnelDown: Bool {
        guard let status = vpnManager?.vpnConnection.status else { return false }
        return (status == .disconnected || status == .invalid)
            && connectionState == .disconnected
            && !isReconnecting
            && !connectInFlight
    }

    // MARK: - VPN Manager Setup

    func loadVPNManager() async {
        do {
            let managers = try await tunnelManagerProvider.loadAllFromPreferences()

            // Remove any stale profiles that don't match our bundle ID
            let bundleId = Config.tunnelBundleIdentifier
            let stale = managers.filter {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier != bundleId
            }
            for manager in stale {
                try? await manager.removeFromPreferences()
            }

            let matching = managers.first {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == bundleId
            }

            self.vpnManager = matching ?? createNewVPNManager()

            observeVPNStatus()
            updateConnectionState()

            if let storedSessionId = Self.sharedDefaults.string(forKey: Self.sessionIdKey) {
                if connectionState != .disconnected {
                    // Tunnel survived the app kill (iOS Network Extension keeps running), or is
                    // coming up. Either way the session is in use.
                    self.sessionId = storedSessionId
                    restoreReconnectContext()
                    LogService.shared.logService("CONN_COUNTER: relaunch found live tunnel (\(connectionState)), restored session \(Self.short(storedSessionId))")
                } else if vpnManager?.isOnDemandEnabled == true {
                    // iOS may be about to start the tunnel, and the extension releases it then.
                    self.sessionId = storedSessionId
                    LogService.shared.logService("CONN_COUNTER: relaunch found stored session \(Self.short(storedSessionId)) with on-demand on — leaving it to the extension")
                } else {
                    LogService.shared.logService("CONN_COUNTER: relaunch found stored session \(Self.short(storedSessionId)) but the tunnel is down — releasing it", level: .warning)
                    releaseSharedSession(reason: "crash recovery — stale session")
                }
            }

            if connectionState == .disconnected && Self.sharedDefaults.bool(forKey: Self.userStoppedKey) {
                // Turned off while the app wasn't running: auto-connect must not undo it.
                UserDefaults.standard.set(true, forKey: VPNManager.userManuallyDisconnectedKey)
            }

            // Retry any /disconnect calls that were owed but never confirmed — e.g. the app lost
            // connectivity right as a previous cleanupOrphanedSession() call went out. Independent
            // of the crash-recovery check above, which only covers the single current session.
            let owed = Self.pendingDisconnectIds()
            if !owed.isEmpty {
                LogService.shared.logService("CONN_COUNTER: \(owed.count) unconfirmed /disconnect owed at launch: \(owed.map(Self.short).joined(separator: ","))", level: .warning)
            }
            retryPendingDisconnects()
            await releaseBlockIfAccessEnded()
            logConnectionCounter("app launch")
        } catch {
            LogService.shared.logService("VPN manager load failed: \(error)", level: .error)
        }
    }

    private func createNewVPNManager() -> VPNTunnelManaging {
        let manager = tunnelManagerProvider.makeNew()

        let protocolConfig = NETunnelProviderProtocol()
        protocolConfig.providerBundleIdentifier = Config.tunnelBundleIdentifier
        protocolConfig.serverAddress = "WireDog VPN"

        manager.protocolConfiguration = protocolConfig
        manager.localizedDescription = "WireDog VPN"
        manager.isEnabled = true

        return manager
    }

    // MARK: - Kill Switch Configuration

    private func configureKillSwitch(enabled: Bool, lanAccessEnabled: Bool = true, for manager: VPNTunnelManaging) {
        guard let protocolConfig = manager.protocolConfiguration as? NETunnelProviderProtocol else {
            return
        }

        if enabled {
            // Enable kill switch via includeAllNetworks (iOS 14+; unavailable on tvOS)
            #if os(iOS)
            if #available(iOS 14.0, *) {
                protocolConfig.includeAllNetworks = true
                protocolConfig.excludeLocalNetworks = lanAccessEnabled
            }
            #endif

            // Configure on-demand rules for always-on VPN
            let connectRule = NEOnDemandRuleConnect()
            connectRule.interfaceTypeMatch = .any

            manager.onDemandRules = [connectRule]
            manager.isOnDemandEnabled = true
        } else {
            // Disable kill switch
            #if os(iOS)
            if #available(iOS 14.0, *) {
                protocolConfig.includeAllNetworks = false
                protocolConfig.excludeLocalNetworks = false
            }
            #endif

            manager.onDemandRules = []
            manager.isOnDemandEnabled = false
        }
    }

    /// True when the saved profile blocks traffic or lets iOS restart the tunnel by itself.
    var isProfileBlocking: Bool {
        guard let manager = vpnManager, manager.isEnabled else { return false }
        if manager.isOnDemandEnabled { return true }
        #if os(iOS)
        return (manager.protocolConfiguration as? NETunnelProviderProtocol)?.includeAllNetworks ?? false
        #else
        return false
        #endif
    }

    /// Whether the saved profile keeps the local network outside the tunnel.
    var isLANAccessAllowed: Bool {
        #if os(iOS)
        return (vpnManager?.protocolConfiguration as? NETunnelProviderProtocol)?.excludeLocalNetworks ?? false
        #else
        return false
        #endif
    }

    /// Turns the kill switch and on-demand off in the saved profile. Needs no network. Does not
    /// stop a running tunnel.
    @discardableResult
    func removeBlock() async -> Bool {
        guard let manager = vpnManager, isProfileBlocking else { return true }
        do {
            try await manager.loadFromPreferences()
            configureKillSwitch(enabled: false, for: manager)
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
        } catch {
            LogService.shared.logService("Could not remove the kill switch: \(error.localizedDescription)", level: .error)
            return false
        }
        refreshKillSwitchState()
        return true
    }

    /// The one way a session is released: whatever shared storage holds, which the app and the
    /// extension both write. The app's own `sessionId` is only a copy and may be old.
    private func releaseSharedSession(reason: String) {
        let held = Self.sharedDefaults.string(forKey: Self.sessionIdKey)
        sessionId = nil
        Self.sharedDefaults.removeObject(forKey: Self.sessionIdKey)
        if let held {
            cleanupOrphanedSession(held, reason: reason)
        } else {
            LogService.shared.logService("CONN_COUNTER: no session to release (\(reason))")
        }
    }

    /// For a tunnel this process didn't start: what is needed to reconnect it.
    private func restoreReconnectContext() {
        guard currentServerId == nil, let last = ServerStorage.lastConnectedServer else { return }
        currentServerId = last.serverId
        currentGatewayId = last.gatewayId
        let options = ServerStorage.tunnelOptions
        lastIPv6Enabled = options.ipv6Enabled
        lastBlockAdsEnabled = options.blockAds
        lastBlockMalwareEnabled = options.blockMalware
        lastKillSwitchEnabled = vpnManager?.isOnDemandEnabled ?? false
        lastLANAccessEnabled = isLANAccessAllowed
    }

    private func stopReconnecting() {
        reconnectTask?.cancel()
        reconnectTask = nil
        isReconnecting = false
        reconnectAttempts = 0
    }

    // MARK: - Connection Methods

    func connect(serverId: String, gatewayId: Int? = nil, killSwitchEnabled: Bool, ipv6Enabled: Bool = true, lanAccessEnabled: Bool = true, blockAdsEnabled: Bool = true, blockMalwareEnabled: Bool = true) async throws {
        LogService.shared.logService("Connect initiated for server \(serverId) (state=\(connectionState), reconnecting=\(isReconnecting), heldSession=\(Self.short(sessionId)))")

        guard connectionState == .disconnected || isReconnecting else {
            LogService.shared.logService("Connect failed: already connecting", level: .error)
            throw VPNError.alreadyConnecting
        }

        // connectionState only flips to .connecting after several awaits below, so the check above
        // alone lets two triggers (launch auto-connect, network-change auto-connect, foreground, a
        // tap, a reconnect) both get through and each call /vpn/connect, orphaning the first
        // session's counter increment. This flag is set before the first await, so only one wins.
        guard !connectInFlight else {
            LogService.shared.logService("CONN_COUNTER: duplicate connect rejected — another connect is already in flight (heldSession=\(Self.short(sessionId)))", level: .warning)
            throw VPNError.alreadyConnecting
        }
        connectInFlight = true
        defer {
            connectInFlight = false
            isPreparingTunnel = false
        }

        // Verify subscription before attempting to connect
        guard authService.isAuthenticated else {
            LogService.shared.logService("Connect failed: not authenticated", level: .error)
            throw VPNError.notAuthenticated
        }

        // Refresh user profile to ensure subscription data is current. Reset pooled
        // connections first — a recent network change (e.g. app relaunch after switching
        // networks) can otherwise leave this request stuck on a dead socket and fail here
        // even though the session/subscription are actually fine.
        await apiClient.resetConnections()
        do {
            try await authService.fetchUserProfile()
        } catch {
            LogService.shared.logService("Connect failed: unable to refresh subscription status", level: .error)
            throw VPNError.connectionFailed("Unable to verify subscription status")
        }

        guard let user = authService.currentUser else {
            LogService.shared.logService("Connect failed: not authenticated", level: .error)
            throw VPNError.notAuthenticated
        }

        // Check if subscription exists and is active
        guard let expiresAt = user.subscriptionExpiresAt, expiresAt > Date() else {
            LogService.shared.logService("Connect failed: subscription expired", level: .error)
            throw VPNError.subscriptionExpired
        }

        // The account was just verified, so anything the tunnel recorded earlier is out of date.
        Self.sharedDefaults.removeObject(forKey: Self.accessEndedKey)
        Self.sharedDefaults.removeObject(forKey: Self.userStoppedKey)
        ServerStorage.saveTunnelOptions(.init(ipv6Enabled: ipv6Enabled, blockAds: blockAdsEnabled, blockMalware: blockMalwareEnabled))
        connectionState = .connecting
        isPreparingTunnel = true
        error = nil
        isConnectionHealthy = true
        health = TunnelHealth()
        if !isReconnecting {
            userInitiatedDisconnect = false
            reconnectAttempts = 0
        }
        lastKillSwitchEnabled = killSwitchEnabled
        lastIPv6Enabled = ipv6Enabled
        lastLANAccessEnabled = lanAccessEnabled
        lastBlockAdsEnabled = blockAdsEnabled
        lastBlockMalwareEnabled = blockMalwareEnabled

        // Set once this attempt has saved a blocking profile, so a failure can undo it.
        var didEnableKillSwitch = false

        do {
            // Phase 1: Fetch WireGuard configuration from API
            let connectRequest = ConnectRequest(serverId: serverId, blockAds: blockAdsEnabled, blockMalware: blockMalwareEnabled, dedicatedIpId: gatewayId)
            #if DEBUG && targetEnvironment(simulator) && os(tvOS)
            let response = VPNSimulation.connectResponse(serverId: serverId)
            #else
            let response = try await requestSession(connectRequest)
            #endif

            // TODO: Test whether vpn_session_id can be replayed to re-authenticate with the backend.
            // If it can, migrate this to Keychain (same pattern as auth token in KeychainService).
            // /connect just incremented the counter. A session still saved here is about to be
            // replaced, so release it or its slot is never freed.
            if let previous = Self.sharedDefaults.string(forKey: Self.sessionIdKey), previous != response.sessionId {
                cleanupOrphanedSession(previous, reason: "replaced by a new connect")
            }
            LogService.shared.logService("CONN_COUNTER: +1 /connect granted session \(Self.short(response.sessionId)) server=\(serverId) reconnect=\(isReconnecting)")
            self.sessionId = response.sessionId
            Self.sharedDefaults.set(response.sessionId, forKey: Self.sessionIdKey)
            Self.storeExitIP(response.server?.exitIp, forSession: response.sessionId)
            self.currentServerId = serverId
            self.currentGatewayId = gatewayId
            // Lets the WireDogTunnel extension know which server to reconnect to if it's ever
            // started standalone (e.g. from iOS Settings > VPN) rather than through the app.
            ServerStorage.setLastConnectedServer(serverId, gatewayId: gatewayId)

            // Cancelled while /connect was out: it was allowed to finish so there is an id to release.
            try Task.checkCancellation()
            LogService.shared.logService("Connecting to server \(serverId)")

            // Phase 2: Build WireGuard configuration
            let wgConfig = TunnelConfigService.buildWgQuickConfig(from: response.config, ipv6Enabled: ipv6Enabled)

            // Phase 3: Configure and start VPN
            guard let manager = vpnManager else {
                throw VPNError.managerNotAvailable
            }

            guard let protocolConfig = manager.protocolConfiguration as? NETunnelProviderProtocol else {
                throw VPNError.invalidConfiguration
            }

            // Configure kill switch
            configureKillSwitch(enabled: killSwitchEnabled, lanAccessEnabled: lanAccessEnabled, for: manager)
            didEnableKillSwitch = killSwitchEnabled

            // Assert enabled every connect, not just on first creation — a different VPN app (or
            // the user editing configs in Settings) can leave iOS having flipped our own manager's
            // isEnabled to false, which surfaces as NEVPNError.configurationDisabled on start.
            manager.isEnabled = true

            // The config holds the private key, so it is never saved in the system VPN profile: the
            // tunnel gets it through the start options below, or fetches a new one when iOS starts
            // it without the app. Setting nil also clears the copy that older versions saved.
            protocolConfig.providerConfiguration = nil

            // Save preferences
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()

            // A cancel (tap-again-to-cancel) may have arrived while awaiting the calls above —
            // check before starting the tunnel, since startVPNTunnel() itself isn't cancellable.
            try Task.checkCancellation()

            // Start the tunnel. iOS enforces a single active VPN tunnel system-wide — starting our
            // own tunnel here is sufficient to preempt whatever else (another app's VPN, or a
            // manually-selected system VPN profile) is currently connected; the OS tears the other
            // one down for us. See startTunnelWithAutoSwapRetry for the retry-on-conflict path.
            let options: [String: NSObject] = ["wgConfig": wgConfig as NSObject]
            try await startTunnelWithAutoSwapRetry(manager: manager, options: options)
            isPreparingTunnel = false

            // The tunnel just started — if a cancel landed in the narrow window right around this
            // call, tear it back down immediately rather than leaving an untracked live tunnel.
            if Task.isCancelled {
                LogService.shared.logService("CONN_COUNTER: cancel landed after tunnel start, session \(Self.short(sessionId)) — extension will release it", level: .warning)
                // Clear the shared sessionId *before* stopping — same ordering as disconnect().
                // The extension's stopTunnel() treats a still-present shared sessionId as "nobody
                // else is telling the backend about this," and calls /disconnect itself; clearing
                // it first here (rather than after, in cleanupLeakedSessionIfNeeded() below) avoids
                // a race where both the extension and this method's own cleanup call /disconnect
                // for the same session — the backend's /disconnect isn't idempotent, so a double
                // call would double-decrement the device counter, not just double-notify it.
                Self.sharedDefaults.removeObject(forKey: Self.sessionIdKey)
                manager.vpnConnection.stopVPNTunnel()
                throw CancellationError()
            }

            // Start statistics polling
            startStatisticsPolling()
            LogService.shared.logService("VPN tunnel started for server \(serverId) session=\(Self.short(sessionId))")
            logConnectionCounter("after connect")

        } catch let vpnError as VPNError {
            LogService.shared.logService("Connect failed: \(vpnError.localizedDescription ?? "unknown error")", level: .error)
            await abandonConnect(removingBlock: didEnableKillSwitch)
            connectionState = .disconnected
            self.error = vpnError
            throw vpnError
        } catch let nsError as NSError where nsError.domain == NEVPNErrorDomain {
            LogService.shared.logService("Connect failed: NEVPNError \(nsError.code) — \(nsError.localizedDescription)", level: .error)
            await abandonConnect(removingBlock: didEnableKillSwitch)
            connectionState = .disconnected
            let vpnError = Self.mapNEVPNError(nsError)
            self.error = vpnError
            throw vpnError
        } catch APIError.deviceLimitReached {
            LogService.shared.logService("Connect failed: device limit reached", level: .error)
            await abandonConnect(removingBlock: didEnableKillSwitch)
            connectionState = .disconnected
            let vpnError = VPNError.deviceLimitReached
            self.error = vpnError
            throw vpnError
        } catch {
            await abandonConnect(removingBlock: didEnableKillSwitch)
            connectionState = .disconnected
            if Self.isCancellation(error) {
                // User-initiated cancel (tap-again-to-cancel) — expected, not a failure.
                // Don't publish `self.error`, so no error alert surfaces for it.
                LogService.shared.logService("Connect cancelled")
                throw VPNError.cancelled
            }
            LogService.shared.logService("Connect failed: \(error.localizedDescription)", level: .error)
            let vpnError = VPNError.connectionFailed(error.localizedDescription)
            self.error = vpnError
            throw vpnError
        }
    }

    /// Asks the backend for a session. The request is not cancelled with the caller: the server
    /// counts the device as soon as it receives it, and without the reply there is no id to release.
    private func requestSession(_ request: ConnectRequest) async throws -> ConnectResponse {
        try Task.checkCancellation()
        let client = apiClient
        return try await Task { () throws -> ConnectResponse in
            try await client.request(endpoint: .connect, body: request)
        }.value
    }

    /// Undoes a connect that did not finish. A first connect takes its kill switch back out; a
    /// reconnect leaves it in place, which is what the kill switch is for.
    private func abandonConnect(removingBlock: Bool) async {
        cleanupLeakedSessionIfNeeded()
        if removingBlock && !isReconnecting {
            await removeBlock()
            // On-demand may have started a tunnel once the profile was saved.
            vpnManager?.vpnConnection.stopVPNTunnel()
        }
    }

    // MARK: - Starting Without the App's Own Request

    /// Starts the tunnel with no config, so the extension fetches one itself. Used while the kill
    /// switch is blocking: the app's own requests can't get out then, the extension's can.
    /// `lanAccessEnabled` rewrites the kill switch settings; nil leaves the profile as it is.
    func startBlockedTunnel(serverId: String, gatewayId: Int?, lanAccessEnabled: Bool?, userRequested: Bool) async throws {
        guard !connectInFlight else { throw VPNError.alreadyConnecting }
        connectInFlight = true
        defer {
            connectInFlight = false
            isPreparingTunnel = false
        }
        guard let manager = vpnManager else { throw VPNError.managerNotAvailable }

        LogService.shared.logService("Starting tunnel through the extension for server \(serverId) (userRequested=\(userRequested))")
        ServerStorage.setLastConnectedServer(serverId, gatewayId: gatewayId)
        currentServerId = serverId
        currentGatewayId = gatewayId
        Self.sharedDefaults.removeObject(forKey: Self.userStoppedKey)
        Self.sharedDefaults.removeObject(forKey: Self.accessEndedKey)
        Self.sharedDefaults.removeObject(forKey: Self.startErrorKey)
        if userRequested {
            userInitiatedDisconnect = false
            reconnectAttempts = 0
            error = nil
            // A tap is a fresh try: don't make it wait out the extension's retry delay.
            Self.sharedDefaults.removeObject(forKey: "standalone_connect_failure_count")
            Self.sharedDefaults.removeObject(forKey: "standalone_connect_last_failure_at")
        }

        connectionState = .connecting
        isPreparingTunnel = true
        isConnectionHealthy = true
        health = TunnelHealth()
        let generation = disconnectGeneration

        do {
            manager.isEnabled = true
            if let lanAccessEnabled {
                lastKillSwitchEnabled = true
                lastLANAccessEnabled = lanAccessEnabled
                configureKillSwitch(enabled: true, lanAccessEnabled: lanAccessEnabled, for: manager)
            }
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
            try Task.checkCancellation()
            guard generation == disconnectGeneration else { throw CancellationError() }
            try await startTunnelWithAutoSwapRetry(manager: manager, options: nil)
            isPreparingTunnel = false
            try Task.checkCancellation()
            startStatisticsPolling()
            // On-demand may have brought it up already, in which case no status change follows.
            if manager.vpnConnection.status == .connected {
                updateConnectionState()
            }
        } catch is CancellationError {
            // Only a user's cancel lifts the block. Being replaced by another start (a different
            // server picked, say) must leave it in place.
            if userInitiatedDisconnect {
                await removeBlock()
                manager.vpnConnection.stopVPNTunnel()
            }
            connectionState = .disconnected
            throw VPNError.cancelled
        } catch let nsError as NSError where nsError.domain == NEVPNErrorDomain {
            connectionState = .disconnected
            let vpnError = Self.mapNEVPNError(nsError)
            self.error = vpnError
            throw vpnError
        } catch {
            connectionState = .disconnected
            let vpnError = VPNError.connectionFailed(error.localizedDescription)
            self.error = vpnError
            throw vpnError
        }
    }

    /// Stops the tunnel and starts it again without lifting the kill switch in between.
    func restartKeepingBlock(serverId: String, gatewayId: Int?, lanAccessEnabled: Bool) async throws {
        LogService.shared.logService("Restarting tunnel with the kill switch held")
        let generation = disconnectGeneration
        userInitiatedDisconnect = true
        stopReconnecting()
        // Saved before stopping: on-demand can restart the tunnel the moment it stops.
        ServerStorage.setLastConnectedServer(serverId, gatewayId: gatewayId)
        vpnManager?.vpnConnection.stopVPNTunnel()

        for _ in 0..<80 {
            let status = vpnManager?.vpnConnection.status
            if status == .disconnected || status == .invalid { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }

        // Turned off while waiting: starting again would put the block back.
        guard generation == disconnectGeneration else { throw VPNError.cancelled }

        try await startBlockedTunnel(serverId: serverId, gatewayId: gatewayId, lanAccessEnabled: lanAccessEnabled, userRequested: true)
    }

    // MARK: - Switching Inside the Tunnel

    /// Moves the running tunnel to another server (or new DNS / IPv6 options) without stopping it,
    /// so nothing leaves outside it. The old session is released only afterwards, through the new
    /// server: releasing it first would cut the tunnel carrying the request.
    func switchInsideTunnel(serverId: String, gatewayId: Int?, ipv6Enabled: Bool, blockAdsEnabled: Bool, blockMalwareEnabled: Bool) async throws {
        guard connectionState == .connected, let manager = vpnManager else { throw VPNError.notConnected }
        guard !connectInFlight else { throw VPNError.alreadyConnecting }
        connectInFlight = true
        isSwitchingInsideTunnel = true
        defer {
            connectInFlight = false
            isSwitchingInsideTunnel = false
        }

        let generation = disconnectGeneration
        LogService.shared.logService("Switching inside the tunnel to server \(serverId)")

        let response: ConnectResponse
        do {
            let request = ConnectRequest(serverId: serverId, blockAds: blockAdsEnabled, blockMalware: blockMalwareEnabled, dedicatedIpId: gatewayId)
            #if DEBUG && targetEnvironment(simulator) && os(tvOS)
            response = VPNSimulation.connectResponse(serverId: serverId)
            #else
            do {
                response = try await requestSession(request)
            } catch APIError.deviceLimitReached {
                // At the limit with this device's own session counted: ask again as a switch.
                LogService.shared.logService("CONN_COUNTER: switch refused at the device limit — retrying as a switch")
                response = try await requestSession(ConnectRequest(serverId: serverId, blockAds: blockAdsEnabled, blockMalware: blockMalwareEnabled, dedicatedIpId: gatewayId, isSwitch: true))
            }
            #endif
        } catch APIError.deviceLimitReached {
            throw VPNError.deviceLimitReached
        } catch let error where Self.isCancellation(error) {
            throw VPNError.cancelled
        }
        LogService.shared.logService("CONN_COUNTER: +1 /connect granted session \(Self.short(response.sessionId)) server=\(serverId) (switch)")

        guard !Task.isCancelled, generation == disconnectGeneration else {
            cleanupOrphanedSession(response.sessionId, reason: "switch cancelled")
            throw VPNError.cancelled
        }

        let wgConfig = TunnelConfigService.buildWgQuickConfig(from: response.config, ipv6Enabled: ipv6Enabled)
        let replied = await manager.vpnConnection.updateTunnelConfiguration(wgConfig, sessionId: response.sessionId)
        // A lost or late reply doesn't mean it failed: the extension also records what it accepted.
        // Releasing a session the tunnel is using would leave it dead.
        guard replied || Self.sharedDefaults.string(forKey: Self.appliedSessionKey) == response.sessionId else {
            cleanupOrphanedSession(response.sessionId, reason: "tunnel did not accept the new server")
            throw VPNError.connectionFailed("The VPN could not switch servers")
        }
        guard generation == disconnectGeneration else {
            cleanupOrphanedSession(response.sessionId, reason: "disconnected during a switch")
            throw VPNError.cancelled
        }

        let previous = Self.sharedDefaults.string(forKey: Self.sessionIdKey)
        sessionId = response.sessionId
        Self.sharedDefaults.set(response.sessionId, forKey: Self.sessionIdKey)
        Self.storeExitIP(response.server?.exitIp, forSession: response.sessionId)
        currentServerId = serverId
        currentGatewayId = gatewayId
        lastIPv6Enabled = ipv6Enabled
        lastBlockAdsEnabled = blockAdsEnabled
        lastBlockMalwareEnabled = blockMalwareEnabled
        ServerStorage.setLastConnectedServer(serverId, gatewayId: gatewayId)
        ServerStorage.saveTunnelOptions(.init(ipv6Enabled: ipv6Enabled, blockAds: blockAdsEnabled, blockMalware: blockMalwareEnabled))
        health = TunnelHealth()
        isConnectionHealthy = true

        // Pooled connections were opened through the old server.
        await apiClient.resetConnections()
        if let previous, previous != response.sessionId {
            cleanupOrphanedSession(previous, reason: "switched server")
        }
    }

    /// True if `error` represents a cancelled operation — either a native `CancellationError`
    /// (from `Task.checkCancellation()`/our own explicit throw) or a cancelled network request
    /// (`URLSession` surfaces Task cancellation as `URLError.cancelled`, which `APIClient` wraps
    /// as `APIError.networkError`).
    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        if let apiError = error as? APIError,
           case .networkError(let underlying) = apiError,
           let urlError = underlying as? URLError, urlError.code == .cancelled {
            return true
        }
        return false
    }

    /// If connect() obtained a sessionId (and thus incremented the backend's device counter) before
    /// failing, notify the backend so the counter doesn't leak. No-op if we failed before that point.
    func cleanupLeakedSessionIfNeeded() {
        guard let leaked = self.sessionId else { return }
        LogService.shared.logService("CONN_COUNTER: connect failed after /connect granted session \(Self.short(leaked)) — releasing", level: .warning)
        cleanupOrphanedSession(leaked, reason: "connect() threw after sessionId obtained")
        self.sessionId = nil
        Self.sharedDefaults.removeObject(forKey: Self.sessionIdKey)
        if !isReconnecting {
            self.currentServerId = nil
            self.currentGatewayId = nil
        }
    }

    /// Starts our tunnel, auto-swapping in for whatever VPN (ours or another app's) is currently
    /// active. iOS enforces a single active tunnel system-wide, so simply starting our own tunnel
    /// is normally enough for the OS to preempt the other one — this is the standard way VPN apps
    /// handle switching on iOS. NEVPNError.configurationDisabled on the first attempt usually
    /// means our own manager's `isEnabled` flag had drifted to false (e.g. iOS reacting to another
    /// VPN app's config being edited/activated), not that the swap itself is disallowed — so we
    /// re-assert `isEnabled`, re-save/reload, and retry once before surfacing it as a real error.
    private func startTunnelWithAutoSwapRetry(manager: VPNTunnelManaging, options: [String: NSObject]?) async throws {
        do {
            try manager.vpnConnection.startVPNTunnel(options: options)
        } catch let nsError as NSError where nsError.domain == NEVPNErrorDomain
            && nsError.code == NEVPNError.Code.configurationDisabled.rawValue {
            LogService.shared.logService("Tunnel start hit configurationDisabled — retrying after re-enabling manager", level: .warning)
            manager.isEnabled = true
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
            try manager.vpnConnection.startVPNTunnel(options: options)
        }
    }

    /// Maps a raw NEVPNError into a user-facing VPNError. NEVPNError.configurationDisabled (code 2)
    /// surviving the enable/save/reload retry in startTunnelWithAutoSwapRetry indicates a genuine
    /// edge case (e.g. an MDM-enforced VPN profile the user isn't permitted to override) rather
    /// than the common "another VPN app is active" case, which the retry now resolves on its own.
    private static func mapNEVPNError(_ nsError: NSError) -> VPNError {
        guard let code = NEVPNError.Code(rawValue: nsError.code) else {
            return .connectionFailed(nsError.localizedDescription)
        }
        switch code {
        case .configurationDisabled:
            return .anotherVPNActive
        case .configurationInvalid, .configurationStale, .configurationUnknown:
            return .invalidConfiguration
        case .connectionFailed, .configurationReadWriteFailed:
            return .connectionFailed(nsError.localizedDescription)
        @unknown default:
            return .connectionFailed(nsError.localizedDescription)
        }
    }

    /// Cancels whatever is coming up, whether a first connect, a reconnect or a start by iOS.
    /// A cancel always lifts the kill switch: the user has asked for the VPN to be off.
    func cancelConnect() {
        if isReconnecting {
            LogService.shared.logService("CONN_COUNTER: cancelConnect during reconnect, session=\(Self.short(sessionId)) attempt=\(reconnectAttempts)")
            userInitiatedDisconnect = true
            disconnectGeneration += 1
            stopReconnecting()
            releaseSharedSession(reason: "reconnect cancelled")
            currentServerId = nil
            currentGatewayId = nil
            Task {
                await removeBlock()
                vpnManager?.vpnConnection.stopVPNTunnel()
            }
        } else if isSwitchingInsideTunnel {
            // A tunnel is already up; cancelling means turning it off.
            if connectionState == .connected || connectionState == .connecting {
                Task { await disconnect() }
            }
        } else if connectInFlight {
            // The caller cancels the task running connect(), which cleans up after itself.
            userInitiatedDisconnect = true
            if connectionState == .connecting {
                connectionState = .disconnecting
            }
        } else if connectionState == .connecting {
            Task { await disconnect() }
        }
    }

    /// Ends the VPN because the account is being signed out: releases the session (waiting for
    /// that while the token may still work), lifts any block and stops the tunnel. A release that
    /// can't be sent stays pending for the same account.
    func disconnectForSignOut() async {
        await waitUntilLoaded()
        await disconnect()
        if Self.sharedDefaults.string(forKey: Self.sessionIdKey) != nil {
            releaseSharedSession(reason: "signed out")
        }
        await lastCleanupTask?.value
    }

    /// Turns the VPN off from any state, including blocked with no tunnel.
    func disconnect() async {
        let isActive = connectionState == .connected || connectionState == .connecting
        guard isActive || isReconnecting || (connectionState == .disconnected && isProfileBlocking) else { return }

        userInitiatedDisconnect = true
        disconnectGeneration += 1
        stopReconnecting()
        isConnectionHealthy = true
        if isActive {
            connectionState = .disconnecting
        }

        // Stop statistics polling
        stopStatisticsPolling()

        releaseSharedSession(reason: "user-initiated disconnect")
        currentServerId = nil
        currentGatewayId = nil

        // Disable kill switch before stopping tunnel so the user has internet while disconnected.
        // It will be re-enabled on the next connect if the setting is still on.
        await removeBlock()

        // Stop VPN tunnel
        vpnManager?.vpnConnection.stopVPNTunnel()
        LogService.shared.logService("VPN disconnecting")
        // Connection state will be updated by status observer
    }

    /// Best-effort notification to the backend that a session is no longer valid, so its device-count
    /// slot is released. Captures `sessionId` by value so an in-flight cleanup for an old session can
    /// never race against / target a newer session's token obtained after this call was made.
    ///
    /// The sessionId is persisted to a durable pending-disconnect list *before* the network call is
    /// attempted, and only removed on confirmed success — if the app has no connectivity right now
    /// (e.g. mid-airplane-mode), the call fails silently as before, but the record survives so
    /// `retryPendingDisconnects()` can retry it on next launch instead of leaking the counter forever.
    func cleanupOrphanedSession(_ sessionId: String, reason: String) {
        // Guards against firing two concurrent /disconnect calls for the same session — e.g.
        // loadVPNManager()'s cold-start retry and the willEnterForeground retry can both fire within
        // the same launch. Without this, each would independently decrement the backend's
        // (non-idempotent) counter.
        // A simulated session was never registered with the backend; sending /disconnect for it
        // would 404 and then sit in the pending-retry list forever.
        if VPNSimulation.isSimulated(sessionId: sessionId) {
            LogService.shared.logService("VPN: simulated session \(Self.short(sessionId)) released locally (\(reason))")
            return
        }
        guard !sessionsPendingCleanup.contains(sessionId) else {
            LogService.shared.logService("CONN_COUNTER: /disconnect for \(Self.short(sessionId)) already in flight, skipping duplicate (\(reason))")
            return
        }
        sessionsPendingCleanup.insert(sessionId)

        LogService.shared.logService("CONN_COUNTER: -1 queued /disconnect for session \(Self.short(sessionId)) (\(reason))")
        Self.addPendingDisconnect(sessionId, owner: authService.currentUser?.id ?? authService.lastAccountId)
        let delay = disconnectNotifyDelayNanoseconds
        let client = apiClient
        lastCleanupTask = Task.detached { [weak self] in
            try? await Task.sleep(nanoseconds: delay) // time for tunnel to fully stop
            do {
                // The backend's /disconnect response body doesn't have a stable/decodable shape
                // worth depending on (it's just a human-readable message) — requestVoid skips
                // decoding entirely and only cares whether the call succeeded.
                try await client.requestVoid(
                    endpoint: .disconnect,
                    body: DisconnectRequest(sessionId: sessionId)
                )
                Self.removePendingDisconnect(sessionId)
                LogService.shared.logService("CONN_COUNTER: -1 /disconnect confirmed for session \(Self.short(sessionId)) (\(reason))")
                await self?.logConnectionCounter("after disconnect")
            } catch {
                LogService.shared.logService("CONN_COUNTER: /disconnect FAILED for session \(Self.short(sessionId)) (\(reason)): \(error.localizedDescription) — counter stays incremented until retried", level: .error)
                // Left in the pending list — retried via retryPendingDisconnects() on next launch.
            }
            await MainActor.run { self?.sessionsPendingCleanup.remove(sessionId) }
        }
    }

    // MARK: - Pending Disconnect Retry

    /// Durable record of sessionIds still owed a confirmed /disconnect. `nonisolated` and backed only
    /// by UserDefaults (thread-safe) + a serial queue, so it can be touched from the detached cleanup
    /// Task without hopping back to the main actor.
    private nonisolated static let pendingDisconnectsKey = "vpn_pending_disconnect_ids"
    /// [sessionId: account id] for the entries above, kept on this device only. The backend takes a
    /// release off whichever account sends it, so each must be sent by the account that made it.
    private nonisolated static let pendingOwnersKey = "vpn_pending_disconnect_accounts"
    /// Written by the extension ("vpn_user_stopped" ↔ TunnelStorage) when the user turns the
    /// tunnel off.
    nonisolated static let userStoppedKey = "vpn_user_stopped"
    /// Written by the extension ("vpn_start_error" ↔ TunnelStorage) when the backend refuses a
    /// start it made on its own.
    nonisolated static let startErrorKey = "vpn_start_error"
    /// Written by the extension ("vpn_applied_session" ↔ TunnelStorage) when it accepts a new config.
    nonisolated static let appliedSessionKey = "vpn_applied_session"
    private nonisolated static let pendingDisconnectsQueue = DispatchQueue(label: "com.wiredog.vpn.pendingDisconnects")

    /// Shared (App Group) storage for the active session's id — not UserDefaults.standard, since the
    /// WireDogTunnel extension can now originate its own session (a Settings-app-initiated connect)
    /// and needs the app's crash-recovery reconciliation in loadVPNManager() to see it too.
    nonisolated static let sessionIdKey = "vpn_session_id"
    /// [sessionId: exitIp] for the most recent session, written by whichever side (app or
    /// WireDogTunnel extension) called /connect. Keyed by session so a value left behind by any of
    /// the session-clearing paths can never be shown for a different session.
    nonisolated static let exitIPKey = "vpn_exit_ip"

    /// The exit IP the backend assigned to the current session, if known. Shown while connected,
    /// instead of looking the address up through the tunnel.
    var currentExitIP: String? {
        // Shared value first: a session the extension started on its own (iOS Settings, on-demand)
        // is only in shared storage until the app next relaunches.
        guard let sessionId = Self.sharedDefaults.string(forKey: Self.sessionIdKey) ?? sessionId,
              let stored = Self.sharedDefaults.dictionary(forKey: Self.exitIPKey) as? [String: String] else {
            return nil
        }
        return stored[sessionId]
    }

    private nonisolated static func storeExitIP(_ exitIP: String?, forSession sessionId: String) {
        if let exitIP, !exitIP.isEmpty {
            sharedDefaults.set([sessionId: exitIP], forKey: exitIPKey)
        } else {
            sharedDefaults.removeObject(forKey: exitIPKey)
        }
    }
    /// Session ids the extension couldn't release itself ("vpn_extension_unreleased" ↔
    /// TunnelStorage). Moved into the pending list so they are retried like any other.
    nonisolated static let extensionUnreleasedKey = "vpn_extension_unreleased"

    private nonisolated static func adoptExtensionUnreleasedSessions() {
        guard let ids = sharedDefaults.stringArray(forKey: extensionUnreleasedKey) else { return }
        ids.forEach { addPendingDisconnect($0, owner: nil) }
        sharedDefaults.removeObject(forKey: extensionUnreleasedKey)
    }

    private nonisolated static var sharedDefaults: UserDefaults {
        UserDefaults(suiteName: Config.appGroupIdentifier) ?? .standard
    }

    private nonisolated static func addPendingDisconnect(_ sessionId: String, owner: Int?) {
        pendingDisconnectsQueue.sync {
            var ids = Set(UserDefaults.standard.stringArray(forKey: pendingDisconnectsKey) ?? [])
            ids.insert(sessionId)
            UserDefaults.standard.set(Array(ids), forKey: pendingDisconnectsKey)

            var owners = UserDefaults.standard.dictionary(forKey: pendingOwnersKey) as? [String: Int] ?? [:]
            if let owner, owners[sessionId] == nil {
                owners[sessionId] = owner
                UserDefaults.standard.set(owners, forKey: pendingOwnersKey)
            }
        }
    }

    private nonisolated static func removePendingDisconnect(_ sessionId: String) {
        pendingDisconnectsQueue.sync {
            var ids = Set(UserDefaults.standard.stringArray(forKey: pendingDisconnectsKey) ?? [])
            ids.remove(sessionId)
            UserDefaults.standard.set(Array(ids), forKey: pendingDisconnectsKey)

            var owners = UserDefaults.standard.dictionary(forKey: pendingOwnersKey) as? [String: Int] ?? [:]
            if owners.removeValue(forKey: sessionId) != nil {
                UserDefaults.standard.set(owners, forKey: pendingOwnersKey)
            }
        }
    }

    nonisolated static func pendingDisconnectIds() -> [String] {
        pendingDisconnectsQueue.sync {
            UserDefaults.standard.stringArray(forKey: pendingDisconnectsKey) ?? []
        }
    }

    /// Retries any /disconnect calls that were owed but never confirmed — e.g. the app had no
    /// connectivity right as cleanupOrphanedSession()'s fire-and-forget call went out, so nothing
    /// ever reached the backend. The backend's /disconnect is NOT idempotent (it unconditionally
    /// decrements on every valid call), so cleanupOrphanedSession()'s per-session in-flight guard is
    /// what keeps a repeated retry from double-decrementing a session that's already being retried.
    func retryPendingDisconnects() {
        Self.adoptExtensionUnreleasedSessions()
        let owners = UserDefaults.standard.dictionary(forKey: Self.pendingOwnersKey) as? [String: Int] ?? [:]
        for sessionId in Self.pendingDisconnectIds() {
            // Waits until the account that made it is the one signed in.
            if let owner = owners[sessionId], owner != authService.currentUser?.id { continue }
            cleanupOrphanedSession(sessionId, reason: "retrying pending disconnect from previous launch")
        }
    }

    // MARK: - Access Ended

    /// Written by the tunnel extension ("vpn_access_ended" ↔ TunnelStorage) when it ends itself
    /// because the account lost access.
    nonisolated static let accessEndedKey = "vpn_access_ended"
    private var isReleasingBlock = false

    private var accessEndedReason: String? {
        Self.sharedDefaults.string(forKey: Self.accessEndedKey)
    }

    /// Turns off the kill switch and on-demand after the tunnel ended itself, so the device is not
    /// left without internet. Needs no network. The record is kept if saving fails, to retry on the
    /// next launch or foreground.
    func releaseBlockIfAccessEnded() async {
        guard let reason = accessEndedReason, let manager = vpnManager, !isReleasingBlock else { return }
        isReleasingBlock = true
        defer { isReleasingBlock = false }

        userInitiatedDisconnect = true
        disconnectGeneration += 1
        stopReconnecting()

        do {
            try await manager.loadFromPreferences()
            configureKillSwitch(enabled: false, for: manager)
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
        } catch {
            LogService.shared.logService("Access ended: could not remove the kill switch: \(error.localizedDescription)", level: .error)
            return
        }
        manager.vpnConnection.stopVPNTunnel()
        stopStatisticsPolling()
        Self.sharedDefaults.removeObject(forKey: Self.accessEndedKey)

        releaseSharedSession(reason: "account access ended")
        currentServerId = nil
        currentGatewayId = nil
        refreshKillSwitchState()

        LogService.shared.logService("Access ended (\(reason)): VPN turned off and kill switch removed", level: .warning)
        error = .accessEnded(reason == "signIn"
            ? "The VPN was turned off because you were signed out."
            : "Your subscription is no longer active, so the VPN was turned off.")
    }

    // MARK: - Status Observation

    private func observeVPNStatus() {
        // Remove existing observer if any
        if let observer = statusObserver {
            NotificationCenter.default.removeObserver(observer)
        }

        statusObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange,
            object: vpnManager?.vpnConnection,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.updateConnectionState()
            }
        }
    }

    private func refreshKillSwitchState() {
        #if os(iOS)
        let active = (vpnManager?.protocolConfiguration as? NETunnelProviderProtocol)?.includeAllNetworks ?? false
        #else
        let active = false
        #endif
        if active != isKillSwitchActive {
            isKillSwitchActive = active
        }
    }

    func updateConnectionState() {
        refreshKillSwitchState()
        guard let status = vpnManager?.vpnConnection.status else {
            connectionState = .disconnected
            return
        }

        switch status {
        case .invalid, .disconnected:
            // Until the tunnel has been started there is nothing to drop. Saving a new VPN profile
            // (first install) still reports "disconnected", and treating that as a drop released
            // the session just granted, leaving the tunnel up with no exit IP.
            if isPreparingTunnel && connectionState == .connecting {
                LogService.shared.logService("VPN status: disconnected while preparing the tunnel — ignored")
                return
            }
            let wasActive = connectionState == .connected || connectionState == .connecting || connectionState == .disconnecting
            LogService.shared.logService("VPN status: disconnected (wasActive=\(wasActive), userInitiated=\(userInitiatedDisconnect), session=\(Self.short(sessionId)), server=\(currentServerId ?? "none"))")
            connectionState = .disconnected
            stopStatisticsPolling()
            health = TunnelHealth()

            // Auto-reconnect on unexpected disconnect, unless the tunnel ended itself because the
            // account lost access, or the user turned it off in iOS Settings.
            if accessEndedReason != nil {
                Task { await releaseBlockIfAccessEnded() }
            } else if wasActive && !userInitiatedDisconnect && Self.sharedDefaults.bool(forKey: Self.userStoppedKey) {
                LogService.shared.logService("VPN turned off outside the app — not reconnecting")
                UserDefaults.standard.set(true, forKey: VPNManager.userManuallyDisconnectedKey)
                stopReconnecting()
                // With on-demand on, iOS restarts the tunnel and the extension handles the session.
                if vpnManager?.isOnDemandEnabled == true {
                    sessionId = nil
                } else {
                    releaseSharedSession(reason: "turned off outside the app")
                    currentServerId = nil
                    currentGatewayId = nil
                }
            } else if wasActive && !userInitiatedDisconnect,
                      let reason = Self.sharedDefaults.string(forKey: Self.startErrorKey) {
                // The backend refused the extension. Trying again would get the same answer.
                Self.sharedDefaults.removeObject(forKey: Self.startErrorKey)
                LogService.shared.logService("Tunnel start refused: \(reason)", level: .error)
                stopReconnecting()
                // iOS keeps retrying: say it once, until the user tries again.
                if case .refused(let shown) = error, shown == reason {
                    LogService.shared.logService("Same refusal as before — not repeating the alert")
                } else {
                    error = .refused(reason)
                }
            } else if wasActive && !userInitiatedDisconnect && currentServerId != nil {
                LogService.shared.logService("CONN_COUNTER: unexpected drop, session=\(Self.short(sessionId)) — reconnecting", level: .warning)
                // With on-demand on, the extension releases the old session when it starts again.
                // Otherwise release it, unless the extension already did on its way down.
                if vpnManager?.isOnDemandEnabled == true {
                    sessionId = nil
                } else {
                    releaseSharedSession(reason: "tunnel dropped")
                }

                attemptReconnect()
            }
        case .connecting, .reasserting:
            LogService.shared.logService("VPN status: connecting (session=\(Self.short(sessionId)))")
            connectionState = .connecting
        case .connected:
            LogService.shared.logService("VPN status: connected (session=\(Self.short(sessionId)), shared=\(Self.short(Self.sharedDefaults.string(forKey: Self.sessionIdKey))))")
            connectionState = .connected
            isReconnecting = false
            reconnectAttempts = 0
            // The extension may have started this tunnel with a session of its own.
            if let shared = Self.sharedDefaults.string(forKey: Self.sessionIdKey) {
                sessionId = shared
            }
            restoreReconnectContext()
            if statisticsTimer == nil {
                startStatisticsPolling()
            }
        case .disconnecting:
            LogService.shared.logService("VPN status: disconnecting")
            connectionState = .disconnecting
        @unknown default:
            LogService.shared.logService("VPN status: unknown", level: .warning)
            connectionState = .disconnected
        }
    }

    // MARK: - Auto-Reconnect

    private static func cannotBeRetried(_ error: VPNError) -> Bool {
        switch error {
        case .subscriptionExpired, .notAuthenticated, .deviceLimitReached: return true
        default: return false
        }
    }

    func attemptReconnect() {
        guard reconnectAttempts < maxReconnectAttempts,
              let serverId = currentServerId else {
            isReconnecting = false
            if reconnectAttempts >= maxReconnectAttempts {
                LogService.shared.logService("Reconnection failed after \(maxReconnectAttempts) attempts", level: .error)
                error = .connectionFailed("Reconnection failed after \(maxReconnectAttempts) attempts")
                if vpnManager?.isOnDemandEnabled != true {
                    releaseSharedSession(reason: "reconnect attempts exhausted")
                }
                currentServerId = nil
                currentGatewayId = nil
            }
            return
        }

        isReconnecting = true
        reconnectAttempts += 1
        LogService.shared.logService("Auto-reconnect attempt \(reconnectAttempts)/\(maxReconnectAttempts)", level: .warning)

        // Exponential backoff with jitter, scaled by reconnectBaseDelay/reconnectMaxDelay
        // (defaults: 1s, 2s, 4s, 8s, 15s max)
        let baseDelay = min(reconnectBaseDelay * pow(2.0, Double(reconnectAttempts - 1)), reconnectMaxDelay)
        let jitterFactor = Double.random(in: 0.5...1.5)
        let delay = baseDelay * jitterFactor

        reconnectTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))

            guard !Task.isCancelled, !userInitiatedDisconnect else { return }

            do {
                if isProfileBlocking {
                    try await startBlockedTunnel(serverId: serverId, gatewayId: currentGatewayId, lanAccessEnabled: nil, userRequested: false)
                } else {
                    try await connect(
                        serverId: serverId,
                        gatewayId: currentGatewayId,
                        killSwitchEnabled: lastKillSwitchEnabled,
                        ipv6Enabled: lastIPv6Enabled,
                        lanAccessEnabled: lastLANAccessEnabled,
                        blockAdsEnabled: lastBlockAdsEnabled,
                        blockMalwareEnabled: lastBlockMalwareEnabled
                    )
                }
            } catch VPNError.anotherVPNActive {
                // Not a transient failure — retrying against a system VPN slot another app
                // owns will just fail the same way every time until the user switches back
                // to WireDog in Settings. Stop the loop instead of burning all retry attempts.
                LogService.shared.logService("Reconnect aborted: another VPN configuration is active", level: .error)
                isReconnecting = false
                reconnectAttempts = 0
                currentServerId = nil
                currentGatewayId = nil
                releaseSharedSession(reason: "reconnect aborted — another VPN active")
            } catch VPNError.cancelled {
                // Cancelled by the user.
            } catch let failure as VPNError where Self.cannotBeRetried(failure) {
                // Trying again would fail the same way.
                self.error = failure
                stopReconnecting()
                currentServerId = nil
                currentGatewayId = nil
            } catch {
                // A failure before the tunnel starts changes no status, so the next try is
                // scheduled from here.
                LogService.shared.logService("Reconnect attempt \(reconnectAttempts) failed: \(error.localizedDescription)", level: .warning)
                if !Task.isCancelled && !userInitiatedDisconnect {
                    attemptReconnect()
                }
            }
        }
    }

    // MARK: - Statistics

    private func startStatisticsPolling() {
        stopStatisticsPolling()
        statisticsTimer = Timer.scheduledTimer(
            withTimeInterval: Config.statisticsPollingInterval,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.fetchStatistics()
            }
        }
    }

    private func stopStatisticsPolling() {
        statisticsTimer?.invalidate()
        statisticsTimer = nil
        statistics = nil
    }

    private func fetchStatistics() async {
        #if DEBUG && targetEnvironment(simulator) && os(tvOS)
        if let simulated = vpnManager?.vpnConnection as? SimulatedVPNConnection {
            let stats = simulated.nextStatistics()
            statistics = stats
            health.record(handshake: stats.lastHandshake, isPaused: false, at: Date())
            checkConnectionHealth()
            return
        }
        #endif
        guard let session = vpnManager?.vpnConnection as? NETunnelProviderSession else {
            checkConnectionHealth()
            return
        }

        let message = TunnelMessage(type: .getStatistics)
        guard let messageData = try? JSONEncoder().encode(message) else { return }

        do {
            try session.sendProviderMessage(messageData) { [weak self] responseData in
                guard let data = responseData,
                      let stats = try? JSONDecoder().decode(TunnelStatistics.self, from: data) else {
                    Task { @MainActor in
                        self?.checkConnectionHealth()
                    }
                    return
                }

                Task { @MainActor in
                    self?.statistics = stats
                    self?.health.record(handshake: stats.lastHandshake, isPaused: stats.isPaused ?? false, at: Date())

                    self?.checkConnectionHealth()
                }
            }
        } catch {
            LogService.shared.logService("Failed to fetch statistics: \(error)", level: .error)
            checkConnectionHealth()
        }
    }

    private func checkConnectionHealth() {
        guard connectionState == .connected else { return }
        refreshKillSwitchState()

        // After foregrounding, give WireGuard time to complete a fresh handshake before
        // evaluating health — stale background-era timestamps would cause false positives.
        let inGracePeriod = foregroundedAt.map {
            Date().timeIntervalSince($0) < Self.foregroundGracePeriod
        } ?? false

        // nil: no statistics yet, so leave things as they are.
        guard let healthy = health.isHealthy(at: Date(), inGracePeriod: inGracePeriod) else { return }
        if !healthy && isConnectionHealthy {
            let reason = health.isAwaitingNewHandshake ? "no network, waiting for a new handshake" : "no recent handshake"
            LogService.shared.logService("Connection unhealthy: \(reason)", level: .warning)
        }
        isConnectionHealthy = healthy
    }

    /// Called when the app returns to the foreground. Triggers an immediate stats fetch
    /// so fresh WireGuard data is available as soon as possible. Health state and grace
    /// period are already set by the willEnterForeground notification observer in init.
    func handleAppForeground() {
        logConnectionCounter("app foreground")
        guard connectionState == .connected else { return }
        Task { await fetchStatistics() }
    }

    deinit {
        if let observer = statusObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        statisticsTimer?.invalidate()
    }
}
