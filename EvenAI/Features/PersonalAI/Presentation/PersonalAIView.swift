import SwiftUI

/// Settings → Personal AI. The landing screen for Memory / Memory & Cloud,
/// plus the global memory switch.
///
/// **No link into Personal AI Chat here.** That used to exist (Phase 1) but
/// created a second, simultaneously-reachable path to the exact same
/// `PersonalAIChatView` the AI tab now hosts as its root (see
/// `RootView.swift`) — both bound to the same shared `PersonalAIService`
/// singleton, both firing `.task { await personalAI.open() }` on appear.
/// Physical testing after the AI tab shipped showed this nested duplicate
/// could leave a user stuck mid-conversation with no way back short of
/// restarting the app. Personal AI Chat now has exactly one entry point —
/// the AI tab — so that trap cannot exist. Memory and Memory & Cloud remain
/// here unchanged; they were never duplicated.
struct PersonalAIView: View {
    @Environment(PersonalAIService.self) private var personalAI

    var body: some View {
        List {
            Section {
                NavigationLink {
                    MemoryCenterView()
                } label: {
                    Label("Memory", systemImage: "tray.full")
                }
                NavigationLink {
                    PersonalAIDataBackupView()
                } label: {
                    Label("Memory & Cloud", systemImage: "externaldrive.badge.icloud")
                }
            } footer: {
                Text("Your Personal AI remembers useful things you tell it and connects new questions to relevant past context. Everything it remembers is visible and editable in Memory.")
            }

            Section {
                Toggle("Remember things from conversations", isOn: Binding(
                    get: { personalAI.memoryEnabled },
                    set: { newValue in Task { await personalAI.setMemoryEnabled(newValue) } }
                ))
            } footer: {
                Text("When off, the Personal AI answers only from the current conversation and stores nothing new. Existing memories are kept but not used.")
            }
        }
        .navigationTitle("Personal AI")
        .navigationBarTitleDisplayMode(.inline)
        .task { await personalAI.open() }
    }
}
