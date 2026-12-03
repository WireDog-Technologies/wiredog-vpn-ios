import XCTest

/// Reads phone settings the Mac cannot see and prints them for run.sh to judge (`WDCHECK`).
/// It only reports; run.sh decides pass or fail, so the rules live in one place.
final class PhonePreflightTests: WDTestCase {

    func testReadPhoneSettings() {
        iosSettings.terminate()
        iosSettings.launch()

        check("wifi", rowText("Wi-Fi"))
        check("vpn", rowText("VPN"))
        check("vpn-switch", (iosSettings.switches["VPN"].value as? String) ?? "absent")

        openRow("Display & Brightness")
        check("auto-lock", rowText("Auto-Lock"))
        backToRoot()

        openRow("Battery")
        check("low-power", (iosSettings.switches["Low Power Mode"].value as? String) ?? "unknown")
        backToRoot()

        openRow("Developer")
        check("nlc", rowText("Network Link Conditioner"))
        backToRoot()

        check("public-ip", publicIP() ?? "none")
    }

    /// Every label in the Settings row that holds `title`, for example "Wi-Fi | HomeNet".
    private func rowText(_ title: String) -> String {
        let cell = iosSettings.cells.containing(.staticText, identifier: title).firstMatch
        for _ in 0..<10 where !cell.exists || !cell.isHittable { iosSettings.swipeUp() }
        guard cell.exists else { return "absent" }
        let labels = cell.staticTexts.allElementsBoundByIndex.map(\.label)
        let value = (cell.value as? String) ?? ""
        return (labels + [value]).filter { !$0.isEmpty }.joined(separator: " | ")
    }

    private func openRow(_ title: String) {
        let row = iosSettings.staticTexts[title]
        for _ in 0..<10 where !row.exists || !row.isHittable { iosSettings.swipeUp() }
        row.tap()
    }

    private func backToRoot() {
        iosSettings.terminate()
        iosSettings.launch()
    }
}
