import XCTest

/// Settings > View Logs (1.8.2 plan, L1-L5).
final class LogsTests: WDTestCase {

    private var deleteButton: XCUIElement {
        app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "Delete Logs")).firstMatch
    }

    private func deleteLogs() {
        deleteButton.tap()
        let alert = app.alerts["Delete Logs"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5), "No confirmation")
        alert.buttons["Delete"].tap()
        XCTAssertTrue(app.staticTexts["Logs Deleted"].waitForExistence(timeout: 5), "Button did not change to Logs Deleted")
    }

    /// L1, L2: the button is there; Cancel keeps the logs.
    func testDeleteLogsCancelKeepsThem() {
        launchSignedIn()
        openLogs()
        XCTAssertTrue(deleteButton.exists, "No Delete Logs button")
        deleteButton.tap()
        app.alerts["Delete Logs"].buttons["Cancel"].tap()
        XCTAssertFalse(app.staticTexts["Logs Deleted"].exists, "Logs deleted after Cancel")
        XCTAssertFalse(readLog("Application Logs").contains("No logs available."), "Application log empty after Cancel")
    }

    /// L3, L4: Delete empties both logs; a connect started from iOS Settings writes new [Ext] lines.
    func testDeleteLogsThenNewEntries() {
        launchSignedIn()
        disconnect()
        applyProfile("P0")
        connect()
        disconnect()
        openLogs()
        deleteLogs()
        XCTAssertTrue(readLog("Application Logs").contains("No logs available."), "Application log not empty")
        XCTAssertTrue(readLog("Service Logs").contains("No logs available."), "Service log not empty")

        app.terminate()
        setIOSVPN(on: true)
        pause(15)
        app.launch()
        openLogs()
        XCTAssertTrue(readLog("Service Logs").contains("[Ext]"), "No [Ext] lines after a Settings-toggle connect")
        closeScreen()
        disconnect()
        settleForCountRead()
    }

    /// L5: deleting logs while connected leaves the VPN alone.
    func testDeleteLogsWhileConnected() {
        launchSignedIn()
        disconnect()
        applyProfile("P0")
        connect()
        openLogs()
        deleteLogs()
        closeScreen()
        openTab("Connect")
        XCTAssertEqual(status, Status.protected, "VPN changed after deleting logs")
        disconnect()
        settleForCountRead()
    }
}
