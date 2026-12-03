import XCTest

/// Test 0 from the leak plan: proves the capture and checker can see a leak.
/// With the VPN off, traffic goes straight out, so run.sh expects the checker to FLAG this window.
/// If it does not, the checker is blind and the run stops.
final class LeakBaselineTests: WDTestCase {

    func testCheckerSeesDirectTraffic() {
        launchSignedIn()
        disconnect()
        mark("guard-start")
        generateTraffic()
        mark("guard-end")
    }
}
