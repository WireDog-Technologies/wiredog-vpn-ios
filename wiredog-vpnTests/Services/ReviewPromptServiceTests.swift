import Testing
import Foundation
@testable import wiredog_vpn

/// The review pre-prompt: every 3rd successful connection, at most 3 times, 90 days apart,
/// never again after a positive answer.
@Suite(.serialized)
struct ReviewPromptServiceTests {

    private let keys = ["reviewPromptConnectionCount", "reviewPromptAskCount",
                        "reviewPromptLastShownDate", "reviewPromptRespondedPositively"]

    private func reset() {
        keys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
    }

    private var service: ReviewPromptService { ReviewPromptService.shared }

    @Test func thirdConnection_showsThePrompt() {
        reset(); defer { reset() }
        #expect(service.recordSuccessfulConnection() == false)
        #expect(service.recordSuccessfulConnection() == false)
        #expect(service.recordSuccessfulConnection() == true)
    }

    @Test func afterShowing_cooldownBlocksTheNextOne() {
        reset(); defer { reset() }
        for _ in 0..<3 { service.recordSuccessfulConnection() }
        for _ in 0..<6 {
            #expect(service.recordSuccessfulConnection() == false)
        }
    }

    @Test func afterCooldown_countsAgainFromZero() {
        reset(); defer { reset() }
        for _ in 0..<3 { service.recordSuccessfulConnection() }
        UserDefaults.standard.set(Date().addingTimeInterval(-91 * 24 * 60 * 60), forKey: "reviewPromptLastShownDate")
        #expect(service.recordSuccessfulConnection() == false)
        #expect(service.recordSuccessfulConnection() == false)
        #expect(service.recordSuccessfulConnection() == true)
    }

    @Test func positiveAnswer_stopsItForGood() {
        reset(); defer { reset() }
        service.recordPositiveResponse()
        for _ in 0..<5 {
            #expect(service.recordSuccessfulConnection() == false)
        }
    }

    @Test func threeLifetimeAsks_isTheMaximum() {
        reset(); defer { reset() }
        UserDefaults.standard.set(3, forKey: "reviewPromptAskCount")
        for _ in 0..<5 {
            #expect(service.recordSuccessfulConnection() == false)
        }
    }
}
