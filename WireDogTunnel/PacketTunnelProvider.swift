import NetworkExtension
// WireGuardKit sources are embedded directly in this target - no import needed

class PacketTunnelProvider: NEPacketTunnelProvider {

    private var adapter: WireGuardAdapter?
    private var tunnelConfiguration: TunnelConfiguration?
    private var accessMonitor: TunnelAccessMonitor?
    /// Set once stopTunnel is called, so a standalone start still waiting on the backend gives up.
    private var isStopping = false
    /// The standalone start under way, if any. A stop waits for it.
    private var standaloneStart: Task<Void, Never>?

    // MARK: - Tunnel Lifecycle

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        // The app always passes wgConfig when it initiates the connect (VPNService.connect()). A nil
        // options dict only happens when iOS itself starts the tunnel — the Settings > VPN toggle, or
        // an on-demand rule evaluation — with no app process involved to hand over a fresh config.
        isStopping = false
        TunnelStorage.userStopped = false
        TunnelStorage.startError = nil

        if let configString = options?["wgConfig"] as? String {
            // The app only starts a tunnel after checking the account itself.
            TunnelStorage.accessEndedReason = nil
            TunnelLog.write("CONN_COUNTER: tunnel start from app, shared session=\(TunnelLog.short(TunnelStorage.sessionId))")
            startWireGuardTunnel(configString: configString, completionHandler: completionHandler)
            return
        }

        TunnelLog.write("CONN_COUNTER: standalone start (Settings/on-demand, no app) — extension will originate its own session; shared session before=\(TunnelLog.short(TunnelStorage.sessionId))", level: "warning")
        startStandaloneTunnel(completionHandler: completionHandler)
    }

    /// Handles a start with no app-provided options by fetching a fresh WireGuard config directly
    /// from the backend, using the auth token and last-connected server persisted (by the app) to
    /// the shared App Group container. Fails cleanly with no user-facing surface — there is no UI to
    /// report to here — the toggle in Settings will simply revert to off.
    private func startStandaloneTunnel(completionHandler: @escaping (Error?) -> Void) {
        guard TunnelStandaloneConnectBackoff.shouldAttempt() else {
            NSLog("[WireDog] Standalone connect backing off after repeated failures")
            completionHandler(PacketTunnelError.standaloneUnavailable)
            return
        }

        guard let token = TunnelKeychain.getAuthToken() else {
            NSLog("[WireDog] Standalone start failed: no auth token available")
            TunnelStandaloneConnectBackoff.recordFailure()
            completionHandler(PacketTunnelError.standaloneUnavailable)
            return
        }

        guard let serverId = TunnelStorage.lastConnectedServerId else {
            NSLog("[WireDog] Standalone start failed: no last-connected server on record")
            TunnelStandaloneConnectBackoff.recordFailure()
            completionHandler(PacketTunnelError.standaloneUnavailable)
            return
        }

        standaloneStart = Task {
            // Before /connect, so a device already at its limit can free its own slot first.
            await releasePreviousSession(token: token)
            if isStopping {
                completionHandler(PacketTunnelError.standaloneUnavailable)
                return
            }
            do {
                let result = try await TunnelAPIClient.connect(
                    token: token,
                    serverId: serverId,
                    dedicatedIpId: TunnelStorage.lastConnectedGatewayId,
                    ipv6Enabled: TunnelStorage.ipv6Enabled,
                    blockAds: TunnelStorage.blockAds,
                    blockMalware: TunnelStorage.blockMalware
                )
                // Stopped while the request was out: release what was just granted.
                if isStopping {
                    await releaseUnused(result.sessionId, token: token)
                    completionHandler(PacketTunnelError.standaloneUnavailable)
                    return
                }
                if let existing = TunnelStorage.sessionId, existing != result.sessionId {
                    TunnelLog.write("CONN_COUNTER: standalone /connect session \(TunnelLog.short(result.sessionId)) overwrites unreleased \(TunnelLog.short(existing)) — old counter increment orphaned", level: "error")
                }
                TunnelLog.write("CONN_COUNTER: +1 standalone /connect granted session \(TunnelLog.short(result.sessionId))")
                TunnelStorage.sessionId = result.sessionId
                TunnelStorage.setExitIP(result.exitIp, forSession: result.sessionId)
                TunnelStandaloneConnectBackoff.recordSuccess()
                TunnelStorage.accessEndedReason = nil
                NSLog("[WireDog] Standalone /connect succeeded, starting tunnel")
                startWireGuardTunnel(configString: result.wgConfig, completionHandler: completionHandler)
            } catch {
                TunnelLog.write("CONN_COUNTER: standalone /connect failed: \(error)", level: "error")
                if case TunnelAPIError.refused(let reason) = error {
                    TunnelStorage.startError = reason
                }
                TunnelStandaloneConnectBackoff.recordFailure()
                // A refused connect can mean access ended while no tunnel was up to notice (after a
                // reboot, say). Ask once, and tell the user only the first time.
                if TunnelStorage.accessEndedReason == nil, case .ended(let reason) = await TunnelAccessMonitor.check() {
                    await TunnelAccessMonitor.recordEnded(reason)
                }
                completionHandler(PacketTunnelError.standaloneUnavailable)
            }
        }
    }

    /// A session still saved at a standalone start was never released: the last tunnel ended without
    /// stopTunnel getting to run, as happens when the phone restarts.
    private func releasePreviousSession(token: String) async {
        guard let previous = TunnelStorage.sessionId else { return }
        do {
            try await TunnelAPIClient.disconnect(token: token, sessionId: previous)
            TunnelLog.write("CONN_COUNTER: -1 extension released previous session \(TunnelLog.short(previous)) before standalone /connect")
        } catch {
            TunnelStorage.addUnreleasedSession(previous)
            TunnelLog.write("CONN_COUNTER: could not release previous session \(TunnelLog.short(previous)): \(error) — left for the app to retry", level: "error")
        }
        // The app may have changed it while the request was out.
        if TunnelStorage.sessionId == previous {
            TunnelStorage.sessionId = nil
        }
    }

    private func releaseUnused(_ sessionId: String, token: String) async {
        do {
            try await TunnelAPIClient.disconnect(token: token, sessionId: sessionId)
            TunnelLog.write("CONN_COUNTER: -1 extension released \(TunnelLog.short(sessionId)), stopped before the tunnel started")
        } catch {
            TunnelStorage.addUnreleasedSession(sessionId)
            TunnelLog.write("CONN_COUNTER: could not release \(TunnelLog.short(sessionId)): \(error) — left for the app to retry", level: "error")
        }
    }

    private func startWireGuardTunnel(configString: String, completionHandler: @escaping (Error?) -> Void) {
        NSLog("[WireDog] Starting tunnel with config length: \(configString.count)")

        // Parse WireGuard configuration
        do {
            tunnelConfiguration = try TunnelConfiguration(fromWgQuickConfig: configString, called: "WireDog")
        } catch {
            NSLog("[WireDog] Failed to parse WireGuard config: \(error)")
            completionHandler(PacketTunnelError.invalidConfiguration)
            return
        }

        guard let tunnelConfig = tunnelConfiguration else {
            completionHandler(PacketTunnelError.invalidConfiguration)
            return
        }

        // Create WireGuard adapter
        adapter = WireGuardAdapter(with: self) { logLevel, message in
            #if DEBUG
            NSLog("[WireGuard/\(logLevel)] \(message)")
            #endif
        }

        // Start the WireGuard tunnel
        adapter?.start(tunnelConfiguration: tunnelConfig) { [weak self] adapterError in
            if let error = adapterError {
                NSLog("[WireDog] Failed to start tunnel: \(error)")
                self?.adapter = nil
                completionHandler(error)
                return
            }

            NSLog("[WireDog] Tunnel started successfully")
            self?.startAccessMonitor()
            completionHandler(nil)
        }
    }

    // MARK: - Account Access

    private func startAccessMonitor() {
        let monitor = TunnelAccessMonitor { [weak self] reason in
            self?.endForLostAccess(reason)
        }
        accessMonitor = monitor
        monitor.start(after: 15)
    }

    private func endForLostAccess(_ reason: TunnelAccessEndedReason) {
        TunnelLog.write("access ended (\(reason.rawValue)) — stopping tunnel", level: "warning")
        Task {
            await TunnelAccessMonitor.recordEnded(reason)
            // Release the device slot first; the system tears the tunnel down after the cancel.
            notifyBackendOfDisconnectIfOwed { [weak self] in
                self?.cancelTunnelWithError(PacketTunnelError.accessEnded)
            }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        TunnelLog.write("CONN_COUNTER: stopTunnel reason=\(reason.rawValue) shared session=\(TunnelLog.short(TunnelStorage.sessionId))")

        isStopping = true
        if reason == .userInitiated {
            TunnelStorage.userStopped = true
        }

        accessMonitor?.stop()
        accessMonitor = nil

        // No adapter yet: stopped during a standalone start. Wait for it to release what it was
        // granted before reporting done, since the process can be ended right after.
        guard let adapter else {
            let starting = standaloneStart
            Task { [weak self] in
                await starting?.value
                guard let self else {
                    completionHandler()
                    return
                }
                self.notifyBackendOfDisconnectIfOwed(completionHandler: completionHandler)
            }
            return
        }

        adapter.stop { [weak self] error in
            if let error = error {
                NSLog("[WireDog] Error stopping tunnel: \(error)")
            } else {
                NSLog("[WireDog] Tunnel stopped successfully")
            }

            self?.adapter = nil
            self?.tunnelConfiguration = nil
            self?.notifyBackendOfDisconnectIfOwed(completionHandler: completionHandler)
        }
    }

    /// If a sessionId is still present in shared storage at teardown time, nobody else has claimed
    /// responsibility for telling the backend yet. The app's own disconnect() clears this key
    /// *before* it calls stopVPNTunnel(), so an app-initiated disconnect always finds it already
    /// nil here and skips this entirely (avoiding a double /disconnect against the backend's
    /// non-idempotent counter decrement). A Settings-toggled-off session, or any teardown the app
    /// never initiated, still has the key set — that's what this path is for.
    ///
    /// Best-effort only: stopTunnel runs under a limited time budget before iOS may reclaim the
    /// extension process, so this isn't a hard guarantee. On failure/timeout the key is deliberately
    /// left in place — the app's existing crash-recovery reconciliation (VPNService.loadVPNManager)
    /// will find it stale on next launch and retry via its own durable pending-disconnect queue.
    private func notifyBackendOfDisconnectIfOwed(completionHandler: @escaping () -> Void) {
        guard let sessionId = TunnelStorage.sessionId, let token = TunnelKeychain.getAuthToken() else {
            TunnelLog.write("CONN_COUNTER: stopTunnel owes no /disconnect (session=\(TunnelLog.short(TunnelStorage.sessionId)), token=\(TunnelKeychain.getAuthToken() != nil))")
            completionHandler()
            return
        }

        Task {
            do {
                try await TunnelAPIClient.disconnect(token: token, sessionId: sessionId)
                // A newer session may have been saved while the request was out.
                if TunnelStorage.sessionId == sessionId {
                    TunnelStorage.sessionId = nil
                }
                TunnelLog.write("CONN_COUNTER: -1 extension /disconnect confirmed for session \(TunnelLog.short(sessionId))")
            } catch {
                TunnelLog.write("CONN_COUNTER: extension /disconnect FAILED for session \(TunnelLog.short(sessionId)): \(error) — left for app reconciliation", level: "error")
            }
            completionHandler()
        }
    }

    // MARK: - App Communication

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        guard let message = try? JSONDecoder().decode(TunnelMessage.self, from: messageData) else {
            NSLog("[WireDog] Failed to decode app message")
            completionHandler?(nil)
            return
        }

        switch message.type {
        case .getStatistics:
            handleGetStatistics(completionHandler: completionHandler)
        case .updateConfiguration:
            handleUpdateConfiguration(data: message.data, completionHandler: completionHandler)
        }
    }

    private func handleGetStatistics(completionHandler: ((Data?) -> Void)?) {
        guard let adapter = adapter else {
            completionHandler?(nil)
            return
        }

        adapter.getIsPaused { [weak self] isPaused in
            adapter.getRuntimeConfiguration { configString in
                var stats = self?.parseStatistics(from: configString) ?? TunnelStatistics()
                stats.isPaused = isPaused
                let response = try? JSONEncoder().encode(stats)
                completionHandler?(response)
            }
        }
    }

    private func handleUpdateConfiguration(data: Data?, completionHandler: ((Data?) -> Void)?) {
        guard let data = data,
              let request = try? JSONDecoder().decode([String: String].self, from: data),
              let configString = request["config"],
              let sessionId = request["sessionId"],
              let newConfig = try? TunnelConfiguration(fromWgQuickConfig: configString, called: "WireDog") else {
            let response = try? JSONEncoder().encode(["success": false])
            completionHandler?(response)
            return
        }

        guard let adapter else {
            completionHandler?(try? JSONEncoder().encode(["success": false]))
            return
        }

        adapter.update(tunnelConfiguration: newConfig) { error in
            let success = error == nil
            if success {
                TunnelStorage.appliedSessionId = sessionId
            }
            if let error = error {
                NSLog("[WireDog] Failed to update config: \(error)")
            }
            let response = try? JSONEncoder().encode(["success": success])
            completionHandler?(response)
        }
    }

    private func parseStatistics(from configString: String?) -> TunnelStatistics {
        var bytesReceived: UInt64 = 0
        var bytesSent: UInt64 = 0
        var lastHandshake: Date?

        guard let config = configString else {
            return TunnelStatistics(bytesReceived: 0, bytesSent: 0, lastHandshake: nil)
        }

        // Parse WireGuard runtime config output
        // Format: key=value pairs, one per line
        let lines = config.components(separatedBy: "\n")
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("rx_bytes=") {
                let value = trimmed.replacingOccurrences(of: "rx_bytes=", with: "")
                bytesReceived = UInt64(value) ?? 0
            } else if trimmed.hasPrefix("tx_bytes=") {
                let value = trimmed.replacingOccurrences(of: "tx_bytes=", with: "")
                bytesSent = UInt64(value) ?? 0
            } else if trimmed.hasPrefix("last_handshake_time_sec=") {
                let value = trimmed.replacingOccurrences(of: "last_handshake_time_sec=", with: "")
                if let seconds = Int64(value), seconds > 0 {
                    lastHandshake = Date(timeIntervalSince1970: TimeInterval(seconds))
                }
            }
        }

        return TunnelStatistics(
            bytesReceived: bytesReceived,
            bytesSent: bytesSent,
            lastHandshake: lastHandshake
        )
    }

    // MARK: - Sleep/Wake

    override func sleep(completionHandler: @escaping () -> Void) {
        // WireGuard handles sleep gracefully
        NSLog("[WireDog] Going to sleep")
        completionHandler()
    }

    override func wake() {
        // WireGuard handles wake gracefully
        NSLog("[WireDog] Waking up")
        // A few seconds for the network to come back first.
        accessMonitor?.start(after: 5)
    }
}

// MARK: - Error Types

enum PacketTunnelError: Error, LocalizedError {
    case missingConfiguration
    case invalidConfiguration
    case adapterCreationFailed
    case standaloneUnavailable
    case accessEnded

    var errorDescription: String? {
        switch self {
        case .missingConfiguration:
            return "WireGuard configuration not provided"
        case .invalidConfiguration:
            return "Invalid WireGuard configuration"
        case .adapterCreationFailed:
            return "Failed to create WireGuard adapter"
        case .standaloneUnavailable:
            return "Unable to start VPN without the app — sign in or connect from WireDog VPN first"
        case .accessEnded:
            return "This account no longer has access to WireDog VPN"
        }
    }
}

// MARK: - Tunnel Message Types (shared with main app)

struct TunnelMessage: Codable {
    let type: MessageType
    let data: Data?

    enum MessageType: String, Codable {
        case getStatistics
        case updateConfiguration
    }
}

struct TunnelStatistics: Codable {
    let bytesReceived: UInt64
    let bytesSent: UInt64
    let lastHandshake: Date?
    var isPaused: Bool?

    init(bytesReceived: UInt64 = 0, bytesSent: UInt64 = 0, lastHandshake: Date? = nil) {
        self.bytesReceived = bytesReceived
        self.bytesSent = bytesSent
        self.lastHandshake = lastHandshake
    }
}
