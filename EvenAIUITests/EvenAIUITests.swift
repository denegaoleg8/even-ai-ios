import XCTest

@MainActor
final class EvenAIUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testLaunch() throws {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.exists)
    }

    /// **Auth-cleanup regression.** EvenAI's legacy account system targeted
    /// a now-permanently-decommissioned backend (Railway) — every sign-in/
    /// create-account attempt against it failed unconditionally, showing a
    /// generic "Something went wrong" error for a feature that was never
    /// required. Settings' Account section now shows a neutral, honest
    /// state instead of inviting the user into that dead flow. This
    /// replaces `testSettingsShowsAccountSection` / `testAuthWelcomeNavigation`,
    /// which exercised the removed "Sign In or Create Account" → Welcome →
    /// Login/SignUp navigation — that flow is no longer reachable from
    /// normal UI, by design (see `SettingsView.accountSection`'s own doc
    /// comment for what remains dormant-but-compiled underneath).
    func testSettingsAccountSectionIsNeutralNotAuthPrompting() throws {
        let app = XCUIApplication()
        app.launch()

        app.buttons["Settings"].firstMatch.tap()

        // The neutral state is what's shown …
        XCTAssertTrue(
            app.staticTexts["settings.accountNotRequired"].waitForExistence(timeout: 10),
            "Settings must show the neutral 'account not required' state"
        )

        // … and none of the legacy auth entry points are reachable from here.
        XCTAssertFalse(app.buttons["settings.signInButton"].exists)
        XCTAssertFalse(app.buttons["settings.signOutButton"].exists)
        XCTAssertFalse(app.buttons["settings.deleteAccountButton"].exists)
        XCTAssertFalse(app.buttons["settings.mergeButton"].exists)
        XCTAssertFalse(app.buttons["settings.retrySessionButton"].exists)
        XCTAssertFalse(app.otherElements["settings.accountLoading"].exists)
        XCTAssertFalse(app.otherElements["settings.accountSignedIn"].exists)
    }

    /// The rest of the app must be fully usable with the legacy account
    /// system gone: Personal AI (Memory & Cloud, including Recovery Code)
    /// is reachable from Settings with no sign-in detour anywhere in the
    /// path.
    func testPersonalAIReachableWithNoAccount() throws {
        let app = XCUIApplication()
        app.launch()

        app.buttons["Settings"].firstMatch.tap()
        app.buttons["Personal AI"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Memory & Cloud"].waitForExistence(timeout: 10))
        app.buttons["Memory & Cloud"].tap()

        // "Create Recovery Code" (or the "Not set up" label it replaces
        // once tapped) renders — Memory & Cloud never routes through a
        // sign-in prompt to get here.
        XCTAssertTrue(
            app.staticTexts["Recovery Protection"].waitForExistence(timeout: 10)
                || app.buttons["recovery.createCode"].waitForExistence(timeout: 2),
            "Memory & Cloud must render its Recovery Protection section with no account"
        )
        XCTAssertFalse(app.buttons["settings.signInButton"].exists)
        XCTAssertFalse(app.buttons["welcome.signInButton"].exists)
    }
}
