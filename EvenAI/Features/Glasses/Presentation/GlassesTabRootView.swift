import SwiftUI

/// **Phase A (navigation shell) — wiring only, no new behavior.**
///
/// The Glasses tab's root. There are two existing, independent G2 screens
/// today — `AIConversationView` (the actual live transcribe → translate →
/// suggest → display control surface: profile/language/audio pickers,
/// Start/Stop) and `GlassesView` (BLE connect/disconnect status, plus two
/// still-un-gated dev-test buttons). Neither one subsumes the other:
/// `AIConversationEngine.start()` reads `lastKnownGlassesConnectionState`
/// but never calls `glassesTransport.connect()` itself — that BLE handshake
/// only ever happens via `GlassesView`'s own "Connect" button — so dropping
/// either screen from navigation would be a real behavior regression, not
/// pure wiring. This view exists ONLY to promote both, unmodified, out of
/// `SettingsView`'s "Preview Features" section and into their own tab —
/// exactly the same two destinations, same labels, same icons, same
/// `AIConversationView()` / `GlassesView(transport:)` construction
/// `SettingsView` already uses, just no longer nested three taps deep.
///
/// This is intentionally still a small two-item menu, not a merged/
/// redesigned single screen — that consolidation is future work (see the
/// product audit's Phase C), deliberately deferred so Phase A touches
/// nothing about how either screen behaves.
struct GlassesTabRootView: View {
    @Environment(\.glassesTransport) private var glassesTransport

    var body: some View {
        NavigationStack {
            List {
                NavigationLink {
                    AIConversationView()
                } label: {
                    Label("AI Conversation", systemImage: "waveform")
                }
                .accessibilityIdentifier("glassesTab.aiConversation")

                NavigationLink {
                    GlassesView(transport: glassesTransport)
                } label: {
                    Label("Glasses", systemImage: "eyeglasses")
                }
                .accessibilityIdentifier("glassesTab.glasses")
            }
            .navigationTitle("Glasses")
        }
    }
}

#Preview {
    GlassesTabRootView()
        .environment(\.glassesTransport, MockGlassesTransport())
}
