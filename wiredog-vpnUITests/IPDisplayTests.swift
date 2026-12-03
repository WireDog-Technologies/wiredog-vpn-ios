import XCTest

/// The location and IP card (1.8.2 plan, W1-W12), and the paywall for an account with no plan.
final class IPDisplayTests: WDTestCase {

    /// W1: disconnected, the card shows the real IP (never stuck on "Loading...").
    func testRealIPWhenDisconnected() {
        launchSignedIn()
        disconnect()
        XCTAssertTrue(wait(for: ipLabel, label: homeIP, timeout: 20), "Real IP not shown, shows: \(shownIP)")
        XCTAssertNotEqual(locationLabel.label, "Loading...", "Location stuck on Loading...")
    }

    /// W2, W3: connected, the card shows the exit IP the internet sees; disconnected, the real IP again.
    func testExitIPWhenConnectedRealIPAfter() {
        launchSignedIn()
        disconnect()
        applyProfile("P0")
        connect()
        let exit = publicIP() ?? "none"
        XCTAssertNotEqual(exit, homeIP, "Connected, but traffic shows the home IP")
        XCTAssertTrue(wait(for: ipLabel, label: exit, timeout: 15), "Card shows \(shownIP), the internet sees \(exit)")
        disconnect()
        XCTAssertTrue(wait(for: ipLabel, label: homeIP, timeout: 20), "Real IP not back after disconnect: \(shownIP)")
        settleForCountRead()
    }

    /// W4: connection details show the real IP as "My IP", not the exit IP.
    func testDetailsShowRealIP() {
        launchSignedIn()
        disconnect()
        applyProfile("P0")
        connect()
        openServerDetails()
        let reveal = app.buttons.matching(NSPredicate(
            format: "label CONTAINS[c] 'eye' OR label CONTAINS[c] 'show' OR label CONTAINS[c] 'reveal'")).firstMatch
        if reveal.exists { reveal.tap() }
        XCTAssertTrue(app.staticTexts[homeIP].waitForExistence(timeout: 5), "My IP is not the real IP")
        app.swipeDown()
        disconnect()
        settleForCountRead()
    }

    /// W10: opened offline, the card says "Unknown" instead of "Loading..." forever.
    func testOfflineShowsUnknown() {
        launchSignedIn()
        disconnect()
        app.terminate()
        networkOff()
        app.launch()
        openTab("Connect")
        XCTAssertTrue(wait(for: ipLabel, label: "Unknown", timeout: 45), "Offline card shows \(shownIP)")
        networkOn()
        returnToApp()
    }

    /// W12: Connect tapped right at launch; the real IP is never replaced by the exit IP afterwards.
    func testConnectRightAtLaunch() {
        launchSignedIn()
        disconnect()
        applyProfile("P0")
        app.terminate()
        app.launch()
        XCTAssertTrue(powerButton.waitForExistence(timeout: 20), "No power button")
        powerButton.tap()
        acceptSystemAlerts()
        waitForStatus(Status.protected, timeout: 45, "Did not connect")
        disconnect()
        XCTAssertTrue(wait(for: ipLabel, label: homeIP, timeout: 20), "Real IP not shown after disconnect: \(shownIP)")
        settleForCountRead()
    }

    /// PW-1, W11: an account with no plan gets the paywall on Connect; closing it leaves the real IP.
    func testPaywallForNoPlan() {
        launchSignedIn()
        disconnect()
        let paywall = app.staticTexts["See All Plans"]
        // The paywall may already show once per launch for an account with no plan.
        if !paywall.waitForExistence(timeout: 5) {
            tapPower()
            XCTAssertTrue(paywall.waitForExistence(timeout: 20), "No paywall for an account with no plan")
        }
        XCTAssertNotEqual(status, Status.protected, "Connected without a plan")
        let close = app.buttons.matching(NSPredicate(format: "label IN %@", ["Close", "xmark"])).firstMatch
        if close.exists { close.tap() } else { app.swipeDown() }
        XCTAssertTrue(wait(for: ipLabel, label: homeIP, timeout: 20), "Real IP not shown after the paywall: \(shownIP)")
    }
}
