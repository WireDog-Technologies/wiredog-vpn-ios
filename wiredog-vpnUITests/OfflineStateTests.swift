import XCTest

/// Offline and blocked status labels (1.8.2 plan, T14: O1-O10).
final class OfflineStateTests: WDTestCase {

    /// Connects, force-quits, cuts the network, reopens. Returns the status the app settles on.
    private func reopenOffline(profile: String) -> String? {
        launchSignedIn()
        disconnect()
        applyProfile(profile)
        connect()
        app.terminate()
        networkOff()
        app.launch()
        openTab("Connect")
        return wait(for: statusLabel, anyOf: [Status.protectedNoVPN, Status.connectionIssue], timeout: 30)
    }

    /// O1, O2, O4, O5: kill switch on, offline at launch: amber PROTECTED (NO VPN), never green;
    /// back online: green within about 30 s.
    func testOfflineAtLaunchKillSwitchOn() {
        let shown = reopenOffline(profile: "P1")
        XCTAssertEqual(shown, Status.protectedNoVPN, "Offline with the kill switch: wrong status \(status)")
        pause(isFullRun ? 300 : 30)
        XCTAssertNotEqual(status, Status.protected, "Turned green while offline")
        networkOn()
        returnToApp()
        waitForStatus(Status.protected, timeout: 45, "Not green after the network came back")
        XCTAssertTrue(internetWorks(), "Green, but pages do not load")
        disconnect()
        settleForCountRead()
    }

    /// O8: kill switch off: orange CONNECTION ISSUE, never green, never PROTECTED (NO VPN).
    func testOfflineAtLaunchKillSwitchOff() {
        let shown = reopenOffline(profile: "P0")
        XCTAssertEqual(shown, Status.connectionIssue, "Offline without the kill switch: wrong status \(status)")
        pause(30)
        XCTAssertNotEqual(status, Status.protected, "Turned green while offline")
        networkOn()
        returnToApp()
        waitForStatus(Status.protected, timeout: 45, "Not green after the network came back")
        disconnect()
        settleForCountRead()
    }

    /// O6, O7: the power button disconnects while offline; back online the internet is normal and
    /// the real address shows.
    func testDisconnectWhileOffline() {
        launchSignedIn()
        disconnect()
        applyProfile("P1")
        connect()
        networkOff()
        returnToApp()
        _ = wait(for: statusLabel, anyOf: [Status.protectedNoVPN, Status.connectionIssue], timeout: 30)
        tapPower()
        waitForStatus(Status.unprotected, timeout: 30, "Did not disconnect while offline")
        XCTAssertFalse(iosVPNIsOn(), "iOS still has the VPN or on-demand on")
        networkOn()
        returnToApp()
        XCTAssertTrue(waitForInternet(timeout: 20), "No internet after going back online")
        pause(20)
        XCTAssertEqual(status, Status.unprotected, "Reconnected by itself")
        XCTAssertTrue(wait(for: ipLabel, label: homeIP, timeout: 20), "Real IP not shown, shows: \(shownIP)")
        settleForCountRead()
    }

    /// O9, O10: offline with the app in use: the label changes, then returns to green with the same server.
    func testOfflineWhileOpen() {
        launchSignedIn()
        disconnect()
        applyCaseProfile(default: "P1")
        connect()
        let server = locationLabel.label
        networkOff()
        returnToApp()
        let shown = wait(for: statusLabel, anyOf: [Status.protectedNoVPN, Status.connectionIssue], timeout: 30)
        XCTAssertNotNil(shown, "Label did not change within 30 s of going offline, status: \(status)")
        networkOn()
        returnToApp()
        waitForStatus(Status.protected, timeout: 45, "Not green after the network came back")
        XCTAssertEqual(locationLabel.label, server, "Server changed while offline")
        disconnect()
        settleForCountRead()
    }
}
