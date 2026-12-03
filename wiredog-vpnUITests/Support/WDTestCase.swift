import CryptoKit
import XCTest

/// Base class for WireDog device tests.
///
/// These tests drive a real iPhone signed in to an int test account. They are started one case at a
/// time by `scripts/device-tests/run.sh`, which resets the account first and records a packet capture
/// around the case. Run anywhere else (Cmd+U, the Simulator) they skip.
///
/// The test talks to run.sh through its console output:
/// - `WDMARK <name> <epoch>`: a moment the leak checker uses (for example `guard-start`).
/// - `WDREQUEST <action>`: asks run.sh to act on the Mac side (revoke, restore, kill-extension,
///   recovery-used).
/// - `WDCHECK <name> <value>`: a value for run.sh to judge (phone preflight).
class WDTestCase: XCTestCase {
    let app = XCUIApplication()
    let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    let iosSettings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
    let env = ProcessInfo.processInfo.environment

    /// Status texts shown under the power button (`VPNStatusPresentation`).
    enum Status {
        static let protected = "PROTECTED"
        static let protectedNoVPN = "PROTECTED (NO VPN)"
        static let connectionIssue = "CONNECTION ISSUE"
        static let connecting = "CONNECTING..."
        static let reconnecting = "RECONNECTING..."
        static let disconnecting = "DISCONNECTING..."
        static let unprotected = "UNPROTECTED"
        static let blocked = "INTERNET BLOCKED"
    }

    struct TestAccount {
        let email: String
        let password: String
        let number: String
        let totpSecret: String
        let recoveryCode: String
        var isAnonymous: Bool { email.isEmpty }
        var digits: String { number.filter(\.isNumber) }
    }

    override func setUpWithError() throws {
        guard env["WD_DEVICE_RUN"] == "1" else {
            throw XCTSkip("Device test: run it with scripts/device-tests/run.sh")
        }
        continueAfterFailure = false
        mark("case-start")
    }

    override func tearDownWithError() throws {
        if env["WD_DEVICE_RUN"] == "1" { mark("case-end") }
    }

    // MARK: - Messages to run.sh

    func mark(_ name: String) {
        print("WDMARK \(name) \(String(format: "%.3f", Date().timeIntervalSince1970))")
    }

    func request(_ action: String) {
        print("WDREQUEST \(action) \(String(format: "%.3f", Date().timeIntervalSince1970))")
    }

    func check(_ name: String, _ value: String) {
        let oneLine = value.replacingOccurrences(of: "\n", with: " | ")
        print("WDCHECK \(name) \(oneLine)")
    }

    /// Stops the tunnel extension from the Mac (a crash or memory kill), then waits for it to land.
    func killExtension() {
        request("kill-extension")
        pause(12)
    }

    // MARK: - Case settings from run.sh

    private func account(_ prefix: String) -> TestAccount {
        TestAccount(email: env["\(prefix)EMAIL"] ?? "",
                    password: env["\(prefix)PASSWORD"] ?? "",
                    number: env["\(prefix)NUMBER"] ?? "",
                    totpSecret: env["\(prefix)TOTP_SECRET"] ?? "",
                    recoveryCode: env["\(prefix)RECOVERY_CODE"] ?? "")
    }

    /// The case's account (cases.tsv `account` column).
    var caseAccount: TestAccount { account("WD_ACCOUNT_") }
    /// A second account, for cases with `also=` in cases.tsv.
    var secondAccount: TestAccount { account("WD_ACCOUNT2_") }

    var intAPI: String { env["WD_INT_API"] ?? "" }
    var homeIP: String { env["WD_HOME_IP"] ?? "" }
    var isFullRun: Bool { env["WD_MODE"] == "full" }
    /// P0-P3 from the case's `profile=` option, or nil.
    var caseProfile: String? { (env["WD_PROFILE"] ?? "").isEmpty ? nil : env["WD_PROFILE"] }

    // MARK: - Waiting

    @discardableResult
    func wait(for element: XCUIElement, label expected: String, timeout: TimeInterval) -> Bool {
        let predicate = NSPredicate(format: "label == %@", expected)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    /// Waits until the element's label is any of `labels`. Returns the one seen, or nil.
    func wait(for element: XCUIElement, anyOf labels: [String], timeout: TimeInterval) -> String? {
        let predicate = NSPredicate(format: "label IN %@", labels)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        guard XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed else { return nil }
        return element.label
    }

    /// Lets time pass without touching anything.
    func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter().wait(for: [XCTestExpectation(description: "pause")], timeout: seconds)
    }

    // MARK: - System alerts

    /// Accepts the iOS prompts the app can raise (add VPN configuration, notifications).
    func acceptSystemAlerts() {
        let alert = springboard.alerts.firstMatch
        guard alert.waitForExistence(timeout: 2) else { return }
        for title in ["Allow", "Allow While Using App", "OK"] {
            let button = alert.buttons[title]
            if button.exists {
                button.tap()
                return
            }
        }
    }

    // MARK: - Network from the test runner
    //
    // The runner is an app on the phone, so its requests follow the same VPN rules as any app.
    // That makes it a quick way to create traffic for the leak checker and to test reachability.

    /// GET a URL. Returns the HTTP status and body, or nil if the request failed.
    func fetch(_ urlString: String, timeout: TimeInterval = 10) -> (status: Int, body: Data)? {
        guard let url = URL(string: urlString) else { return nil }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let done = DispatchSemaphore(value: 0)
        var result: (status: Int, body: Data)?
        session.dataTask(with: url) { data, response, _ in
            if let http = response as? HTTPURLResponse {
                result = (http.statusCode, data ?? Data())
            }
            done.signal()
        }.resume()
        _ = done.wait(timeout: .now() + timeout + 2)
        return result
    }

    /// DNS lookups for names never asked before, plus a page load: what a leak would show.
    func generateTraffic(rounds: Int = 3) {
        for _ in 0..<rounds {
            _ = fetch("https://wd-\(UUID().uuidString.prefix(8).lowercased()).example.com/", timeout: 5)
            _ = fetch("https://example.org/", timeout: 5)
        }
    }

    func internetWorks() -> Bool {
        fetch("https://example.org/", timeout: 10)?.status == 200
    }

    /// Polls until the internet works, or the time runs out.
    func waitForInternet(timeout: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if internetWorks() { return true }
            pause(3)
        }
        return false
    }

    /// The phone's public IP as int's `whoami` sees it, or nil.
    func publicIP() -> String? {
        guard let response = fetch("\(intAPI)/app/whoami", timeout: 10),
              let json = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any]
        else { return nil }
        return json["ip"] as? String
    }

    // MARK: - 2FA codes (RFC 6238: SHA-1, 30 s, 6 digits)

    func totpCode(secret: String, at date: Date = Date()) -> String {
        let key = SymmetricKey(data: base32Decode(secret))
        var counter = UInt64(date.timeIntervalSince1970 / 30).bigEndian
        let message = Data(bytes: &counter, count: MemoryLayout<UInt64>.size)
        let digest = Array(HMAC<Insecure.SHA1>.authenticationCode(for: message, using: key))
        let offset = Int(digest[digest.count - 1] & 0x0F)
        let value = (UInt32(digest[offset] & 0x7F) << 24) | (UInt32(digest[offset + 1]) << 16)
            | (UInt32(digest[offset + 2]) << 8) | UInt32(digest[offset + 3])
        return String(format: "%06u", value % 1_000_000)
    }

    /// A fresh code: waits out the last few seconds of a window so the code does not expire mid-entry.
    func freshTotpCode(secret: String) -> String {
        let secondsLeft = 30 - Int(Date().timeIntervalSince1970) % 30
        if secondsLeft < 6 { pause(TimeInterval(secondsLeft + 1)) }
        return totpCode(secret: secret)
    }

    private func base32Decode(_ text: String) -> Data {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var bits = 0, value = 0
        var bytes = [UInt8]()
        for char in text.uppercased() where char != "=" {
            guard let index = alphabet.firstIndex(of: char) else { continue }
            value = (value << 5) | index
            bits += 5
            if bits >= 8 {
                bytes.append(UInt8((value >> (bits - 8)) & 0xFF))
                bits -= 8
                value &= (1 << bits) - 1   // keep only the bits not yet used
            }
        }
        return Data(bytes)
    }
}
