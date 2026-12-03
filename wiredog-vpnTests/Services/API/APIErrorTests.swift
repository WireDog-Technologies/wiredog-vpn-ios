import Testing
import Foundation
@testable import wiredog_vpn

/// Messages users see, and which errors are worth retrying. The device tests look for the
/// device-limit wording ("5-device limit").
struct APIErrorTests {

    @Test func deviceLimit_namesTheLimit() {
        #expect(APIError.deviceLimitReached.errorDescription?.contains("5-device limit") == true)
    }

    @Test func userFacingMessages() {
        #expect(APIError.twoFactorChallengeExpired.errorDescription == "Your sign-in timed out. Please enter your password again.")
        #expect(APIError.serverNotAvailable.errorDescription == "Your organization does not have access to this location.")
        #expect(APIError.subscriptionRequired.errorDescription == "An active subscription is required to connect.")
        #expect(APIError.serverError(503).errorDescription == "Server error (503). Please try again later.")
    }

    @Test func retryable_onlyTransientErrors() {
        #expect(APIError.serverError(500).isRetryable)
        #expect(APIError.rateLimited.isRetryable)
        #expect(APIError.networkError(URLError(.notConnectedToInternet)).isRetryable)
    }

    @Test func notRetryable_answersThatWillNotChange() {
        let final: [APIError] = [.deviceLimitReached, .subscriptionRequired, .unauthorized, .forbidden,
                                 .twoFactorSetupRequired, .twoFactorChallengeExpired, .serverNotAvailable,
                                 .badRequest, .notFound, .unknown(418)]
        for error in final {
            #expect(!error.isRetryable, "\(error) should not be retried")
        }
    }
}
