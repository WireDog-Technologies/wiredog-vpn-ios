import Foundation

/// Shared (App Group) storage the extension reads/writes when it originates its own session — e.g.
/// a tunnel started standalone from iOS Settings > VPN rather than through the app. Key names are
/// duplicated literals rather than shared constants (VPNService.swift / ServerStorage.swift aren't
/// part of this target) — keep them in sync if either side's key ever changes:
///   - "lastConnectedServerId" ↔ ServerStorage.lastConnectedServerKey
///   - "lastConnectedGatewayId" ↔ ServerStorage.lastConnectedGatewayKey
///   - "vpn_session_id" ↔ VPNService.sessionIdKey
///   - "vpn_exit_ip" ↔ VPNService.exitIPKey ([sessionId: exitIp])
///   - "vpn_access_ended" ↔ VPNService.accessEndedKey
///   - "vpn_extension_unreleased" ↔ VPNService.extensionUnreleasedKey
///   - "vpn_user_stopped" ↔ VPNService.userStoppedKey
///   - "vpn_start_error" ↔ VPNService.startErrorKey
///   - "vpn_applied_session" ↔ VPNService.appliedSessionKey
///   - "tunnelIPv6Enabled" / "tunnelBlockAds" / "tunnelBlockMalware" ↔ ServerStorage.TunnelOptions
enum TunnelStorage {
    private static let lastConnectedServerKey = "lastConnectedServerId"
    private static let lastConnectedGatewayKey = "lastConnectedGatewayId"
    private static let sessionIdKey = "vpn_session_id"
    private static let exitIPKey = "vpn_exit_ip"
    private static let accessEndedKey = "vpn_access_ended"
    private static let unreleasedKey = "vpn_extension_unreleased"
    private static let userStoppedKey = "vpn_user_stopped"
    private static let startErrorKey = "vpn_start_error"
    private static let appliedSessionKey = "vpn_applied_session"

    /// Why the backend refused the last standalone start, in words the app can show.
    static var startError: String? {
        get { TunnelConfig.sharedDefaults.string(forKey: startErrorKey) }
        set { TunnelConfig.sharedDefaults.set(newValue, forKey: startErrorKey) }
    }

    /// The session whose config the running tunnel last accepted, so the app can tell a switch
    /// worked even if the reply to it was lost.
    static var appliedSessionId: String? {
        get { TunnelConfig.sharedDefaults.string(forKey: appliedSessionKey) }
        set { TunnelConfig.sharedDefaults.set(newValue, forKey: appliedSessionKey) }
    }

    /// Set when the system reports that the user turned the tunnel off, so the app doesn't treat
    /// it as a dropped connection and turn it back on.
    static var userStopped: Bool {
        get { TunnelConfig.sharedDefaults.bool(forKey: userStoppedKey) }
        set { TunnelConfig.sharedDefaults.set(newValue, forKey: userStoppedKey) }
    }

    /// The user's tunnel toggles, saved by the app. On when never saved.
    static var ipv6Enabled: Bool { option("tunnelIPv6Enabled") }
    static var blockAds: Bool { option("tunnelBlockAds") }
    static var blockMalware: Bool { option("tunnelBlockMalware") }

    private static func option(_ key: String) -> Bool {
        TunnelConfig.sharedDefaults.object(forKey: key) as? Bool ?? true
    }

    /// Leaves a session the extension couldn't release for the app to retry. Without this the id
    /// is lost once a new session replaces it, and its device slot is never freed.
    static func addUnreleasedSession(_ sessionId: String) {
        var ids = TunnelConfig.sharedDefaults.stringArray(forKey: unreleasedKey) ?? []
        guard !ids.contains(sessionId) else { return }
        ids.append(sessionId)
        TunnelConfig.sharedDefaults.set(ids, forKey: unreleasedKey)
    }

    /// Set when the tunnel ends itself because the account lost access (TunnelAccessEndedReason).
    /// The app reads it, removes the kill switch, and clears it.
    static var accessEndedReason: String? {
        get { TunnelConfig.sharedDefaults.string(forKey: accessEndedKey) }
        set {
            if let newValue {
                TunnelConfig.sharedDefaults.set(newValue, forKey: accessEndedKey)
            } else {
                TunnelConfig.sharedDefaults.removeObject(forKey: accessEndedKey)
            }
        }
    }

    /// Records the exit IP the backend assigned to a session this extension started, so the app
    /// can show it without looking it up.
    static func setExitIP(_ exitIP: String?, forSession sessionId: String) {
        if let exitIP, !exitIP.isEmpty {
            TunnelConfig.sharedDefaults.set([sessionId: exitIP], forKey: exitIPKey)
        } else {
            TunnelConfig.sharedDefaults.removeObject(forKey: exitIPKey)
        }
    }

    static var lastConnectedServerId: String? {
        TunnelConfig.sharedDefaults.string(forKey: lastConnectedServerKey)
    }

    /// The organization's named Dedicated IP gateway the last connection used, nil for the shared
    /// network. (UserDefaults.integer returns 0 for a missing key and real ids start at 1.)
    static var lastConnectedGatewayId: Int? {
        let id = TunnelConfig.sharedDefaults.integer(forKey: lastConnectedGatewayKey)
        return id > 0 ? id : nil
    }

    static var sessionId: String? {
        get { TunnelConfig.sharedDefaults.string(forKey: sessionIdKey) }
        set {
            if let newValue {
                TunnelConfig.sharedDefaults.set(newValue, forKey: sessionIdKey)
            } else {
                TunnelConfig.sharedDefaults.removeObject(forKey: sessionIdKey)
            }
        }
    }
}

/// Guards against a Settings/on-demand retry storm: if standalone connect attempts keep failing
/// (e.g. an expired token), iOS's on-demand rule can re-invoke startTunnel repeatedly. Without this,
/// each retry would immediately re-hit the backend with a doomed /connect call. Backs off
/// exponentially (capped) between attempts instead.
enum TunnelStandaloneConnectBackoff {
    private static let failureCountKey = "standalone_connect_failure_count"
    private static let lastFailureAtKey = "standalone_connect_last_failure_at"
    private static let maxBackoffSeconds: TimeInterval = 300

    static func shouldAttempt() -> Bool {
        let defaults = TunnelConfig.sharedDefaults
        let count = defaults.integer(forKey: failureCountKey)
        guard count > 0 else { return true }

        let lastFailureAt = defaults.double(forKey: lastFailureAtKey)
        let backoff = min(pow(2.0, Double(count)), maxBackoffSeconds)
        return Date().timeIntervalSince1970 - lastFailureAt >= backoff
    }

    static func recordFailure() {
        let defaults = TunnelConfig.sharedDefaults
        let count = defaults.integer(forKey: failureCountKey) + 1
        defaults.set(count, forKey: failureCountKey)
        defaults.set(Date().timeIntervalSince1970, forKey: lastFailureAtKey)
    }

    static func recordSuccess() {
        let defaults = TunnelConfig.sharedDefaults
        defaults.removeObject(forKey: failureCountKey)
        defaults.removeObject(forKey: lastFailureAtKey)
    }
}

/// Appends to the same `service_logs.txt` the app's LogService writes (App Group container), so
/// extension-side session events land in the log a user exports. Uses O_APPEND so a write from this
/// process can't interleave mid-line with one from the app. Also mirrors to NSLog.
enum TunnelLog {
    // Same limits as the app's LogService: the app may not run for a long time to trim the file.
    private static let maxLogSize = 1024 * 1024
    private static let linesKept = 500

    static func write(_ message: String, level: String = "info") {
        NSLog("[WireDog] \(message)")
        guard let dir = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: TunnelConfig.appGroupIdentifier) else { return }
        let path = dir.appendingPathComponent("service_logs.txt").path
        let line = "[\(ISO8601DateFormatter().string(from: Date()))] [\(level.uppercased())] [Ext] \(message)\n"
        trimIfTooLarge(path)
        let fd = open(path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        guard fd >= 0 else { return }
        defer { close(fd) }
        _ = line.withCString { Foundation.write(fd, $0, strlen($0)) }
    }

    private static func trimIfTooLarge(_ path: String) {
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        guard let size = attributes?[.size] as? Int, size > maxLogSize,
              let content = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        let kept = content.components(separatedBy: "\n").suffix(linesKept).joined(separator: "\n")
        try? kept.write(toFile: path, atomically: true, encoding: .utf8)
    }

    static func short(_ sessionId: String?) -> String {
        sessionId.map { String($0.prefix(8)) } ?? "none"
    }
}
