import Foundation
import NetworkExtension

/// Thin seam over `NEVPNConnection` so `VPNService`'s connect/disconnect accounting logic can be
/// unit tested without a real Network Extension entitlement (which unit tests can't obtain).
protocol VPNConnectionManaging: AnyObject {
    var status: NEVPNStatus { get }
    func startVPNTunnel(options: [String: NSObject]?) throws
    func stopVPNTunnel()
    /// Hands the running tunnel a new WireGuard config without stopping it. False if it couldn't,
    /// or didn't say.
    func updateTunnelConfiguration(_ wgConfig: String, sessionId: String) async -> Bool
}

/// Thin seam over `NETunnelProviderManager`. Production code wraps the real system type;
/// tests substitute a fully-controllable fake.
protocol VPNTunnelManaging: AnyObject {
    var protocolConfiguration: NEVPNProtocol? { get set }
    var localizedDescription: String? { get set }
    var isEnabled: Bool { get set }
    var onDemandRules: [NEOnDemandRule]? { get set }
    var isOnDemandEnabled: Bool { get set }
    var vpnConnection: VPNConnectionManaging { get }
    func saveToPreferences() async throws
    func loadFromPreferences() async throws
    func removeFromPreferences() async throws
}

/// Seam over `NETunnelProviderManager.loadAllFromPreferences()` / `NETunnelProviderManager()`,
/// both of which touch real system VPN configuration state.
protocol VPNTunnelManagerProviding {
    func loadAllFromPreferences() async throws -> [VPNTunnelManaging]
    func makeNew() -> VPNTunnelManaging
}

// MARK: - Production adapters

extension NEVPNConnection: VPNConnectionManaging {
    func updateTunnelConfiguration(_ wgConfig: String, sessionId: String) async -> Bool {
        guard let session = self as? NETunnelProviderSession,
              let payload = try? JSONEncoder().encode(["config": wgConfig, "sessionId": sessionId]),
              let message = try? JSONEncoder().encode(TunnelMessage(type: .updateConfiguration, data: payload)) else {
            return false
        }
        return await withCheckedContinuation { continuation in
            let reply = SingleReply(continuation)
            do {
                try session.sendProviderMessage(message) { data in
                    let result = data.flatMap { try? JSONDecoder().decode([String: Bool].self, from: $0) }
                    reply.resume(result?["success"] == true)
                }
            } catch {
                reply.resume(false)
            }
            // The extension may never answer (it was killed, say).
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { reply.resume(false) }
        }
    }
}

/// Resumes a continuation exactly once, whichever of the reply or the timeout comes first.
private final class SingleReply: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?

    init(_ continuation: CheckedContinuation<Bool, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: Bool) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}

extension NETunnelProviderManager: VPNTunnelManaging {
    var vpnConnection: VPNConnectionManaging { self.connection }
}

struct SystemVPNTunnelManagerProvider: VPNTunnelManagerProviding {
    func loadAllFromPreferences() async throws -> [VPNTunnelManaging] {
        try await NETunnelProviderManager.loadAllFromPreferences().map { $0 as VPNTunnelManaging }
    }

    func makeNew() -> VPNTunnelManaging {
        NETunnelProviderManager()
    }
}
