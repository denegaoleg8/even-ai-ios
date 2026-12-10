import Testing
import Foundation
@testable import EvenAI

@MainActor
@Suite("SettingsViewModel")
struct SettingsViewModelTests {
    private struct FakeDeviceIdentityStore: DeviceIdentityStoring {
        let id: UUID
        func currentDeviceID() -> UUID { id }
    }

    @Test("deviceID reflects the injected device identity store, not a fabricated value")
    func deviceIDReflectsStore() {
        let expectedID = UUID()
        let viewModel = SettingsViewModel(deviceIdentityStore: FakeDeviceIdentityStore(id: expectedID))

        #expect(viewModel.deviceID == expectedID.uuidString)
    }

    @Test("subscriptionTier is the one real tier that exists today")
    func subscriptionTierIsFree() {
        let viewModel = SettingsViewModel()
        #expect(viewModel.subscriptionTier == "Free")
    }

    @Test("appearance defaults to system")
    func appearanceDefaultsToSystem() {
        let viewModel = SettingsViewModel()
        #expect(viewModel.appearance == .system)
    }
}

/// **Auth cleanup (Option A).** EvenAI's legacy account system targeted a
/// permanently decommissioned backend (Railway): every Create Account / Sign
/// In / session-recovery attempt against it fails unconditionally, and did so
/// before this change too — never a transient outage. `SettingsView` no
/// longer invites the user into that dead flow. These are source-scanning
/// regression tests (same convention as `BackupProviderIndependenceTests`)
/// pinning that property directly against the file, since `SettingsView`
/// itself isn't unit-testable — see `EvenAIUITests
/// .testSettingsAccountSectionIsNeutralNotAuthPrompting` /
/// `.testPersonalAIReachableWithNoAccount` for the on-device behavioral proof.
@Suite("Auth cleanup: legacy account UI removed from Settings")
struct SettingsAuthCleanupTests {

    private func settingsViewSource() -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
        let path = root.appendingPathComponent("EvenAI/Features/Settings/Presentation/SettingsView.swift")
        return (try? String(contentsOf: path, encoding: .utf8)) ?? ""
    }

    /// Only non-comment source lines are scanned — this file's own
    /// documentation deliberately *names* the removed controls in prose
    /// (`/// ... "Sign Out" / "Delete Account" ...`) to explain what changed
    /// and why; that is not a code reference and must not trip the check.
    private func codeLines(_ src: String) -> [String] {
        src.split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
    }

    @Test("SettingsView no longer presents Create Account / Sign In / Retry Session / Sign Out / Delete Account / Merge controls")
    func noLegacyAuthControlsInSettings() {
        let src = settingsViewSource()
        #expect(!src.isEmpty, "could not read SettingsView.swift — test path is stale")
        let code = codeLines(src).joined(separator: "\n")
        // Precise, code-level tokens (accessibility identifiers, state
        // variable names, view-construction calls) — never a bare English
        // phrase that could also appear in an explanatory comment.
        let removedControls = [
            "settings.signInButton", "settings.signOutButton", "settings.deleteAccountButton",
            "settings.mergeButton", "settings.retrySessionButton", "settings.accountLoading",
            "settings.accountSignedIn",
            "AuthWelcomeView(", "MergeAccountView(", "DeleteAccountView(",
            "isAuthSheetPresented", "isSignOutConfirmationPresented",
            "isMergeSheetPresented", "isDeleteAccountPresented",
        ]
        for token in removedControls {
            #expect(!code.contains(token), "SettingsView still presents a legacy auth control: \(token)")
        }
    }

    @Test("SettingsView no longer reads AuthState at all — the neutral account section needs none of it")
    func settingsNoLongerReadsAuthState() {
        let code = codeLines(settingsViewSource()).joined(separator: "\n")
        #expect(!code.contains("@Environment(AuthState"))
        #expect(!code.contains("authState."))
    }

    @Test("the account section shows the neutral, non-account-inviting state")
    func accountSectionIsNeutral() {
        let src = settingsViewSource()
        #expect(src.contains("Account features are not required for this version"))
        #expect(src.contains("settings.accountNotRequired"))
    }

    @Test("the legacy auth screens are NOT deleted — they stay compiled and dormant for a future identity mechanism")
    func legacyAuthScreensStillCompileButAreUnreferenced() {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
        let authDir = root.appendingPathComponent("EvenAI/Features/Auth/Presentation")
        for file in ["AuthWelcomeView.swift", "LoginView.swift", "SignUpView.swift", "MergeAccountView.swift", "DeleteAccountView.swift", "ForgotPasswordView.swift"] {
            #expect(FileManager.default.fileExists(atPath: authDir.appendingPathComponent(file).path), "\(file) was deleted — it should stay dormant, not removed")
        }
        // Compile-time proof these types still exist and still conform —
        // if any were deleted or broken this file would fail to build.
        let _: AuthServicing.Type = NetworkAuthService.self
        let _: AuthServicing.Type = MockAuthService.self
    }
}
