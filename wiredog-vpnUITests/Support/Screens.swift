import XCTest

// Steps through the WireDog app and the iOS screens the cases need.
// Identifiers come from `.accessibilityIdentifier` in the app (connect.*, settings.*, login.*, server.*).

extension WDTestCase {

    // MARK: - App elements

    var powerButton: XCUIElement { app.descendants(matching: .any)["connect.power"] }
    var statusLabel: XCUIElement { app.staticTexts["connect.status"] }
    var ipLabel: XCUIElement { app.staticTexts["connect.ip"] }
    var locationLabel: XCUIElement { app.staticTexts["connect.location"] }
    var status: String { statusLabel.exists ? statusLabel.label : "" }
    var shownIP: String { ipLabel.exists ? ipLabel.label : "" }
    var turnOffBlockingButton: XCUIElement { app.buttons["Turn off blocking"].firstMatch }
    var codeField: XCUIElement { app.textFields["Authentication code"] }

    // MARK: - Launch and sign-in

    /// Launches the app and brings it to the Connect tab, signed in to `account` (default: the case's).
    func launchSignedIn(as account: TestAccount? = nil) {
        let account = account ?? caseAccount
        app.launch()
        acceptSystemAlerts()
        acceptPrivacyIfShown()
        if app.tabBars.buttons["Connect"].waitForExistence(timeout: 15) {
            if !isSignedIn(to: account) {
                signOut()
                signIn(account)
            }
        } else {
            if app.staticTexts["Account Revoked"].exists { app.buttons["Sign Out"].firstMatch.tap() }
            signIn(account)
        }
        openTab("Connect")
        XCTAssertTrue(statusLabel.waitForExistence(timeout: 15), "Connect screen did not appear")
    }

    func acceptPrivacyIfShown() {
        let accept = app.buttons["Accept"]
        if accept.waitForExistence(timeout: 3) { accept.tap() }
    }

    func openTab(_ name: String) {
        let tab = app.tabBars.buttons[name]
        XCTAssertTrue(tab.waitForExistence(timeout: 10), "Tab \(name) not found")
        tab.tap()
    }

    /// The profile screen shows the account number; compare its digits with the account's.
    func isSignedIn(to account: TestAccount) -> Bool {
        guard !account.digits.isEmpty else { return true }
        openProfile()
        let found = app.staticTexts.allElementsBoundByIndex.contains { $0.label.filter(\.isNumber) == account.digits }
        closeScreen()
        return found
    }

    func openProfile() {
        openTab("Settings")
        let profile = app.buttons["View Profile"]
        XCTAssertTrue(profile.waitForExistence(timeout: 10), "View Profile not found")
        profile.tap()
    }

    /// Leaves a pushed screen (Profile, Logs) through its Back button.
    func closeScreen() {
        let back = app.buttons["Back"].firstMatch
        if back.exists { back.tap() } else { app.swipeRight() }
    }

    /// Fills in the sign-in form and submits. Does not wait for the result.
    func submitSignIn(_ account: TestAccount) {
        let email = app.textFields["login.email"]
        _ = email.waitForExistence(timeout: 10)
        if account.isAnonymous {
            app.buttons["Anonymous Login"].tap()
            let number = app.textFields["login.accountNumber"]
            XCTAssertTrue(number.waitForExistence(timeout: 10), "Account number field not found")
            number.tap()
            number.typeText(account.digits)
        } else {
            if !email.exists { app.buttons["Standard Login"].tap() }
            XCTAssertTrue(email.waitForExistence(timeout: 10), "Sign-in screen not found")
            email.tap()
            email.typeText(account.email)
            let password = app.secureTextFields.firstMatch
            password.tap()
            password.typeText(account.password)
        }
        app.buttons["Sign In"].firstMatch.tap()
    }

    /// Signs in, including the 2FA code when the account has one.
    func signIn(_ account: TestAccount? = nil) {
        let account = account ?? caseAccount
        submitSignIn(account)
        if !account.totpSecret.isEmpty {
            XCTAssertTrue(codeField.waitForExistence(timeout: 20), "2FA code screen did not appear")
            codeField.typeText(freshTotpCode(secret: account.totpSecret))
        }
        acceptSystemAlerts()
        acceptPrivacyIfShown()
        XCTAssertTrue(app.tabBars.buttons["Connect"].waitForExistence(timeout: 30), "Sign-in did not finish")
        acceptSystemAlerts()
    }

    /// Profile > Sign Out > confirm. Returns false if the app refused (for example "Disconnect Required").
    @discardableResult
    func signOut() -> Bool {
        openProfile()
        let signOut = app.buttons["Sign Out"]
        for _ in 0..<5 where !signOut.isHittable { app.swipeUp() }
        signOut.tap()
        if app.alerts["Disconnect Required"].waitForExistence(timeout: 3) { return false }
        let confirm = app.alerts.buttons["Sign Out"]
        if confirm.waitForExistence(timeout: 5) { confirm.tap() }
        XCTAssertTrue(app.textFields["login.email"].waitForExistence(timeout: 15)
                      || app.buttons["Standard Login"].waitForExistence(timeout: 5), "Sign-out did not finish")
        return true
    }

    // MARK: - Settings

    /// The leak plan's profiles: P0 neither, P1 kill switch, P2 auto-connect, P3 both. Other toggles stay on.
    func applyProfile(_ profile: String) {
        setProfile(killSwitch: profile == "P1" || profile == "P3",
                   autoConnect: profile == "P2" || profile == "P3")
    }

    /// The case's `profile=` option if it has one, otherwise `fallback`.
    func applyCaseProfile(default fallback: String) {
        applyProfile(caseProfile ?? fallback)
    }

    var caseKillSwitch: Bool { caseProfile == "P1" || caseProfile == "P3" }

    func setProfile(killSwitch: Bool, autoConnect: Bool = false) {
        openTab("Settings")
        setToggle("settings.killSwitch", on: killSwitch)
        setToggle("settings.autoConnect", on: autoConnect)
        openTab("Connect")
    }

    func toggle(_ identifier: String) -> XCUIElement {
        let toggle = app.switches[identifier]
        XCTAssertTrue(toggle.waitForExistence(timeout: 10), "Toggle \(identifier) not found")
        for _ in 0..<6 where !toggle.isHittable { app.swipeUp() }
        return toggle
    }

    func isOn(_ identifier: String) -> Bool { (toggle(identifier).value as? String) == "1" }

    /// Sets a toggle while disconnected. A reconnect prompt, if any, is answered "Later".
    func setToggle(_ identifier: String, on: Bool) {
        let element = toggle(identifier)
        if ((element.value as? String) == "1") != on { element.tap() }
        let later = app.alerts.buttons["Later"]
        if later.waitForExistence(timeout: 2) { later.tap() }
        XCTAssertEqual((element.value as? String) == "1", on, "Toggle \(identifier) did not change")
    }

    /// Flips a toggle and answers the "Reconnect Required" prompt with `answer`
    /// ("Reconnect Now", "Cancel" or "Later"). Returns false if no prompt appeared.
    @discardableResult
    func flipToggle(_ identifier: String, answer: String) -> Bool {
        openTab("Settings")
        toggle(identifier).tap()
        let alert = app.alerts["Reconnect Required"]
        guard alert.waitForExistence(timeout: 5) else { return false }
        alert.buttons[answer].tap()
        return true
    }

    // MARK: - Connect and disconnect

    func tapPower() {
        openTab("Connect")
        powerButton.tap()
    }

    func connect(timeout: TimeInterval = 45) {
        openTab("Connect")
        if status != Status.protected {
            powerButton.tap()
            acceptSystemAlerts()
        }
        XCTAssertTrue(wait(for: statusLabel, label: Status.protected, timeout: timeout),
                      "Not PROTECTED after \(Int(timeout)) s, status: \(status)")
        dismissReviewPromptIfShown()
    }

    /// The app asks for a review after every third successful connection (at most every 90 days).
    func dismissReviewPromptIfShown() {
        guard app.staticTexts["Enjoying WireDog VPN?"].waitForExistence(timeout: 2) else { return }
        app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "Loving it")).firstMatch.tap()
        // iOS's own rating sheet can follow.
        for target in [app, springboard] {
            let notNow = target.buttons["Not Now"]
            if notNow.waitForExistence(timeout: 3) {
                notNow.tap()
                break
            }
        }
    }

    func disconnect(timeout: TimeInterval = 30) {
        dismissReviewPromptIfShown()
        openTab("Connect")
        if status == Status.blocked {
            turnOffBlockingButton.tap()
        } else if status != Status.unprotected {
            powerButton.tap()
        }
        XCTAssertTrue(wait(for: statusLabel, label: Status.unprotected, timeout: timeout),
                      "Not UNPROTECTED after \(Int(timeout)) s, status: \(status)")
    }

    func waitForStatus(_ expected: String, timeout: TimeInterval, _ message: String) {
        XCTAssertTrue(wait(for: statusLabel, label: expected, timeout: timeout),
                      "\(message). Expected \(expected), status: \(status)")
    }

    /// Opens the server list and picks a server other than the current one. Does not wait.
    func startServerSwitch(index: Int = 0) {
        openTab("Connect")
        let card = app.buttons["connect.serverCard"]
        XCTAssertTrue(card.waitForExistence(timeout: 10), "Server card not found")
        card.tap()
        let rows = app.buttons.matching(identifier: "server.row")
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 10), "No other server to switch to")
        rows.element(boundBy: min(index, max(rows.count - 1, 0))).tap()
    }

    func openServerDetails() {
        openTab("Connect")
        ipLabel.tap()
        XCTAssertTrue(app.staticTexts["Connection details"].waitForExistence(timeout: 10), "Server details did not open")
    }

    /// What the leak plan asks before reading the device count: VPN off, the app in front with a
    /// working network, then 10 seconds so pending releases can retry.
    func settleForCountRead() {
        app.activate()
        openTab("Connect")
        pause(10)
    }

    // MARK: - Logs

    func openLogs() {
        openTab("Settings")
        let logs = app.buttons["View Logs"].firstMatch
        for _ in 0..<6 where !logs.isHittable { app.swipeUp() }
        logs.tap()
        XCTAssertTrue(app.staticTexts["View application and VPN service logs"].waitForExistence(timeout: 10),
                      "Logs screen did not open")
    }

    /// Opens one log ("Application Logs" or "Service Logs") and returns its visible text.
    func readLog(_ title: String) -> String {
        app.buttons.containing(NSPredicate(format: "label CONTAINS %@", title)).firstMatch.tap()
        pause(2)
        let text = app.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: "\n")
            + app.textViews.allElementsBoundByIndex.compactMap { $0.value as? String }.joined(separator: "\n")
        closeScreen()
        return text
    }

    // MARK: - iOS Settings

    func openIOSSettings() {
        iosSettings.terminate()
        iosSettings.launch()
    }

    /// The VPN switch on the first page of iOS Settings (present once a VPN profile exists).
    func setIOSVPN(on: Bool) {
        openIOSSettings()
        let vpn = iosSettings.switches["VPN"]
        XCTAssertTrue(vpn.waitForExistence(timeout: 10), "VPN switch not found in iOS Settings")
        let isOn = (vpn.value as? String) == "1"
        if isOn != on { vpn.tap() }
    }

    /// Whether iOS reports the VPN on (the switch on the first Settings page).
    func iosVPNIsOn() -> Bool {
        openIOSSettings()
        let vpn = iosSettings.switches["VPN"]
        return vpn.waitForExistence(timeout: 10) && (vpn.value as? String) == "1"
    }

    /// Network Link Conditioner (Settings > Developer). nil turns it off; otherwise a profile name,
    /// for example "100% Loss" or "Very Bad Network".
    func setNetworkLinkConditioner(_ profile: String?) {
        openIOSSettings()
        let developer = iosSettings.staticTexts["Developer"]
        for _ in 0..<10 where !developer.isHittable { iosSettings.swipeUp() }
        developer.tap()
        let nlc = iosSettings.staticTexts["Network Link Conditioner"]
        for _ in 0..<6 where !nlc.isHittable { iosSettings.swipeUp() }
        nlc.tap()
        let enable = iosSettings.switches.firstMatch
        XCTAssertTrue(enable.waitForExistence(timeout: 10), "Network Link Conditioner switch not found")
        if let profile {
            let row = iosSettings.staticTexts[profile]
            for _ in 0..<6 where !row.isHittable { iosSettings.swipeUp() }
            row.tap()
            for _ in 0..<6 where !enable.isHittable { iosSettings.swipeDown() }
            if (enable.value as? String) != "1" { enable.tap() }
        } else if (enable.value as? String) == "1" {
            enable.tap()
        }
    }

    /// No network: Network Link Conditioner at 100% loss (stands in for airplane mode, which would
    /// also cut the Mac's view of the phone's Wi-Fi traffic).
    func networkOff() { setNetworkLinkConditioner("100% Loss") }
    func networkOn() { setNetworkLinkConditioner(nil) }
    /// A slow network, to widen timing windows.
    func networkSlow() { setNetworkLinkConditioner("Very Bad Network") }

    /// Back to the app after an iOS Settings step.
    func returnToApp() {
        app.activate()
        openTab("Connect")
    }
}
