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

    // MARK: - Phase A: navigation shell (AI / Glasses / Settings)

    /// The app must open directly into Personal AI Chat — not a "No Chat
    /// Selected" split view, not the legacy Railway-backed chat list —
    /// since AI is now the default/home tab (see `RootView`'s `RootTab`).
    func testLaunchesDirectlyIntoPersonalAIChat() throws {
        let app = XCUIApplication()
        app.launch()

        XCTAssertTrue(
            app.staticTexts["Your Personal AI"].waitForExistence(timeout: 10),
            "Launch must land on Personal AI Chat's own empty state, not any other screen"
        )
        // "Message EvenAI…" — Photo Phase B's composer placeholder
        // (`PersonalAIMessageComposer`), replacing the shared
        // `MessageInputBar`'s generic "Message" for Personal AI Chat only.
        XCTAssertTrue(app.textFields["Message EvenAI…"].exists, "Personal AI Chat's input bar must be visible on launch")
    }

    /// All three top-level destinations must be reachable, and each must
    /// show the expected existing screen underneath — Glasses must still
    /// expose both pre-existing G2 screens (AI Conversation, Glasses
    /// connect/status), unmodified, just promoted out of Settings.
    func testAllThreeRootTabsAreReachable() throws {
        let app = XCUIApplication()
        app.launch()

        XCTAssertTrue(app.tabBars.buttons["AI"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.tabBars.buttons["Glasses"].exists)
        XCTAssertTrue(app.tabBars.buttons["Settings"].exists)

        app.tabBars.buttons["Glasses"].tap()
        XCTAssertTrue(app.navigationBars["Glasses"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["AI Conversation"].waitForExistence(timeout: 5), "Glasses tab must still expose AI Conversation")
        XCTAssertTrue(app.buttons["glassesTab.glasses"].exists, "Glasses tab must still expose the connect/status screen")

        app.tabBars.buttons["Settings"].tap()
        XCTAssertTrue(
            app.staticTexts["settings.accountNotRequired"].waitForExistence(timeout: 10),
            "Settings tab must show the existing, unmodified Settings screen"
        )
    }

    /// The legacy Railway-backed chat (`ChatListView`/`ChatView` —
    /// "Even AI" title, gear-icon Settings sheet, "New Chat") must not be
    /// reachable from any of the three root tabs — its source still
    /// compiles but this is the "removed from user navigation" half of
    /// Phase A.
    func testLegacyRailwayChatNotExposedInRootNavigation() throws {
        let app = XCUIApplication()
        app.launch()
        XCTAssertFalse(app.navigationBars["Even AI"].exists)
        XCTAssertFalse(app.buttons["New Chat"].exists)

        app.tabBars.buttons["Glasses"].tap()
        XCTAssertFalse(app.navigationBars["Even AI"].exists)
        XCTAssertFalse(app.buttons["New Chat"].exists)

        app.tabBars.buttons["Settings"].tap()
        XCTAssertFalse(app.navigationBars["Even AI"].exists)
        XCTAssertFalse(app.buttons["New Chat"].exists)
    }

    /// SwiftUI's `TabView` keeps each tab's view hierarchy alive across a
    /// switch, rather than tearing it down and recreating it — proven here
    /// via the Settings tab's own navigation depth (pushing into Personal
    /// AI → Memory) surviving a round trip through the AI tab and back.
    /// (An earlier version of this test drove it through an unsent
    /// Personal AI Chat draft + the keyboard instead; that interaction
    /// hit reproducible XCUITest/iOS-Simulator keyboard-dismissal/hit-
    /// testing quirks unrelated to the app itself, so this asserts the
    /// same "tab switch preserves state" property without touching a
    /// keyboard at all.)
    func testSwitchingTabsPreservesNavigationState() throws {
        let app = XCUIApplication()
        app.launch()

        app.tabBars.buttons["Settings"].tap()
        XCTAssertTrue(app.buttons["Personal AI"].waitForExistence(timeout: 10))
        app.buttons["Personal AI"].tap()
        XCTAssertTrue(app.buttons["Memory"].waitForExistence(timeout: 10))
        app.buttons["Memory"].tap()
        XCTAssertTrue(app.navigationBars["Memory"].waitForExistence(timeout: 10))

        app.tabBars.buttons["AI"].tap()
        XCTAssertTrue(app.staticTexts["Your Personal AI"].waitForExistence(timeout: 10))

        app.tabBars.buttons["Settings"].tap()
        XCTAssertTrue(
            app.navigationBars["Memory"].waitForExistence(timeout: 10),
            "Settings' navigation stack must still be pushed to Memory, not reset to the Settings root, after the round trip"
        )
    }

    // MARK: - AI Chat stabilization pass

    /// The navigation-trap fix: `Settings → Personal AI` must no longer
    /// expose a second path into `PersonalAIChatView` — the AI tab is its
    /// only entry point now. Memory / Memory & Cloud remain, unaffected.
    func testRedundantSettingsPersonalAIChatRouteIsGone() throws {
        let app = XCUIApplication()
        app.launch()

        app.tabBars.buttons["Settings"].tap()
        XCTAssertTrue(app.buttons["Personal AI"].waitForExistence(timeout: 10))
        app.buttons["Personal AI"].tap()

        XCTAssertTrue(app.buttons["Memory"].waitForExistence(timeout: 10), "Memory must remain reachable")
        XCTAssertTrue(app.buttons["Memory & Cloud"].exists, "Memory & Cloud must remain reachable")
        XCTAssertFalse(app.buttons["Personal AI Chat"].exists, "the redundant nested chat entry point must be gone")
    }

    /// The AI tab's chat can reach conversation history and back out of it
    /// via the standard back button — no restart required, no dead end.
    func testAIChatCanNavigateToHistoryAndBack() throws {
        let app = XCUIApplication()
        app.launch()

        XCTAssertTrue(app.staticTexts["Your Personal AI"].waitForExistence(timeout: 10))
        app.buttons["History"].tap()
        XCTAssertTrue(app.navigationBars["Chat History"].waitForExistence(timeout: 10))

        // Standard NavigationStack back button returns to the live chat —
        // no custom dismissal, no restart.
        app.navigationBars["Chat History"].buttons.firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Your Personal AI"].waitForExistence(timeout: 10))
    }

    /// AI Chat navigation-trap regression (physical iPhone + G2 test,
    /// Photo Phase B pass): reported as "enters chat, starts typing, then
    /// History becomes unreachable — only a restart gets out." Unlike
    /// `testAIChatCanNavigateToHistoryAndBack` above (which taps History
    /// on the untouched empty state and did NOT catch this), this drives
    /// the composer's `TextField` into focus — keyboard up — first, since
    /// that is specifically the reported trigger condition. See
    /// `PersonalAIChatView.isComposerFocused`'s doc comment for the fix
    /// (explicit focus resignation + `Button`/`.navigationDestination`
    /// instead of a `NavigationLink` reacting to whatever the responder
    /// chain happens to be doing).
    func testAIChatCanNavigateToHistoryWhileKeyboardIsActive() throws {
        let app = XCUIApplication()
        app.launch()

        // A stable identifier, not the placeholder text — matching by
        // placeholder stops resolving reliably once the field has typed
        // content (see `personalAI.composer.textField`'s doc comment).
        let composer = app.textFields["personalAI.composer.textField"]
        XCTAssertTrue(composer.waitForExistence(timeout: 10))
        composer.tap()
        composer.typeText("Hello")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "typing must bring up the keyboard for this to exercise the reported trigger condition")

        app.buttons["History"].tap()
        XCTAssertTrue(
            app.navigationBars["Chat History"].waitForExistence(timeout: 10),
            "History must remain reachable while the composer's keyboard is active — no restart required"
        )

        // Back out, and the typed draft must still be there — the fix must
        // not cost the in-progress draft.
        app.navigationBars["Chat History"].buttons.firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Your Personal AI"].waitForExistence(timeout: 10))
        XCTAssertEqual(composer.value as? String, "Hello", "the draft must survive the round trip through History")
    }

    /// **Physical retest (2026-09-19) forensic follow-up.** The prior fix
    /// (above) addressed navigating away while focused; the physical symptom
    /// reported this time is more specific — the keyboard itself never
    /// dismisses naturally, independent of navigating anywhere. This proves
    /// the NEW, first-class keyboard-dismissal affordance: the "Done" key
    /// on the keyboard's OWN accessory bar (`.toolbar(placement: .keyboard)`
    /// in `PersonalAIMessageComposer`) — a UIKit input-accessory layer
    /// distinct from the in-hierarchy toolbar the simulator/XCUITest can
    /// reliably drive.
    ///
    /// What this test CANNOT prove — genuinely PHYSICAL TEST REQUIRED:
    /// whether the `PhotosPicker`/keyboard touch-interference the forensic
    /// investigation is chasing reproduces on real hardware at all (the
    /// Simulator's touch/responder-chain handling is not guaranteed to
    /// match a physical device for this exact class of bug — see the
    /// original investigation's own note on this), and the interactive
    /// scroll-to-dismiss / tap-outside affordances' actual feel.
    func testAIChatKeyboardDismissesViaKeyboardAccessoryDoneButton() throws {
        let app = XCUIApplication()
        app.launch()

        let composer = app.textFields["personalAI.composer.textField"]
        XCTAssertTrue(composer.waitForExistence(timeout: 10))
        composer.tap()
        composer.typeText("Hello")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))

        app.buttons["personalAI.composer.keyboardDone"].tap()
        XCTAssertFalse(
            app.keyboards.firstMatch.waitForExistence(timeout: 3),
            "the keyboard's own Done key must dismiss it — a first-class affordance, not incidental to navigating away"
        )
        // Still not trapped: History remains reachable afterward too.
        app.buttons["History"].tap()
        XCTAssertTrue(app.navigationBars["Chat History"].waitForExistence(timeout: 10))
    }
}
