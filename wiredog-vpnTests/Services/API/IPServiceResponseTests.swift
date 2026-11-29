import Testing
import Foundation
@testable import wiredog_vpn

struct IPServiceResponseTests {
    private func body(_ response: String) -> String? {
        IPService.body(ofHTTPResponse: Data(response.utf8)).map { String(decoding: $0, as: UTF8.self) }
    }

    @Test func okResponse_returnsBody() {
        #expect(body("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n{\"ip\":\"192.0.2.1\"}") == "{\"ip\":\"192.0.2.1\"}")
    }

    @Test func errorStatus_returnsNil() {
        #expect(body("HTTP/1.1 429 Too Many Requests\r\n\r\n{}") == nil)
    }

    @Test func truncatedResponse_returnsNil() {
        #expect(body("HTTP/1.1 200 OK\r\nContent-Type: appli") == nil)
    }
}
