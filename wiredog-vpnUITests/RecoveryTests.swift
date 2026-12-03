import XCTest

/// Not a case: run.sh runs this after a case that did not pass, so one failure does not spill
/// into the next case. Each step is best effort.
final class RecoveryTests: WDTestCase {

    func testReturnToCleanState() {
        continueAfterFailure = true
        // A network cut left on would fail everything after it.
        networkOn()
        // A tunnel or on-demand left on.
        openIOSSettings()
        let vpn = iosSettings.switches["VPN"]
        if vpn.waitForExistence(timeout: 5), (vpn.value as? String) == "1" { vpn.tap() }

        app.terminate()
        app.launch()
        acceptSystemAlerts()
        for title in ["OK", "Cancel", "Later"] where app.alerts.buttons[title].exists {
            app.alerts.buttons[title].tap()
        }
        dismissReviewPromptIfShown()
        if app.tabBars.buttons["Connect"].waitForExistence(timeout: 15) {
            openTab("Connect")
            if turnOffBlockingButton.exists { turnOffBlockingButton.tap() }
            if status != Status.unprotected, statusLabel.exists { powerButton.tap() }
            _ = wait(for: statusLabel, label: Status.unprotected, timeout: 30)
        }
    }
}
