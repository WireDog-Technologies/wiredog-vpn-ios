import XCTest

/// Account access lost while connected (1.8.2 plan A1-A9, post-fix O3). run.sh revokes and restores
/// the account when asked (`WDREQUEST`), and always restores it after the case.
/// The tunnel extension checks access about every 6 minutes, so most of these wait up to 8.
final class AccountLostTests: WDTestCase {

    private let accessCheckWait: TimeInterval = 8 * 60

    private func startConnected(profile: String) {
        launchSignedIn()
        disconnect()
        applyCaseProfile(default: profile)
        connect()
    }

    /// Polls iOS Settings until the VPN is off, or the time runs out.
    private func waitForIOSVPNOff(timeout: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if !iosVPNIsOn() { return true }
            pause(30)
        }
        return false
    }

    /// A1 (kill switch off) and A2 (on): revoked with the app closed. The tunnel ends by itself and
    /// the internet works, before the app is opened.
    func testRevokedWithAppClosed() {
        startConnected(profile: "P0")
        app.terminate()
        request("revoke")
        XCTAssertTrue(waitForIOSVPNOff(timeout: accessCheckWait), "Tunnel still up 8 minutes after the revoke")
        let worksBeforeOpening = internetWorks()
        XCTContext.runActivity(named: "Internet before opening the app: \(worksBeforeOpening)") { _ in }
        if !caseKillSwitch {
            XCTAssertTrue(worksBeforeOpening, "No internet after the tunnel ended")
        }
        app.launch()
        XCTAssertTrue(app.staticTexts["Account Revoked"].waitForExistence(timeout: 30), "App does not say why")
        XCTAssertTrue(waitForInternet(timeout: 20), "No internet once the app is open")
        request("restore")
    }

    /// A6: revoked with the app open on the Connect screen: revoked screen, no reconnect.
    func testRevokeWhileAppOpen() {
        startConnected(profile: "P0")
        request("revoke")
        let revoked = app.staticTexts["Account Revoked"]
        XCTAssertTrue(revoked.waitForExistence(timeout: accessCheckWait), "No revoked screen within 8 minutes")
        pause(30)
        XCTAssertTrue(internetWorks(), "No internet after the account was revoked")
        XCTAssertFalse(iosVPNIsOn(), "VPN came back after the revoke")
        request("restore")
    }

    /// A7: with Auto-Connect on, reopening the app twice after a revoke does not turn the VPN on.
    func testRevokedNoAutoConnect() {
        startConnected(profile: "P2")
        app.terminate()
        request("revoke")
        XCTAssertTrue(waitForIOSVPNOff(timeout: accessCheckWait), "Tunnel still up 8 minutes after the revoke")
        for _ in 0..<2 {
            app.launch()
            pause(15)
            app.terminate()
        }
        XCTAssertFalse(iosVPNIsOn(), "Auto-Connect turned the VPN back on for a revoked account")
        request("restore")
    }

    /// A8: after the account is restored it connects normally, with no old alert.
    func testRestoredAccountConnects() {
        startConnected(profile: "P1")
        request("revoke")
        XCTAssertTrue(app.staticTexts["Account Revoked"].waitForExistence(timeout: accessCheckWait), "No revoked screen")
        request("restore")
        pause(10)
        app.terminate()
        launchSignedIn()
        XCTAssertFalse(app.alerts.firstMatch.exists, "An old alert is still showing")
        connect()
        disconnect()
        settleForCountRead()
    }

    /// O3: Sign Out from the revoked screen: signed out, VPN off, internet works, no on-demand.
    func testSignOutFromRevokedScreen() {
        startConnected(profile: "P1")
        request("revoke")
        XCTAssertTrue(app.staticTexts["Account Revoked"].waitForExistence(timeout: accessCheckWait), "No revoked screen")
        app.buttons["Sign Out"].firstMatch.tap()
        let confirm = app.alerts.buttons["Sign Out"]
        if confirm.waitForExistence(timeout: 5) { confirm.tap() }
        XCTAssertTrue(app.textFields["login.email"].waitForExistence(timeout: 15)
                      || app.buttons["Standard Login"].exists, "Not signed out")
        XCTAssertTrue(waitForInternet(timeout: 20), "No internet after signing out")
        XCTAssertFalse(iosVPNIsOn(), "VPN or on-demand still on after signing out")
        request("restore")
    }

    /// A9: 15 minutes without a network does not end the tunnel of a good account.
    func testLongOutageDoesNotEndTunnel() {
        startConnected(profile: "P0")
        networkOff()
        pause(15 * 60)
        networkOn()
        returnToApp()
        waitForStatus(Status.protected, timeout: 120, "Tunnel ended or did not recover after 15 minutes offline")
        XCTAssertFalse(app.staticTexts["Account Revoked"].exists, "Good account shown as revoked")
        disconnect()
        settleForCountRead()
    }
}
