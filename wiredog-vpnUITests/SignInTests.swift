import XCTest

/// Sign-in, 2FA and sign-out (1.8.2 plan F1-F7, 2FA plan section 2, post-fix O1).
/// Int allows 5 sign-ins a minute per address, so these tests pause before signing in.
final class SignInTests: WDTestCase {

    private func startSignedOut() {
        app.launch()
        acceptSystemAlerts()
        acceptPrivacyIfShown()
        if app.tabBars.buttons["Connect"].waitForExistence(timeout: 15) {
            openTab("Connect")
            if status != Status.unprotected { disconnect() }
            XCTAssertTrue(signOut(), "Could not sign out")
        }
        pause(12)
    }

    /// SI-1: sign in with the case's account (standard or anonymous, with 2FA if it has it), then
    /// relaunch: still signed in, no code asked again.
    func testSignInAndSessionRestore() {
        startSignedOut()
        signIn()
        app.terminate()
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["Connect"].waitForExistence(timeout: 20), "Not signed in after relaunch")
        XCTAssertFalse(codeField.exists, "Asked for a 2FA code again after relaunch")
        XCTAssertTrue(isSignedIn(to: caseAccount), "Signed in to a different account")
    }

    /// SI-2: a wrong password shows an error and leaves the form usable.
    func testWrongPassword() {
        startSignedOut()
        let account = caseAccount
        submitSignIn(TestAccount(email: account.email, password: account.password + "x",
                                 number: account.number, totpSecret: "", recoveryCode: ""))
        XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 20), "No error for a wrong password")
        app.alerts.firstMatch.buttons.firstMatch.tap()
        XCTAssertFalse(app.tabBars.buttons["Connect"].exists, "Signed in with a wrong password")
        pause(12)
        signIn()
    }

    /// F6: a wrong 2FA code shows an error, clears, and the right code still works.
    func testTwoFactorWrongCodeThenRight() throws {
        let account = caseAccount
        guard !account.totpSecret.isEmpty else { throw XCTSkip("Case account has no 2FA") }
        startSignedOut()
        submitSignIn(account)
        XCTAssertTrue(codeField.waitForExistence(timeout: 20), "2FA code screen did not appear")
        codeField.typeText("000000")
        let error = app.alerts["Verification Error"]
        XCTAssertTrue(error.waitForExistence(timeout: 20), "No error for a wrong code")
        error.buttons["OK"].tap()
        XCTAssertTrue((codeField.value as? String ?? "").isEmpty, "Code field not cleared")
        codeField.typeText(freshTotpCode(secret: account.totpSecret))
        XCTAssertTrue(app.tabBars.buttons["Connect"].waitForExistence(timeout: 30), "Right code did not sign in")
    }

    /// F7, 2FA plan: a recovery code signs in once. run.sh then drops it from the account file.
    func testTwoFactorRecoveryCode() throws {
        let account = caseAccount
        guard !account.recoveryCode.isEmpty else { throw XCTSkip("No unused recovery code for this account") }
        startSignedOut()
        submitSignIn(account)
        XCTAssertTrue(codeField.waitForExistence(timeout: 20), "2FA code screen did not appear")
        app.buttons["Use a recovery code instead"].tap()
        let field = app.textFields.matching(NSPredicate(format: "placeholderValue == %@", "Recovery code")).firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5), "Recovery code field not shown")
        field.tap()
        field.typeText(account.recoveryCode)
        app.buttons["Verify"].tap()
        request("recovery-used")
        XCTAssertTrue(app.tabBars.buttons["Connect"].waitForExistence(timeout: 30), "Recovery code did not sign in")
    }

    /// O1: Sign Out while connected is refused with "Disconnect Required"; nothing changes.
    func testSignOutRefusedWhileConnected() {
        launchSignedIn()
        disconnect()
        applyProfile("P0")
        connect()
        XCTAssertFalse(signOut(), "Signed out while connected")
        app.alerts["Disconnect Required"].buttons.firstMatch.tap()
        closeScreen()
        openTab("Connect")
        XCTAssertEqual(status, Status.protected, "The connection changed")
        disconnect()
        settleForCountRead()
    }
}
