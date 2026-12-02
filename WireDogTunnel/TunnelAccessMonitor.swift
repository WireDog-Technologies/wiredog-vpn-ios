import Foundation
#if os(iOS)
import UserNotifications
#endif

/// Why the account behind a running tunnel lost the right to use it. The raw value is written to
/// shared storage ("vpn_access_ended" ↔ VPNService.accessEndedKey) for the app to act on.
enum TunnelAccessEndedReason: String {
    /// Plan lapsed, organization seat removed, or account revoked.
    case subscription
    /// The backend no longer accepts the login, or the app signed out.
    case signIn
}

/// Re-checks the account while the tunnel is up. The app is suspended in the background, so only
/// this process can notice that access ended; asking also renews the login before it expires. Same timing as the Windows app: every 5 minutes
/// (±1), and at the moment a plan expires. An unreachable backend never ends the tunnel.
final class TunnelAccessMonitor {
    private static let pollInterval: TimeInterval = 5 * 60
    private static let pollJitter: TimeInterval = 60

    private let onEnded: (TunnelAccessEndedReason) -> Void
    private var task: Task<Void, Never>?

    init(onEnded: @escaping (TunnelAccessEndedReason) -> Void) {
        self.onEnded = onEnded
    }

    /// Checks after `initialDelay` seconds, then keeps checking. Calling it again restarts the schedule,
    /// which is what a wake from sleep needs (the pending sleep did not advance while asleep).
    func start(after initialDelay: TimeInterval) {
        task?.cancel()
        task = Task { [onEnded] in
            var delay = initialDelay
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled else { return }

                var expiry: Date?
                switch await Self.check() {
                case .ended(let reason):
                    guard !Task.isCancelled else { return }
                    onEnded(reason)
                    return
                case .active(let until):
                    expiry = until
                case .unknown:
                    break
                }

                delay = Self.pollInterval + TimeInterval.random(in: -Self.pollJitter...Self.pollJitter)
                if let expiry {
                    delay = min(delay, max(expiry.timeIntervalSinceNow + 0.5, 1))
                }
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    static func check() async -> TunnelAccessStatus {
        var token = TunnelKeychain.getAuthToken()
        if token == nil, TunnelKeychain.isSignedOut {
            // The app replaces the token with a delete followed by an add, so look twice.
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            token = TunnelKeychain.getAuthToken()
            if token == nil, TunnelKeychain.isSignedOut { return .ended(.signIn) }
        }
        // Any other keychain failure says nothing about the account.
        guard let token else { return .unknown }
        return await TunnelAPIClient.accessStatus(token: token)
    }

    /// Records why the tunnel is ending and, on iOS, tells the user. With the kill switch on, iOS
    /// keeps traffic blocked until the app opens and removes it, so the notification says to open
    /// it. Apple TV has neither; its app shows the reason when opened.
    static func recordEnded(_ reason: TunnelAccessEndedReason) async {
        TunnelStorage.accessEndedReason = reason.rawValue

        #if os(iOS)
        let content = UNMutableNotificationContent()
        content.title = "VPN disconnected"
        switch reason {
        case .subscription:
            content.body = "Your WireDog plan is no longer active. If your internet is blocked, open WireDog VPN to restore it."
        case .signIn:
            content.body = "You were signed out of WireDog. If your internet is blocked, open WireDog VPN to restore it."
        }
        content.sound = .default

        let request = UNNotificationRequest(identifier: "wd.access-ended", content: content, trigger: nil)
        do {
            try await UNUserNotificationCenter.current().add(request)
        } catch {
            TunnelLog.write("access ended: notification not shown: \(error.localizedDescription)", level: "warning")
        }
        #endif
    }
}
