import SwiftUI
// `TranslationSession` predates Swift 6 strict-concurrency annotations —
// see `AppleLanguageTranslator.swift`'s import comment.
@preconcurrency import Translation

/// The three top-level destinations of the redesigned app — see the
/// product audit's "Proposed Final Navigation" section for the rationale
/// (three tabs, not four: Memory is reachable through Settings → Personal
/// AI for now, deliberately not promoted to its own tab, since it's meant
/// to read as part of the Personal AI intelligence layer, not a peer
/// destination to converse with).
private enum RootTab: Hashable {
    case ai, glasses, settings
}

struct RootView: View {
    // `AppState`/`\.chatService`/`\.glassesTransport` are no longer read
    // here — they existed only for the legacy `ChatListView`/`ChatView`
    // split-view wiring this file no longer references (each of
    // `GlassesTabRootView`/`GlassesView` reads `\.glassesTransport` for
    // itself where it's actually needed). Still injected at the
    // `WindowGroup` level in `EvenAIApp.swift` for whatever else in the
    // tree needs them (e.g. `ChatListView`/`ChatView` themselves, still
    // compiled, just unreachable from root navigation — see the product
    // audit's Legacy/Dead UI section).
    @Environment(AuthState.self) private var authState
    @Environment(PersonalAIService.self) private var personalAI
    @Environment(AIConversationEngine.self) private var liveTranslation
    @Environment(\.languageTranslator) private var languageTranslator
    @State private var translationConfiguration: TranslationSession.Configuration?
    // AI is the default/home tab — see the product audit: Personal AI
    // Chat, not the legacy Railway-backed chat, is what the app should
    // communicate as "this is my personal AI" on launch.
    @State private var selectedTab: RootTab = .ai

    var body: some View {
        TabView(selection: $selectedTab) {
            // Phase A (navigation shell) — wiring only. `PersonalAIChatView`
            // is the existing, fully-working, local-first, memory-integrated
            // chat (unmodified here); it previously had no NavigationStack
            // ancestor of its own (it relied on being pushed from
            // `PersonalAIView`'s), so one is provided here at the tab root.
            // The legacy `ChatListView`/`ChatView` (Railway-backed, see the
            // product audit's AI Chat Audit) are deliberately NOT referenced
            // anywhere in this file anymore — their source is untouched and
            // still compiles, just no longer reachable from root navigation.
            Tab("AI", systemImage: "brain.head.profile", value: RootTab.ai) {
                NavigationStack {
                    PersonalAIChatView()
                }
            }
            .accessibilityIdentifier("rootTab.ai")

            // `GlassesTabRootView` is a brand-new, trivial container — see
            // its own doc comment — that promotes the two existing,
            // untouched G2 screens (`AIConversationView`/`GlassesView`) out
            // of Settings' "Preview Features" section into their own tab.
            Tab("Glasses", systemImage: "eyeglasses", value: RootTab.glasses) {
                GlassesTabRootView()
            }
            .accessibilityIdentifier("rootTab.glasses")

            // `SettingsView` is completely unmodified — it already hosts its
            // own `NavigationStack`. Its toolbar "Done" button (`dismiss()`)
            // is a no-op now that Settings is a tab rather than a `.sheet`;
            // left as-is deliberately (Settings' own redesign, including
            // that button, is later work — see the product audit's Phase E).
            Tab("Settings", systemImage: "gearshape", value: RootTab.settings) {
                SettingsView()
            }
            .accessibilityIdentifier("rootTab.settings")
        }
        // Fire-and-forget: the rest of the UI never blocks on this. Chat
        // already works whether or not a session has been restored yet
        // (anonymous-by-default), and each screen has its own
        // network-failure handling if a chat call ends up unauthorized —
        // there's nothing auth-specific to show here (no login gate, no
        // loading screen), just the bootstrapping call itself.
        .task {
            await authState.restoreSession()
        }
        // Personal AI resolves its own canonical owner identity (V1: this
        // device's Keychain-stable id — see `PersonalAIIdentityProvider`), so
        // backup/recovery works with no account and no backend. The legacy
        // EvenAI account session is deliberately NOT wired in as the account
        // identity: it is decommissioned and must never key disaster recovery.
        // When a durable, verified account identity exists, pass it as the
        // argument here.
        .task(id: authState.currentUser?.id) {
            await personalAI.updateOwner(nil)
        }
        // `AIConversationEngine` is app-level and must outlive any one
        // screen, but the `Translation` framework only vends a usable
        // `TranslationSession` through this exact SwiftUI modifier — this
        // is the highest, always-present place in the hierarchy to host
        // it. `languageTranslator.runSession(_:)` just drains translation
        // requests as they arrive; it doesn't care which view attached it.
        //
        // `translationConfiguration` is now kept in sync with
        // `liveTranslation.resolvedSourceLanguageCode` (see
        // `syncTranslationConfiguration()`) rather than being created
        // once, statically, with `source: nil` (auto-detect) forever —
        // that static configuration was the actual root cause of "select
        // EN/DE/PL but the app keeps asking to select a language again":
        // Apple's `Translation` framework has no per-call source-language
        // override (confirmed against the framework's own interface —
        // see `resolvedSourceLanguageCode`'s doc comment); the ONLY way
        // to make it stop running its own internal auto-detection is to
        // give the session itself a concrete `Configuration.source`.
        // Changing this value's identity is what causes SwiftUI to tear
        // down the old session and stand up a new one via this exact
        // modifier — `Configuration` is `Equatable`, so a change that
        // doesn't actually alter the resolved language never triggers a
        // pointless session rebuild.
        .translationTask(translationConfiguration) { session in
            await languageTranslator.runSession(session)
        }
        .onAppear {
            syncTranslationConfiguration()
        }
        .onChange(of: liveTranslation.resolvedSourceLanguageCode) {
            syncTranslationConfiguration()
        }
    }

    /// The one place `translationConfiguration` is ever written — keeps
    /// the real `TranslationSession`'s `source` equal to whatever
    /// `AIConversationEngine` currently considers authoritative
    /// (explicit selection, or the current Auto lock; `nil` only while
    /// Auto hasn't locked onto anything yet this session). See
    /// `AIConversationEngine.resolvedSourceLanguageCode`'s doc comment
    /// for the full root-cause explanation this fixes.
    private func syncTranslationConfiguration() {
        let sourceCode = liveTranslation.resolvedSourceLanguageCode
        let source = sourceCode.map { Locale.Language(identifier: $0) }
        // "Explicit mode must never run detection" is enforced at the
        // actual Translation-API level by construction here: whenever
        // `sourceLanguageMode` is explicit, `resolvedSourceLanguageCode`
        // always returns that fixed code (never `nil`), so `source` can
        // never be `nil` in that case — this assertion exists purely as
        // insurance against a future regression re-introducing the
        // "impossible state" the product explicitly called out, not
        // because normal control flow can reach it today.
        assert(
            liveTranslation.sourceLanguageMode.explicitLanguageCode == nil || source != nil,
            "explicit source-language mode must never configure the TranslationSession with a nil (auto-detect) source"
        )
        let newConfiguration = TranslationSession.Configuration(source: source, target: Locale.Language(identifier: "uk"))
        guard translationConfiguration != newConfiguration else { return }
        DiagnosticTrace.log(
            "TRANSLATION_SESSION_RECONFIGURED",
            "source=\(sourceCode ?? "nil(auto)") mode=\(liveTranslation.sourceLanguageMode.rawValue)"
        )
        translationConfiguration = newConfiguration
    }
}

#Preview {
    RootView()
        .environment(AppState())
        .environment(AuthState())
        .environment(
            AIConversationEngine(
                glassesTransport: MockGlassesTransport(),
                transcriber: GlassesSpeechTranscriber(),
                translator: AppleLanguageTranslator()
            )
        )
        .environment(AgentContextStore())
        .environment(GlassesChatProvider(localStore: LocalGlassesChatStore(modelContainer: PersistenceController.preview)))
}
