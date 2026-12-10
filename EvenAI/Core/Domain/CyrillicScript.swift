import Foundation

/// Cheap, deterministic script-level check — the SAME technique
/// `HeuristicPersonalAIModelProvider.detectedResponseLanguage` already uses
/// to answer a Personal AI Chat question in the right language. Deliberately
/// NOT a second, independent detection architecture: this is that exact
/// one-line idiom, factored out so `AIConversationEngine`'s Auto-mode
/// language resolution can reuse it too, rather than inventing anything
/// new. (`HeuristicPersonalAIModelProvider`'s own inline check is left as
/// it is — untouched, still physically verified — this is additive.)
///
/// Cyrillic script alone is an unambiguous, near-zero-cost signal that text
/// is NOT English/German/Polish — this app's three primary Auto source
/// languages, none of which use Cyrillic script at all. It does not
/// distinguish WHICH Cyrillic-script language (Ukrainian vs. Russian vs.
/// others); this app only ever surfaces Ukrainian, so "Cyrillic" and
/// "Ukrainian" are treated as equivalent here, exactly as
/// `detectedResponseLanguage` already does for Personal AI Chat.
enum CyrillicScript {
    static func isPresent(in text: String) -> Bool {
        text.unicodeScalars.contains { (0x0400...0x04FF).contains($0.value) }
    }
}
