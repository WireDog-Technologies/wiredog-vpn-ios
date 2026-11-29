import Foundation

/// Decides whether a connected tunnel is actually passing traffic, from the statistics the tunnel
/// extension reports.
struct TunnelHealth {
    static let staleHandshake: TimeInterval = 190
    static let firstHandshakeWait: TimeInterval = 15
    static let pausedPollsToFail = 2

    private var lastHandshake: Date?
    private var firstReply: Date?
    private var pausedPolls = 0
    private var handshakeBeforePause: Date?
    /// Set once the tunnel has paused (no network). Only a new handshake clears it.
    private(set) var isAwaitingNewHandshake = false

    mutating func record(handshake: Date?, isPaused: Bool, at now: Date) {
        if firstReply == nil { firstReply = now }

        if isPaused {
            pausedPolls += 1
            if pausedPolls >= Self.pausedPollsToFail && !isAwaitingNewHandshake {
                isAwaitingNewHandshake = true
                handshakeBeforePause = lastHandshake
                lastHandshake = nil
            }
            return
        }

        pausedPolls = 0
        guard let handshake else { return }
        if isAwaitingNewHandshake, let old = handshakeBeforePause, handshake <= old { return }
        isAwaitingNewHandshake = false
        lastHandshake = handshake
    }

    /// nil when there is nothing to judge by yet. `inGracePeriod` is the allowance after returning
    /// to the foreground, when an old handshake time says little. A pause overrides it.
    func isHealthy(at now: Date, inGracePeriod: Bool) -> Bool? {
        if isAwaitingNewHandshake { return false }
        if inGracePeriod { return true }
        if let lastHandshake {
            return now.timeIntervalSince(lastHandshake) < Self.staleHandshake
        }
        // Measured from the first reply: replies keep arriving even when nothing gets through.
        if let firstReply {
            return now.timeIntervalSince(firstReply) < Self.firstHandshakeWait
        }
        return nil
    }
}
