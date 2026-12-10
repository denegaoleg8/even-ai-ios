import SwiftUI

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.glassesTransport) private var glassesTransport
    @State private var viewModel = SettingsViewModel()

    var body: some View {
        @Bindable var viewModel = viewModel

        NavigationStack {
            List {
                accountSection

                Section {
                    Picker("Appearance", selection: $viewModel.appearance) {
                        ForEach(AppearanceMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                } header: {
                    SectionHeader(title: "Appearance")
                }

                Section {
                    NavigationLink {
                        PersonalAIView()
                    } label: {
                        Label("Personal AI", systemImage: "brain.head.profile")
                    }
                } header: {
                    SectionHeader(title: "Personal AI")
                }

                Section {
                    NavigationLink {
                        AIConversationView()
                    } label: {
                        Label("AI Conversation", systemImage: "waveform")
                    }
                    NavigationLink {
                        VisionPlaceholderView()
                    } label: {
                        Label("Vision", systemImage: "eye")
                    }
                    NavigationLink {
                        GlassesView(transport: glassesTransport)
                    } label: {
                        Label("Glasses", systemImage: "eyeglasses")
                    }
                } header: {
                    SectionHeader(title: "Preview Features")
                }

                Section {
                    LabeledContent("Version", value: viewModel.appVersion)
                } header: {
                    SectionHeader(title: "About")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("settings.doneButton")
                }
            }
        }
    }

    /// **Legacy-account cleanup.** EvenAI's original account system
    /// (`AuthWelcomeView` / `LoginView` / `SignUpView` / `MergeAccountView` /
    /// `DeleteAccountView`, all backed by `AuthState` → `NetworkAuthService`
    /// → `AuthenticatedAPIClient`) targeted a backend (Railway) that is now
    /// permanently decommissioned — every sign-in/create-account/session-
    /// recovery attempt against it fails, and did so unconditionally before
    /// this change (never a transient outage). This section used to invite
    /// the user into that dead flow ("Sign In or Create Account", "Retry
    /// Session") and, once "signed in" was reachable, offered "Sign Out" /
    /// "Delete Account" / merge — none of which can ever be reached anymore
    /// in practice, and all of which implied an account is required when it
    /// is not.
    ///
    /// Nothing here is deleted: `AuthState`, `AuthServicing`,
    /// `NetworkAuthService`, `AuthenticatedAPIClient`, and every one of the
    /// account screens above still compile and still work exactly as before
    /// (proven by their own still-passing test suites) — they are simply no
    /// longer reachable from normal navigation, so the broken flow is never
    /// presented. This keeps the seam intact and additive for a future
    /// identity mechanism (Sign in with Apple, once a paid Apple Developer
    /// Program membership exists) without requiring any of this UI code back.
    ///
    /// No feature in the app depends on this section, or on `AuthState`,
    /// to function: Personal AI Chat/memory, Recovery Code v2, local backup/
    /// recovery, G2, and Live Translation's default (on-device) path all
    /// already work with no account — see `PersonalAIIdentityProvider` for
    /// Personal AI's own device-stable identity, which replaced any account
    /// dependency there.
    @ViewBuilder
    private var accountSection: some View {
        Section {
            Text("Account features are not required for this version.")
                .foregroundStyle(AppColor.textSecondary)
                .accessibilityIdentifier("settings.accountNotRequired")
        } header: {
            SectionHeader(title: "Account")
        }
    }
}

#Preview {
    SettingsView()
        .environment(AppState())
}
