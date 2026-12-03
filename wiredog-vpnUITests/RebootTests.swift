import XCTest

/// Reboot cases. Each is two UI tests with a phone reboot between them, run by run.sh as
/// `RebootTests/testConnectBeforeReboot>reboot>RebootTests/testAfter...`.
/// Leak checking across a reboot needs a capture on the Mac's own network (the USB capture stops
/// while the phone restarts), so these cases check behaviour and the device count only.
final class RebootTests: WDTestCase {

    /// First half: connected with the case's profile, then left as is for the reboot.
    func testConnectBeforeReboot() {
        launchSignedIn()
        disconnect()
        applyCaseProfile(default: "P1")
        connect()
        pause(40)
    }

    /// R1, N1 (kill switch on): without opening the app, on-demand brings the tunnel back and traffic
    /// goes through it. Then the app disconnects and the count is back where it started.
    func testAfterRebootOnDemandReconnected() {
        var up = false
        for _ in 0..<12 where !up {
            up = iosVPNIsOn()
            if !up { pause(10) }
        }
        XCTAssertTrue(up, "On-demand did not reconnect within about 2 minutes of the reboot")
        let ip = publicIP()
        XCTAssertNotNil(ip, "No internet after the reboot")
        XCTAssertNotEqual(ip, homeIP, "Traffic not going through the VPN after the reboot")

        app.launch()
        openTab("Connect")
        waitForStatus(Status.protected, timeout: 30, "App does not show the tunnel as connected")
        disconnect()
        settleForCountRead()
    }

    /// M5: after the reboot, wait 2 minutes, open the app, disconnect; it stays off.
    func testAfterRebootOpenAndDisconnect() {
        pause(120)
        app.launch()
        acceptSystemAlerts()
        openTab("Connect")
        pause(10)
        disconnect(timeout: 60)
        pause(30)
        XCTAssertEqual(status, Status.unprotected, "VPN came back after Disconnect")
        XCTAssertTrue(internetWorks(), "No internet after Disconnect")
        settleForCountRead()
    }
}
