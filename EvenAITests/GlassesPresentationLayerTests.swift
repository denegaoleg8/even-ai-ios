import Foundation
import Testing
@testable import EvenAI

/// Pure tests for `GlassesPresentationLayer` — no SwiftUI, no
/// `MentraGlassesTransport`, no hardware.
///
/// Covers the glanceable Conversation-mode reply layout: with replies
/// present, one PRIMARY page shows up to 2 short source-language
/// suggestions under the translation header (both readable without a
/// swipe), followed by one MEANINGS page pairing each with its Ukrainian
/// gloss. The translation is on every page, so a reply update never
/// removes it. A very long translation falls back to the legacy
/// one-bilingual-reply-per-page layout — still never truncating.
@Suite("GlassesPresentationLayer")
struct GlassesPresentationLayerTests {
    private func reply(_ original: String, _ ukrainian: String, ordering: Int) -> SuggestedReply {
        SuggestedReply(originalLanguageText: original, ukrainianText: ukrainian, ordering: ordering)
    }

    private func turn(
        originalText: String = "original phrase",
        translation: String?,
        replies: [SuggestedReply] = [],
        detectedLanguage: String? = "en-US"
    ) -> ConversationTurn {
        ConversationTurn(
            originalText: originalText,
            detectedLanguage: detectedLanguage,
            ukrainianTranslation: translation,
            suggestedReplies: replies,
            source: .liveConversation
        )
    }

    @Test("a foreign turn with no replies yet produces a single page: the original phrase and its Ukrainian translation")
    func headerOnly() {
        let pages = GlassesPresentationLayer.pages(for: turn(originalText: "Hallo", translation: "Привіт"))
        #expect(pages == ["Hallo\n\nUA: Привіт"])
    }

    @Test("one reply: a single page, header plus that reply, no 'Reply 1:' label")
    func headerPlusOneReply() {
        let pages = GlassesPresentationLayer.pages(for: turn(
            originalText: "Hallo",
            translation: "Привіт",
            replies: [reply("Hi", "Привіт", ordering: 0)]
        ))
        #expect(pages == ["Hallo\n\nUA: Привіт\n\nHi\nUA: Привіт"])
    }

    @Test("two short replies: ONE primary page shows both as numbered source lines under the header — no swipe needed to read either")
    func twoRepliesShareThePrimaryPage() {
        let pages = GlassesPresentationLayer.pages(for: turn(
            originalText: "Wie geht es dir?",
            translation: "Як справи?",
            replies: [
                reply("Ganz gut.", "Досить добре.", ordering: 0),
                reply("Alles bestens.", "Все чудово.", ordering: 1),
            ]
        ))
        // primary + one meanings page
        #expect(pages.count == 2)
        let primary = pages[0]
        #expect(primary.contains("Wie geht es dir?"))
        #expect(primary.contains("UA: Як справи?"))
        #expect(primary.contains("1. Ganz gut."))
        #expect(primary.contains("2. Alles bestens."))
        #expect(primary.count <= GlassesTextPaginator.defaultMaxCharactersPerPage) // fits one page — no scroll
        // the Ukrainian glosses are on the swipe-away meanings page
        #expect(pages[1].contains("1. Ganz gut.\nUA: Досить добре."))
        #expect(pages[1].contains("2. Alles bestens.\nUA: Все чудово."))
    }

    @Test("a third reply is dropped — Conversation shows at most 2 primary suggestions")
    func maxTwoPrimaryReplies() {
        let pages = GlassesPresentationLayer.pages(for: turn(
            translation: "Переклад",
            replies: [
                reply("A", "А", ordering: 0),
                reply("B", "Б", ordering: 1),
                reply("C", "В", ordering: 2),
            ]
        ))
        #expect(pages[0].contains("1. A"))
        #expect(pages[0].contains("2. B"))
        #expect(!pages.contains { $0.contains("C") })
    }

    @Test("replies are numbered by ordering on the primary page, independent of array position")
    func preservesOrdering() {
        let pages = GlassesPresentationLayer.pages(for: turn(
            translation: "Переклад",
            replies: [
                reply("Second", "Другий", ordering: 1),
                reply("First", "Перший", ordering: 0),
            ]
        ))
        #expect(pages[0].contains("1. First"))
        #expect(pages[0].contains("2. Second"))
    }

    @Test("a reply with empty original text is dropped before the cap, so a real reply still takes its slot")
    func omitsEmptyReplyText() {
        let pages = GlassesPresentationLayer.pages(for: turn(
            translation: "Переклад",
            replies: [
                reply("First", "Перший", ordering: 0),
                reply("   ", "Порожній", ordering: 1),
                reply("Third", "Третій", ordering: 2),
            ]
        ))
        #expect(pages[0].contains("1. First"))
        #expect(pages[0].contains("2. Third"))
        #expect(!pages.contains { $0.contains("Порожній") })
    }

    @Test("an empty or whitespace-only translation produces no pages at all, even with replies present")
    func omitsEmptyTranslation() {
        let emptyPages = GlassesPresentationLayer.pages(for: turn(
            translation: "",
            replies: [reply("Hi", "Привіт", ordering: 0)]
        ))
        let whitespacePages = GlassesPresentationLayer.pages(for: turn(
            translation: "   \n  ",
            replies: [reply("Hi", "Привіт", ordering: 0)]
        ))
        #expect(emptyPages.isEmpty)
        #expect(whitespacePages.isEmpty)
    }

    @Test("a Ukrainian/no-translation turn produces no pages")
    func ukrainianOrNoTranslationProducesNoPages() {
        let noTranslation = GlassesPresentationLayer.pages(for: turn(translation: nil))
        let ukrainianTurn = ConversationTurn.liveConversationTurn(
            originalText: "Привіт!",
            detectedLanguage: "uk-UA",
            ukrainianTranslation: "Привіт!" // liveConversationTurn nulls this out itself
        )
        #expect(noTranslation.isEmpty)
        #expect(GlassesPresentationLayer.pages(for: ukrainianTurn).isEmpty)
    }

    @Test("a long header-only translation (no replies yet) is paginated exactly as GlassesTextPaginator would on its own")
    func longTranslationUsesExistingPaginationRules() {
        let translation = "Це дуже довгий переклад, який точно не поміститься на одній сторінці дисплея окулярів G2 без розбиття на кілька частин для читання."
        let originalText = "phrase"
        let maxCharactersPerPage = 20

        let pages = GlassesPresentationLayer.pages(for: turn(originalText: originalText, translation: translation), maxCharactersPerPage: maxCharactersPerPage)
        let expected = GlassesTextPaginator.pages(for: "\(originalText)\n\nUA: \(translation)", maxCharactersPerPage: maxCharactersPerPage)

        #expect(pages == expected)
        #expect(pages.count > 1)
    }

    @Test("when even a compact header + two short replies cannot fit (very long translation), it falls back to the legacy per-reply layout — no character dropped")
    func longTranslationFallsBackToLegacyReplyLayout() {
        let longTranslation = "Це надзвичайно довгий переклад фрази, який сам по собі майже повністю заповнює всю доступну сторінку дисплея окулярів G2 ще до того, як додати будь-які відповіді."
        let pages = GlassesPresentationLayer.pages(for: turn(
            originalText: "Q",
            translation: longTranslation,
            replies: [
                reply("Ja.", "Так.", ordering: 0),
                reply("Nein.", "Ні.", ordering: 1),
            ]
        ))
        // legacy path: one bilingual page per reply (paginated if needed)
        #expect(pages.count >= 2)
        #expect(pages.joined().contains("Ja."))
        #expect(pages.joined().contains("Nein."))
        #expect(pages.joined().contains("Так."))
        #expect(!pages.contains { $0.contains("…") })
    }

    @Test("an over-budget reply that slips past validation degrades to GlassesTextPaginator's split, never truncation")
    func overlongReplyDegradesGracefully() {
        let longReply = "This is a much longer reply than usual, long enough that even alongside the header it cannot fit on a single G2 page no matter how the budget is sliced."
        let pages = GlassesPresentationLayer.pages(
            for: turn(originalText: "Q", translation: "П", replies: [reply(longReply, "УА", ordering: 0)]),
            maxCharactersPerPage: 40
        )
        #expect(pages.count > 1)
        #expect(pages.joined().contains("reply"))
        #expect(pages.joined().contains("sliced"))
        #expect(!pages.contains { $0.contains("…") })
    }

    @Test("output is deterministic across repeated calls with the same input")
    func deterministicOutput() {
        let sourceTurn = turn(
            translation: "Переклад",
            replies: [
                reply("A", "А", ordering: 0),
                reply("B", "Б", ordering: 1),
            ]
        )
        let first = GlassesPresentationLayer.pages(for: sourceTurn)
        let second = GlassesPresentationLayer.pages(for: sourceTurn)
        #expect(first == second)
    }

    @Test("replies from two different turns never mix in either turn's pages")
    func neverMixesRepliesAcrossTurns() {
        let turnA = turn(originalText: "A?", translation: "Переклад А", replies: [reply("A-reply", "А-відповідь", ordering: 0)])
        let turnB = turn(originalText: "B?", translation: "Переклад Б", replies: [reply("B-reply", "Б-відповідь", ordering: 0)])

        let pagesA = GlassesPresentationLayer.pages(for: turnA)
        let pagesB = GlassesPresentationLayer.pages(for: turnB)

        #expect(pagesA.contains { $0.contains("A-reply") })
        #expect(!pagesA.contains { $0.contains("B-reply") })
        #expect(pagesB.contains { $0.contains("B-reply") })
        #expect(!pagesB.contains { $0.contains("A-reply") })
    }

    @Test("the translation is on every page of a with-replies turn — a swipe never loses it")
    func translationIsOnEveryPage() {
        let pages = GlassesPresentationLayer.pages(for: turn(
            originalText: "How are you?",
            translation: "Як ти?",
            replies: [
                reply("Doing well.", "Все добре.", ordering: 0),
                reply("Pretty good.", "Досить добре.", ordering: 1),
            ]
        ))
        #expect(pages.count == 2)
        #expect(pages[0].contains("How are you?"))        // primary keeps the full header
        for page in pages {
            #expect(page.contains("Як ти?") || page.contains("Все добре.") || page.contains("Досить добре."))
        }
        #expect(pages[0].contains("UA: Як ти?"))
    }

    // MARK: - Direct Personal AI answers (Ask Personal AI / profile direct answers)

    private func directAnswer(_ original: String, _ ukrainian: String) -> SuggestedReply {
        SuggestedReply(originalLanguageText: original, ukrainianText: ukrainian, ordering: 0, isDirectAnswer: true)
    }

    @Test("a direct answer on a turn WITHOUT a translation (an Ask Personal AI turn) is still shown, as its own Personal AI block")
    func directAnswerWithoutTranslationIsShown() {
        let askTurn = turn(originalText: "What is my hobby?", translation: nil,
                           replies: [directAnswer("From what you've told me: swimming", "Плавання")], detectedLanguage: "askPersonalAI")
        let expected = ["Personal AI:\nFrom what you've told me: swimming\nUA: Плавання"]
        #expect(GlassesPresentationLayer.pages(for: askTurn) == expected)
        #expect(GlassesPresentationLayer.conversationPages(for: askTurn, previousTurn: nil) == expected)
        #expect(GlassesPresentationLayer.meetingPages(for: askTurn) == expected)
    }

    @Test("a direct answer on a TRANSLATED turn keeps the conversation header and labels the answer inside the reply block")
    func directAnswerWithTranslationKeepsHeader() {
        let translated = turn(originalText: "What's my name?", translation: "Як мене звати?",
                              replies: [directAnswer("Your name is Zoe.", "Тебе звати Zoe.")])
        let pages = GlassesPresentationLayer.pages(for: translated)
        #expect(pages == ["What's my name?\n\nUA: Як мене звати?\n\nPersonal AI:\nYour name is Zoe.\nUA: Тебе звати Zoe."])

        let meeting = GlassesPresentationLayer.meetingPages(for: translated).joined(separator: "\n---\n")
        #expect(meeting.contains("What's my name?"))
        #expect(meeting.contains("UA: Як мене звати?"))
        #expect(meeting.contains("Personal AI:\nYour name is Zoe."))
    }

    @Test("unchanged: a turn without a translation and without a direct answer still produces no page")
    func noTranslationNoDirectAnswerStillEmpty() {
        let untranslated = turn(originalText: "Hello", translation: nil, replies: [reply("Hi!", "Привіт!", ordering: 0)])
        #expect(GlassesPresentationLayer.pages(for: untranslated).isEmpty)
        #expect(GlassesPresentationLayer.meetingPages(for: untranslated).isEmpty)
    }

    @Test("unchanged: ordinary (non-direct) suggested replies carry no Personal AI label")
    func ordinaryRepliesHaveNoPersonalAILabel() {
        let ordinary = turn(originalText: "How are you?", translation: "Як ти?", replies: [reply("Fine, thanks.", "Добре, дякую.", ordering: 0)])
        #expect(!GlassesPresentationLayer.pages(for: ordinary).joined().contains("Personal AI:"))
        #expect(!GlassesPresentationLayer.meetingPages(for: ordinary).joined().contains("Personal AI:"))
    }
}
