import XCTest

/// The post-fix regression matrix (M1-M8). Each method runs once per profile P0-P3: cases.tsv
/// passes the profile with `profile=`. M3 (Wi-Fi to cellular) and M5 (reboot) live elsewhere.
final class MatrixTests: WDTestCase {

    private func startConnected() {
        launchSignedIn()
        disconnect()
        applyCaseProfile(default: "P0")
        connect()
    }

    /// Ends the case: disconnect, confirm it stays off and the internet works, settle for the count.
    private func finishOff() {
        disconnect()
        pause(isFullRun ? 30 : 10)
        XCTAssertEqual(status, Status.unprotected, "VPN came back after Disconnect")
        XCTAssertTrue(internetWorks(), "No internet after Disconnect")
        settleForCountRead()
    }

    /// M1: connect, 40 s, disconnect.
    func testM1ConnectWaitDisconnect() {
        startConnected()
        pause(40)
        XCTAssertTrue(internetWorks(), "Connected, but no internet")
        finishOff()
    }

    /// M2: connected, network gone 60 s, back, recover, disconnect.
    func testM2NetworkLossRecovers() {
        startConnected()
        networkOff()
        pause(60)
        networkOn()
        returnToApp()
        waitForStatus(Status.protected, timeout: 120, "Did not recover after the network came back")
        XCTAssertTrue(internetWorks(), "Recovered, but no internet")
        finishOff()
    }

    /// M4: swipe the app away while connected, reopen, disconnect; it stays off.
    func testM4SwipeAwayReopenDisconnect() {
        startConnected()
        app.terminate()
        pause(5)
        app.launch()
        openTab("Connect")
        waitForStatus(Status.protected, timeout: 30, "Not shown as connected after reopening")
        finishOff()
    }

    /// M6: five quick switches, then disconnect.
    func testM6QuickSwitches() {
        startConnected()
        for round in 0..<5 {
            startServerSwitch()
            waitForStatus(Status.protected, timeout: 60, "Not connected after switch \(round + 1)")
        }
        finishOff()
    }

    /// M7: Connect tapped repeatedly while Auto-Connect fires on launch; it never gets stuck.
    func testM7RepeatedTapsWithAutoConnect() {
        launchSignedIn()
        disconnect()
        applyCaseProfile(default: "P2")
        app.terminate()
        app.launch()
        openTab("Connect")
        for _ in 0..<3 {
            powerButton.tap()
            pause(0.5)
        }
        acceptSystemAlerts()
        let settled = wait(for: statusLabel, anyOf: [Status.protected, Status.unprotected], timeout: 60)
        XCTAssertNotNil(settled, "Stuck after repeated taps, status: \(status)")
        if status == Status.unprotected { connect() }
        finishOff()
    }

    /// M8: iOS starts the VPN with the app swiped away; open the app after, disconnect; it stays off.
    func testM8SettingsStartAppClosed() {
        startConnected()
        disconnect()
        app.terminate()
        setIOSVPN(on: true)
        pause(20)
        app.launch()
        openTab("Connect")
        waitForStatus(Status.protected, timeout: 30, "Tunnel started by iOS not shown as connected")
        finishOff()
    }
}
