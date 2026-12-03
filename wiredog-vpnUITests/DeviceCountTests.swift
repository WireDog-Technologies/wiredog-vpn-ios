import XCTest

/// Device count. run.sh sets the account's count before each case and checks it after; these tests
/// only drive the phone. Expected end values are in scripts/device-tests/cases.tsv.
/// IDs follow the leak plan (C*) and the 1.8.2 plan (D*).
final class DeviceCountTests: WDTestCase {

    /// DC-1 (D1): connect, force-quit the app, reopen, disconnect.
    func testForceQuitThenDisconnect() {
        launchSignedIn()
        disconnect()
        applyCaseProfile(default: "P1")
        connect()

        app.terminate()
        app.launch()
        openTab("Connect")
        waitForStatus(Status.protected, timeout: 20, "Tunnel not shown as connected after relaunch")
        disconnect()
        settleForCountRead()
    }

    /// DC-2 (C1): iOS starts the tunnel (Settings toggle), then the app disconnects.
    func testIOSStartThenAppDisconnect() {
        launchSignedIn()
        disconnect()
        applyCaseProfile(default: "P0")
        // Connect once so the VPN profile exists and remembers the server.
        connect()
        disconnect()

        XCUIDevice.shared.press(.home)   // app stays alive in the background
        setIOSVPN(on: true)
        pause(15)
        returnToApp()
        waitForStatus(Status.protected, timeout: 30, "Tunnel started by iOS not shown as connected")
        disconnect()
        pause(15)
        settleForCountRead()
    }

    /// DC-3 (S6c): at the 5-device limit, Connect is refused and the count stays at 5.
    func testLimitReachedIsRefused() {
        launchSignedIn()
        disconnect()
        applyProfile("P0")
        tapPower()
        acceptSystemAlerts()
        let message = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "5-device limit")).firstMatch
        XCTAssertTrue(message.waitForExistence(timeout: 30), "No device-limit message")
        XCTAssertNotEqual(status, Status.protected, "Connected past the device limit")
        let ok = app.alerts.buttons["OK"]
        if ok.exists { ok.tap() }
        disconnect()
        settleForCountRead()
    }

    /// C2: three connects cancelled while /vpn/connect is in flight (slow network).
    func testCancelWhileConnectInFlight() {
        launchSignedIn()
        disconnect()
        applyProfile("P0")
        networkSlow()
        returnToApp()
        for delay in [2.0, 4.0, 6.0] {
            tapPower()
            acceptSystemAlerts()
            _ = wait(for: statusLabel, label: Status.connecting, timeout: 10)
            pause(delay)
            tapPower()
            waitForStatus(Status.unprotected, timeout: 60, "Cancel after \(Int(delay)) s did not stop the connect")
        }
        networkOn()
        returnToApp()
        settleForCountRead()
        XCUIDevice.shared.press(.home)
        app.activate()
        settleForCountRead()
    }

    /// C2b: a connect cancelled by picking another server while it is in flight.
    func testCancelBySwitchingInFlight() {
        launchSignedIn()
        disconnect()
        applyProfile("P0")
        networkSlow()
        returnToApp()
        tapPower()
        acceptSystemAlerts()
        _ = wait(for: statusLabel, label: Status.connecting, timeout: 10)
        pause(3)
        startServerSwitch()
        networkOn()
        returnToApp()
        _ = wait(for: statusLabel, anyOf: [Status.protected, Status.unprotected], timeout: 90)
        disconnect()
        settleForCountRead()
    }

    /// C3: a stable tunnel dies offline and cannot release its session itself.
    func testStableTunnelKilledOffline() {
        launchSignedIn()
        disconnect()
        applyCaseProfile(default: "P0")
        connect()
        pause(40)
        networkOff()
        returnToApp()
        killExtension()
        pause(10)
        if status == Status.blocked {
            turnOffBlockingButton.tap()
        } else if status != Status.unprotected {
            tapPower()
        }
        networkOn()
        returnToApp()
        disconnect(timeout: 60)
        settleForCountRead()
        XCUIDevice.shared.press(.home)
        app.activate()
        settleForCountRead()
    }

    /// C4: Settings off within 20 seconds of connecting (short-lived tunnel, released once).
    func testSettingsOffSoonAfterConnect() {
        launchSignedIn()
        disconnect()
        applyProfile("P0")
        connect()
        pause(5)
        setIOSVPN(on: false)
        returnToApp()
        pause(15)
        if status != Status.unprotected { disconnect() }
        pause(15)
        settleForCountRead()
    }

    /// C5: the app opened while iOS is still bringing the tunnel up.
    func testLaunchWhileTunnelConnecting() {
        launchSignedIn()
        disconnect()
        applyProfile("P1")
        connect()
        pause(40)
        app.terminate()
        networkSlow()
        setIOSVPN(on: false)
        setIOSVPN(on: true)
        app.launch()
        pause(60)
        networkOn()
        returnToApp()
        waitForStatus(Status.protected, timeout: 60, "Not connected after the slow start")
        XCTAssertTrue(internetWorks(), "Connected, but pages do not load")
        disconnect()
        settleForCountRead()
    }

    /// C6: a release left pending offline does not follow a sign-in to another account.
    /// run.sh checks both counts (the case account and `also=`).
    func testPendingReleaseStaysWithItsAccount() {
        launchSignedIn()
        disconnect()
        applyProfile("P0")
        connect()
        pause(40)
        networkOff()
        returnToApp()
        disconnect(timeout: 60)
        XCTAssertTrue(signOut(), "Sign-out refused while disconnected")
        networkOn()
        app.activate()
        pause(12)   // sign-in rate limit
        signIn(secondAccount)
        XCUIDevice.shared.press(.home)
        app.activate()
        settleForCountRead()
        pause(5)
        // Back to the case account, so its pending release can go through.
        XCTAssertTrue(signOut(), "Sign-out refused")
        pause(12)
        signIn(caseAccount)
        settleForCountRead()
    }

    /// C7, O14: the tunnel stopped while the extension is still starting it (app closed).
    /// run.sh reads the count before the app is opened again.
    func testStopDuringStandaloneStart() {
        launchSignedIn()
        disconnect()
        applyProfile("P0")
        connect()
        disconnect()
        app.terminate()
        networkSlow()
        setIOSVPN(on: true)
        pause(3)
        setIOSVPN(on: false)
        pause(60)
        networkOn()
    }
}
