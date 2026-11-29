import Testing
@testable import wiredog_vpn

struct ExitAnswerTests {
    @Test func simpleReasonsNeedNothingMore() {
        #expect(!ExitAnswer().isComplete)
        #expect(ExitAnswer(reason: "too_expensive").isComplete)
        #expect(ExitAnswer(reason: "not_ready").isComplete)
    }

    @Test func otherAndMissingFeatureRequireRealText() {
        for reason in ["other", "missing_feature"] {
            #expect(!ExitAnswer(reason: reason).isComplete)
            #expect(!ExitAnswer(reason: reason, text: "  <> {} ").isComplete)
            #expect(ExitAnswer(reason: reason, text: " split  tunneling ").textToSend == "split tunneling")
        }
    }

    @Test func serverLocationsRequireAPickAndSendKnownCodesInListOrder() {
        #expect(!ExitAnswer(reason: "server_locations").isComplete)
        let answer = ExitAnswer(reason: "server_locations", text: "x", locations: ["TX", "FOREIGN", "ZZ", "AL"])
        #expect(answer.isComplete)
        #expect(answer.locationsToSend == ["FOREIGN", "AL", "TX"])
        #expect(answer.textToSend == nil)
    }

    @Test func detailsFromAnotherReasonAreNotSent() {
        let answer = ExitAnswer(reason: "too_expensive", text: "hello", locations: ["TX"])
        #expect(answer.textToSend == nil)
        #expect(answer.locationsToSend == nil)
    }

    @Test func locationListHasWorldwideFirstThenStatesAndDCAlphabetically() {
        #expect(ExitLocation.all.count == 52)
        #expect(ExitLocation.all.first == .outsideUS)
        let names = ExitLocation.all.dropFirst().map(\.name)
        #expect(names == names.sorted())
        #expect(Set(ExitLocation.all.map(\.code)).count == 52)
    }

    @Test func textIsCutByCodePoint() {
        let long = String(repeating: "a", count: 400)
        #expect(FeedbackText.sanitize(long).unicodeScalars.count == 250)
    }
}
