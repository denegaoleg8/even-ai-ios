import SwiftUI

/// AI tab → conversation history. Lists every past Personal AI Chat
/// conversation (newest activity first), each with a deterministic local
/// title/preview (no model call — see `PersonalAIConversationHistoryBuilder`).
/// Tapping a row makes that conversation current and returns to the live
/// chat, continuing it. Pushed from `PersonalAIChatView`'s toolbar, so the
/// standard back button is the "obvious way back" — no custom dismissal.
///
/// Deliberately minimal: this is the conceptual behavior of ChatGPT's
/// conversation history (create, retain, list, reopen, continue, return),
/// not a visual clone. Polish is later work.
struct PersonalAIConversationHistoryView: View {
    @Environment(PersonalAIService.self) private var personalAI
    @Environment(\.dismiss) private var dismiss
    @State private var summaries: [PersonalAIConversationSummary] = []
    @State private var hasLoaded = false

    var body: some View {
        List {
            if hasLoaded, summaries.isEmpty {
                EmptyStateView(
                    systemImage: "clock",
                    title: "No Conversations Yet",
                    subtitle: "Start chatting and your conversations will appear here."
                )
            }
            ForEach(summaries) { summary in
                Button {
                    Task {
                        await personalAI.openConversation(summary.id)
                        dismiss()
                    }
                } label: {
                    row(for: summary)
                }
                .accessibilityIdentifier("personalAI.history.row")
            }
            .onDelete(perform: delete)
        }
        .navigationTitle("Chat History")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task {
                        await personalAI.startNewConversation()
                        dismiss()
                    }
                } label: {
                    Label("New Chat", systemImage: "square.and.pencil")
                }
                .accessibilityIdentifier("personalAI.history.newChat")
            }
        }
        .task { await reload() }
    }

    private func row(for summary: PersonalAIConversationSummary) -> some View {
        VStack(alignment: .leading, spacing: AppMetrics.Spacing.xs) {
            Text(summary.title)
                .font(AppTypography.chatTitle)
                .foregroundStyle(AppColor.textPrimary)
                .lineLimit(1)
            HStack(spacing: AppMetrics.Spacing.xs) {
                Text(Self.relativeDay(summary.lastActivityAt))
                if summary.doNotRemember {
                    Text("· Not remembered")
                }
            }
            .font(.caption)
            .foregroundStyle(AppColor.textSecondary)
        }
    }

    private func delete(at offsets: IndexSet) {
        let toDelete = offsets.map { summaries[$0].id }
        summaries.remove(atOffsets: offsets)
        Task {
            for id in toDelete { await personalAI.deleteConversation(id) }
        }
    }

    private func reload() async {
        summaries = await personalAI.conversationHistory()
        hasLoaded = true
    }

    private static func relativeDay(_ date: Date) -> String {
        let days = Int(Date().timeIntervalSince(date) / 86_400)
        switch days {
        case ..<1: return "Today"
        case 1: return "Yesterday"
        case 2..<7: return "\(days) days ago"
        default:
            let formatter = DateFormatter()
            formatter.dateStyle = .medium
            return formatter.string(from: date)
        }
    }
}

#Preview {
    NavigationStack {
        PersonalAIConversationHistoryView()
    }
}
