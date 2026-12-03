import XCTest

/// Server switching (post-fix plan stage 1). Device counts are checked by run.sh.
final class SwitchTests: WDTestCase {

    private func startConnected(profile: String) {
        launchSignedIn()
        disconnect()
        applyCaseProfile(default: profile)
        connect()
    }

    /// S1: three switches; pages load after each and the exit IP changes.
    func testSwitchesChangeExitIP() {
        startConnected(profile: "P0")
        var previous = publicIP()
        for round in 0..<3 {
            startServerSwitch()
            waitForStatus(Status.protected, timeout: 60, "Not connected after switch \(round + 1)")
            pause(3)
            let ip = publicIP()
            XCTAssertNotNil(ip, "No internet after switch \(round + 1)")
            XCTAssertNotEqual(ip, previous, "Exit IP did not change on switch \(round + 1)")
            XCTAssertNotEqual(ip, homeIP, "Home IP showing after switch \(round + 1)")
            previous = ip
        }
        disconnect()
        settleForCountRead()
    }

    /// S4: five switches, then disconnect; each switch releases its old session.
    func testFiveSwitchesKeepCount() {
        startConnected(profile: "P0")
        for round in 0..<5 {
            startServerSwitch()
            waitForStatus(Status.protected, timeout: 60, "Not connected after switch \(round + 1)")
        }
        disconnect()
        settleForCountRead()
    }

    /// S5: several servers tapped quickly; it ends connected and working.
    func testRapidServerTaps() {
        startConnected(profile: "P1")
        for index in 0..<3 {
            startServerSwitch(index: index)
            pause(1)
        }
        waitForStatus(Status.protected, timeout: 90, "Not connected after rapid switching")
        XCTAssertTrue(internetWorks(), "Connected, but no internet")
        disconnect()
        settleForCountRead()
    }

    /// S7: the power button during a slow switch turns the VPN off cleanly.
    func testPowerDuringSlowSwitch() {
        startConnected(profile: "P1")
        networkSlow()
        returnToApp()
        startServerSwitch()
        pause(2)
        tapPower()
        waitForStatus(Status.unprotected, timeout: 60, "Not off after tapping power during a switch")
        networkOn()
        returnToApp()
        XCTAssertTrue(waitForInternet(timeout: 20), "No internet after stopping a switch")
        XCTAssertFalse(iosVPNIsOn(), "VPN still on in iOS")
        returnToApp()
        settleForCountRead()
    }
}
