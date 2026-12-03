import XCTest

/// Connect, disconnect and server switching with the kill switch off (profile P0).
/// Leak rule: traffic must stay inside the tunnel while connected and steady (`steady-*` marks).
final class ConnectTests: WDTestCase {

    /// CN-1: connect, browse through the tunnel with a VPN exit IP, disconnect.
    func testConnectAndDisconnect() {
        launchSignedIn()
        disconnect()
        setProfile(killSwitch: false)

        connect()
        mark("steady-start")
        generateTraffic()
        let ip = publicIP()
        mark("steady-end")
        XCTAssertNotNil(ip, "whoami failed while connected")
        XCTAssertNotEqual(ip, homeIP, "Connected, but the public IP is still the home IP")

        disconnect()
        XCTAssertTrue(internetWorks(), "No internet after disconnecting")
        settleForCountRead()
    }

    /// CN-2: switch server while connected; it must end PROTECTED on the new server.
    func testSwitchServer() {
        launchSignedIn()
        disconnect()
        setProfile(killSwitch: false)

        connect()
        mark("steady-start")
        generateTraffic(rounds: 1)
        mark("steady-end")

        startServerSwitch()
        XCTAssertTrue(wait(for: statusLabel, label: Status.protected, timeout: 60),
                      "Not PROTECTED after the switch, status: \(status)")
        pause(3)
        mark("steady-start")
        generateTraffic()
        mark("steady-end")

        disconnect()
        settleForCountRead()
    }
}
