import Foundation
import Combine
import Network
import UIKit
import SwiftUI

@MainActor
class VPNManager: ObservableObject {
    // MARK: - Published Properties
    @Published var connectionState: ConnectionState = .disconnected
    @Published var selectedServer: Server?
    @Published var connectionStats: ConnectionStats
    @Published var settings: VPNSettings = VPNSettings()
    @Published var availableServers: [Server] = []
    @Published var recommendedServers: [Server] = []
    @Published var recentServers: [Server] = []
    @Published var favoriteServers: [Server] = []
    @Published var connectionDuration: TimeInterval = 0
    @Published var user: User?
    @Published var publicIP: String?
    @Published var originalIP: String?
    @Published var currentLocation: String?
    @Published var isLoading = false
    @Published var isFetchingNetworkInfo = false
    /// True while a server switch is tearing down the old tunnel before bringing up the new
    /// one. Lets the UI (e.g. the map marker) treat that whole disconnect-old → connect-new
    /// sequence as one continuous "in progress" state instead of flickering through the
    /// intermediate connected/disconnected values `connectionState` genuinely passes through.
    @Published private(set) var isSwitchingServer = false
    @Published var isConnectionHealthy = true
    @Published private(set) var isKillSwitchActive = false
    @Published var errorMessage: String?
    @Published var needsSubscription: Bool = false
    @Published var showReviewPrompt: Bool = false
    private(set) var pendingServer: Server? = nil

    // MARK: - Services
    private let vpnService = VPNService.shared
    private let authService = AuthService.shared
    private let ipService = IPService.shared

    // MARK: - Status Presentation

    private var statusPresentation: VPNStatusPresentation {
        VPNStatusPresentation(state: connectionState, isHealthy: isConnectionHealthy, isKillSwitchActive: isKillSwitchActive, isBlocked: isTrafficBlocked)
    }

    /// The kill switch is blocking all traffic and no tunnel is up or coming up.
    var isTrafficBlocked: Bool { connectionState == .disconnected && isKillSwitchActive }

    var statusText: String { statusPresentation.text }
    var statusColor: Color { statusPresentation.color }
    var statusIconName: String { statusPresentation.iconName }
    /// A line explaining an unhealthy connection, nil otherwise.
    var statusDetail: String? { statusPresentation.detail }

    // MARK: - Private Properties
    private var timer: Timer?
    private var cancellables = Set<AnyCancellable>()
    private var serverCacheTimestamp: Date?
    private let serverCacheTTL: TimeInterval = 5 * 60 // 5 minutes
    private var lastAPIServers: [APIServer] = []
    private static let lastConnectedServerKey = "lastConnectedServerId"
    static let userManuallyDisconnectedKey = "userManuallyDisconnected"
    private static let connectedAtKey = "vpnConnectedAt"
    private var hasRecordedReviewPromptForCurrentConnection = false
    private var connectTask: Task<Void, Never>?
    // True while a connect(to:) task is running, including its pre-flight checks.
    private var isConnectAttemptActive = false

    // Network monitoring for auto-connect triggers
    private var pathMonitor: NWPathMonitor?
    private let pathMonitorQueue = DispatchQueue(label: "com.wiredog.vpn.pathmonitor", qos: .utility)
    private var isInitialPathUpdate = true
    private var networkAutoConnectTask: Task<Void, Never>?

    // Foreground latency polling
    private var latencyPollingTask: Task<Void, Never>?
    private static let latencyPollingInterval: TimeInterval = 60
    private static let latencyPollingJitter: TimeInterval = 20

    // MARK: - Initialization

    init() {
        self.connectionStats = ConnectionStats(
            downloadSpeed: 0,
            uploadSpeed: 0,
            connectionTime: 0,
            dataTransferred: 0
        )

        self.settings = SettingsStorage.loadSettings()

        setupBindings()
        setupSettingsObserver()

        // The user's own address and city. Waits for the VPN profile to load, so a tunnel that
        // is already up is seen and no lookup is made.
        refreshNetworkInfo()

        // Load initial data
        Task {
            await loadSavedServers()
            await loadServers()
            await measureLatencies()
            startLatencyPolling()
        }

        // Monitor network path changes for auto-connect (WiFi join, network recovery, device wake)
        setupNetworkMonitoring()
        setupLatencyPollingLifecycle()
    }

    // MARK: - Bindings

    private func setupBindings() {
        // Bind VPN service connection state
        vpnService.$connectionState
            .combineLatest(vpnService.$isReconnecting)
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state, isReconnecting in
                guard let self = self else { return }

                if isReconnecting && state == .disconnected {
                    self.connectionState = .reconnecting
                } else {
                    self.connectionState = state
                }

                // A tunnel is starting or up: drop any lookup still running.
                if state != .disconnected || isReconnecting {
                    self.cancelNetworkLookup()
                }

                if state == .connected {
                    let savedStart = UserDefaults.standard.object(forKey: Self.connectedAtKey) as? Date
                    self.startTimer(restoreFrom: savedStart)
                    if !self.hasRecordedReviewPromptForCurrentConnection {
                        self.hasRecordedReviewPromptForCurrentConnection = true
                        if ReviewPromptService.shared.recordSuccessfulConnection() {
                            self.showReviewPrompt = true
                        }
                    }
                    Task { await self.fetchPublicIPOnConnect() }
                } else if state == .disconnected && !isReconnecting {
                    self.hasRecordedReviewPromptForCurrentConnection = false
                    self.stopTimer()
                    self.connectionDuration = 0
                    self.resetStats()
                    self.refreshNetworkInfo()
                    Task { await self.measureLatencies() }
                }
            }
            .store(in: &cancellables)

        // Bind VPN statistics
        vpnService.$statistics
            .compactMap { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] stats in
                self?.updateStats(from: stats)
            }
            .store(in: &cancellables)

        // Bind auth service user
        authService.$currentUser
            .receive(on: DispatchQueue.main)
            .sink { [weak self] profile in
                if let profile = profile {
                    self?.user = User(
                        username: profile.username ?? profile.displayName ?? profile.accountNumber ?? "User",
                        accountNumber: profile.accountNumber ?? "",
                        subscriptionPlan: profile.planTier.rawValue.capitalized,
                        subscriptionEndDate: profile.subscriptionExpiresAt
                    )
                } else {
                    self?.user = nil
                }
            }
            .store(in: &cancellables)

        // A tunnel that is already up outlives the connect-time subscription check, so every
        // /auth/me refresh (foreground, post-purchase, etc.) re-checks entitlement and tears the
        // tunnel down if it has lapsed. A nil profile (sign-out, failed decode) is ignored.
        authService.$currentUser
            .compactMap { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] profile in
                self?.disconnectIfEntitlementLost(profile)
            }
            .store(in: &cancellables)

        // No tunnel or kill switch block may outlive the sign-in it belongs to.
        authService.willSignOut = { [weak self] in
            UserDefaults.standard.set(true, forKey: Self.userManuallyDisconnectedKey)
            self?.connectTask?.cancel()
            await VPNService.shared.disconnectForSignOut()
        }
        authService.sessionDidExpire = { [weak self] in
            self?.connectTask?.cancel()
            Task { await VPNService.shared.disconnectForSignOut() }
        }

        // Releases still owed by this account can be sent now.
        authService.$currentUser
            .map { $0?.id }
            .removeDuplicates()
            .compactMap { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.vpnService.retryPendingDisconnects()
            }
            .store(in: &cancellables)

        // The server list depends on who is signed in: an organization member on a
        // dedicated-network-only plan gets a different list than the public one. The list is also
        // fetched at launch, before anyone has signed in, so drop the cache whenever auth flips
        // and reload.
        authService.$isAuthenticated
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isAuthenticated in
                guard let self = self else { return }
                // Nothing from this account's list may carry over to the next one.
                if !isAuthenticated {
                    self.availableServers = []
                    self.recommendedServers = []
                    self.favoriteServers = []
                    self.recentServers = []
                    self.lastAPIServers = []
                    self.selectedServer = nil
                }
                self.serverCacheTimestamp = nil
                Task { await self.loadServers() }
            }
            .store(in: &cancellables)

        // Bind connection health
        vpnService.$isConnectionHealthy
            .receive(on: DispatchQueue.main)
            .sink { [weak self] healthy in
                self?.isConnectionHealthy = healthy
            }
            .store(in: &cancellables)

        vpnService.$isKillSwitchActive
            .receive(on: DispatchQueue.main)
            .sink { [weak self] active in
                self?.isKillSwitchActive = active
            }
            .store(in: &cancellables)

        // Bind VPN errors
        vpnService.$error
            .compactMap { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] error in
                LogService.shared.logApp("[VPNManager] VPN error: \(error.localizedDescription)", level: .error)
                // Same flag as a manual disconnect so auto-connect doesn't bring it back up.
                if case .accessEnded = error {
                    UserDefaults.standard.set(true, forKey: Self.userManuallyDisconnectedKey)
                }
                self?.errorMessage = error.localizedDescription
            }
            .store(in: &cancellables)
    }

    private func setupSettingsObserver() {
        $settings
            .debounce(for: .milliseconds(300), scheduler: DispatchQueue.main)
            .sink { settings in
                SettingsStorage.saveSettings(settings)
                // The extension reads these when it starts the tunnel without the app.
                ServerStorage.saveTunnelOptions(.init(
                    ipv6Enabled: settings.isIPv6Enabled,
                    blockAds: settings.isBlockAdsEnabled,
                    blockMalware: settings.isBlockMalwareEnabled
                ))
            }
            .store(in: &cancellables)
    }

    // MARK: - Server Management

    func loadServers() async {
        // Return cache if still fresh
        if let cacheTime = serverCacheTimestamp,
           Date().timeIntervalSince(cacheTime) < serverCacheTTL,
           !availableServers.isEmpty {
            LogService.shared.logApp("[VPNManager] Servers loaded from cache (\(availableServers.count) servers)")
            return
        }

        isLoading = true
        defer { isLoading = false }

        let generation = ServerListCache.generation
        do {
            let apiServers: [APIServer] = try await APIClient.shared.request(
                endpoint: .servers
            )
            // Signed out while the request was in flight: this is the previous account's list.
            guard generation == ServerListCache.generation else { return }
            if KeychainService.shared.hasAuthToken {
                ServerListCache.save(apiServers)
            }

            await showServers(apiServers)
            serverCacheTimestamp = Date()

            LogService.shared.logApp("[VPNManager] Servers loaded from API (\(availableServers.count) servers)")

            // The public fleet is never empty, so an empty list for a signed-in account means a
            // business plan restricted to the organization's own network with no location set up.
            if availableServers.isEmpty && authService.isAuthenticated {
                errorMessage = "No locations are available for your account yet. If you're on a business plan, contact your organization's administrator."
            }

        } catch let apiError as APIError {
            if case .unauthorized = apiError {
                authService.handleUnauthorized()
                return
            }
            // Fallback to stale cache
            if !availableServers.isEmpty {
                LogService.shared.logApp("[VPNManager] Failed to load servers from API, using stale cache: \(apiError.localizedDescription)", level: .warning)
                return
            }
            LogService.shared.logApp("[VPNManager] Failed to load servers from API: \(apiError.localizedDescription)", level: .error)
            errorMessage = apiError.localizedDescription
        } catch {
            // Fallback to stale cache if available
            if !availableServers.isEmpty {
                LogService.shared.logApp("[VPNManager] Failed to load servers, using stale cache: \(error.localizedDescription)", level: .warning)
                return
            }
            LogService.shared.logApp("[VPNManager] Failed to load servers from API: \(error.localizedDescription)", level: .error)
            errorMessage = "Failed to load servers. Please check your connection."
        }
    }

    /// Shows the list saved from the last successful load, before asking the network for a new one.
    /// serverCacheTimestamp stays nil so it is refreshed straight away.
    private func loadSavedServers() async {
        guard KeychainService.shared.hasAuthToken, availableServers.isEmpty,
              let saved = ServerListCache.load(), !saved.isEmpty else { return }
        await showServers(saved)
        LogService.shared.logApp("[VPNManager] Showing saved server list (\(availableServers.count) servers)")
    }

    private func showServers(_ apiServers: [APIServer]) async {
        let generation = ServerListCache.generation

        // Convert API servers to local Server model
        var servers = apiServers.map { apiServer in
            Server.from(apiServer: apiServer, isFavorite: ServerStorage.isFavorite(apiServer.id))
        }

        // Apply cached latencies immediately so the UI is never blank
        let cached = await LatencyService.shared.loadCache()
        guard generation == ServerListCache.generation else { return }
        applyLatencies(cached, to: &servers)

        lastAPIServers = apiServers
        availableServers = servers
        updateServerFavoriteStates()
        updateRecommendedServers()

        // Also re-pick when the current selection is no longer offered (e.g. the account just
        // changed and the new list is restricted to the organization's own servers).
        if selectedServer == nil || !availableServers.contains(where: { $0.id == selectedServer?.id }) {
            if let lastServerId = UserDefaults.standard.string(forKey: Self.lastConnectedServerKey),
               let lastServer = availableServers.first(where: { $0.id == lastServerId }) {
                selectedServer = lastServer
            } else {
                selectedServer = availableServers.first
            }
        }
    }

    /// Measures fresh latencies for all servers and updates the UI.
    /// Only runs while disconnected: probes made with the tunnel up are routed through the
    /// connected node, which inflates every server's latency. While connected, the last
    /// pre-connect values (and persisted cache) are left untouched.
    func measureLatencies() async {
        guard connectionState == .disconnected else { return }
        let fresh = await LatencyService.shared.measureAll(availableServers)
        // A connect may have started mid-measurement; those samples are tunnel-skewed.
        guard connectionState == .disconnected else { return }
        guard !fresh.isEmpty else { return }
        await LatencyService.shared.saveCache(fresh)
        applyLatencies(fresh, to: &availableServers)
        updateRecommendedServers()
    }

    // MARK: - Latency Polling

    private func startLatencyPolling() {
        latencyPollingTask?.cancel()
        latencyPollingTask = Task { [weak self] in
            while !Task.isCancelled {
                let jitter = TimeInterval.random(in: 0...Self.latencyPollingJitter)
                let delay = Self.latencyPollingInterval + jitter
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled else { break }
                await self?.measureLatencies()
            }
        }
    }

    private func stopLatencyPolling() {
        latencyPollingTask?.cancel()
        latencyPollingTask = nil
    }

    private func setupLatencyPollingLifecycle() {
        NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.stopLatencyPolling()
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.startLatencyPolling()
        }
    }

    private func applyLatencies(_ latencies: [String: Int], to servers: inout [Server]) {
        for i in servers.indices {
            if let ms = latencies[servers[i].id] {
                servers[i].latencyMs = ms
            }
        }
    }

    private func updateRecommendedServers() {
        let measured = availableServers.filter { $0.latencyMs > 0 && $0.load < 0.8 }
        if measured.isEmpty {
            // First launch before any measurement — fall back to backend isRecommended flag
            let recommendedIds = Set(lastAPIServers.filter { $0.isRecommended }.map { $0.id })
            recommendedServers = availableServers.filter { recommendedIds.contains($0.id) }
        } else {
            // score = latency + (load% × 2)  where load% = load * 100
            recommendedServers = Array(
                measured
                    .sorted { ($0.latencyMs + Int($0.load * 100) * 2) < ($1.latencyMs + Int($1.load * 100) * 2) }
                    .prefix(3)
            )
        }
    }

    // MARK: - Connection Methods

    /// tvOS can't enforce a kill switch (`includeAllNetworks` is unavailable), so it is never
    /// offered or applied there, whatever a stored setting says.
    private var killSwitchEnabled: Bool {
        #if os(tvOS)
        return false
        #else
        return settings.isKillSwitchEnabled
        #endif
    }

    /// Shows the paywall up front (not in response to a connect attempt), so an unpaid account
    /// learns it needs a plan before it taps Connect. There's no server to resume afterwards.
    func presentPaywall() {
        pendingServer = nil
        needsSubscription = true
    }

    func connect(to server: Server) {
        guard connectionState == .disconnected else { return }
        // connectionState stays .disconnected for the whole pre-flight below (profile refresh, app
        // config), so a second trigger would start a second connect and replace connectTask,
        // leaving the first one impossible to cancel.
        guard !isConnectAttemptActive else {
            LogService.shared.logApp("[VPNManager] Connect ignored: another connect attempt is already running")
            return
        }
        isConnectAttemptActive = true
        cancelNetworkLookup()

        LogService.shared.logApp("[VPNManager] Connect requested: \(server.city ?? server.countryName) (\(server.id))")

        connectTask = Task {
            // An attempt that ends without a tunnel (paywall, maintenance) changes no state, so
            // look again here. Does nothing if a tunnel is up or coming up.
            defer {
                isConnectAttemptActive = false
                refreshNetworkInfo()
            }
            do {
                // With the kill switch blocking, the app's own requests can't get out, so none of
                // the checks below could run. The extension connects instead, and the backend
                // enforces the subscription there.
                if vpnService.isProfileBlocking {
                    if killSwitchEnabled {
                        // Cached config only: nothing can be fetched while blocked.
                        switch AppConfigService.shared.updateAction {
                        case .maintenance:
                            errorMessage = "WireDog VPN is currently under maintenance. Please try again later."
                            return
                        case .forceUpdate(let message):
                            errorMessage = "A required update is available. Please update the app before connecting. \(message)"
                            return
                        case .softUpdate, .none:
                            break
                        }
                        pendingServer = nil
                        selectedServer = server
                        errorMessage = nil
                        UserDefaults.standard.set(false, forKey: Self.userManuallyDisconnectedKey)
                        try await vpnService.startBlockedTunnel(
                            serverId: server.connectServerId,
                            gatewayId: server.gatewayId,
                            lanAccessEnabled: settings.isLANAccessEnabled,
                            userRequested: true
                        )
                        remember(server)
                        return
                    }
                    await vpnService.removeBlock()
                }

                // Subscription check. The foreground refresh in MainTabView normally keeps this
                // current, but if the user pays on the website and switches back fast enough to
                // beat that refresh, the cached profile can still show inactive here — refetch
                // once before actually surfacing the paywall, so a just-completed purchase doesn't
                // force a cold restart to be recognized.
                if authService.currentUser == nil {
                    try? await authService.fetchUserProfile()
                }

                guard let userProfile = authService.currentUser else {
                    LogService.shared.logApp("[VPNManager] Connect failed: user profile not loaded", level: .error)
                    errorMessage = "Unable to verify subscription. Please try logging out and back in."
                    return
                }

                // hasEntitlement, not a bare expiry check: an organization seat can have no expiry
                // date of its own, and its access is carried by /auth/me's isActive instead.
                var isSubscriptionActive = userProfile.hasEntitlement
                if !isSubscriptionActive {
                    try? await authService.fetchUserProfile()
                    isSubscriptionActive = authService.currentUser?.hasEntitlement ?? false
                }

                guard isSubscriptionActive else {
                    // An organization used to cover this account and no longer does: say so,
                    // rather than showing a personal paywall that would not fix an employer-side
                    // problem. (A revoked person who wants personal service can subscribe from
                    // Manage Account on the website.)
                    if let lost = authService.currentUser?.lostOrganizationAccess {
                        LogService.shared.logApp("[VPNManager] Connect blocked: organization access \(lost.rawValue)", level: .warning)
                        errorMessage = lost.userMessage
                        return
                    }
                    LogService.shared.logApp("[VPNManager] Connect failed: subscription not active", level: .error)
                    // Every manual connect path (power button, server tap, Settings toggle) ends
                    // here for an unpaid account; auto-connect can't, it needs a server that
                    // was connected to before.
                    pendingServer = server
                    needsSubscription = true
                    return
                }

                pendingServer = nil
                selectedServer = server
                errorMessage = nil
                UserDefaults.standard.set(false, forKey: Self.userManuallyDisconnectedKey)

                // Check app config before connecting
                await AppConfigService.shared.checkAppConfig()

                switch AppConfigService.shared.updateAction {
                case .maintenance:
                    LogService.shared.logApp("[VPNManager] Connect blocked: maintenance mode enabled", level: .warning)
                    errorMessage = "WireDog VPN is currently under maintenance. Please try again later."
                    return
                case .forceUpdate(let message):
                    LogService.shared.logApp("[VPNManager] Connect blocked: force update required", level: .warning)
                    errorMessage = "A required update is available. Please update the app before connecting. \(message)"
                    return
                case .softUpdate, .none:
                    // Allow connection
                    break
                }

                try await vpnService.connect(
                    serverId: server.connectServerId,
                    gatewayId: server.gatewayId,
                    killSwitchEnabled: killSwitchEnabled,
                    ipv6Enabled: settings.isIPv6Enabled,
                    lanAccessEnabled: settings.isLANAccessEnabled,
                    blockAdsEnabled: settings.isBlockAdsEnabled,
                    blockMalwareEnabled: settings.isBlockMalwareEnabled
                )
                remember(server)
            } catch VPNError.cancelled {
                // User-initiated cancel (tap-again-to-cancel) — expected, nothing to surface.
                LogService.shared.logApp("[VPNManager] Connect cancelled")
            } catch VPNError.alreadyConnecting {
                // A duplicate trigger lost the race to a connect that is already running. Nothing
                // went wrong, so no error for the user.
                LogService.shared.logApp("[VPNManager] Connect skipped: already connecting")
            } catch let apiError as APIError {
                if case .unauthorized = apiError {
                    authService.handleUnauthorized()
                } else {
                    LogService.shared.logApp("[VPNManager] Connect error: \(apiError.localizedDescription)", level: .error)
                    errorMessage = apiError.localizedDescription
                }
            } catch {
                LogService.shared.logApp("[VPNManager] Connect error: \(error.localizedDescription)", level: .error)
                errorMessage = error.localizedDescription
            }
        }
    }

    private func disconnectIfEntitlementLost(_ profile: UserProfile) {
        guard !profile.hasEntitlement else { return }
        guard connectionState != .disconnected || vpnService.isReconnecting || vpnService.isProfileBlocking else { return }

        LogService.shared.logApp("[VPNManager] Subscription no longer active — disconnecting tunnel", level: .warning)
        // Same flag as a manual disconnect so auto-connect doesn't immediately bring it back up.
        UserDefaults.standard.set(true, forKey: Self.userManuallyDisconnectedKey)
        connectTask?.cancel()
        vpnService.cancelConnect()

        if let lost = profile.lostOrganizationAccess {
            errorMessage = lost.userMessage
        } else {
            pendingServer = selectedServer
            needsSubscription = true
        }

        Task { await vpnService.disconnect() }
    }

    func disconnect() {
        // Still coming up: that is a cancel, which also stops the task doing the connecting.
        if connectionState == .connecting || connectionState == .reconnecting {
            cancelConnect()
            return
        }
        guard connectionState == .connected || isTrafficBlocked else { return }

        LogService.shared.logApp("[VPNManager] Disconnect requested")
        UserDefaults.standard.set(true, forKey: Self.userManuallyDisconnectedKey)
        // A server switch or restart still under way must not carry on afterwards.
        connectTask?.cancel()

        Task {
            await vpnService.disconnect()
        }
    }

    /// Cancels an in-flight connect attempt — covers both a first attempt still awaiting the
    /// backend/tunnel, and an in-progress auto-reconnect loop (which outlives connectTask, since
    /// its retries are scheduled internally by VPNService rather than by this Task).
    func cancelConnect() {
        guard connectionState == .connecting || connectionState == .reconnecting else { return }

        LogService.shared.logApp("[VPNManager] Cancel connect requested")
        UserDefaults.standard.set(true, forKey: Self.userManuallyDisconnectedKey)

        connectTask?.cancel()
        vpnService.cancelConnect()
    }

    /// Lifts the kill switch's block, from any state without a working tunnel. Needs no network.
    func turnOffBlocking() {
        guard connectionState != .connected else { return }
        disconnect()
    }

    /// Applies changed settings to a live connection, keeping the kill switch up where it is on.
    func reconnectForSettingsChange() {
        guard connectionState == .connected, let server = selectedServer else { return }

        let wasProtected = vpnService.isKillSwitchActive
        // Kill switch and LAN access live in the VPN profile, which only a restart picks up.
        let profileChanged = wasProtected != killSwitchEnabled
            || (killSwitchEnabled && vpnService.isLANAccessAllowed != settings.isLANAccessEnabled)

        if !profileChanged && Config.switchInsideTunnel {
            moveConnection(to: server)
        } else if profileChanged && wasProtected && killSwitchEnabled {
            restartHeld(to: server)
        } else {
            teardownAndConnect(to: server)
        }
    }

    /// Whether the saved VPN profile lets local network traffic bypass the tunnel.
    var isLANAccessApplied: Bool { vpnService.isLANAccessAllowed }

    private func remember(_ server: Server) {
        addRecentServer(server)
        UserDefaults.standard.set(server.id, forKey: Self.lastConnectedServerKey)
    }

    func toggleConnection() {
        switch connectionState {
        case .connected:
            disconnect()
        case .disconnected:
            if let server = selectedServer {
                connect(to: server)
            }
        case .connecting, .reconnecting:
            cancelConnect()
        case .disconnecting:
            break // nothing to do — can't cancel a disconnect already in progress
        }
    }

    // MARK: - Network Monitoring

    private func setupNetworkMonitoring() {
        let monitor = NWPathMonitor()
        pathMonitor = monitor

        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor [weak self] in
                guard let self else { return }

                // Skip the first callback fired immediately on monitor start —
                // app-launch auto-connect is already handled by MainTabView.task
                if self.isInitialPathUpdate {
                    self.isInitialPathUpdate = false
                    return
                }

                guard path.status == .satisfied else { return }

                // Debounce rapid transitions (e.g., WiFi handoff, cellular → WiFi switch)
                self.networkAutoConnectTask?.cancel()
                self.networkAutoConnectTask = Task {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    guard !Task.isCancelled else { return }
                    await self.attemptAutoConnect()
                }
            }
        }

        monitor.start(queue: pathMonitorQueue)
    }

    // MARK: - Foreground Handling

    func handleAppForeground() {
        vpnService.handleAppForeground()
    }

    // MARK: - Auto-Connect

    func attemptAutoConnect() async {
        guard settings.isAutoConnectEnabled else {
            LogService.shared.logApp("[VPNManager] Auto-connect skipped: disabled")
            return
        }

        // A server switch passes through "disconnected"; it is not an invitation to connect.
        guard !isSwitchingServer else {
            LogService.shared.logApp("[VPNManager] Auto-connect skipped: switching server")
            return
        }

        // Until the VPN profile is read, "disconnected" is only the default.
        await vpnService.waitUntilLoaded()

        guard connectionState == .disconnected, vpnService.connectionState == .disconnected else {
            LogService.shared.logApp("[VPNManager] Auto-connect skipped: not disconnected")
            return
        }

        guard !UserDefaults.standard.bool(forKey: Self.userManuallyDisconnectedKey) else {
            LogService.shared.logApp("[VPNManager] Auto-connect skipped: manually disconnected")
            return
        }

        guard let lastServerId = UserDefaults.standard.string(forKey: Self.lastConnectedServerKey) else {
            LogService.shared.logApp("[VPNManager] Auto-connect skipped: no last server")
            return
        }

        // Ensure servers are loaded
        if availableServers.isEmpty {
            await loadServers()
        }

        guard let server = availableServers.first(where: { $0.id == lastServerId }) else {
            LogService.shared.logApp("[VPNManager] Auto-connect skipped: last server not in list", level: .warning)
            return
        }

        LogService.shared.logApp("[VPNManager] Auto-connect triggered for server \(server.city ?? server.countryName)")
        connect(to: server)
    }

    // MARK: - Public IP

    /// Uses the exit IP the backend assigned in the /vpn/connect response rather than looking it up
    /// through the tunnel. No fallback lookup: if the backend didn't return one, the UI shows
    /// "Unknown".
    private func fetchPublicIPOnConnect() async {
        publicIP = vpnService.currentExitIP
        LogService.shared.logApp("[VPNManager] Connected - VPN IP \(publicIP == nil ? "unknown" : "assigned")")
    }

    private var networkInfoTask: Task<Void, Never>?

    /// A lookup made while a tunnel is up or starting would report the exit address as the user's
    /// own. Server switches pass through "disconnected" and so are excluded by name.
    private var canLookUpNetworkInfo: Bool {
        vpnService.isTunnelDown && !isSwitchingServer && !isConnectAttemptActive
    }

    /// Fetches the user's own address and city, if and only if no tunnel is up or coming up.
    private func refreshNetworkInfo() {
        guard connectionState == .disconnected, !isSwitchingServer, !isConnectAttemptActive else { return }

        networkInfoTask?.cancel()
        isFetchingNetworkInfo = true
        networkInfoTask = Task {
            await vpnService.waitUntilLoaded()
            var location: IPService.Location?
            if !Task.isCancelled, canLookUpNetworkInfo {
                await ipService.resetConnections()
                if !Task.isCancelled, canLookUpNetworkInfo {
                    location = await ipService.lookUp()
                }
            }
            // Cancelled: whoever cancelled has already reset the loading state.
            guard !Task.isCancelled else { return }
            // Asked again, so an answer that raced with a new tunnel is thrown away.
            if canLookUpNetworkInfo {
                publicIP = location?.ip
                currentLocation = location?.place
                if let ip = location?.ip {
                    originalIP = ip
                }
            }
            isFetchingNetworkInfo = false
        }
    }

    private func cancelNetworkLookup() {
        networkInfoTask?.cancel()
        networkInfoTask = nil
        isFetchingNetworkInfo = false
    }

    // MARK: - Timer Management

    private var connectedAt: Date?

    private func startTimer(restoreFrom savedDate: Date? = nil) {
        stopTimer()
        let start = savedDate ?? Date()
        connectedAt = start
        UserDefaults.standard.set(start, forKey: Self.connectedAtKey)
        connectionDuration = Date().timeIntervalSince(start)
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let start = self.connectedAt else { return }
                self.connectionDuration = Date().timeIntervalSince(start)
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
        connectedAt = nil
        UserDefaults.standard.removeObject(forKey: Self.connectedAtKey)
    }

    // MARK: - Statistics

    private var previousBytesReceived: UInt64 = 0
    private var previousBytesSent: UInt64 = 0
    private var previousStatsTime: Date?

    private func updateStats(from tunnelStats: TunnelStatistics) {
        let now = Date()
        let totalBytes = Double(tunnelStats.bytesReceived + tunnelStats.bytesSent)
        let totalGB = totalBytes / (1024 * 1024 * 1024)

        // Delta-based speed calculation
        var downloadSpeed: Double = 0
        var uploadSpeed: Double = 0

        if let prevTime = previousStatsTime {
            let elapsed = now.timeIntervalSince(prevTime)
            if elapsed > 0 {
                let rxDelta = tunnelStats.bytesReceived > previousBytesReceived
                    ? Double(tunnelStats.bytesReceived - previousBytesReceived)
                    : 0
                let txDelta = tunnelStats.bytesSent > previousBytesSent
                    ? Double(tunnelStats.bytesSent - previousBytesSent)
                    : 0

                // Convert bytes/sec to Mbps (bytes * 8 / 1_000_000)
                downloadSpeed = (rxDelta / elapsed) * 8 / 1_000_000
                uploadSpeed = (txDelta / elapsed) * 8 / 1_000_000
            }
        }

        previousBytesReceived = tunnelStats.bytesReceived
        previousBytesSent = tunnelStats.bytesSent
        previousStatsTime = now

        connectionStats = ConnectionStats(
            downloadSpeed: downloadSpeed,
            uploadSpeed: uploadSpeed,
            connectionTime: connectionDuration,
            dataTransferred: totalGB
        )
    }

    private func resetStats() {
        previousBytesReceived = 0
        previousBytesSent = 0
        previousStatsTime = nil
        connectionStats = ConnectionStats(downloadSpeed: 0, uploadSpeed: 0, connectionTime: 0, dataTransferred: 0)
    }

    // MARK: - Server Selection

    func selectServer(_ server: Server) {
        let previousServer = selectedServer
        selectedServer = server
        let isSameServer = server.id == previousServer?.id

        switch connectionState {
        case .connected, .connecting, .reconnecting:
            // Already connected/connecting to this exact server — nothing to move.
            guard !isSameServer else { return }
            switchServer(to: server)
        case .disconnecting:
            // Mid-teardown from something else — just update the selection and let it settle.
            return
        case .disconnected:
            // Re-tapping the already-selected server while idle reads as "connect to this."
            // Picking a *different* server just updates the selection, same as before — the
            // user still has to hit Connect for that one.
            guard isSameServer else { return }
            connect(to: server)
        }
    }

    private func switchServer(to server: Server) {
        if connectionState == .connected && Config.switchInsideTunnel {
            moveConnection(to: server)
        } else if connectionState != .disconnected && vpnService.isKillSwitchActive && killSwitchEnabled {
            restartHeld(to: server)
        } else {
            teardownAndConnect(to: server)
        }
    }

    /// Switches without stopping the tunnel, so nothing leaves outside it.
    private func moveConnection(to server: Server) {
        // A tunnel that can't reach its server can't carry the request to move it.
        guard isConnectionHealthy else {
            replaceBrokenConnection(with: server)
            return
        }

        isSwitchingServer = true
        let previousConnect = connectTask
        connectTask = Task { [weak self] in
            await previousConnect?.value
            guard let self else { return }
            defer { self.isSwitchingServer = false }
            guard !Task.isCancelled else { return }

            do {
                try await self.vpnService.switchInsideTunnel(
                    serverId: server.connectServerId,
                    gatewayId: server.gatewayId,
                    ipv6Enabled: self.settings.isIPv6Enabled,
                    blockAdsEnabled: self.settings.isBlockAdsEnabled,
                    blockMalwareEnabled: self.settings.isBlockMalwareEnabled
                )
                self.remember(server)
                self.publicIP = self.vpnService.currentExitIP
                self.startTimer()
                self.resetStats()
            } catch VPNError.cancelled, VPNError.alreadyConnecting {
                LogService.shared.logApp("[VPNManager] Server switch not completed")
            } catch VPNError.deviceLimitReached {
                // The new session is asked for before the old one is released.
                self.errorMessage = "You're at your 5-device limit, so the server can't be switched while connected. Disconnect another device, or disconnect here and connect again."
                self.selectCurrentServer()
            } catch {
                // Stay where we are: the current connection is still protecting the user.
                LogService.shared.logApp("[VPNManager] Server switch failed: \(error.localizedDescription)", level: .error)
                self.errorMessage = "Unable to switch servers. You're still connected to the previous one."
                self.selectCurrentServer()
            }
        }
    }

    /// Puts the selection back on the server actually connected, after a switch that didn't happen.
    private func selectCurrentServer() {
        if let current = availableServers.first(where: {
            $0.connectServerId == vpnService.currentServerId && $0.gatewayId == vpnService.currentGatewayId
        }) {
            selectedServer = current
        }
    }

    private func replaceBrokenConnection(with server: Server) {
        if vpnService.isKillSwitchActive && killSwitchEnabled {
            restartHeld(to: server)
        } else {
            teardownAndConnect(to: server)
        }
    }

    /// Restarts on another server while the kill switch keeps blocking.
    private func restartHeld(to server: Server) {
        isSwitchingServer = true
        let previousConnect = connectTask
        previousConnect?.cancel()
        connectTask = Task { [weak self] in
            await previousConnect?.value
            guard let self else { return }
            defer { self.isSwitchingServer = false }
            guard !Task.isCancelled else { return }
            do {
                try await self.vpnService.restartKeepingBlock(
                    serverId: server.connectServerId,
                    gatewayId: server.gatewayId,
                    lanAccessEnabled: self.settings.isLANAccessEnabled
                )
                self.remember(server)
            } catch VPNError.cancelled, VPNError.alreadyConnecting {
                LogService.shared.logApp("[VPNManager] Restart not completed")
            } catch is CancellationError {
                LogService.shared.logApp("[VPNManager] Restart cancelled")
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    private func teardownAndConnect(to server: Server) {
        isSwitchingServer = true

        switch connectionState {
        case .connected:
            disconnect()
        case .connecting, .reconnecting:
            cancelConnect()
        default:
            break
        }

        let previousConnect = connectTask
        previousConnect?.cancel()
        connectTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.isSwitchingServer = false
                self.refreshNetworkInfo()
            }
            let didDisconnect = await self.waitForDisconnected()
            // A cancelled connect may still be unwinding; let it finish so its in-flight flag is
            // cleared before the new connect starts.
            await previousConnect?.value
            guard !Task.isCancelled else { return }
            guard didDisconnect else {
                self.errorMessage = "Unable to switch servers. Please try again."
                return
            }
            self.connect(to: server)
        }
    }

    /// Waits for `connectionState` to settle at `.disconnected` (e.g. after a server-switch
    /// disconnect), bounded by a timeout so a stuck tunnel teardown can't hang forever.
    private func waitForDisconnected(timeout: TimeInterval = 8) async -> Bool {
        // A cancelled connect finishes its /connect request first, which can take a while.
        let limit = connectionState == .disconnecting ? max(timeout, Config.apiRequestTimeout + 5) : timeout
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { [weak self] in
                guard let self else { return false }
                for await state in await self.$connectionState.values {
                    if state == .disconnected { return true }
                }
                return false
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
                return false
            }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
    }

    func selectServerFromMap(_ serverId: String) {
        if let server = availableServers.first(where: { $0.id == serverId }) {
            selectServer(server)
        }
    }

    // MARK: - Favorites & Recent

    func toggleFavorite(_ server: Server) {
        ServerStorage.toggleFavorite(server.id)
        updateServerFavoriteStates()
    }

    private func addRecentServer(_ server: Server) {
        ServerStorage.addRecentServer(server.id)
        recentServers = ServerStorage.getRecentServers(from: availableServers)
    }

    private func updateServerFavoriteStates() {
        var updatedServers = availableServers
        for i in 0..<updatedServers.count {
            updatedServers[i].isFavorite = ServerStorage.isFavorite(updatedServers[i].id)
        }
        availableServers = updatedServers
        favoriteServers = ServerStorage.getFavoriteServers(from: availableServers)
        recentServers = ServerStorage.getRecentServers(from: availableServers)
    }

    // MARK: - Cleanup

    deinit {
        timer?.invalidate()
        pathMonitor?.cancel()
        networkAutoConnectTask?.cancel()
    }
}

/// The label, color, icon and explanation for a connection state.
struct VPNStatusPresentation {
    let text: String
    let color: Color
    let iconName: String
    let detail: String?

    init(state: ConnectionState, isHealthy: Bool, isKillSwitchActive: Bool, isBlocked: Bool = false) {
        let gold = Color(red: 0.824, green: 0.710, blue: 0.047)
        let orange = Color(red: 0.894, green: 0.494, blue: 0.133)

        switch state {
        case .connected where isHealthy:
            (text, color, iconName, detail) = ("PROTECTED", .vpnGreen, "shield.fill", nil)
        case .connected where isKillSwitchActive:
            (text, color, iconName, detail) = ("PROTECTED (NO VPN)", .vpnYellow, "exclamationmark.shield.fill",
                "Your internet is blocked until the VPN reconnects. Tap the button to disconnect and restore it.")
        case .connected:
            (text, color, iconName, detail) = ("CONNECTION ISSUE", orange, "exclamationmark.shield.fill",
                "The VPN can't reach the server.")
        case .connecting:
            (text, color, iconName, detail) = ("CONNECTING...", gold, "shield.slash", nil)
        case .disconnected where isBlocked:
            (text, color, iconName, detail) = ("INTERNET BLOCKED", .vpnYellow, "exclamationmark.shield.fill",
                "Your kill switch is blocking all traffic. Tap the button to connect, or turn off blocking below.")
        case .disconnected:
            (text, color, iconName, detail) = ("UNPROTECTED", .vpnRed, "shield.slash", nil)
        case .disconnecting:
            (text, color, iconName, detail) = ("DISCONNECTING...", gold, "shield.slash", nil)
        case .reconnecting:
            (text, color, iconName, detail) = ("RECONNECTING...", gold, "shield.slash", nil)
        }
    }
}
