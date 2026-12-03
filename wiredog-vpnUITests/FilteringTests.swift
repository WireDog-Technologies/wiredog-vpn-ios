import XCTest

/// Block Ads through the tunnel (post-fix E2). doubleclick.net is on every common ad list.
final class FilteringTests: WDTestCase {

    private let adHost = "https://doubleclick.net/"

    /// FL-1: Block Ads on blocks an ad domain while connected; off, it loads.
    func testBlockAdsOnAndOff() {
        launchSignedIn()
        disconnect()
        applyProfile("P0")

        openTab("Settings")
        setToggle("settings.blockAds", on: true)
        connect()
        XCTAssertTrue(internetWorks(), "Connected, but no internet")
        XCTAssertNil(fetch(adHost, timeout: 8), "Ad domain loaded with Block Ads on")
        disconnect()

        openTab("Settings")
        setToggle("settings.blockAds", on: false)
        connect()
        XCTAssertNotNil(fetch(adHost, timeout: 10), "Ad domain blocked with Block Ads off")
        disconnect()

        openTab("Settings")
        setToggle("settings.blockAds", on: true)
        settleForCountRead()
    }
}
