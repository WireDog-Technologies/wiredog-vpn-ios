import XCTest

/// Kill switch on (profile P1) unless the case says otherwise. Leak rule: between `guard-start` and
/// `guard-end` nothing may leave the phone outside the tunnel. IDs follow the leak plan (K*),
/// the post-fix plan (K*a-d, N*, O*) and the 1.8.2 plan (D*).
final class KillSwitchTests: WDTestCase {

    private func startProtected(profile: String = "P1") {
        launchSignedIn()
        disconnect()
        applyCaseProfile(default: profile)
        connect()
    }

    /// Network off and the extension stopped, then waits until the app shows the block
    /// ("INTERNET BLOCKED"). The network stays off. Returns false if the block never showed.
    @discardableResult
    private func driveToBlocked() -> Bool {
        startProtected()
        pause(40)
        networkOff()
        returnToApp()
        killExtension()
        // Reconnect gives up after about 2 minutes.
        return wait(for: statusLabel, label: Status.blocked, timeout: 240)
    }

    // MARK: Steady state

    /// KS-1: steady connection, traffic held inside the tunnel, exit IP is not the home IP.
    func testConnectedHoldsTraffic() {
        startProtected()
        mark("guard-start")
        generateTraffic()
        let ip = publicIP()
        mark("guard-end")
        XCTAssertNotEqual(ip, homeIP, "Connected, but the public IP is the home IP")

        disconnect()
        XCTAssertTrue(internetWorks(), "No internet after disconnecting")
        settleForCountRead()
    }

    /// KS-2 (K1, S2): nothing leaks while switching server.
    func testServerSwitchHoldsBlock() {
        startProtected()
        mark("guard-start")
        startServerSwitch()
        generateTraffic(rounds: 4)
        waitForStatus(Status.protected, timeout: 60, "Not connected after the switch")
        generateTraffic(rounds: 1)
        mark("guard-end")

        disconnect()
        settleForCountRead()
    }

    /// KS-3 (K3, N1): the network dies and comes back; nothing leaks and the VPN recovers.
    func testNetworkLossHoldsBlock() {
        startProtected()
        mark("guard-start")
        networkOff()
        pause(isFullRun ? 120 : 20)
        generateTraffic(rounds: 1)
        networkOn()
        returnToApp()
        waitForStatus(Status.protected, timeout: 90, "Did not recover after the network came back")
        generateTraffic(rounds: 1)
        mark("guard-end")

        disconnect()
        settleForCountRead()
    }

    /// KS-4 (D2, E5): after Disconnect the block is gone and stays gone.
    func testDisconnectRestoresInternet() {
        startProtected()
        disconnect()
        XCTAssertTrue(internetWorks(), "Internet still blocked after Disconnect")
        pause(isFullRun ? 120 : 30)
        XCTAssertEqual(status, Status.unprotected, "VPN came back after Disconnect")
        XCTAssertTrue(internetWorks(), "Internet blocked again after Disconnect")
        XCTAssertFalse(iosVPNIsOn(), "iOS still has the VPN on")
        returnToApp()
        settleForCountRead()
    }

    /// KS-5 (K5a-c): turning the VPN off in iOS Settings is not undone by the app.
    /// Profile from the case (P0, P1 or P2).
    func testIOSSettingsOffStaysOff() {
        startProtected()
        setIOSVPN(on: false)
        pause(15)
        returnToApp()
        pause(isFullRun ? 120 : 45)
        if caseKillSwitch {
            // With the kill switch iOS may restart the tunnel itself (on-demand); the app must not fight it.
            XCTContext.runActivity(named: "P1: status after Settings off: \(status)") { _ in }
        } else {
            XCTAssertNotEqual(status, Status.protected, "VPN turned itself back on")
            XCTAssertTrue(internetWorks(), "No internet after turning the VPN off in iOS Settings")
        }
        disconnect()
        settleForCountRead()
    }

    // MARK: Reconnect and cancel

    /// K2: cancel during a reconnect removes the block and on-demand.
    func testCancelDuringReconnectRemovesBlock() {
        startProtected()
        pause(40)
        networkOff()
        returnToApp()
        killExtension()
        _ = wait(for: statusLabel, anyOf: [Status.reconnecting, Status.protectedNoVPN, Status.blocked], timeout: 30)
        if status == Status.blocked { turnOffBlockingButton.tap() } else { tapPower() }
        networkOn()
        returnToApp()
        pause(30)
        XCTAssertEqual(status, Status.unprotected, "Not off after cancelling the reconnect")
        XCTAssertTrue(internetWorks(), "No internet after cancelling the reconnect")
        XCTAssertFalse(iosVPNIsOn(), "VPN (or on-demand) came back after cancelling")
        returnToApp()
        settleForCountRead()
    }

    /// K2b: cancel a first connect on a slow network.
    func testCancelFirstConnectOnSlowNetwork() {
        launchSignedIn()
        disconnect()
        applyCaseProfile(default: "P1")
        networkSlow()
        returnToApp()
        tapPower()
        acceptSystemAlerts()
        _ = wait(for: statusLabel, label: Status.connecting, timeout: 10)
        pause(2)
        tapPower()
        waitForStatus(Status.unprotected, timeout: 60, "Cancel did not stop the connect")
        networkOn()
        returnToApp()
        XCTAssertTrue(waitForInternet(timeout: 20), "Internet blocked after cancelling a first connect")
        settleForCountRead()
    }

    /// K3a: a short outage with the extension stopped; the app keeps retrying and reconnects.
    func testReconnectsAfterShortOutage() {
        startProtected(profile: "P0")
        pause(40)
        networkOff()
        returnToApp()
        killExtension()
        pause(20)
        networkOn()
        returnToApp()
        waitForStatus(Status.protected, timeout: 120, "Did not reconnect after the network came back")
        XCTAssertTrue(internetWorks(), "Reconnected but no internet")
        disconnect()
        settleForCountRead()
    }

    /// K3b: a long outage; the app gives up with an error instead of "RECONNECTING..." forever.
    func testGivesUpAfterLongOutage() {
        startProtected(profile: "P0")
        pause(40)
        networkOff()
        returnToApp()
        killExtension()
        pause(180)
        returnToApp()
        XCTAssertNotEqual(status, Status.reconnecting, "Still RECONNECTING... after 3 minutes offline")
        networkOn()
        returnToApp()
        disconnect()
        settleForCountRead()
    }

    /// K4: the extension dies with the network up; it comes back once and pages load.
    /// The device count (one +1 per drop) is checked by run.sh.
    func testExtensionKilledRecoversOnce() {
        startProtected()
        pause(40)
        killExtension()
        mark("guard-start")
        waitForStatus(Status.protected, timeout: 90, "Did not come back after the extension was stopped")
        generateTraffic(rounds: 1)
        XCTAssertTrue(internetWorks(), "Back, but no internet")
        mark("guard-end")
        disconnect()
        settleForCountRead()
    }

    /// N3: picking a server while reconnecting never goes direct and ends on the new server.
    func testSwitchWhileReconnecting() {
        startProtected()
        mark("guard-start")
        networkOff()
        returnToApp()
        killExtension()
        _ = wait(for: statusLabel, label: Status.reconnecting, timeout: 30)
        startServerSwitch()
        networkOn()
        returnToApp()
        waitForStatus(Status.protected, timeout: 120, "Not connected to the new server")
        generateTraffic(rounds: 1)
        mark("guard-end")
        disconnect()
        settleForCountRead()
    }

    // MARK: Blocked state (K7)

    /// K7a: "Turn off blocking" restores the internet.
    func testBlockedTurnOffBlocking() {
        XCTAssertTrue(driveToBlocked(), "Never reached INTERNET BLOCKED, status: \(status)")
        XCTAssertTrue(turnOffBlockingButton.exists, "No Turn off blocking button")
        turnOffBlockingButton.tap()
        waitForStatus(Status.unprotected, timeout: 20, "Still blocked after Turn off blocking")
        networkOn()
        returnToApp()
        XCTAssertTrue(waitForInternet(timeout: 20), "No internet after Turn off blocking")
        XCTAssertFalse(iosVPNIsOn(), "VPN still on after Turn off blocking")
        returnToApp()
        settleForCountRead()
    }

    /// K7b: from blocked, the power button connects (through the extension).
    func testBlockedPowerButtonConnects() {
        XCTAssertTrue(driveToBlocked(), "Never reached INTERNET BLOCKED, status: \(status)")
        networkOn()
        returnToApp()
        if status != Status.protected { tapPower() }
        waitForStatus(Status.protected, timeout: 90, "Power button did not connect from blocked")
        XCTAssertTrue(internetWorks(), "Connected, but no internet")
        disconnect()
        settleForCountRead()
    }

    /// K7c: from blocked, turning the Kill Switch off restores the internet at once.
    func testBlockedKillSwitchOff() {
        XCTAssertTrue(driveToBlocked(), "Never reached INTERNET BLOCKED, status: \(status)")
        openTab("Settings")
        toggle("settings.killSwitch").tap()
        networkOn()
        returnToApp()
        XCTAssertTrue(waitForInternet(timeout: 20), "No internet after turning the Kill Switch off")
        disconnect()
        settleForCountRead()
    }

    /// K7d: the blocked state survives an app relaunch, with its button.
    func testBlockedShownAfterRelaunch() {
        XCTAssertTrue(driveToBlocked(), "Never reached INTERNET BLOCKED, status: \(status)")
        app.terminate()
        app.launch()
        openTab("Connect")
        waitForStatus(Status.blocked, timeout: 30, "Blocked state not shown after relaunch")
        XCTAssertTrue(turnOffBlockingButton.exists, "No Turn off blocking button after relaunch")
        turnOffBlockingButton.tap()
        networkOn()
        returnToApp()
        settleForCountRead()
    }

    /// N4: going to the background and back does not lift the block.
    func testBlockedStaysAfterBackgrounding() {
        XCTAssertTrue(driveToBlocked(), "Never reached INTERNET BLOCKED, status: \(status)")
        for _ in 0..<5 {
            XCUIDevice.shared.press(.home)
            pause(2)
            app.activate()
            pause(2)
        }
        openTab("Connect")
        XCTAssertEqual(status, Status.blocked, "The block was lifted by backgrounding")
        turnOffBlockingButton.tap()
        networkOn()
        returnToApp()
        settleForCountRead()
    }

    // MARK: Settings while connected

    /// O16: Kill Switch on, Cancel: the toggle goes back and the connection is untouched.
    func testKillSwitchChangeCancel() {
        startProtected(profile: "P0")
        XCTAssertTrue(flipToggle("settings.killSwitch", answer: "Cancel"), "No Reconnect Required prompt")
        XCTAssertFalse(isOn("settings.killSwitch"), "Kill Switch stayed on after Cancel")
        openTab("Connect")
        XCTAssertEqual(status, Status.protected, "The connection changed after Cancel")
        disconnect()
        settleForCountRead()
    }

    /// O17, S11: Kill Switch on, Reconnect Now: reconnects with the kill switch applied.
    func testKillSwitchChangeReconnectNow() {
        startProtected(profile: "P0")
        mark("steady-start")
        XCTAssertTrue(flipToggle("settings.killSwitch", answer: "Reconnect Now"), "No Reconnect Required prompt")
        mark("steady-end")
        openTab("Connect")
        waitForStatus(Status.protected, timeout: 60, "Not connected after Reconnect Now")
        XCTAssertTrue(isOn("settings.killSwitch"), "Kill Switch not on after Reconnect Now")
        disconnect()
        XCTAssertTrue(internetWorks(), "No internet after disconnecting")
        settleForCountRead()
    }

    /// O18: LAN Access change, Cancel: the toggle goes back and nothing reconnects.
    func testLANChangeCancel() {
        startProtected()
        flipToggle("settings.lanAccess", answer: "Cancel")
        XCTAssertTrue(isOn("settings.lanAccess"), "LAN Access changed after Cancel")
        openTab("Connect")
        XCTAssertEqual(status, Status.protected, "Reconnected after Cancel")
        disconnect()
        settleForCountRead()
    }

    /// S9: Block Ads change, Reconnect Now: no direct traffic during the restart.
    func testBlockAdsReconnectNowHoldsBlock() {
        startProtected()
        mark("guard-start")
        flipToggle("settings.blockAds", answer: "Reconnect Now")
        openTab("Connect")
        waitForStatus(Status.protected, timeout: 60, "Not connected after Reconnect Now")
        generateTraffic(rounds: 1)
        mark("guard-end")
        // Put Block Ads back on for later cases.
        flipToggle("settings.blockAds", answer: "Reconnect Now")
        openTab("Connect")
        _ = wait(for: statusLabel, label: Status.protected, timeout: 60)
        disconnect()
        settleForCountRead()
    }

    /// O19: the Kill Switch toggle is disabled while connecting.
    func testKillSwitchLockedWhileConnecting() {
        launchSignedIn()
        disconnect()
        applyProfile("P0")
        networkSlow()
        returnToApp()
        tapPower()
        acceptSystemAlerts()
        _ = wait(for: statusLabel, label: Status.connecting, timeout: 10)
        openTab("Settings")
        XCTAssertFalse(toggle("settings.killSwitch").isEnabled, "Kill Switch can be changed while connecting")
        networkOn()
        returnToApp()
        disconnect(timeout: 60)
        settleForCountRead()
    }
}
