import Foundation
import Observation
import os

/// Ambient G2-microphone translation — app-level, not owned by any screen.
/// G2's own mic stays enabled continuously once started; finalized foreign-
/// language phrases are translated to Ukrainian and shown directly on G2
/// via `GlassesTransport.displayPages(_:)` (Milestone 6) — the translation
/// alone at first, then automatically updated with
/// `GlassesPresentationLayer`-formatted suggested replies once generation
/// completes (see `processTurn(_:text:languageCode:turnStartTime:)`).
/// Nothing here ever touches `ChatMessageSending`/`ChatServicing` for the
/// phone's own Chat feature — recognized/translated phrases are only ever
/// exposed as read-only observable state (`lastRecognizedPhrase`/
/// `lastTranslation`) for `ChatView` to display; the separate "Glasses
/// Chat" persistence path is its own, explicit `chatService`/
/// `glassesChatProvider` wiring below.
///
/// Constructed once in `EvenAIApp` and injected via `.environment(_:)`,
/// mirroring `AppState`/`AuthState` — survives navigation between Voice,
/// Chat, Settings, etc. by construction, since it isn't owned by any of
/// those views. `RootView` hosts the one `.translationTask` this needs
/// (SwiftUI only vends a `TranslationSession` through that modifier, and it
/// has to be attached to something that outlives any single screen).
///
/// Stops itself — never silently keeps the mic hot — on an explicit
/// `stop()` call, G2 disconnecting (`observeConnection()`), or a Personal AI
/// session's one question being answered (or never asked). Deliberately does *not* react to navigation or
/// `scenePhase` — an earlier foreground-only milestone stopped Live
/// Translation whenever the app left `.active`, which also meant it
/// stopped the instant the Voice screen was merely navigated away from or
/// the screen locked; that was removed once the product requirement
/// became "survives navigation and stays active while locked, provided
/// iOS permits it" (see `UIBackgroundModes: audio` in `project.yml`, added
/// alongside this removal so a genuinely active `AVAudioSession` —
/// `GlassesSpeechTranscriber` already holds one while transcribing — has
/// something to extend background execution from). A future interruption
/// (e.g. iOS forcibly deactivating the audio session for a phone call)
/// still surfaces through the existing `consume(_:)` error path, which
/// already calls `stop()` — no separate handling needed for that case.
/// Constructing this eagerly at app launch is inert in the
/// same sense `AppContainer.live`'s `glassesTransport` already
/// is: subscribing to `connectionStateUpdates()` does not, by itself,
/// force `MentraGlassesTransport`'s lazy SDK construction or prompt for
/// Bluetooth access — only an explicit `start()` (via `setMicrophoneEnabled`)
/// does that.
///
/// ## Per-turn concurrency (the fix for "Live Translation hangs on one
/// phrase and never continues")
///
/// Root cause, confirmed by tracing the exact code path: `consume(_:)`'s
/// loop used to `await handle(final:)` directly, and `handle(final:)` ran
/// the ENTIRE pipeline — language resolution, translation (bounded by a
/// timeout, but the timeout only made the *caller* stop waiting; see
/// `AppleLanguageTranslator`'s own fix for why that alone wasn't enough),
/// turn creation, and G2 display (no timeout at all) — synchronously,
/// before returning. As long as `handle(final:)` hadn't returned, the loop
/// could never read the next element from `finals`, no matter how many new
/// final transcripts STT had already produced and buffered in the
/// background. A slow translation, or a G2 display call that hangs (a real
/// possibility given the BLE/SDK reconcile behavior this app has already
/// had to harden against), didn't just delay that one phrase — it wedged
/// the entire session, silently, for the rest of its lifetime.
///
/// The fix: `consume(_:)` only ever awaits a fast, synchronous-feeling
/// "prepare" phase per final (`prepareAndDispatch(final:)` — empty/dedupe
/// checks, language resolution, and appending a *draft* turn, none of
/// which touch translation, display, chat persistence, or reply
/// generation). Everything slow is handed off to an independent, per-turn
/// `Task` (`processTurn(_:text:languageCode:turnStartTime:)`), tracked
/// only so `stop()` can cancel it — never awaited by the loop. A turn's
/// `id` is assigned at the moment it's prepared (before any async work),
/// giving every trace line for that turn a stable identity from the very
/// first checkpoint, and letting `agentContextStore.session.turns` stay in
/// true chronological (spoken) order even though translations can now
/// complete out of order under real concurrency — which is also what makes
/// the existing "is this still the latest turn" staleness guard (already
/// used for suggested replies, now also used for the translation display
/// itself) meaningful: `latestTurn` always means "most recently *spoken*,"
/// never "most recently finished processing."
///
/// ## Streaming translation (major performance pass)
///
/// Waiting for a full utterance to finalize (silence-debounced, ~1.3s of
/// dead air on the STT side alone) before translation even started made
/// "perceptually immediate" translation structurally impossible — the
/// product goal is translated text appearing while the speaker is still
/// talking, refined once the final arrives, not created by it.
/// `ContinuousTranscribing` now yields `.partial(_:)` updates for the
/// utterance currently being spoken as well as the terminal `.final(_:)`
/// — `handlePartial(_:)` reacts to those: it updates
/// `currentPartialTranscript` immediately (free — local state, no I/O),
/// then debounces (`partialDebounceInterval`, 150ms) before actually
/// translating and redisplaying, so a burst of rapidly-growing partials
/// collapses into one G2/network round trip instead of one per partial.
/// `.final(_:)` always wins immediately — any in-flight partial debounce
/// for the same utterance is cancelled the moment a final for it arrives
/// (see `consume(_:)`), and `prepareAndDispatch(final:)` reuses that
/// utterance's already-claimed display-ordering slot
/// (`utteranceSequence`) so the final's own display participates in
/// EXACTLY the same newest-wins ordering a partial's would have — a
/// stale, late-settling partial for an old utterance can never overwrite
/// either a newer utterance's partial OR that same utterance's own final.
/// Partials are never persisted: no `ConversationTurn` is created, and
/// nothing reaches Glasses Chat, until `.final(_:)` arrives — see
/// `prepareAndDispatch(final:)`, unchanged in that respect.
///
/// Priority order, enforced structurally, not by convention: (1) keep
/// listening — `handlePartial(_:)` is synchronous and `consume(_:)`'s
/// loop never awaits translation/display/replies for ANY utterance,
/// partial or final; (2) show translation immediately — the debounced
/// partial path exists for exactly this; (3) persist the final turn —
/// `processTurn(...)`'s translation/display/Chat-append steps, unchanged;
/// (4) generate replies asynchronously — `generateSuggestedReplies(...)`
/// only ever starts after (3), in its own untracked-by-priority `Task`,
/// and can never delay, block, or take priority over (1)-(3).
@MainActor
@Observable
final class AIConversationEngine {
    enum State: Sendable, Equatable {
        case idle
        case listening
        case error(String)
    }

    /// Explicit model of what's currently on G2 for the active turn —
    /// orthogonal to `state` (session listening on/off): the session can
    /// stay `.listening` through every one of these transitions, and none
    /// of them ever stop or restart STT. `.none` before any turn has ever
    /// displayed anything (or after a turn's translation fails/times out
    /// and is removed, leaving nothing on screen); `.translated` the
    /// moment a turn's Source+Ukrainian header is shown, with no reply
    /// section yet — a legitimate, stable display state on its own (see
    /// `GlassesPresentationLayer`'s doc comment: "Source + Translation, no
    /// reply section yet" is allowed, not a placeholder needing a spinner);
    /// `.withReplies` once that same turn's reply section has been added
    /// below the still-visible header. A new turn's `.translated` update
    /// always replaces whatever this held before — see `processTurn`'s
    /// staleness guard for what actually decides whether a given turn is
    /// allowed to make that transition.
    enum TurnDisplayState: Sendable, Equatable {
        case none
        /// A partial (still-growing) transcript/translation for the
        /// utterance currently being spoken is on screen — see the
        /// "Streaming translation" section of this class's doc comment.
        /// Never backed by a persisted `ConversationTurn`.
        case streaming(utteranceID: UUID)
        case translated(turnID: ConversationTurn.ID)
        case withReplies(turnID: ConversationTurn.ID, replyCount: Int)
    }

    /// What G2's display is currently doing, relative to the live
    /// conversation — replaces a bare `followLive: Bool` because two very
    /// different things used to collapse into one "not following live"
    /// state. Deliberately SEMANTIC, not positional: each case carries
    /// the actual conversation identity it refers to, never a raw G2
    /// page index.
    ///
    /// - `.browsingReplies(turnID:replyIndex:)`: the user is cycling
    ///   reply pages for the CURRENT/latest turn — temporary, assistive
    ///   UI, not a deliberate look back through history. New speech must
    ///   reclaim this automatically (see
    ///   `reclaimLiveDisplayIfBrowsingReplies(reason:)`) — no double-tap
    ///   should be required.
    /// - `.browsingHistory(anchorTurnID:)`: the user swiped past the
    ///   replies into the one bounded look-back window (the previous
    ///   turn's context, keyed by that turn's own id — see
    ///   `renderHistoryViewport(anchorTurnID:)`). This IS a deliberate
    ///   look at history; new speech must NOT yank the display back — it
    ///   keeps capturing/persisting/showing a "↓ LIVE" indicator until
    ///   the user returns manually.
    ///
    /// ## The race this eliminates
    ///
    /// A prior revision inferred which of the two a raw `pageChanged
    /// (index:)` event meant by comparing it against
    /// `lastDisplayedHistoryPageIndex` — bookkeeping captured at the
    /// moment a page set was last SENT. Under rapid speech, a turn's own
    /// reply-generation stage can lose the "newest turn already
    /// displayed" staleness race (by design — see `processTurn`'s doc
    /// comment) and simply never run, so the trailing history page for
    /// THAT specific send could be silently missing even though the
    /// underlying conversation history (`agentContextStore.session
    /// .turns`) already had everything needed to render it. A user
    /// swiping toward history at exactly that instant would be
    /// misclassified as `.browsingReplies`, purely because of what had
    /// or hadn't finished RENDERING — not because of anything about
    /// their actual intent.
    ///
    /// The fix: `applyPageIndexNavigation(_:)` never trusts "what got
    /// sent." It reclassifies fresh, every time, directly from
    /// `agentContextStore.session` — the logical, always-consistent
    /// source of truth — at the exact moment the navigation event
    /// arrives, and `renderHistoryViewport(anchorTurnID:)` then renders
    /// the correct content on demand, regardless of whatever
    /// (potentially stale/incomplete) content happened to already be on
    /// that G2 page slot. Page generation follows `DisplayMode`; it is
    /// never the other way around.
    enum DisplayMode: Sendable, Equatable {
        case followLive
        case browsingHistory(anchorTurnID: ConversationTurn.ID)
        case browsingReplies(turnID: ConversationTurn.ID, replyIndex: Int)
    }

    private(set) var state: State = .idle {
        didSet {
            guard state != oldValue else { return }
            DiagnosticTrace.log("SESSION_LISTENING_STATE", "state=\(state)")
        }
    }
    /// See `TurnDisplayState`'s own doc comment. `private(set)` — the only
    /// writes happen at the exact two points G2's display actually
    /// changes (end of `processTurn`'s display block, end of
    /// `generateSuggestedReplies`'s display block), both gated by the same
    /// sequence-based staleness guard that decides whether the underlying
    /// `displayPages` call itself was even attempted.
    private(set) var currentTurnDisplayState: TurnDisplayState = .none
    /// The most recent recognized (source-language) phrase — read-only
    /// live information `ChatView` displays alongside `lastTranslation`.
    private(set) var lastRecognizedPhrase: String?
    /// The most recent Ukrainian translation actually sent to G2.
    private(set) var lastTranslation: String?
    /// Required streaming-translation state (major performance pass) —
    /// `finalTranscript`/`finalTranslation` are simply the authoritative
    /// names for `lastRecognizedPhrase`/`lastTranslation` above (kept as
    /// computed aliases rather than a second copy of the same data, so
    /// there's no way for the two to diverge).
    var finalTranscript: String? { lastRecognizedPhrase }
    var finalTranslation: String? { lastTranslation }
    /// The utterance currently being spoken's still-growing recognized
    /// text — `nil` whenever no utterance is in progress (between
    /// utterances, or right after one finalizes). Updated on every
    /// `.partial(_:)` update; never itself debounced (cheap, local, no
    /// I/O) — only the G2 display/translation call that *reacts* to it is
    /// debounced (see `handlePartial(_:)`).
    private(set) var currentPartialTranscript: String?
    /// The current best-effort Ukrainian translation of
    /// `currentPartialTranscript`, once the debounced translate call for
    /// it resolves — `nil` until then, or whenever no language is known
    /// yet for this utterance (Auto mode, not yet locked; see
    /// `resolveLanguageForNewUtterance()`). Never persisted anywhere;
    /// wiped the moment the utterance's own final transcript arrives.
    private(set) var currentPartialTranslation: String?
    /// The most recent raw final transcript accepted past the empty
    /// check, and when — used only for the short, time-bounded
    /// duplicate-suppression window in `prepareAndDispatch(final:)`. See
    /// that method's doc comment for why this must be time-bounded, not
    /// permanent.
    private var lastFinalReceived: (text: String, at: Date)?
    /// The user's explicit source-language choice — `.auto`, or one of the
    /// primary supported source languages. `private(set)`, changed only
    /// through `setSourceLanguageMode(_:)` (never a raw property setter),
    /// so persistence and the Auto-lock reset always happen together, never
    /// separately. Loaded from `defaults` at construction; see `init`.
    private(set) var sourceLanguageMode: SourceLanguageMode
    /// Which physical microphone Live Translation captures from — see
    /// `AudioSource`'s own doc comment. `private(set)`, changed only
    /// through `setAudioSource(_:)`. Loaded from `defaults` at
    /// construction, same pattern as `sourceLanguageMode`.
    private(set) var audioSource: AudioSource
    /// See `ConversationProfile`'s own doc comment. `private(set)`, changed
    /// only through `setConversationProfile(_:)`. Loaded from `defaults` at
    /// construction, same pattern as `sourceLanguageMode`/`audioSource`.
    private(set) var conversationProfile: ConversationProfile
    /// The user's STT provider preference — see `TranscriptionProviderMode`'s
    /// own doc comment. `private(set)`, changed only through
    /// `setTranscriptionProviderMode(_:)`. Loaded from `defaults` at
    /// construction, same pattern as `sourceLanguageMode`/`audioSource`/
    /// `conversationProfile`. Read live by `TranscriptionProviderRouter` (via
    /// the `mode:` closure `EvenAIApp` wires it up with) every time a
    /// session starts — this property is the single source of truth the
    /// router consults, so persisting it here (not duplicating it inside
    /// the router) keeps exactly one place able to change it.
    private(set) var transcriptionProviderMode: TranscriptionProviderMode
    /// Which STT provider actually transcribed the current/most recent
    /// session — `nil` before the first `start()`. Read by the Live
    /// Translation UI for the "clear provider labeling" requirement (on-
    /// device vs. cloud). Set once `start()`'s `transcriber
    /// .startTranscribing(pcmUpdates:)` call returns successfully, by
    /// reading `(transcriber as? TranscriptionProviderRouter)?.lastActiveProvider`
    /// — `nil` for any transcriber that isn't a `TranscriptionProviderRouter`
    /// (e.g. a test's own fake), which simply means this label is unknown,
    /// not that anything is wrong.
    private(set) var lastActiveTranscriptionProvider: ActiveTranscriptionProvider?
    /// Cloud-mode production-safety fix: non-`nil` exactly when the user
    /// selected `.cloud` and the session is actually running on-device
    /// because cloud failed (at start, or mid-session) — a truthful,
    /// non-blocking notice for the Live Translation UI, e.g. "Cloud
    /// transcription is currently unavailable. Using on-device
    /// transcription." Never treated as an error: `state` stays
    /// `.listening`, translation/G2 display/history continue completely
    /// unaffected — see `noteCloudFallback(_:)` and
    /// `TranscriptionProviderRouter.onCloudFallback`. Reset to `nil` at
    /// the start of every new `start()` call (a fresh session gets a
    /// fresh chance) and whenever the user switches away from `.cloud`
    /// mode (the notice would otherwise be stale/irrelevant).
    private(set) var cloudFallbackNotice: String?
    /// Non-`nil` exactly when the MOST RECENT reply-generation attempt
    /// failed specifically because the local (on-device) provider itself
    /// isn't usable right now — device ineligible, Apple Intelligence
    /// disabled, model not ready, or (pre-iOS 26) not supported at all —
    /// see `LocalReplyUnavailableError`. Deliberately distinct from every
    /// OTHER reply-generation failure (a timeout, a cancellation, a
    /// single bad generation): those are treated as transient and never
    /// touch this property, since flashing an "unavailable" notice for a
    /// one-off blip would be misleading. Never treated as a session error
    /// either way: translation/G2 display/listening are completely
    /// unaffected by any reply failure, local-unavailable or otherwise.
    /// Cleared the moment a reply generation attempt actually succeeds
    /// (the capability recovered — e.g. the model finished downloading)
    /// and at the start of every new `start()` call.
    private(set) var repliesUnavailableReason: String?
    /// Conversation Mode: see `DisplayMode`'s own doc comment.
    /// Listening/translation/history recording are NEVER gated on this —
    /// only the act of actually pushing a new display update to G2 is
    /// (see `displayPartial`/`processTurn`/`generateSuggestedReplies`'s
    /// own "while not following live, skip the send" guards). Reset to
    /// `.followLive` in `start()` — a new session always begins on the
    /// live page. Updated from `GlassesNavigationEvent`s via
    /// `navigationObserverTask`, and automatically reclaimed from
    /// `.browsingReplies` (never `.browsingHistory`) the moment new
    /// speech starts — see `reclaimLiveDisplayIfBrowsingReplies(reason:)`.
    private(set) var displayMode: DisplayMode = .followLive
    /// Back-compat convenience some call sites/tests read directly —
    /// `true` iff `displayMode == .followLive`. Both `.browsingHistory`
    /// and `.browsingReplies` mean "don't push a new display update right
    /// now," which is all the three-way `displayPartial`/`processTurn`/
    /// `generateSuggestedReplies` guards ever needed to know.
    var followLive: Bool { displayMode == .followLive }
    /// Auto mode's session-scoped language lock — see
    /// `resolveSourceLanguage(for:)`'s doc comment for the full hysteresis
    /// behavior this drives. `nil` means "not yet locked this session";
    /// reset in `start()`, exactly matching "reset the Auto language lock
    /// when a new Live Translation session begins."
    private var autoLockedLanguage: String?
    /// **Single-tap "Ask Personal AI."** Armed by a G2 `single_tap`
    /// (`GlassesNavigationEvent.askPersonalAIRequested`), consumed by
    /// exactly the next FINALIZED utterance (never a partial — see
    /// `prepareAndDispatch(final:)`, the only place this is read and
    /// cleared together). One-shot by construction: reading it always
    /// clears it in the same statement, so there is no separate place
    /// that could forget to disarm it after a successful consumption.
    /// Also explicitly reset — logged as a disarm whenever it was
    /// actually armed — in `start()` and `terminateSession(...)`, so a
    /// stale arm from a prior/aborted session, a G2 disconnect, or a
    /// fatal STT failure never lets some later, unrelated utterance
    /// become an unexpected Personal AI query.
    private var askPersonalAIArmed = false
    /// Correlates one armed tap with the turn it produces in the logs.
    private var askPersonalAIArmID: UUID?
    /// The utterance that was ALREADY being spoken when the tap arrived
    /// (when the recognizer couldn't be restarted in the question locale,
    /// e.g. cloud STT). Its final belongs to the conversation, not to the
    /// question — see `prepareAndDispatch(final:)`.
    private var askPersonalAIPreTapUtteranceID: UUID?
    /// Set when a tap lands while someone is speaking AND the recognizer was
    /// restarted in the question language. That restart cuts the phrase in
    /// two: its remainder arrives as a brand-new utterance — the OTHER
    /// person's words, transcribed in the wearer's language — which used to
    /// become "the question" (wrong answer). An utterance that starts before
    /// this deadline MAY be that remainder — or the wearer, who started the
    /// question right away. It is never dropped on that guess alone (that
    /// lost real questions: no request at all, "Personal AI…" stuck until the
    /// arm expired, the wearer had to tap again): it is collected as the
    /// question's first fragment, marked, and dropped only when more speech
    /// follows it (`askPersonalAIQuestionLeadsWithPossibleTail`).
    private var askPersonalAIPreTapTailDeadline: Date?
    private static let askPersonalAIPreTapTailGrace: TimeInterval = 1.0
    /// The utterance that started before `askPersonalAIPreTapTailDeadline`.
    private var askPersonalAIPossibleTailUtteranceID: UUID?
    /// The collected question starts with a possible tail: if another
    /// fragment follows, the tail is dropped; if not, it IS the question.
    /// A lone possible tail waits `askPersonalAIPossibleTailWindowFactor`×
    /// the continuation window for the question that may still follow.
    private var askPersonalAIQuestionLeadsWithPossibleTail = false
    private static let askPersonalAIPossibleTailWindowFactor = 3
    /// How long resumed speech is waited for before the question is sent.
    private static let askPersonalAIContinuationSpeechCap: Duration = .seconds(4)
    /// When the last partial arrived. Partials keep coming while someone is
    /// talking and stop during the recognizer's ~1.3 s end-of-phrase
    /// silence — so a recent one means the speaker was still mid-phrase at
    /// the tap (a tail will follow), an older one means they had already
    /// stopped (the next speech is the wearer's question).
    private var lastPartialAt: Date?
    private static let speakerStillTalkingWithin: TimeInterval = 0.6
    /// Disarms an Ask AI tap nobody followed with a question — see
    /// `armAskPersonalAI()`.
    private var askPersonalAIArmTimeoutTask: Task<Void, Never>?
    private let askPersonalAIArmTimeout: Duration
    /// **Question fragments (Personal AI session).** The recognizer ends an
    /// utterance after ~1.3 s of silence (`GlassesSpeechTranscriber`), so a
    /// question asked with a pause ("Скажи мені… яке моє хобі") arrives as
    /// several finals. They are collected here and sent to Personal AI as
    /// ONE question once no new speech starts within
    /// `askPersonalAIQuestionContinuationWindow`.
    private var askPersonalAIQuestionFragments: [String] = []
    private var askPersonalAIQuestionStartedAt: Date?
    private var askPersonalAIQuestionSequence: Int?
    private var askPersonalAIContinuationTask: Task<Void, Never>?
    private let askPersonalAIQuestionContinuationWindow: Duration
    /// The newest Ask AI turn whose answer reached G2. An answer takes
    /// seconds (remote tier), and any speech in the meantime — the other
    /// person, background noise — claims `highestDisplayedTurnSequence`
    /// with its partials; gating the answer on that counter discarded it
    /// as stale. The user explicitly asked, so the answer is shown anyway
    /// — unless a NEWER Ask AI answer is already on screen.
    private var highestDisplayedAskAISequence = 0
    /// The newest Ask AI question of this session (its turn sequence). Only
    /// that question's outcome — answer or "no answer" note — may reach G2:
    /// a slower answer to an EARLIER question never replaces or precedes the
    /// newest question's own outcome.
    private var latestAskPersonalAISequence = 0

    /// What the running session is for. A G2 tap with no session running
    /// starts a `.personalAI` session: one question, answered from Personal
    /// AI memory, then the microphone turns off. `start()` (the phone's
    /// "Start Live Translation") is Live Translation, unchanged — a tap
    /// inside it asks Personal AI one question without leaving it.
    enum SessionPurpose: String, Sendable {
        case liveTranslation
        case personalAI
    }
    private(set) var sessionPurpose: SessionPurpose = .liveTranslation

    /// **Continuous Personal AI session.** After a question is sent to the
    /// pipeline the session re-arms itself for the next one — no tap per
    /// question. It ends after `personalAISessionIdleTimeout` with no new
    /// question, counted from the last shown outcome (never while an
    /// answer is still being generated), or from the phone / disconnect.
    private let personalAISessionIdleTimeout: Duration
    /// **Automatic Personal AI (production).** When `true`, the engine
    /// starts a Personal AI session by itself whenever G2 is connected and
    /// Live Translation is not running — no tap, ever. It listens until G2
    /// disconnects or Live Translation is started from the phone (and comes
    /// back when Live Translation stops). Only speech addressed to Personal
    /// AI (`isAddressedToPersonalAI`) reaches the pipeline; anything else
    /// is ignored silently. `false` (tests, previews): the tap-started
    /// session, unchanged.
    private let autoStartPersonalAI: Bool
    /// Whether the running Personal AI session is the automatic one.
    private(set) var isAutomaticPersonalAISession = false
    /// The automatic loop's invariant: a Personal AI session is listening
    /// AND armed for its next question — no gesture is needed for it to be
    /// sent and answered. Re-established after every question by
    /// `armNextPersonalAIQuestion()`.
    var isPersonalAIReadyForNextQuestion: Bool {
        state == .listening && isEnabledIntent && sessionPurpose == .personalAI && askPersonalAIArmed
    }
    /// Recovery of the automatic Personal AI session after it ENDS FATALLY
    /// (STT stream failure, start failure) while G2 stays connected —
    /// without it nothing restarts listening until the next G2 connect, and
    /// the only way back was a G2 tap or the phone's Live Translation
    /// button. Backs off over the first `personalAIRecoveryMaxAttempts`
    /// attempts, then keeps retrying at the slow
    /// `personalAIRecoveryPersistentFactor` pace for as long as G2 stays
    /// connected — it is never "left alone" until a tap (2026-12-09: that
    /// give-up was a hidden gesture dependency of the automatic loop). A
    /// session that ran healthily for `personalAIRecoveryHealthySpan`
    /// resets the count. Never after a disconnect (the connection observer
    /// restarts on reconnect), a user stop or a switch to Live Translation.
    private let personalAIRecoveryDelay: Duration
    private static let personalAIRecoveryMaxAttempts = 3
    private static let personalAIRecoveryPersistentFactor = 10
    private static let personalAIRecoveryHealthySpan: TimeInterval = 30
    private var personalAIRecoveryAttempts = 0
    private var personalAIRecoveryTask: Task<Void, Never>?
    private var personalAISessionStartedAt: Date?
    /// Audio watchdog for Personal AI sessions (diagnostic only — never
    /// touches the microphone): G2's mic lives inside the firmware's EvenHub
    /// page, which the firmware can tear down at any time; nothing in the
    /// app sees that except PCM stopping. See `G2_PA_AUDIO_STALLED`.
    private var personalAIAudioWatchdogTask: Task<Void, Never>?
    private var personalAIAudioStalledSince: Date?
    private static let personalAIAudioStallThreshold: TimeInterval = 3
    /// Personal AI answers still being generated in this session — the
    /// idle timeout never ends the session under them.
    private var personalAIAnswersInFlight = 0
    /// When the last Personal AI outcome (answer or note) reached G2 — the
    /// idle countdown runs from here.
    private var lastPersonalAIOutcomeAt: Date?

    /// The language the wearer asks Personal AI in — see
    /// `PersonalAILanguage`. Persisted; survives relaunch.
    private(set) var personalAILanguage: PersonalAILanguage
    private let defaults: UserDefaults

    private let glassesTransport: GlassesTransport
    private let transcriber: ContinuousTranscribing
    private let translator: LanguageTranslating
    /// Milestone 2: the app-level shared conversation/session record —
    /// see `AgentContextStore`'s doc comment. Defaulted to a fresh,
    /// private instance rather than a required parameter so every
    /// existing construction call site (tests included) keeps compiling
    /// unchanged; `EvenAIApp` passes the one real, shared instance
    /// explicitly.
    private let agentContextStore: AgentContextStore
    /// Milestone 4: generates suggested replies for a finalized foreign-
    /// language turn — provider-agnostic (see `SuggestedReplyGenerating`'s
    /// doc comment). Defaulted to `NoOpSuggestedReplyGenerator()` (no
    /// real provider chosen yet) for the same reason `agentContextStore`
    /// is defaulted — every existing construction call site keeps
    /// compiling unchanged.
    private let replyGenerator: SuggestedReplyGenerating
    /// **JARVIS shared pipeline.** When present, a G2 Personal AI question
    /// (`turn.isAskPersonalAIQuery`) is answered ONLY through this — the
    /// same `JarvisTurnPipeline` AI Chat uses — and never reaches
    /// `replyGenerator` / `remoteReplyGenerator`. `nil` (tests, previews):
    /// the question gets G2's "no answer" notice — no other generator
    /// answers it.
    private let personalAIAnswerer: (any PersonalAIQuestionAnswering)?
    /// Incremented every time a session begins — lets a Personal AI answer
    /// that arrives after its session ended (or after a newer session
    /// started) be recognised as late and not shown.
    private var sessionGeneration = 0
    /// "Glasses Chat" — persists each finalized, translated turn as a real,
    /// local-first message via `GlassesChatProvider.appendTurn(originalText:translation:)`
    /// (see that type's own doc comment: SwiftData-backed, no network call,
    /// never blocked by Railway being offline). Optional, defaulted to
    /// `nil`, so every existing construction call site (tests included)
    /// keeps compiling unchanged, matching `agentContextStore`/
    /// `replyGenerator`'s own pattern; `EvenAIApp` passes the real instance
    /// explicitly. `nil` means "don't persist to Chat" — never attempted,
    /// never logged as a failure, since there's nothing wrong with a
    /// caller (e.g. a test) that simply isn't exercising this feature.
    private let glassesChatProvider: GlassesChatProvider?

    private var consumeTask: Task<Void, Never>?
    private var connectionObserverTask: Task<Void, Never>?
    /// Subscribes to `glassesTransport.navigationEvents()` — drives
    /// `followLive` and the Personal AI tap. Lives as long as the engine;
    /// paging events are ignored while no session runs.
    private var navigationObserverTask: Task<Void, Never>?
    /// One entry per in-flight per-turn pipeline task (translation →
    /// display) AND per-turn reply-generation task — tracked only so
    /// `stop()` can cancel every still-running piece of work, satisfying
    /// "disconnect/stop does not leave stale display state." Cleared
    /// wholesale on `stop()`; not individually removed on completion,
    /// since a Live Translation session realistically never accumulates
    /// more than a handful of these before it ends (same accepted pattern
    /// this file already used for the pre-decoupling reply-task list).
    private var turnTasks: [Task<Void, Never>] = []
    /// Monotonically increasing per-turn sequence number, assigned in
    /// `prepareAndDispatch(final:)` (true arrival order) — the basis for
    /// `processTurn(_:text:languageCode:turnStartTime:sequence:)`'s
    /// translation-display staleness guard. See that guard's own doc
    /// comment for why comparing against `agentContextStore.session
    /// .latestTurn` (i.e. "has a newer turn been *spoken*") is the wrong
    /// check — the right one is "has a newer turn already *displayed*."
    /// Both counters reset in `start()`, matching the Auto-lock reset:
    /// a new session's sequence numbers start fresh.
    private var turnSequenceCounter = 0
    private var highestDisplayedTurnSequence = 0

    /// **Phase 3 (DEBUG remote path) — reply presentation state, per turn.**
    /// One entry per turn that reached the reply stage while remote
    /// enrichment was wired. Tracks the held local replies, the remote
    /// result (once it lands), whether the grace window has elapsed, and
    /// which source (if any) has actually been published to G2 for that
    /// turn — so `presentReplyRegion(turnID:)` can always pick the best
    /// available source deterministically and idempotently. Pruned as soon
    /// as a newer turn displays (`pruneReplyPresentationsOlderThan(_:)`),
    /// and cleared wholesale on `start()` / session teardown. Empty — and
    /// never written — whenever `remoteReplyGenerator` is `nil`.
    private var replyPresentationByTurn: [ConversationTurn.ID: ReplyPresentationState] = [:]

    private enum ReplySource: String { case local, remote }

    private struct ReplyPresentationState {
        /// The turn's global display-ordering slot — compared against
        /// `highestDisplayedTurnSequence` exactly like every other stage.
        let sequence: Int
        /// When the utterance started — for the same end-to-end latency
        /// diagnostics the immediate path logs.
        let turnStartTime: Date
        /// `effectiveDisplayProfile == .meeting` captured at hold time, so
        /// the page builder choice can't drift between hold and present.
        let isMeeting: Bool
        /// The turn carrying the immediately-generated local replies —
        /// always present; this is the fallback.
        var localTurn: ConversationTurn
        /// The turn carrying the remote-enriched replies — set once (and
        /// only if) remote enrichment succeeds for this turn.
        var remoteTurn: ConversationTurn?
        /// `true` once the grace window has elapsed OR remote has failed /
        /// timed out / had nothing to personalise with — i.e. "stop waiting,
        /// the local fallback is now allowed to show."
        var graceElapsed = false
        /// Which source was last actually published to G2 for this turn —
        /// `nil` until the first publish. Prevents re-publishing the same
        /// source and lets a diagnostic say "first display" vs "replaced".
        var shownSource: ReplySource?
    }
    /// Identifies the utterance currently in progress (partials received,
    /// no final yet) — `nil` between utterances. Not a `ConversationTurn`
    /// id and never becomes one; purely a correlation token so a
    /// debounced partial-translation response can tell "am I still
    /// talking about the utterance that scheduled me, or has it already
    /// finalized / been superseded" — see `handlePartial(_:)`/
    /// `settlePartial(...)`.
    private var utteranceID: UUID?
    /// The global display-ordering slot claimed for the utterance
    /// currently in progress — assigned from the SAME `turnSequenceCounter`
    /// finals use, the moment the utterance's first partial arrives (not
    /// when it finalizes). This is what lets a newer utterance's partial
    /// correctly pre-empt an older utterance's still-in-flight FINAL
    /// display (and vice versa never happening): both partials and finals
    /// share one ordering, checked against the same
    /// `highestDisplayedTurnSequence`. Reused, not reassigned, when this
    /// same utterance's final is dispatched in `prepareAndDispatch(final:)`.
    private var utteranceSequence: Int?
    /// The language resolved for the utterance currently in progress —
    /// see `resolveLanguageForNewUtterance()`. `nil` means either no
    /// utterance is in progress, or Auto mode hasn't locked onto a
    /// language yet (in which case partials for this utterance show
    /// source text only, no translation, until the final runs full
    /// detection).
    private var utteranceLanguageCode: String?
    /// Decides WHEN a growing partial is worth actually translating — see
    /// `AdaptiveStreamingTranslationBuffer`'s own doc comment for the full
    /// design (punctuation / pause / max-latency-budget chunk boundaries)
    /// and the "word-by-word" bug it replaces. Reset (via
    /// `beginUtterance`/`endUtterance`) in lockstep with `utteranceID`.
    private var streamingBuffer = AdaptiveStreamingTranslationBuffer()
    /// Runs for the lifetime of one utterance — periodically calls
    /// `streamingBuffer.tick(now:)` so a genuine pause or the max-latency
    /// budget can fire a chunk even when no NEW partial has arrived (see
    /// `runUtteranceTicker()`). Cancelled the moment the utterance's
    /// final arrives, or on `stop()`.
    private var utteranceTickTask: Task<Void, Never>?
    /// The currently in-flight streaming-chunk translate call, if any —
    /// cancelled (never left to keep running unobserved) the instant a
    /// NEWER chunk becomes ready, so at most one streaming translation
    /// request is ever outstanding per utterance ("backpressure favors
    /// recency, never queue obsolete requests" — see
    /// `settleStreamingChunk(...)`'s doc comment).
    private var streamingTranslateTask: Task<Void, Never>?
    /// The revision (from `AdaptiveStreamingTranslationBuffer.Decision
    /// .ready(text:revision:)`) most recently dispatched for translation
    /// — the authoritative staleness key `settleStreamingChunk(...)`
    /// checks, both before and after its network round trip. NOT
    /// redundant with `streamingTranslateTask?.cancel()`: cancelling a
    /// `Task` only marks it cancelled — it does not retroactively un-
    /// happen a `Task.sleep`/network call that had already finished
    /// (e.g. a translator's own artificial delay elapsing) microseconds
    /// before the cancellation lands. A chunk's result is only ever
    /// trusted if its own `revision` still equals this value when
    /// checked, closing that exact race.
    private var latestDispatchedStreamingRevision = 0
    /// How often `utteranceTickTask` re-evaluates `streamingBuffer` while
    /// an utterance is in progress and no new partial has arrived — fine-
    /// grained enough to catch a stability/max-latency boundary promptly
    /// (worst case, `tickInterval` of extra latency) without doing
    /// meaningful work more often than that; each tick that doesn't
    /// result in `.ready` is a few cheap, in-memory comparisons, no I/O.
    private static let tickInterval: Duration = .milliseconds(100)
    /// The user's explicit on/off intent, distinct from `state` — guards
    /// `observeConnection()` so a disconnect/reconnect cycle before the
    /// user has ever started Live Translation doesn't do anything.
    private var isEnabledIntent = false
    /// G2's most recently observed connection state — updated by
    /// `observeConnection()`'s subscription UNCONDITIONALLY (started at
    /// construction time, in `init`, independent of `isEnabledIntent`),
    /// so it's always current, never a stale snapshot, when `start()`
    /// reads it for `LIVE_START_G2_STATE`.
    private var lastKnownGlassesConnectionState: GlassesTransportState = .disconnected
    /// Session-lifetime reliability counters — see
    /// `ConversationSessionMetrics`'s own doc comment for why this is a
    /// plain, directly-testable value type rather than loose private
    /// vars: `DiagnosticTrace` only ever renders a snapshot of it
    /// (`CONVERSATION_SESSION_METRICS`), tests read it directly via
    /// `currentSessionMetrics()`. Reset in `start()`.
    private(set) var sessionMetrics = ConversationSessionMetrics()
    /// Wall-clock time `start()` last began listening — `duration=` in
    /// `CONVERSATION_SESSION_METRICS`. `nil` before the first `start()`.
    private var sessionStartedAt: Date?

    // MARK: - Audio-path reliability instrumentation (Section 10/17 audit)
    //
    // The SDK hands over raw PCM `Data` with no per-chunk sequence number
    // or embedded capture timestamp (confirmed by reading
    // `MentraGlassesTransport`'s `didReceiveMicPcm` delegate callback —
    // there is nothing else in the payload to key off of). That makes an
    // EXACT dropped-chunk count structurally impossible to derive from
    // this client alone; what `recordAudioChunk(_:)` writes into
    // `sessionMetrics` is a SUSPECTED estimate, derived from client-
    // observed wall-clock arrival gaps against a self-adapting expected-
    // interval baseline. This is deliberately reported as "suspected,"
    // never presented as exact. The two fields below are pure timing
    // SCRATCH STATE used to derive those counters — not reportable
    // metrics themselves, which is why they live here rather than in
    // `ConversationSessionMetrics`.
    private var audioFirstByteAt: Date?
    private var lastAudioChunkAt: Date?
    /// AI Conversation consolidation pass — performance-target tracing
    /// (§20): `AI_CONVERSATION_FIRST_PARTIAL`/`AI_CONVERSATION_FIRST_TRANSLATION`
    /// each fire exactly once per session, the first time a partial
    /// transcript/translation appears — reset in `start()`, same pattern
    /// as `audioFirstByteAt`'s own "first of this session" tracking.
    private var hasLoggedFirstPartialThisSession = false
    private var hasLoggedFirstTranslationThisSession = false
    /// Exponential moving average of "normal" (non-anomalous) inter-
    /// chunk gaps, in milliseconds — the adaptive baseline
    /// `recordAudioChunk(_:)` compares each new gap against. `nil` until
    /// the second chunk of the session arrives (nothing to compare the
    /// first gap to).
    private var audioExpectedIntervalMs: Double?

    private static let ukrainianLanguageCode = "uk"
    /// Sentinel `detectedLanguage` for an Ask Personal AI turn — see
    /// `prepareAndDispatch(final:)`'s Ask AI branch. Deliberately not a
    /// real BCP-47 code (so it can never collide with one, and trivially
    /// never equals `ukrainianLanguageCode`): an Ask AI question's
    /// language is irrelevant to Conversation-mode's Auto-lock/translation
    /// machinery, which this bypasses entirely rather than perturbs — the
    /// eventual ANSWER's language is resolved independently, from the
    /// question text itself, exactly like the existing profile
    /// direct-answer path already does.
    private static let askPersonalAILanguageCode = "askPersonalAI"
    /// Lightweight, non-destructive G2 feedback shown the instant a
    /// single-tap arms Ask Personal AI — see `armAskPersonalAI()`.
    private static let askPersonalAIArmedFeedback = "Personal AI…"
    /// Shown when G2 connects with no session running, so EvenAI's page
    /// (and with it the tap-capturing container) is on the glasses and the
    /// first tap reaches the app.
    static let personalAIIdlePrompt = "Personal AI — tap to ask"
    /// Shown when the automatic Personal AI session starts listening.
    static let personalAIListeningPrompt = "Personal AI — listening"
    /// Shown when an Ask Personal AI question got no answer at all (reply
    /// timeout, provider failure, memory off) — never a generic reply in
    /// its place, and never "Personal AI…" left up with nothing after it.
    static let askPersonalAINoAnswerFeedback = "Personal AI: no answer right now — tap to try again"
    /// Shown when a tap armed Personal AI but no question was heard before
    /// the arm expired — the screen never stays on "Personal AI…" with
    /// nothing after it.
    static let askPersonalAINoQuestionFeedback = "Personal AI: no question heard — tap to ask again"
    /// Shown instead of sending a fragment (a single word, or speech still
    /// going when the wait ran out) to Personal AI — an answer to a
    /// fragment is an answer to a different question.
    static let askPersonalAIIncompleteQuestionFeedback = "Personal AI: didn't catch the whole question — tap to ask again"
    /// Continuous Personal AI session: the same notes, but the session is
    /// still listening — "tap" would be wrong (a tap there does nothing).
    static let personalAISessionIncompleteQuestionFeedback = "Personal AI: didn't catch the whole question — please ask again"
    static let personalAISessionNoAnswerFeedback = "Personal AI: no answer right now — please ask again"
    private static let personalAILanguageDefaultsKey = "com.evenai.personalAI.questionLanguage"
    /// An Ask AI question is the wearer speaking, so it is recognized in
    /// the wearer's chosen `personalAILanguage`, not the conversation's.
    var askPersonalAILocale: Locale { Locale(identifier: personalAILanguage.localeIdentifier) }
    /// The primary supported source languages — everything requirement #1
    /// / #3 is scoped to. Auto mode only ever *locks* onto one of these
    /// (never onto some other confidently-detected language — a stray
    /// Spanish/French utterance still translates for that one turn, but
    /// doesn't start a session-wide lock); explicit mode is restricted to
    /// exactly these three by `SourceLanguageMode` itself.
    private static let primarySourceLanguages: Set<String> = ["en", "de", "pl"]
    /// See `lastFinalReceived`/`prepareAndDispatch(final:)`'s doc comment.
    /// Real STT double-emission of the same final arrives within (well
    /// under) this window; a deliberate new utterance of the same short
    /// word does not — the user has to pause, speak again, and a new
    /// backend VAD utterance/commit cycle has to run, which alone takes
    /// well over a second. Overridable only by tests (see `init`), which
    /// need a much shorter bound to stay fast.
    private let duplicateSuppressionWindow: TimeInterval
    /// Bounds `translator.translateToUkrainian(_:from:)` for one turn's
    /// pipeline task — see `translateWithTimeout(_:from:)`'s doc comment.
    /// Independent of `AppleLanguageTranslator`'s own internal per-call
    /// timeout (a different, deeper fix — see that type) — this one
    /// protects against a stuck call from *any* `LanguageTranslating`
    /// implementation, not just that specific one. Overridable only by
    /// tests (see `init`), which need a much shorter bound to stay fast.
    private let translationTimeout: Duration
    /// Bounds `replyGenerator.generateReplies(for:context:)` for one
    /// turn's reply-generation task — same reasoning as
    /// `translationTimeout`, for the same class of failure (a stuck
    /// network call must degrade to "no replies for this turn," never an
    /// unbounded hang). Reply generation is already fully decoupled from
    /// every other turn's processing even without this, but an unbounded
    /// wait still leaves a zombie task running for the rest of the
    /// process's lifetime, and this repo's own convention (see
    /// `translationTimeout`) is to bound every awaited external call.
    private let repliesTimeout: Duration
    /// How long G2 waits for a Personal AI answer before saying "no
    /// answer". Must outlast the shared pipeline's own worst case: its
    /// remote tier alone may take up to 20 s (`RemotePersonalAIModelProvider`),
    /// after the on-device tier and context building. With the old 15 s
    /// (`repliesTimeout`) an answer arriving at 15–20 s was generated and
    /// saved to history but never shown on G2.
    private let askPersonalAIAnswerTimeout: Duration
    /// **Phase 3 (DEBUG physical-test path).** An optional *second*,
    /// asynchronous `SuggestedReplyGenerating` — same provider-agnostic
    /// protocol as `replyGenerator` — intended for a slower, more capable
    /// remote reasoning generator. The engine names no concrete generator and
    /// holds no credential; whatever is injected here is entirely the
    /// composition root's concern (`EvenAIApp`), which only wires one at all
    /// under a DEBUG dev flag. `nil` (the default, and always so in Release)
    /// means this whole feature is inert — the engine runs exactly its
    /// existing local reply path. When present it is invoked strictly *after*
    /// the immediate local replies have been shown, on a cancellable child
    /// task, and its result replaces the local replies for the same turn only
    /// if that turn is still current (see `enhanceRepliesRemotely`). It never
    /// touches translation, transcription, the transport, or the microphone.
    private let remoteReplyGenerator: SuggestedReplyGenerating?
    /// Bounds one turn's `remoteReplyGenerator.generateReplies(for:context:)`
    /// call — same reasoning as `repliesTimeout`. On elapse the local replies
    /// already on the glasses are simply kept. Deliberately shorter than the
    /// underlying `RemotePersonalAIModelProvider`'s own 20 s ceiling so a
    /// stuck remote reasoning call is abandoned well before it.
    private let remoteRepliesTimeout: Duration

    /// **Phase 3 (DEBUG remote path) — reply *presentation* grace window.**
    ///
    /// Separates reply *generation* from reply *presentation*. When remote
    /// enrichment is wired AND eligible for a turn, the immediately-generated
    /// local replies are held as a fallback rather than shown at once — so the
    /// user does not see a low-value generic suggestion ("Thank you for
    /// sharing") flash for ~1 s before the good remote answer replaces it. If
    /// the remote answer lands within this window it is shown directly and the
    /// user never sees the local one; if the window elapses first (or remote
    /// fails / times out / has nothing to personalise with) the held local
    /// reply is shown, and a later remote answer for that same still-current
    /// turn may still replace it. Translation and listening are never gated by
    /// this — only the reply region waits, and only by this bounded amount.
    /// `nil` `remoteReplyGenerator` (Release, or DEBUG flag off) bypasses the
    /// whole mechanism: local replies display immediately, exactly as before.
    /// Injected so physical testing can tune it without a rebuild and tests
    /// can drive it at a few milliseconds.
    private let replyPresentationGrace: Duration

    /// Persisted `sourceLanguageMode` storage key — `UserDefaults`, same
    /// pattern as `GlassesChatProvider`'s reserved-chat-id persistence,
    /// not SwiftData (this is a lightweight per-device UI preference, not
    /// synced/shared conversation data).
    private static let sourceLanguageModeDefaultsKey = "com.evenai.liveTranslation.sourceLanguageMode"
    private static let audioSourceDefaultsKey = "com.evenai.liveTranslation.audioSource"
    private static let conversationProfileDefaultsKey = "com.evenai.liveTranslation.conversationProfile"
    private static let transcriptionProviderModeDefaultsKey = "com.evenai.liveTranslation.transcriptionProviderMode"

    init(
        glassesTransport: GlassesTransport,
        transcriber: ContinuousTranscribing,
        translator: LanguageTranslating,
        agentContextStore: AgentContextStore = AgentContextStore(),
        replyGenerator: SuggestedReplyGenerating = NoOpSuggestedReplyGenerator(),
        translationTimeout: Duration = .seconds(8),
        glassesChatProvider: GlassesChatProvider? = nil,
        duplicateSuppressionWindow: TimeInterval = 2,
        defaults: UserDefaults = .standard,
        repliesTimeout: Duration = .seconds(15),
        remoteReplyGenerator: SuggestedReplyGenerating? = nil,
        remoteRepliesTimeout: Duration = .seconds(8),
        replyPresentationGrace: Duration = .milliseconds(1200),
        askPersonalAIArmTimeout: Duration = .seconds(10),
        askPersonalAIAnswerTimeout: Duration = .seconds(35),
        askPersonalAIQuestionContinuationWindow: Duration = .milliseconds(1000),
        personalAIAnswerer: (any PersonalAIQuestionAnswering)? = nil,
        personalAISessionIdleTimeout: Duration = .seconds(30),
        autoStartPersonalAI: Bool = false,
        personalAIRecoveryDelay: Duration = .seconds(1)
    ) {
        self.autoStartPersonalAI = autoStartPersonalAI
        self.personalAIRecoveryDelay = personalAIRecoveryDelay
        self.askPersonalAIArmTimeout = askPersonalAIArmTimeout
        self.personalAISessionIdleTimeout = personalAISessionIdleTimeout
        self.askPersonalAIQuestionContinuationWindow = askPersonalAIQuestionContinuationWindow
        self.askPersonalAIAnswerTimeout = askPersonalAIAnswerTimeout
        self.glassesTransport = glassesTransport
        self.transcriber = transcriber
        self.translator = translator
        self.agentContextStore = agentContextStore
        self.replyGenerator = replyGenerator
        self.translationTimeout = translationTimeout
        self.glassesChatProvider = glassesChatProvider
        self.duplicateSuppressionWindow = duplicateSuppressionWindow
        self.defaults = defaults
        self.repliesTimeout = repliesTimeout
        self.remoteReplyGenerator = remoteReplyGenerator
        self.remoteRepliesTimeout = remoteRepliesTimeout
        self.replyPresentationGrace = replyPresentationGrace
        self.personalAIAnswerer = personalAIAnswerer
        if let saved = defaults.string(forKey: Self.sourceLanguageModeDefaultsKey),
           let savedMode = SourceLanguageMode(rawValue: saved) {
            self.sourceLanguageMode = savedMode
        } else {
            self.sourceLanguageMode = .auto
        }
        if let saved = defaults.string(forKey: Self.audioSourceDefaultsKey),
           let savedSource = AudioSource(rawValue: saved) {
            self.audioSource = savedSource
        } else {
            self.audioSource = .g2Mic
        }
        if let saved = defaults.string(forKey: Self.conversationProfileDefaultsKey),
           let savedMode = ConversationProfile(rawValue: saved) {
            self.conversationProfile = savedMode
        } else {
            // Deliberately `.conversation`, NOT `.auto`, as the actual
            // default: this is the exact, already-proven behavior every
            // existing test/physical-device session already exercises
            // (immediate reply-merge display — see `GlassesPresentationLayer
            // .pages(for:)`). `.auto` is offered FIRST in the picker (see
            // `ConversationProfile`'s own declaration order) as the
            // recommended choice for a new/normal user, but a silent
            // change to the app's actual default behavior is exactly the
            // kind of regression risk "preserve proven code" exists to
            // avoid — a user (or test) that never touches this setting
            // keeps getting precisely what already worked.
            self.conversationProfile = .conversation
        }
        if let saved = defaults.string(forKey: Self.transcriptionProviderModeDefaultsKey),
           let savedMode = TranscriptionProviderMode(rawValue: saved) {
            self.transcriptionProviderMode = savedMode
        } else {
            self.transcriptionProviderMode = .auto
        }
        if let saved = defaults.string(forKey: Self.personalAILanguageDefaultsKey),
           let language = PersonalAILanguage(rawValue: saved) {
            self.personalAILanguage = language
        } else {
            self.personalAILanguage = .uk
        }
        observeConnection()
        // For the engine's whole lifetime, not per session — a G2 tap with
        // no session running is what starts a Personal AI session.
        observeNavigation()
    }

    func setPersonalAILanguage(_ language: PersonalAILanguage) {
        guard language != personalAILanguage else { return }
        personalAILanguage = language
        defaults.set(language.rawValue, forKey: Self.personalAILanguageDefaultsKey)
        DiagnosticTrace.log("PERSONAL_AI_LANGUAGE_SELECTED", "language=\(language.rawValue)")
    }

    /// The one way `conversationProfile` ever changes — persists
    /// immediately (survives app relaunch). Takes effect on the NEXT
    /// reply (mid-turn is not retroactively affected — a reply already
    /// displayed doesn't un-display itself), which is an acceptable,
    /// simple semantic for a preset switch a user makes deliberately
    /// between conversations, not mid-sentence.
    func setConversationProfile(_ mode: ConversationProfile) {
        guard mode != conversationProfile else { return }
        conversationProfile = mode
        defaults.set(mode.rawValue, forKey: Self.conversationProfileDefaultsKey)
        DiagnosticTrace.log("CONVERSATION_MODE_SELECTED", "mode=\(mode.rawValue)")
    }

    /// The one way `audioSource` ever changes — persists immediately
    /// (survives app relaunch) and, if a session is already listening,
    /// pushes the new preference to the transport right away so it takes
    /// effect on the mic that's already active (no restart required —
    /// matches the explicit-language-selection fix's own "must propagate
    /// immediately" requirement).
    func setAudioSource(_ source: AudioSource) {
        guard source != audioSource else { return }
        audioSource = source
        defaults.set(source.rawValue, forKey: Self.audioSourceDefaultsKey)
        // `MentraGlassesTransport.setPreferredAudioSource(_:)` itself
        // applies this live if the mic is already on — safe/no-op
        // otherwise (see its own doc comment).
        Task { [glassesTransport] in
            await glassesTransport.setPreferredAudioSource(source)
        }
    }

    /// The one way `sourceLanguageMode` ever changes — persists the choice
    /// immediately (survives app relaunch) and resets the Auto lock,
    /// so switching e.g. Auto → EN → Auto mid-session never resumes with a
    /// stale lock from before the explicit switch.
    func setSourceLanguageMode(_ mode: SourceLanguageMode) {
        guard mode != sourceLanguageMode else { return }
        sourceLanguageMode = mode
        defaults.set(mode.rawValue, forKey: Self.sourceLanguageModeDefaultsKey)
        autoLockedLanguage = nil
        DiagnosticTrace.log("LANGUAGE_MODE", "selected=\(mode.rawValue)")
        // Confirms the SERVICE actually received and applied the change —
        // see `resolvedSourceLanguageCode`'s doc comment for why this,
        // not `sourceLanguageMode` alone, is what actually mattered for
        // the physical "select EN/DE/PL but the app keeps asking again"
        // bug: `sourceLanguageMode` itself was ALWAYS updated correctly
        // and instantly by this method — the break was one level deeper,
        // in the real on-device `TranslationSession`'s own `source`
        // configuration never being told about this change at all (see
        // `RootView.syncTranslationConfiguration()`).
        DiagnosticTrace.log("LANGUAGE_MODE_SERVICE_UPDATED", "mode=\(mode.rawValue)")
        // Same "must propagate immediately, no restart required" fix as
        // the real `TranslationSession`'s own reconfiguration
        // (`RootView.syncTranslationConfiguration()`) — if `transcriber`
        // is a `TranscriptionProviderRouter`, an already-listening
        // on-device session's `SFSpeechRecognizer` locale switches right
        // now, not on the next `start()`. A no-op for any other
        // `ContinuousTranscribing` (cloud-only sessions have no per-call
        // locale to reconfigure; a test's own fake simply doesn't
        // implement this).
        (transcriber as? TranscriptionProviderRouter)?.applyCurrentLocale()
    }

    /// The one way `transcriptionProviderMode` ever changes — persists
    /// immediately (survives app relaunch). Takes effect on the NEXT
    /// `start()` — switching provider mid-session isn't attempted (unlike
    /// `sourceLanguageMode`'s live locale switch above): tearing down a
    /// live cloud WebSocket or on-device recognizer and rebuilding the
    /// other provider mid-utterance would risk losing in-flight audio, and
    /// a user changing this setting is a deliberate, infrequent choice —
    /// not something that needs to interrupt an active conversation to
    /// honor immediately. See `TranscriptionProviderMode`'s own doc
    /// comment for what each case means and `TranscriptionProviderRouter`
    /// for how `EvenAIApp` wires this property's live value in.
    func setTranscriptionProviderMode(_ mode: TranscriptionProviderMode) {
        guard mode != transcriptionProviderMode else { return }
        transcriptionProviderMode = mode
        defaults.set(mode.rawValue, forKey: Self.transcriptionProviderModeDefaultsKey)
        DiagnosticTrace.log("STT_PROVIDER_MODE_SELECTED", "mode=\(mode.rawValue)")
        // A stale "Cloud is unavailable, using on-device" notice from a
        // PREVIOUS Cloud session is meaningless once the user has moved
        // away from Cloud mode entirely.
        if mode != .cloud {
            cloudFallbackNotice = nil
        }
    }

    /// Wired up as `TranscriptionProviderRouter.onCloudFallback` (see
    /// `EvenAIApp.init()`) — called on the main actor the moment an
    /// explicit-Cloud session falls back to on-device, whether that
    /// happens before `start()` even returns or well into an already-
    /// `.listening` session. Deliberately touches NOTHING except
    /// `cloudFallbackNotice`/`lastActiveTranscriptionProvider`: `state`
    /// stays `.listening`, `agentContextStore`/history/G2 display are
    /// completely untouched — a cloud-provider failure is explicitly NOT
    /// a session-ending event once local-first architecture exists to
    /// absorb it. Never confused with a G2/auth/session error: this is
    /// the ONE path that produces `cloudFallbackNotice`'s message, and it
    /// is never routed through `LiveTranslationStartError` at all.
    func noteCloudFallback(_ error: Error) {
        cloudFallbackNotice = "Cloud transcription is currently unavailable. Using on-device transcription."
        lastActiveTranscriptionProvider = .onDevice
        DiagnosticTrace.log("STT_CLOUD_FALLBACK_NOTICED", "error=\(error)")
    }

    /// THE single authoritative resolved source language for the current
    /// moment — explicit mode returns its fixed code immediately; Auto
    /// mode returns whatever it's currently locked to (`nil` before the
    /// first lock this session). Priority is structural, not a runtime
    /// check: explicit mode's own state (`sourceLanguageMode
    /// .explicitLanguageCode`) is consulted FIRST and, if present,
    /// `autoLockedLanguage` is never even read — an explicit selection
    /// can never be overridden by a stale Auto lock from before the
    /// switch (also cleared outright by `setSourceLanguageMode(_:)`).
    ///
    /// This is what `RootView` observes to keep the real
    /// `TranslationSession`'s own `Configuration.source` in sync — see
    /// that type's doc comment for the actual root cause this exists to
    /// fix: `AppleLanguageTranslator.translateToUkrainian(_:from:)`'s
    /// `sourceLanguageCode` parameter has no effect on Apple's
    /// `Translation` framework at all (there is no per-call source
    /// override in that framework's API — confirmed against the
    /// `Translation.framework` interface: `TranslationSession.Request`
    /// carries only `sourceText`/`clientIdentifier`, and `translate(_:)`
    /// always uses the session's own fixed `Configuration.source`/
    /// `sourceLanguage`). Every one of THIS class's own language-
    /// resolution call sites (`resolveLanguageForNewUtterance()`,
    /// `resolveSourceLanguage(for:)`) already correctly skip detection in
    /// explicit mode — the missing piece was that the REAL underlying
    /// `TranslationSession` was still configured with `source: nil`
    /// (auto-detect) regardless, so Apple's own framework kept running
    /// its own, entirely separate internal detection on every call and
    /// could still fail/prompt ("Не вдалось визначити мову...") no
    /// matter what the user picked in this app's own UI. Without a
    /// concrete `source` on the session itself, there was no way to make
    /// explicit mode "never run detection" at the actual translation-API
    /// level — only at this class's own (already-correct, but
    /// insufficient on its own) decision layer.
    var resolvedSourceLanguageCode: String? {
        sourceLanguageMode.explicitLanguageCode ?? autoLockedLanguage
    }

    /// AI Conversation consolidation pass — Auto profile's presentation
    /// heuristic. `.conversation`/`.meeting` always return themselves
    /// unconditionally; this only does real work when `conversationProfile
    /// == .auto`, resolving to whichever of THOSE TWO profiles'
    /// presentation behavior (see the reply-display branch in
    /// `generateSuggestedReplies`) currently fits the recent conversation
    /// better. Deliberately NOT speaker diarization, sentiment, or
    /// anything requiring a model — only simple, honest evidence already
    /// sitting in `agentContextStore.session.turns`:
    ///
    /// - A direct question as the latest turn always resolves to
    ///   `.conversation` — surfacing a prompt reply matters most exactly
    ///   when the user has just been asked something.
    /// - Otherwise, recent cadence (average gap between the last several
    ///   turns) and recent utterance length (average word count) vote
    ///   together: frequent, short exchanges look like `.conversation`
    ///   (1-to-1 back-and-forth); slower cadence or longer utterances
    ///   look like `.meeting` (a monologue or group discussion, where the
    ///   transcript should stay dominant and replies shouldn't crowd it).
    /// - Fewer than 2 recent turns is insufficient evidence either way —
    ///   resolves to `.conversation`, matching `conversationProfile`'s own
    ///   proven, simpler default (see its own `init` doc comment).
    ///
    /// Recomputed fresh on every call (cheap — a handful of array
    /// operations over an already-bounded recent window) rather than
    /// cached, so it always reflects the CURRENT state of the
    /// conversation, not a snapshot from whenever `.auto` was selected.
    var effectiveDisplayProfile: ConversationProfile {
        switch conversationProfile {
        case .conversation, .meeting:
            return conversationProfile
        case .auto:
            return Self.autoHeuristicDisplayProfile(recentTurns: agentContextStore.session.turns.suffix(6))
        }
    }

    /// `static`/pure (no `self` access beyond the passed-in turns) so this
    /// exact heuristic is directly unit-testable without needing a full
    /// `AIConversationEngine` instance — see `AutoProfileHeuristicTests`.
    static func autoHeuristicDisplayProfile(recentTurns: some BidirectionalCollection<ConversationTurn>) -> ConversationProfile {
        guard recentTurns.count >= 2 else { return .conversation }

        if let latest = recentTurns.last, Self.looksLikeDirectQuestion(latest.originalText) {
            return .conversation
        }

        let timestamps = recentTurns.map(\.timestamp)
        let gaps = zip(timestamps, timestamps.dropFirst()).map { $1.timeIntervalSince($0) }
        let averageGapSeconds = gaps.isEmpty ? 0 : gaps.reduce(0, +) / Double(gaps.count)
        let averageWordCount = recentTurns
            .map { $0.originalText.split(separator: " ").count }
            .reduce(0, +) / recentTurns.count

        // Both a fast cadence AND short utterances → clearly a quick
        // back-and-forth. Either a slow cadence OR long utterances →
        // leans toward a monologue/group discussion. A mixed signal
        // (e.g. fast cadence but long utterances) defaults to
        // `.conversation` — the simpler, more reply-forward behavior,
        // consistent with never overcomplicating this heuristic.
        if averageGapSeconds >= Self.autoMeetingCadenceThresholdSeconds || averageWordCount >= Self.autoMeetingWordCountThreshold {
            return .meeting
        }
        return .conversation
    }

    private static let autoMeetingCadenceThresholdSeconds: Double = 6
    private static let autoMeetingWordCountThreshold = 14

    private static func looksLikeDirectQuestion(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?")
    }

    /// Enables the G2 microphone and starts the continuous transcribe →
    /// detect → translate → display loop. Safe to call again while already
    /// `.listening` (no-op).
    func start() async {
        cancelPersonalAIRecovery(reason: "liveTranslationStarted")
        if isEnabledIntent, sessionPurpose == .personalAI {
            // Live Translation from the phone replaces the (automatic)
            // Personal AI session; it comes back when Live Translation stops.
            DiagnosticTrace.log("PERSONAL_AI_AUTO", "paused reason=liveTranslationStarted")
            await terminateSession(reason: "switchToLiveTranslation", fatal: false, source: "start", error: nil)
        }
        await beginSession(.liveTranslation)
    }

    /// Starts the automatic Personal AI session if it should be running:
    /// enabled, G2 connected, nothing else running.
    private func startAutomaticPersonalAIIfNeeded(reason: String) async {
        guard autoStartPersonalAI, !isEnabledIntent, lastKnownGlassesConnectionState == .connected else { return }
        DiagnosticTrace.log("PERSONAL_AI_AUTO", "start reason=\(reason)")
        // A fresh G2 connection starts a fresh failure-recovery budget.
        if reason == "glassesConnected" { personalAIRecoveryAttempts = 0 }
        await beginSession(.personalAI, automatic: true)
    }

    /// One Personal AI question from a G2 tap — see `SessionPurpose`.
    private func startPersonalAISession() async {
        await beginSession(.personalAI, automatic: autoStartPersonalAI)
    }

    private func beginSession(_ purpose: SessionPurpose, automatic: Bool = false) async {
        guard state != .listening else { return }
        isAutomaticPersonalAISession = purpose == .personalAI && automatic
        personalAISessionStartedAt = isAutomaticPersonalAISession ? Date() : nil
        DiagnosticTrace.log("LIVE_START_REQUESTED", "purpose=\(purpose.rawValue) audioSource=\(audioSource.rawValue) conversationProfile=\(conversationProfile.rawValue)")
        sessionGeneration += 1
        sessionPurpose = purpose
        isEnabledIntent = true
        lastRecognizedPhrase = nil
        // A stale "Cloud unavailable, using on-device" notice from a
        // PREVIOUS session must never carry over — this session gets its
        // own fresh attempt (Railway/cloud connectivity may have changed).
        cloudFallbackNotice = nil
        // Same reasoning for a stale "replies unavailable" notice — a
        // fresh session re-checks local-reply availability on its own
        // first turn.
        repliesUnavailableReason = nil
        // "Reset the Auto language lock when a new Live Translation
        // session begins" — a lock from a previous session (possibly a
        // different speaker/language entirely) must never carry over.
        autoLockedLanguage = nil
        // Same reasoning for a stale Ask Personal AI arm — a tap from a
        // session that already ended must never make this fresh session's
        // first unrelated utterance become an unexpected Personal AI query.
        disarmAskPersonalAI(reason: "sessionStart")
        turnSequenceCounter = 0
        highestDisplayedTurnSequence = 0
        highestDisplayedAskAISequence = 0
        latestAskPersonalAISequence = 0
        personalAIAnswersInFlight = 0
        lastPersonalAIOutcomeAt = nil
        replyPresentationByTurn.removeAll()
        currentTurnDisplayState = .none
        displayMode = .followLive
        sessionMetrics = ConversationSessionMetrics()
        sessionStartedAt = Date()
        audioFirstByteAt = nil
        lastAudioChunkAt = nil
        audioExpectedIntervalMs = nil
        hasLoggedFirstPartialThisSession = false
        hasLoggedFirstTranslationThisSession = false
        resetUtteranceState()

        // `ready` mirrors `connected` here — this protocol exposes
        // connection state as a stream of `GlassesTransportState`, with
        // no separate, richer "ready" concept beneath it; reporting a
        // fabricated distinction would be worse than reporting the one
        // real signal available twice, honestly labeled.
        let isG2Connected = lastKnownGlassesConnectionState == .connected
        DiagnosticTrace.log("LIVE_START_G2_STATE", "connected=\(isG2Connected) ready=\(isG2Connected) rawState=\(lastKnownGlassesConnectionState)")

        DiagnosticTrace.log("LIVE_START_AUDIO_SOURCE", "source=\(audioSource.rawValue)")
        await glassesTransport.setPreferredAudioSource(audioSource)
        DiagnosticTrace.log("LIVE_START_MIC_ENABLE_BEGIN", "audioSource=\(audioSource.rawValue)")
        do {
            try await glassesTransport.setMicrophoneEnabled(true)
            DiagnosticTrace.log("LIVE_START_MIC_ENABLE_OK", "audioSource=\(audioSource.rawValue)")
        } catch {
            DiagnosticTrace.log("LIVE_START_MIC_ENABLE_FAILED", "audioSource=\(audioSource.rawValue) errorType=\(type(of: error)) errorMessage=\(error)")
            // The audio-source SELECTION (not the underlying transport)
            // is what determines whether this is genuinely a G2 problem
            // or a phone-microphone one — `setMicrophoneEnabled`'s own
            // failure doesn't distinguish the two on its own.
            let classified: LiveTranslationStartError = audioSource == .g2Mic
                ? .glassesUnavailable(underlying: "\(error)")
                : .microphoneUnavailable(underlying: "\(error)")
            DiagnosticTrace.log("LIVE_START_FAILED", "stage=\(classified.stage) errorType=\(type(of: error)) errorMessage=\(error)")
            state = .error(classified.userFacingMessage)
            await terminateSession(reason: "startFailed(\(classified.stage))", fatal: true, source: "start", error: error)
            return
        }
        do {
            let pcmUpdates = await glassesTransport.microphonePCMUpdates()
            let updates = try await transcriber.startTranscribing(pcmUpdates: instrumentedPCMStream(pcmUpdates))
            state = .listening
            lastActiveTranscriptionProvider = (transcriber as? TranscriptionProviderRouter)?.lastActiveProvider
            DiagnosticTrace.log(
                "LIVE_START_SESSION_STARTED",
                "audioSource=\(audioSource.rawValue) sttProvider=\(lastActiveTranscriptionProvider?.rawValue ?? "unknown")"
            )
            consumeTask = Task { [weak self] in
                await self?.consume(updates)
            }
            if purpose == .personalAI {
                startPersonalAIAudioWatchdog()
                Self.paLog("G2_PA_SESSION", "started automatic=\(automatic) \(personalAIListeningSnapshot)")
                if automatic {
                    await armAskPersonalAI(trigger: "autoStart", feedback: Self.personalAIListeningPrompt)
                } else {
                    await armAskPersonalAI(trigger: "singleTap")
                }
            }
        } catch {
            // TEMPORARY — Milestone 8b physical-device diagnosis. Remove
            // once root-caused. See DiagnosticTrace.swift.
            DiagnosticTrace.log("8B_TRACE", "STOP reason=transcriber.startTranscribing() threw synchronously: \(error)")
            let classified = LiveTranslationStartError.classifyTranscriberStartFailure(error)
            DiagnosticTrace.log("LIVE_START_FAILED", "stage=\(classified.stage) errorType=\(type(of: error)) errorMessage=\(error)")
            state = .error(classified.userFacingMessage)
            await terminateSession(reason: "startFailed(\(classified.stage))", fatal: true, source: "start", error: error)
        }
    }

    /// Stops transcription and disables the G2 microphone — the ONE
    /// explicit, user/UI-initiated way to end a Live Translation session.
    /// Safe to call from any state, including if `start()` never
    /// succeeded. Never sets `.error` — an explicit stop is not a
    /// failure. See `terminateSession(reason:fatal:source:error:)` for
    /// the shared teardown every ending path (this one included) funnels
    /// through exactly once.
    func stop() async {
        DiagnosticTrace.log("SESSION_STOP_REQUESTED", "source=explicit")
        cancelPersonalAIRecovery(reason: "userStopped")
        let wasLiveTranslation = isEnabledIntent && sessionPurpose == .liveTranslation
        await terminateSession(reason: "userRequested", fatal: false, source: "explicitStop", error: nil)
        if wasLiveTranslation {
            await startAutomaticPersonalAIIfNeeded(reason: "liveTranslationStopped")
        }
    }

    /// The ONE teardown path every way a Live Translation session can
    /// end funnels through — explicit user stop, G2 disconnect, a
    /// start()-time failure, or an unrecoverable STT stream failure —
    /// so `LIVE_SESSION_TERMINATED` is always logged exactly once, with
    /// the one true reason, never duplicated and never silently skipped.
    ///
    /// `fatal` is purely a LOGGING/diagnostic distinction here — it does
    /// NOT gate whether teardown happens (teardown is unconditional and
    /// identical either way). The caller is responsible for setting
    /// `state = .error(...)` BEFORE calling this, for any path where
    /// that's appropriate; this function's own `if state == .listening
    /// { state = .idle }` is a no-op once `state` is already `.error`,
    /// exactly mirroring the previous single `stop()`'s own established
    /// "only clears a .listening state" comment.
    ///
    /// Deliberately never called for a translation/display/reply/
    /// provisional-partial failure — those are isolated per-turn
    /// failures with their own local catch blocks (see `processTurn`/
    /// `generateSuggestedReplies`/`settleStreamingChunk`/`displayPartial`),
    /// none of which touch `state` or call this function; only a
    /// genuinely fatal audio/STT/session-level failure reaches here.
    private func terminateSession(reason: String, fatal: Bool, source: String, error: Error?) async {
        let wasListening = state == .listening
        let wasAutomaticPersonalAI = isEnabledIntent && sessionPurpose == .personalAI && isAutomaticPersonalAISession
        let reconnects = await transcriber.reconnectCount
        DiagnosticTrace.log(
            "LIVE_SESSION_TERMINATED",
            "reason=\(reason) "
                + "fatal=\(fatal) "
                + "source=\(source) "
                + "errorType=\(error.map { String(describing: type(of: $0)) } ?? "nil") "
                + "errorMessage=\(error.map { "\($0)" } ?? "nil") "
                + "sttConnected=\(wasListening) "
                + "audioSource=\(audioSource.rawValue) "
                + "conversationProfile=\(conversationProfile.rawValue) "
                + "lastTurnID=\(agentContextStore.session.latestTurn?.id.uuidString ?? "nil") "
                + "finalTranscriptCount=\(sessionMetrics.finalTranscriptCount) "
                + "sttReconnectCount=\(reconnects)"
        )
        await logSessionMetrics()
        if sessionPurpose == .personalAI, isEnabledIntent {
            Self.paLog("G2_PA_SESSION", "ended reason=\(reason) fatal=\(fatal) source=\(source) \(personalAIListeningSnapshot)")
        }
        personalAIAudioWatchdogTask?.cancel()
        personalAIAudioWatchdogTask = nil
        personalAIAudioStalledSince = nil
        isEnabledIntent = false
        DiagnosticTrace.log("SESSION_CANCEL_REQUESTED", "reason=\(reason)")
        consumeTask?.cancel()
        consumeTask = nil
        // Cancel every still-running per-turn pipeline/reply task — a
        // completion after this point must never call `displayPages`
        // again (the transport itself would likely reject it once
        // disconnected/mic-disabled anyway, but this avoids ever
        // attempting it, and avoids leaving orphaned tasks running).
        turnTasks.forEach { $0.cancel() }
        turnTasks.removeAll()
        // A held local reply for a session that is ending must never be
        // displayed by a grace task that hasn't been cancelled yet.
        replyPresentationByTurn.removeAll()
        // Lifecycle boundary (stop / G2 disconnect / fatal STT failure —
        // every path funnels through here, see this function's own doc
        // comment): an armed-but-never-consumed tap must not survive into
        // whatever happens next.
        disarmAskPersonalAI(reason: reason)
        resetUtteranceState()
        await transcriber.stopTranscribing()
        try? await glassesTransport.setMicrophoneEnabled(false)
        // Only clears a `.listening` state — an `.error` set immediately
        // before this call (a fatal-path caller) must stay visible to
        // the user, not be silently overwritten back to `.idle`.
        if state == .listening {
            state = .idle
        }
        if fatal, wasAutomaticPersonalAI, source != "connectionObserver" {
            schedulePersonalAIRecovery(afterFailure: reason)
        }
    }

    /// See `personalAIRecoveryDelay`. Runs from its own task: the caller is
    /// usually the consume task that teardown just cancelled.
    private func schedulePersonalAIRecovery(afterFailure reason: String) {
        if let startedAt = personalAISessionStartedAt,
           Date().timeIntervalSince(startedAt) >= Self.personalAIRecoveryHealthySpan {
            personalAIRecoveryAttempts = 0
        }
        personalAIRecoveryAttempts += 1
        let attempt = personalAIRecoveryAttempts
        // Backoff (1×, 2×, 3×), then a slow steady retry — never a give-up:
        // the automatic session must not wait for a G2 tap to listen again.
        let persistent = attempt > Self.personalAIRecoveryMaxAttempts
        let delay = personalAIRecoveryDelay * (persistent ? Self.personalAIRecoveryPersistentFactor : attempt)
        Self.paLog("G2_PA_RECOVERY", "scheduled attempt=\(attempt) backoffSteps=\(Self.personalAIRecoveryMaxAttempts) persistent=\(persistent) afterReason=\(reason) delayMs=\(delay.components.seconds * 1000 + delay.components.attoseconds / 1_000_000_000_000_000)")
        personalAIRecoveryTask?.cancel()
        personalAIRecoveryTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            self.personalAIRecoveryTask = nil
            guard !self.isEnabledIntent, self.lastKnownGlassesConnectionState == .connected else {
                Self.paLog("G2_PA_RECOVERY", "skipped attempt=\(attempt) enabled=\(self.isEnabledIntent) connected=\(self.lastKnownGlassesConnectionState == .connected)")
                return
            }
            Self.paLog("G2_PA_RECOVERY", "starting attempt=\(attempt)")
            await self.startAutomaticPersonalAIIfNeeded(reason: "recoverAfterFailure")
        }
    }

    /// A deliberate user action (Live Translation start, stop) — the
    /// failure streak is over either way.
    private func cancelPersonalAIRecovery(reason: String) {
        personalAIRecoveryAttempts = 0
        guard let task = personalAIRecoveryTask else { return }
        task.cancel()
        personalAIRecoveryTask = nil
        Self.paLog("G2_PA_RECOVERY", "cancelled reason=\(reason)")
    }

    /// One concise, diagnostic-only summary line at the end of a session
    /// — Section 3's "session health summary" ask. A no-op (logs nothing)
    /// if the session never actually reached `.listening`, so a `stop()`
    /// called on an already-idle/never-started service doesn't spam a
    /// meaningless all-zero line. `finalTurnsPersisted` reuses
    /// `agentContextStore.session.turns.count` directly rather than a
    /// separate counter: a turn only ever stays in `session.turns` if its
    /// translation actually succeeded (a failed/timed-out/cancelled
    /// translation removes its draft turn — see `processTurn`'s catch
    /// blocks), so the current count already IS "how many turns were
    /// actually persisted this session."
    private func logSessionMetrics() async {
        guard state == .listening else { return }
        let duration = sessionStartedAt.map { Date().timeIntervalSince($0) } ?? 0
        let metrics = await currentSessionMetrics()
        DiagnosticTrace.log(
            "CONVERSATION_SESSION_METRICS",
            "duration=\(String(format: "%.1f", duration))s "
                + "audioChunks=\(metrics.audioChunkCount) "
                + "audioBytes=\(metrics.audioByteCount) "
                + "audioGapCount=\(metrics.audioGapCount) "
                + "maxAudioGapMs=\(metrics.audioMaxGapMs) "
                + "audioSuspectedDroppedChunks=\(metrics.audioSuspectedDroppedChunks) "
                + "sttReconnects=\(metrics.sttReconnectCount) "
                + "finalTranscripts=\(metrics.finalTranscriptCount) "
                + "finalTurnsPersisted=\(metrics.finalTurnsPersistedCount) "
                + "translationFailures=\(metrics.translationFailureCount) "
                + "displayFailures=\(metrics.displayFailureCount) "
                + "avgFirstUsefulTranslationMs=\(metrics.avgFirstUsefulTranslationMs) "
                + "medianFirstUsefulTranslationMs=\(metrics.medianFirstUsefulTranslationMs) "
                + "sampleCount=\(metrics.firstUsefulTranslationSamplesMs.count) "
                + "mode=\(sourceLanguageMode.rawValue) "
                + "audioSource=\(audioSource.rawValue)"
        )
    }

    /// A fresh snapshot of this session's reliability counters, right
    /// now — Section 6 testability: tests call this directly rather than
    /// needing to intercept `DiagnosticTrace`'s console output. Fills in
    /// the two fields `sessionMetrics` alone can't hold on its own
    /// (`sttReconnectCount`, an `async` property on the transcriber;
    /// `finalTurnsPersistedCount`, read live from `agentContextStore` —
    /// see `ConversationSessionMetrics`'s own doc comments for why).
    func currentSessionMetrics() async -> ConversationSessionMetrics {
        var snapshot = sessionMetrics
        snapshot.sttReconnectCount = await transcriber.reconnectCount
        snapshot.finalTurnsPersistedCount = agentContextStore.session.turns.count
        return snapshot
    }

    /// Wraps the raw PCM stream from `glassesTransport
    /// .microphonePCMUpdates()` with a passive side-channel that counts
    /// and times chunks as they pass through, purely for
    /// `CONVERSATION_SESSION_METRICS`/audio-reliability diagnostics
    /// (Section 10/17's audio-path audit) — never drops, reorders,
    /// delays, or otherwise touches a single byte on the way to
    /// `transcriber.startTranscribing(pcmUpdates:)`. Never logs raw audio
    /// content, only counts/sizes/timings.
    private func instrumentedPCMStream(_ source: AsyncStream<Data>) -> AsyncStream<Data> {
        AsyncStream { continuation in
            let forwardingTask = Task { [weak self] in
                for await chunk in source {
                    await self?.recordAudioChunk(chunk)
                    continuation.yield(chunk)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in forwardingTask.cancel() }
        }
    }

    /// One PCM chunk's worth of audio-reliability bookkeeping — see the
    /// "Audio-path reliability instrumentation" properties' own doc
    /// comments for the exact fields this updates, and for why a dropped/
    /// suspected chunk count can only ever be an estimate given what the
    /// SDK actually provides. The expected-interval baseline only folds
    /// in "normal" (non-anomalous) gaps, specifically so a real dropout
    /// can never drag the baseline up and hide itself from detection.
    private func recordAudioChunk(_ data: Data) {
        let now = Date()
        sessionMetrics.audioChunkCount += 1
        sessionMetrics.audioByteCount += data.count
        if audioFirstByteAt == nil {
            audioFirstByteAt = now
            DiagnosticTrace.log("AUDIO_FIRST_BYTE_TS", "value=\(now.timeIntervalSince1970)")
            DiagnosticTrace.log("AI_CONVERSATION_AUDIO_FIRST_BYTE", "value=\(now.timeIntervalSince1970)")
        }
        defer { lastAudioChunkAt = now }
        if let stalledSince = personalAIAudioStalledSince {
            personalAIAudioStalledSince = nil
            Self.paLog("G2_PA_AUDIO_RESUMED", "afterMs=\(Int(now.timeIntervalSince(stalledSince) * 1000)) session=\(sessionGeneration)")
        }
        guard let last = lastAudioChunkAt else { return }
        let gapMs = now.timeIntervalSince(last) * 1000
        guard let expected = audioExpectedIntervalMs else {
            audioExpectedIntervalMs = gapMs
            return
        }
        let anomalyThresholdMs = max(expected * 3, 150)
        guard gapMs > anomalyThresholdMs else {
            audioExpectedIntervalMs = expected * 0.9 + gapMs * 0.1
            return
        }
        sessionMetrics.audioGapCount += 1
        sessionMetrics.audioMaxGapMs = max(sessionMetrics.audioMaxGapMs, Int(gapMs))
        // How many expected-interval-sized chunks COULD have fit in this
        // gap beyond the one chunk we actually got — a suspected-drop
        // estimate, not an exact count (see this section's own doc
        // comment).
        let suspected = max(0, Int((gapMs / expected).rounded(.down)) - 1)
        sessionMetrics.audioSuspectedDroppedChunks += suspected
        DiagnosticTrace.log(
            "AUDIO_GAP_DETECTED",
            "gapMs=\(Int(gapMs)) expectedIntervalMs=\(Int(expected)) suspectedDroppedChunks=\(suspected)"
        )
    }

    /// New speech (whether it first arrives as a growing partial, or —
    /// for a transcriber that emits no partials — directly as a final)
    /// must immediately reclaim the live display from reply-browsing:
    /// replies are temporary, assistive UI for the turn that just
    /// finished, not a deliberate look back through history, so they
    /// must never be allowed to block the NEXT turn from showing up. A
    /// deliberate look back through OLDER finalized turns
    /// (`.browsingHistory`) is left completely alone — see `DisplayMode`'s
    /// own doc comment for why the two need different treatment. A no-op
    /// (and safe to call from multiple call sites) when not currently
    /// `.browsingReplies`.
    private func reclaimLiveDisplayIfBrowsingReplies(reason: String) {
        guard case .browsingReplies = displayMode else { return }
        displayMode = .followLive
        DiagnosticTrace.log("DISPLAY_MODE_CHANGED", "mode=followLive reason=\(reason)")
    }

    private func observeConnection() {
        connectionObserverTask = Task { [weak self] in
            guard let self else { return }
            let updates = await self.glassesTransport.connectionStateUpdates()
            for await connectionState in updates {
                // Tracked UNCONDITIONALLY — not gated on `isEnabledIntent`
                // — so `LIVE_START_G2_STATE` always reflects G2's true,
                // current connection state at the moment of a `start()`
                // attempt, never a stale snapshot left over from before
                // this subscription's very first update, or from a prior
                // session's last-known state.
                let wasConnected = self.lastKnownGlassesConnectionState == .connected
                self.lastKnownGlassesConnectionState = connectionState
                if connectionState == .connected, !wasConnected, !self.isEnabledIntent, self.autoStartPersonalAI {
                    await self.startAutomaticPersonalAIIfNeeded(reason: "glassesConnected")
                } else if connectionState == .connected, !wasConnected, !self.isEnabledIntent {
                    // Puts EvenAI's page on G2 so the first tap reaches the
                    // app — see `personalAIIdlePrompt`.
                    do {
                        try await self.glassesTransport.sendText(Self.personalAIIdlePrompt)
                        DiagnosticTrace.log("PERSONAL_AI_IDLE_PROMPT", "shown=yes")
                    } catch {
                        DiagnosticTrace.log("PERSONAL_AI_IDLE_PROMPT", "shown=no error=\(error)")
                    }
                }
                guard self.isEnabledIntent else { continue }
                switch connectionState {
                case .disconnected, .failed(_):
                    await self.terminateSession(reason: "glassesDisconnected", fatal: true, source: "connectionObserver", error: nil)
                case .connected, .connecting, .scanning:
                    break
                }
            }
        }
    }

    /// Tracks G2 touchpad navigation — `followLive` paging and return-to-
    /// live while a session runs, and the single tap at any time (see
    /// `handlePersonalAITap()`). Subscribed once, in `init`, like
    /// `observeConnection()`.
    private func observeNavigation() {
        navigationObserverTask = Task { [weak self] in
            guard let self else { return }
            let events = await self.glassesTransport.navigationEvents()
            for await event in events {
                await self.handleNavigation(event)
            }
        }
    }

    private func handleNavigation(_ event: GlassesNavigationEvent) async {
        switch event {
        case .pageChanged(let index):
            guard isEnabledIntent else { return }
            await applyPageIndexNavigation(index)
        case .returnToLiveRequested:
            guard isEnabledIntent else { return }
            await returnToLive(reason: "returnToLiveRequested")
        case .askPersonalAIRequested:
            await handlePersonalAITap()
        }
    }

    /// The G2 single tap (delivered since the vendored SDK patch — see
    /// Vendor/MentraBluetoothSDK/EVENAI_PATCH.md). No session: starts a
    /// Personal AI session. Live Translation: asks one Personal AI
    /// question inside it. A Personal AI session already running (or
    /// starting) is never started twice — further taps are ignored until
    /// its answer is shown.
    private func handlePersonalAITap() async {
        if isEnabledIntent {
            guard sessionPurpose == .liveTranslation else {
                // The tap does nothing here — if the wearer tapped because the
                // next question got no answer, this line says why it didn't.
                Self.paLog("G2_PA_TAP_IGNORED", "reason=personalAISessionActive \(personalAIListeningSnapshot)")
                return
            }
            await armAskPersonalAI(trigger: "singleTap")
            return
        }
        Self.paLog("G2_PA_TAP_STARTS_SESSION", "reason=noSessionRunning \(personalAIListeningSnapshot)")
        await startPersonalAISession()
    }

    /// Ends a Personal AI session once its one question is answered (or
    /// never asked). Always from its own task: the caller is a turn or
    /// timeout task that teardown cancels.
    private func endPersonalAISessionSoon(reason: String) {
        Task { [weak self] in
            guard let self, self.isEnabledIntent, self.sessionPurpose == .personalAI else { return }
            await self.terminateSession(reason: reason, fatal: false, source: "personalAI", error: nil)
        }
    }

    /// Single-tap "Ask Personal AI" — arms exactly one turn. Only takes
    /// effect while a live session is actually running (`state ==
    /// .listening`): a tap delivered outside that window (e.g. a stray
    /// event during teardown) has no active utterance stream to attach
    /// to, so arming it would just leave a stale, never-consumed flag for
    /// `start()`'s own reset to clean up later — simpler to not arm it at
    /// all. Gives lightweight, non-destructive feedback ("Ask AI…") on
    /// G2's current display — `sendText(_:)` replaces the visible page
    /// exactly as any other display update already does; it does not
    /// touch `agentContextStore`/Glasses Chat history at all, so the next
    /// turn's normal display (Ask AI answer or ordinary translation)
    /// simply replaces it, same as always.
    ///
    /// The question is the WEARER speaking, in their own language — which
    /// the conversation's recognizer (the other person's EN/DE/PL) can't
    /// transcribe: a Ukrainian question came back as unrelated English
    /// words ("Hello"). So arming switches the on-device recognizer to
    /// `askPersonalAILocale` until the question's final arrives (or the arm
    /// ends), and the switch restarts recognition, so speech that was
    /// already in progress before the tap can't become the question. When
    /// the recognizer can't switch (cloud STT, locale unavailable), that
    /// in-progress utterance is remembered and its final is routed as
    /// ordinary conversation instead.
    ///
    /// A repeated tap while armed keeps the existing arm — re-arming would
    /// cut off a question already being spoken. An arm nobody follows
    /// with speech expires after `askPersonalAIArmTimeout`, so a later,
    /// unrelated utterance never becomes a Personal AI question and the
    /// conversation recognizer isn't left in the question locale.
    private func armAskPersonalAI(trigger: String, feedback: String = askPersonalAIArmedFeedback) async {
        guard state == .listening else {
            DiagnosticTrace.log("G2_ASK_AI_ARMED", "ignored reason=sessionNotListening")
            return
        }
        guard !askPersonalAIArmed else {
            DiagnosticTrace.log("G2_ASK_AI_ARMED", "ignored reason=alreadyArmed askID=\(askPersonalAIArmID?.uuidString ?? "none")")
            return
        }
        let armID = UUID()
        askPersonalAIArmed = true
        askPersonalAIArmID = armID
        let switched = (transcriber as? TranscriptionProviderRouter)?.setQuestionLocale(askPersonalAILocale) ?? false
        let speechInProgress = utteranceID != nil
        if switched {
            // Recognition restarted — the pre-tap speech will never
            // finalize, so its partial state must not absorb the question.
            // But its speaker may still be talking: the remainder will
            // arrive as a new utterance right away — see
            // `askPersonalAIPreTapTailDeadline`.
            if speechInProgress {
                let stillTalking = lastPartialAt.map { Date().timeIntervalSince($0) < Self.speakerStillTalkingWithin } ?? false
                resetUtteranceState()
                if stillTalking {
                    askPersonalAIPreTapTailDeadline = Date().addingTimeInterval(Self.askPersonalAIPreTapTailGrace)
                }
            }
            askPersonalAIPreTapUtteranceID = nil
        } else {
            askPersonalAIPreTapUtteranceID = utteranceID
        }
        DiagnosticTrace.log("G2_ASK_AI_ARMED", "askID=\(armID) reason=\(trigger) sttLocaleSwitched=\(switched ? "yes" : "no") preTapSpeech=\(speechInProgress ? (switched ? "discarded" : "excluded") : "none")")
        scheduleAskPersonalAIArmTimeout(armID: armID)
        do {
            try await glassesTransport.sendText(feedback)
        } catch {
            // Purely cosmetic feedback — a failed display update here must
            // never affect whether the armed state itself takes effect.
            DiagnosticTrace.log("G2_ASK_AI_ARMED", "feedbackDisplayFailed error=\(error)")
        }
    }

    /// The one place `askPersonalAIArmed` is ever cleared without being
    /// consumed by a finalized utterance — lifecycle boundaries only
    /// (`start()`, `terminateSession(...)`). Consumption itself (the
    /// success path) is logged separately, at the exact point it happens,
    /// in `prepareAndDispatch(final:)`. A no-op (no log) when nothing was
    /// actually armed, so `start()`/`terminateSession(...)` don't spam a
    /// disarm line on every single session that never used Ask AI at all.
    private func disarmAskPersonalAI(reason: String) {
        guard askPersonalAIArmed else { return }
        DiagnosticTrace.log("G2_ASK_AI_DISARMED", "askID=\(askPersonalAIArmID?.uuidString ?? "none") reason=\(reason)")
        endAskPersonalAIArm()
    }

    /// Clears every piece of arm state and returns the recognizer to the
    /// conversation locale — shared by consumption and every disarm.
    private func endAskPersonalAIArm(restoreConversationLocale: Bool = true) {
        askPersonalAIArmed = false
        askPersonalAIArmID = nil
        askPersonalAIPreTapUtteranceID = nil
        askPersonalAIPreTapTailDeadline = nil
        askPersonalAIPossibleTailUtteranceID = nil
        askPersonalAIQuestionLeadsWithPossibleTail = false
        askPersonalAIArmTimeoutTask?.cancel()
        askPersonalAIArmTimeoutTask = nil
        askPersonalAIQuestionFragments = []
        askPersonalAIQuestionStartedAt = nil
        askPersonalAIQuestionSequence = nil
        askPersonalAIContinuationTask?.cancel()
        askPersonalAIContinuationTask = nil
        // A continuous Personal AI session re-arms right away in the same
        // locale: restoring the conversation locale in between would
        // restart recognition twice per question for nothing.
        if restoreConversationLocale {
            (transcriber as? TranscriptionProviderRouter)?.setQuestionLocale(nil)
        }
    }

    /// One accepted final of the wearer's question. The arm (and the
    /// question-locale recognizer) stays up while fragments are collected —
    /// in a Personal AI session and inside Live Translation alike: a
    /// question cut by a pause otherwise reached Personal AI as a fragment
    /// and got an answer to a different question. A fragment ending in "?"
    /// is a complete question and is sent at once.
    private func collectAskPersonalAIQuestionFragment(_ text: String, turnStartTime: Date, reusedSequence: Int?, possibleTail: Bool = false) {
        if askPersonalAIQuestionFragments.isEmpty {
            askPersonalAIQuestionLeadsWithPossibleTail = possibleTail
            askPersonalAIQuestionStartedAt = turnStartTime
            // The question has begun: the continuation window owns the arm
            // from here, the "no question" timeout no longer applies.
            askPersonalAIArmTimeoutTask?.cancel()
            askPersonalAIArmTimeoutTask = nil
        }
        askPersonalAIQuestionFragments.append(text)
        if let reusedSequence { askPersonalAIQuestionSequence = reusedSequence }
        askPersonalAIContinuationTask?.cancel()
        askPersonalAIContinuationTask = nil
        DiagnosticTrace.log("G2_ASK_AI_QUESTION_FRAGMENT", "askID=\(askPersonalAIArmID?.uuidString ?? "none") index=\(askPersonalAIQuestionFragments.count) textLen=\(text.count) possibleTail=\(possibleTail ? "yes" : "no")")

        let loneTail = askPersonalAIQuestionLeadsWithPossibleTail && askPersonalAIQuestionFragments.count == 1
        guard !text.hasSuffix("?") || loneTail else {
            finishAskPersonalAIQuestion(reason: "questionMark")
            return
        }
        let armID = askPersonalAIArmID
        // A lone possible tail waits longer for the question that may follow it.
        let window = loneTail ? askPersonalAIQuestionContinuationWindow * Self.askPersonalAIPossibleTailWindowFactor : askPersonalAIQuestionContinuationWindow
        // The rest of a question after a pause is a few words; speech that
        // runs on longer is someone else (Live Translation) — the question
        // already collected is then sent instead of waiting out the arm.
        let speechCap = min(askPersonalAIArmTimeout, Self.askPersonalAIContinuationSpeechCap)
        askPersonalAIContinuationTask = Task { [weak self] in
            try? await Task.sleep(for: window)
            guard !Task.isCancelled, let self, self.askPersonalAIArmID == armID else { return }
            // Speech resumed: its final continues the question (and
            // reschedules this window). Bounded, so a final that never
            // comes cannot hold the question forever.
            let deadline = ContinuousClock.now.advanced(by: speechCap)
            while self.utteranceID != nil, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, self.askPersonalAIArmID == armID else { return }
            }
            self.finishAskPersonalAIQuestion(reason: self.utteranceID == nil ? "pauseEnded" : "continuationCapped")
        }
    }

    /// Sends the collected fragments to Personal AI as one question.
    private func finishAskPersonalAIQuestion(reason: String) {
        guard !askPersonalAIQuestionFragments.isEmpty else { return }
        if askPersonalAIQuestionLeadsWithPossibleTail, askPersonalAIQuestionFragments.count > 1 {
            // Speech followed the possible tail: that was the other person's
            // remainder, the question is what came after it.
            askPersonalAIQuestionFragments.removeFirst()
            askPersonalAIQuestionLeadsWithPossibleTail = false
            DiagnosticTrace.log("G2_ASK_AI_UTTERANCE_SKIPPED", "askID=\(askPersonalAIArmID?.uuidString ?? "none") transcript=final reason=preTapTailFollowedByQuestion")
        }
        let automatic = isAutomaticPersonalAISession && sessionPurpose == .personalAI
        if automatic {
            // Automatic session = a conversation partner (user decision
            // 2026-12-09: "everything from two words"). Every utterance of
            // two or more words goes to Personal AI — "Hello how are you"
            // included. When the collected fragments end in an explicit
            // question/request (`isAddressedToPersonalAI`), background speech
            // just before it is still dropped (longest addressed tail).
            let fragments = askPersonalAIQuestionFragments
            let joined = fragments.joined(separator: " ")
            let first: Int
            if let addressedTail = fragments.indices.first(where: { Self.isAddressedToPersonalAI(fragments[$0...].joined(separator: " ")) }) {
                first = addressedTail
                Self.paLog("G2_PA_GATE", "decision=accepted reason=addressed fragments=\(fragments.count) textLen=\(joined.count) session=\(sessionGeneration)")
            } else if Self.passesAutomaticPersonalAIGate(joined) {
                first = 0
                Self.paLog("G2_PA_GATE", "decision=accepted reason=twoOrMoreWords fragments=\(fragments.count) textLen=\(joined.count) session=\(sessionGeneration)")
            } else {
                DiagnosticTrace.log("G2_PERSONAL_AI_IGNORED", "reason=fewerThanTwoWords fragments=\(fragments.count) textHash=\(DiagnosticTrace.safeHash(joined)) text=\"\(joined.prefix(120))\"")
                Self.paLog("G2_PA_GATE", "decision=ignored reason=fewerThanTwoWords fragments=\(fragments.count) textLen=\(joined.count) session=\(sessionGeneration)")
                endAskPersonalAIArm(restoreConversationLocale: false)
                armNextPersonalAIQuestion()
                return
            }
            if first > 0 {
                DiagnosticTrace.log("G2_PERSONAL_AI_IGNORED", "reason=leadingBackgroundSpeech droppedFragments=\(first)")
                askPersonalAIQuestionFragments = Array(fragments[first...])
            }
        }
        let text = askPersonalAIQuestionFragments.joined(separator: " ")
        let fragmentCount = askPersonalAIQuestionFragments.count
        let startedAt = askPersonalAIQuestionStartedAt ?? Date()
        let sequence = askPersonalAIQuestionSequence
        let askID = askPersonalAIArmID
        if Self.isIncompleteAskPersonalAIQuestion(text, completedBy: reason) {
            DiagnosticTrace.log("G2_ASK_AI_DISARMED", "askID=\(askID?.uuidString ?? "none") reason=incompleteQuestion fragments=\(fragmentCount) completedBy=\(reason) textLen=\(text.count)")
            if automatic {
                // Nobody asked for an answer: a lone word in the room is not
                // worth a note over whatever G2 shows.
                endAskPersonalAIArm(restoreConversationLocale: false)
                armNextPersonalAIQuestion()
                return
            }
            let continuous = sessionPurpose == .personalAI
            endAskPersonalAIArm(restoreConversationLocale: !continuous)
            // Continuous session: the note is shown, then the session
            // listens for the question again — no tap.
            showAskPersonalAIIncompleteQuestion(thenListenForNextQuestion: continuous)
            return
        }
        DiagnosticTrace.log("G2_ASK_AI_DISARMED", "askID=\(askID?.uuidString ?? "none") reason=utteranceAccepted fragments=\(fragmentCount) completedBy=\(reason)")
        let continuous = sessionPurpose == .personalAI
        endAskPersonalAIArm(restoreConversationLocale: !continuous)
        lastRecognizedPhrase = text
        DiagnosticTrace.log("SHORT_UTTERANCE_TRACE", "ASK_AI_LANGUAGE_BYPASSED text=\"\(text)\"")
        commitTurn(text: text, languageCode: Self.askPersonalAILanguageCode, isAskAITurn: true, askID: askID, turnStartTime: startedAt, reusedSequence: sequence)
        if continuous {
            // The next question needs no tap: the session listens for it
            // at once (speech during generation is not lost), with no G2
            // feedback — the answer to this question must stay readable.
            armNextPersonalAIQuestion()
        }
    }

    /// Re-arms a continuous Personal AI session for its next question —
    /// silently (no "Personal AI…" over the answer), without switching the
    /// recognizer (it is already in the question locale), and with the
    /// session idle timeout instead of the tap's arm timeout.
    private func armNextPersonalAIQuestion() {
        guard state == .listening, isEnabledIntent, sessionPurpose == .personalAI, !askPersonalAIArmed else { return }
        let armID = UUID()
        askPersonalAIArmed = true
        askPersonalAIArmID = armID
        // No-op when the locale is already the question locale (the normal
        // case); applies it if a provider fallback had reset it.
        _ = (transcriber as? TranscriptionProviderRouter)?.setQuestionLocale(askPersonalAILocale)
        DiagnosticTrace.log("G2_ASK_AI_ARMED", "askID=\(armID) reason=nextQuestion feedback=none")
        scheduleAskPersonalAIArmTimeout(armID: armID, followUp: true)
    }

    /// Expires an arm with no question. A question already being spoken
    /// (an utterance that started after the tap) is waited for, up to
    /// three timeouts in total, so a long question is never cut off.
    private func scheduleAskPersonalAIArmTimeout(armID: UUID, followUp: Bool = false) {
        askPersonalAIArmTimeoutTask?.cancel()
        askPersonalAIArmTimeoutTask = nil
        // The automatic session listens for as long as G2 is connected —
        // no "no question" / idle ending.
        if isAutomaticPersonalAISession, sessionPurpose == .personalAI { return }
        if followUp {
            let armedAt = Date()
            askPersonalAIArmTimeoutTask = Task { [weak self] in
                await self?.runPersonalAISessionIdleTimeout(armID: armID, armedAt: armedAt)
            }
            return
        }
        let timeout = askPersonalAIArmTimeout
        askPersonalAIArmTimeoutTask = Task { [weak self] in
            for attempt in 1...3 {
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled, let self, self.askPersonalAIArmID == armID else { return }
                let questionInProgress = self.utteranceID != nil && self.utteranceID != self.askPersonalAIPreTapUtteranceID
                if questionInProgress, attempt < 3 { continue }
                self.disarmAskPersonalAI(reason: questionInProgress ? "questionTooLong" : "timeout")
                // Previously silent: "Personal AI…" stayed on G2 with nothing
                // after it, and the wearer could only guess and tap again.
                self.showAskPersonalAINoQuestion()
                self.endPersonalAISessionSoon(reason: "personalAINoQuestion")
                return
            }
        }
    }

    /// Ends a continuous Personal AI session once nothing has happened for
    /// `personalAISessionIdleTimeout` since the last shown outcome. Never
    /// while an answer is still being generated, and a question already
    /// being spoken gets the tap's own bounded wait. Silent: the last
    /// answer stays on G2 (no "no question heard" over it).
    private func runPersonalAISessionIdleTimeout(armID: UUID, armedAt: Date) async {
        let idle = personalAISessionIdleTimeout
        var speechExtensions = 0
        while true {
            let quietSince = max(armedAt, lastPersonalAIOutcomeAt ?? armedAt)
            let elapsed = Date().timeIntervalSince(quietSince)
            let remaining = idle - .milliseconds(Int(elapsed * 1000))
            if remaining > .zero {
                try? await Task.sleep(for: remaining)
            } else if personalAIAnswersInFlight > 0 {
                try? await Task.sleep(for: .milliseconds(100))
            } else if utteranceID != nil || !askPersonalAIQuestionFragments.isEmpty, speechExtensions < 2 {
                speechExtensions += 1
                try? await Task.sleep(for: askPersonalAIArmTimeout)
            } else {
                guard !Task.isCancelled, askPersonalAIArmID == armID else { return }
                disarmAskPersonalAI(reason: "sessionIdle")
                endPersonalAISessionSoon(reason: "personalAISessionIdle")
                return
            }
            guard !Task.isCancelled, askPersonalAIArmID == armID else { return }
        }
    }

    /// **Automatic session gate** — see `passesAutomaticPersonalAIGate`:
    /// every utterance of two or more words is sent to Personal AI.
    /// `isAddressedToPersonalAI` (a question word — G2's recognizer adds no
    /// "?" — a question about oneself, "?", a memory command or a direct
    /// request) is the stronger signal used to drop background speech just
    /// before an explicit question.
    /// Personal AI lifecycle diagnostics: `print` (Xcode console) AND the
    /// `personalAI` os.Logger (Console.app, app launched from the home
    /// screen). `message` must carry no personal text — the recognized
    /// question goes to `DiagnosticTrace` only (`G2_PA_REQUEST`).
    static func paLog(_ tag: String, _ message: String) {
        DiagnosticTrace.log(tag, message)
        AppLogger.personalAI.notice("\(tag, privacy: .public) \(message, privacy: .public)")
    }

    /// Milliseconds since the last PCM chunk, or -1 if none this session.
    private var audioAgeMs: Int {
        lastAudioChunkAt.map { Int(Date().timeIntervalSince($0) * 1000) } ?? -1
    }

    /// One line describing whether Personal AI can take the next question.
    private var personalAIListeningSnapshot: String {
        "session=\(sessionGeneration) state=\(state) enabled=\(isEnabledIntent) purpose=\(sessionPurpose.rawValue) automatic=\(isAutomaticPersonalAISession) armed=\(askPersonalAIArmed) fragments=\(askPersonalAIQuestionFragments.count) answersInFlight=\(personalAIAnswersInFlight) audioAgeMs=\(audioAgeMs) audioStalled=\(personalAIAudioStalledSince != nil) followLive=\(followLive) displayState=\(currentTurnDisplayState)"
    }

    private func startPersonalAIAudioWatchdog() {
        personalAIAudioWatchdogTask?.cancel()
        personalAIAudioStalledSince = nil
        let generation = sessionGeneration
        let startedAt = Date()
        personalAIAudioWatchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, self.sessionGeneration == generation,
                      self.isEnabledIntent, self.sessionPurpose == .personalAI else { return }
                let lastAudio = self.lastAudioChunkAt ?? startedAt
                if self.personalAIAudioStalledSince == nil, Date().timeIntervalSince(lastAudio) >= Self.personalAIAudioStallThreshold {
                    self.personalAIAudioStalledSince = lastAudio
                    Self.paLog("G2_PA_AUDIO_STALLED", "noPcmForMs=\(Int(Date().timeIntervalSince(lastAudio) * 1000)) everReceived=\(self.lastAudioChunkAt != nil) \(self.personalAIListeningSnapshot)")
                }
            }
        }
    }

    static func isAddressedToPersonalAI(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.hasSuffix("?") { return true }
        if PersonalQuestionShape.opensWithQuestionWord(trimmed) || PersonalQuestionShape.asksAboutOneself(trimmed) { return true }
        if !CommandInterpreter().interpret(trimmed).isEmpty { return true }
        let firstWord = trimmed.lowercased().split(whereSeparator: { !$0.isLetter && $0 != "'" && $0 != "’" }).first.map(String.init) ?? ""
        return personalAIRequestStarters.contains(firstWord)
    }

    /// The automatic session's gate (user decision 2026-12-09): an explicit
    /// question/request/memory command, or ANY utterance of two or more
    /// words. Only lone words with no "?" ("Окей", "Hello") are ignored —
    /// the same word count `isIncompleteAskPersonalAIQuestion` uses.
    static func passesAutomaticPersonalAIGate(_ text: String) -> Bool {
        if isAddressedToPersonalAI(text) { return true }
        let words = text.split(whereSeparator: \.isWhitespace).filter { $0.contains(where: \.isLetter) || $0.contains(where: \.isNumber) }
        return words.count >= 2
    }

    private static let personalAIRequestStarters: Set<String> = [
        "скажи", "розкажи", "нагадай", "підкажи", "поясни", "назви",
        "tell", "remind", "explain", "name",
        "sag", "sage", "erzähl", "erinnere", "erkläre",
        "powiedz", "przypomnij", "wyjaśnij",
    ]

    /// A fragment, not a question: one word with no "?" (the recognizer adds
    /// no punctuation, so a lone word is almost always a cut-off start or
    /// noise — the physical "Hello" case). Speech still going when the wait
    /// for the rest ran out (`continuationCapped`) no longer refuses a
    /// question already collected: in Live Translation that speech is
    /// usually someone else talking, and refusing left the wearer with no
    /// answer to a complete question.
    static func isIncompleteAskPersonalAIQuestion(_ text: String, completedBy reason: String) -> Bool {
        let words = text.split(whereSeparator: \.isWhitespace).filter { $0.contains(where: \.isLetter) || $0.contains(where: \.isNumber) }
        return words.count < 2 && !text.hasSuffix("?")
    }

    private func showAskPersonalAIIncompleteQuestion(thenListenForNextQuestion: Bool = false) {
        Task { [weak self] in
            guard let self, !self.askPersonalAIArmed else { return }
            if !self.followLive { self.displayMode = .followLive }
            do {
                try await self.glassesTransport.sendText(
                    thenListenForNextQuestion ? Self.personalAISessionIncompleteQuestionFeedback : Self.askPersonalAIIncompleteQuestionFeedback
                )
            } catch {
                DiagnosticTrace.log("G2_ASK_AI_INCOMPLETE", "displayFailed error=\(type(of: error))")
            }
            if thenListenForNextQuestion {
                self.lastPersonalAIOutcomeAt = Date()
                self.armNextPersonalAIQuestion()
            }
        }
    }

    /// Tells the wearer the tap expired without a question. Its own task:
    /// the caller (the arm-timeout task) was just cancelled by the disarm.
    /// Skipped if a newer tap has already armed again — its "Personal AI…"
    /// must stay up.
    private func showAskPersonalAINoQuestion() {
        Task { [weak self] in
            guard let self, !self.askPersonalAIArmed else { return }
            DiagnosticTrace.log("G2_ASK_AI_NO_QUESTION", "shown=yes")
            if !self.followLive {
                self.displayMode = .followLive
            }
            do {
                try await self.glassesTransport.sendText(Self.askPersonalAINoQuestionFeedback)
            } catch {
                DiagnosticTrace.log("G2_ASK_AI_NO_QUESTION", "displayFailed error=\(type(of: error))")
            }
        }
    }

    /// Translates a raw G2 page index into a semantic `DisplayMode`
    /// transition — see `DisplayMode`'s own doc comment for the exact
    /// rapid-speech race this design eliminates versus a prior revision
    /// that inferred intent from what had actually been RENDERED.
    ///
    /// Page 0 is always `.followLive`, by convention — every page set
    /// this class ever sends puts live content there. Any other index is
    /// classified using ONLY `agentContextStore.session` — the logical,
    /// always-consistent source of truth — read FRESH at the exact
    /// moment this runs, never a cached record of what a past
    /// `displayPages(...)` call happened to include: the live/anchor
    /// turn is `agentContextStore.session.latestTurn`; if `index` falls
    /// within that turn's CURRENT reply count (which only ever grows,
    /// never shrinks, within one turn's lifecycle — capped at 3, see
    /// `generateSuggestedReplies`), it's a reply page for that specific
    /// turn+index; anything beyond that is history, anchored to the turn
    /// immediately before it. Entering `.browsingHistory` immediately
    /// renders the correct viewport on demand
    /// (`renderHistoryViewport(anchorTurnID:)`) rather than trusting
    /// whatever (possibly stale or entirely missing) content that G2
    /// page slot already happened to hold.
    private func applyPageIndexNavigation(_ index: Int) async {
        guard index != 0 else {
            guard displayMode != .followLive else { return }
            displayMode = .followLive
            DiagnosticTrace.log("DISPLAY_MODE_CHANGED", "mode=followLive reason=pageChanged index=0")
            await redisplayLiveContent()
            return
        }
        guard let liveTurn = agentContextStore.session.latestTurn else { return }
        // The glanceable layout no longer emits exactly one page per reply
        // (Conversation: a primary page + at most one glosses page;
        // Meeting: a header page + up to three reply pages). Ask the
        // presentation layer how many pages are "reply region" for THIS
        // turn — pages below that boundary are the live turn's reply/gloss
        // content (`.followLive` / `.browsingReplies`); at or beyond it is
        // the trailing history look-back page.
        let replyRegionPages = GlassesPresentationLayer.replyRegionPageCount(
            for: liveTurn, meeting: effectiveDisplayProfile == .meeting
        )
        if index < replyRegionPages {
            let newMode = DisplayMode.browsingReplies(turnID: liveTurn.id, replyIndex: index)
            guard newMode != displayMode else { return }
            displayMode = newMode
            DiagnosticTrace.log(
                "DISPLAY_MODE_CHANGED",
                "mode=browsingReplies turnID=\(liveTurn.id) replyIndex=\(index) reason=pageChanged index=\(index)"
            )
            // No re-render: G2 already navigated itself to a reply page
            // that was genuinely sent — this only updates what THIS
            // class understands that page to mean.
            return
        }
        guard let anchor = previousTurn(before: liveTurn.id) else {
            // Nothing exists before the live turn yet — there is no
            // history to browse to. Hardware shouldn't be able to
            // produce this index in that case (nothing was ever sent
            // there to swipe onto), but staying put is the safe,
            // defensive response if it somehow does.
            return
        }
        let newMode = DisplayMode.browsingHistory(anchorTurnID: anchor.id)
        if newMode != displayMode {
            displayMode = newMode
            DiagnosticTrace.log(
                "DISPLAY_MODE_CHANGED",
                "mode=browsingHistory anchorTurnID=\(anchor.id) reason=pageChanged index=\(index)"
            )
        }
        // Always re-render on entry/re-entry, even if `newMode ==
        // displayMode` already (e.g. two swipes landing on different
        // raw indices that both resolve to the same anchor) — this is
        // exactly what "do not wait for a special history page to be
        // appended; render the best available historical viewport"
        // means: never trust what's already on screen, always push the
        // logically-correct content the instant history is requested.
        await renderHistoryViewport(anchorTurnID: anchor.id)
    }

    /// Renders a single dedicated page for `anchorTurnID`'s content,
    /// straight from `agentContextStore.session` — the on-demand
    /// counterpart to `redisplayLiveContent()`, used the moment
    /// `.browsingHistory` is entered/re-entered. Deliberately
    /// independent of whatever page set the LIVE turn most recently
    /// sent: this always looks up `anchorTurnID` fresh and builds its
    /// page directly, so it can never be blocked by — or racing against
    /// — the live turn's own translation/reply pipeline. A no-op if the
    /// anchor turn has no usable translation yet (matches
    /// `GlassesPresentationLayer`'s existing "no translation, no page"
    /// rule elsewhere).
    private func renderHistoryViewport(anchorTurnID: ConversationTurn.ID) async {
        guard let anchor = agentContextStore.session.turns.first(where: { $0.id == anchorTurnID }) else { return }
        guard let page = GlassesPresentationLayer.historyViewportPage(for: anchor) else { return }
        do {
            try await glassesTransport.displayPages([page])
            DiagnosticTrace.log("REAL_TURN_TRACE", "HISTORY_VIEWPORT_RENDERED anchorTurnID=\(anchorTurnID)")
        } catch {
            sessionMetrics.displayFailureCount += 1
            DiagnosticTrace.log("LIVE_TRACE", "renderHistoryViewport failed: \(error)")
        }
    }

    /// Jumps G2's display straight back to the live turn and re-enables
    /// `followLive` — the shared implementation behind both G2's own
    /// double-tap gesture (`GlassesNavigationEvent.returnToLiveRequested`)
    /// and an equivalent "↓ LIVE" control the iPhone-side UI can offer
    /// (`AIConversationView`). Safe to call even when already following
    /// live (redisplays the freshest content regardless — a harmless,
    /// idempotent refresh).
    func returnToLive() async {
        await returnToLive(reason: "manualReturnToLive")
    }

    private func returnToLive(reason: String) async {
        // Double tap: re-sends the latest turn's pages — never a new
        // generation (no pipeline call from here).
        let latest = agentContextStore.session.latestTurn
        DiagnosticTrace.log("G2_DOUBLE_TAP_REDISPLAY", "reason=\(reason) session=\(sessionGeneration) purpose=\(sessionPurpose.rawValue) displayStateBefore=\(currentTurnDisplayState) latestTurnID=\(latest?.id.uuidString ?? "none") latestIsPersonalAIAnswer=\(latest.map { $0.isAskPersonalAIQuery && $0.suggestedReplies.contains(where: \.isDirectAnswer) } ?? false) regenerates=no")
        DiagnosticTrace.log("DISPLAY_MODE_CHANGED", "mode=followLive reason=\(reason)")
        displayMode = .followLive
        await redisplayLiveContent()
    }

    /// Rebuilds and resends the freshest available content for G2's live
    /// page — called whenever `followLive` transitions back to `true`
    /// (the user returned to the live page, by swiping back to it or by
    /// double-tapping), since any turns that arrived while they were away
    /// were recorded in history but deliberately never pushed to the
    /// display (see the "while not following live, skip the send" guards
    /// in `displayPartial`/`processTurn`/`generateSuggestedReplies`). A
    /// no-op if nothing has ever been translated yet this session.
    private func redisplayLiveContent() async {
        guard let latestTurn = agentContextStore.session.latestTurn else { return }
        let previousTurn = agentContextStore.session.turns.dropLast().last
        let pages = GlassesPresentationLayer.conversationPages(for: latestTurn, previousTurn: previousTurn)
        guard !pages.isEmpty else { return }
        do {
            try await glassesTransport.displayPages(pages)
            DiagnosticTrace.log("REAL_TURN_TRACE", "REDISPLAY_LIVE_CONTENT turnID=\(latestTurn.id) pageCount=\(pages.count)")
        } catch {
            sessionMetrics.displayFailureCount += 1
            DiagnosticTrace.log("LIVE_TRACE", "redisplayLiveContent failed: \(error)")
        }
    }

    /// The turn immediately preceding `turnID` in true chronological
    /// (spoken/appended) order, if any — the "one bounded page of look-
    /// back context" `GlassesPresentationLayer.conversationPages(for:previousTurn:)`
    /// uses. Looked up by id/index rather than assuming `turnID` is
    /// `session.turns.last` — under real concurrency a newer turn may
    /// already have been appended by the time this runs.
    private func previousTurn(before turnID: ConversationTurn.ID) -> ConversationTurn? {
        let turns = agentContextStore.session.turns
        guard let index = turns.firstIndex(where: { $0.id == turnID }), index > 0 else { return nil }
        return turns[index - 1]
    }

    private func consume(_ updates: AsyncThrowingStream<TranscriptionUpdate, Error>) async {
        // Tracks whether at least one update was ever genuinely received
        // this session — the closest thing to "confirmed handshake" this
        // class can observe (see the catch block below): `state` itself
        // becomes `.listening` optimistically, the moment `transcriber
        // .startTranscribing(pcmUpdates:)` RETURNS (before the real STT
        // handshake is necessarily confirmed — `OpenAIRealtimeTranscriber
        // .startTranscribing`/`URLSessionRealtimeTranscriptionSocket
        // .connect()` return as soon as the connection task is resumed,
        // not once it's confirmed live), so a handshake failure that
        // happens moments later, asynchronously, would otherwise surface
        // ONLY as the generic "stopped unexpectedly" message — exactly
        // the same misleading-classification bug `LiveTranslationStartError`
        // exists to fix, just arriving a few hundred milliseconds later
        // than the synchronous `start()`-time failures it already
        // covers. If the very first thing this loop ever sees is a
        // thrown error — no update, partial or final, ever arrived —
        // that's still fundamentally a STARTUP failure from the user's
        // perspective, and gets the same truthful classification.
        var hasReceivedAnyUpdateThisSession = false
        do {
            for try await update in updates {
                hasReceivedAnyUpdateThisSession = true
                // Proves the loop is still pulling from `updates` — this is
                // the ONE place in the whole pipeline where "continuous
                // listening" is either true or it isn't: if this line
                // never logs again after replies for a previous turn
                // displayed, the STT stream itself stalled (or its
                // upstream producer did), not anything in this class's own
                // per-turn task graph — see this class's own doc comment
                // for why neither `handlePartial(_:)` nor
                // `prepareAndDispatch`/`processTurn` can be the cause of
                // that (nothing here awaits any of them).
                DiagnosticTrace.log("NEXT_TRANSCRIPT_ACCEPTED", "sessionState=\(state)")
                switch update {
                case .partial(let text):
                    // Synchronous/cheap — schedules a debounced task and
                    // returns immediately; never blocks this loop from
                    // reading the next update. See `handlePartial(_:)`.
                    handlePartial(text)
                case .final(let text):
                    // TEMPORARY — upstream-path diagnostic. Remove once
                    // root-caused. See DiagnosticTrace.swift.
                    DiagnosticTrace.log("UPSTREAM_TRACE", "TRANSCRIPT_RECEIVED text=\"\(text.prefix(60))\"")
                    // A final always supersedes any still-pending
                    // streaming (partial) work for the same utterance —
                    // translation has absolute priority, and a partial's
                    // job is done the moment the authoritative text
                    // exists. `prepareAndDispatch(final:)` calls
                    // `resetUtteranceState()` immediately, which cancels
                    // both the ticker and any in-flight streaming
                    // translate call.
                    await prepareAndDispatch(final: text)
                }
            }
            // The stream ended without throwing. Ordinarily this means
            // `terminateSession(...)` already asked
            // `transcriber.stopTranscribing()` to end it cleanly
            // (`isEnabledIntent` already `false` by the time that
            // happens — see `terminateSession`'s own ordering) — the
            // fully expected, benign case. `isEnabledIntent` still being
            // `true` here means the stream ended entirely on its own,
            // with no error AND no stop having been requested — worth
            // making visible (a `ContinuousTranscribing` implementation
            // is never supposed to do this unprompted), but deliberately
            // NOT routed through `terminateSession(...)` again: the
            // stream is already gone, so there is nothing left to cancel
            // or tear down — a second full teardown here would just
            // double-call `stopTranscribing()`/`setMicrophoneEnabled
            // (false)` for no reason. A plain, clean transition to
            // `.idle` (identical to the expected case) is the correct,
            // non-duplicated response; the trace line is what makes the
            // anomaly visible for diagnosis.
            if Task.isCancelled {
                DiagnosticTrace.log("TRANSCRIBER_TASK_CANCELLED", "state=\(state) isEnabledIntent=\(isEnabledIntent)")
            } else {
                DiagnosticTrace.log("TRANSCRIBER_STREAM_ENDED", "state=\(state) isEnabledIntent=\(isEnabledIntent)")
            }
            // Automatic Personal AI only (Live Translation unchanged below):
            // leaving `isEnabledIntent` set with a dead stream wedged the
            // loop — auto-start, recovery and reconnect all require
            // `!isEnabledIntent`, and a G2 tap was ignored as "session
            // active". End it as a recoverable failure instead, so
            // `schedulePersonalAIRecovery` restarts listening by itself.
            if !Task.isCancelled, isEnabledIntent, sessionPurpose == .personalAI, isAutomaticPersonalAISession {
                Self.paLog("G2_PA_SESSION", "streamEndedOnItsOwn recovering=yes \(personalAIListeningSnapshot)")
                await terminateSession(reason: "sttStreamEnded", fatal: true, source: "consume", error: nil)
                return
            }
            if state == .listening {
                if isEnabledIntent {
                    DiagnosticTrace.log("UNEXPECTED_SESSION_END", "reason=streamEndedWithoutErrorOrStopRequest")
                }
                state = .idle
            }
        } catch {
            // This is the exact catch that used to unconditionally
            // produce the physical-device symptom ("Live Translation
            // stopped unexpectedly. Try again.") on the FIRST STT
            // hiccup that couldn't be resolved within
            // `OpenAIRealtimeTranscriber`'s (now bounded-with-backoff,
            // previously single-attempt) reconnect budget — by the time
            // this actually throws, that budget is already exhausted,
            // so this really is a fatal, unrecoverable STT failure, not
            // a single blip.
            DiagnosticTrace.log("TRANSCRIBER_STREAM_ERROR", "error=\(error) everReceivedAnUpdate=\(hasReceivedAnyUpdateThisSession)")
            if hasReceivedAnyUpdateThisSession {
                DiagnosticTrace.log("8B_TRACE", "STOP reason=finals stream threw, surfacing as 'stopped unexpectedly': \(error)")
                state = .error("Live Translation stopped unexpectedly. Try again.")
                await terminateSession(reason: "sttStreamFailed", fatal: true, source: "consume", error: error)
            } else {
                // The handshake was never genuinely confirmed — this is a
                // STARTUP failure that simply surfaced a little later
                // than `start()`'s own synchronous catch blocks, so it
                // gets the exact same truthful classification they do,
                // not the generic "stopped unexpectedly" message.
                let classified = LiveTranslationStartError.classifyTranscriberStartFailure(error)
                DiagnosticTrace.log("LIVE_START_FAILED", "stage=\(classified.stage) errorType=\(type(of: error)) errorMessage=\(error)")
                state = .error(classified.userFacingMessage)
                await terminateSession(reason: "startFailed(\(classified.stage),handshakeNeverConfirmed)", fatal: true, source: "consume", error: error)
            }
        }
    }

    /// The FAST half of the pipeline — the only part `consume(_:)`'s loop
    /// ever awaits directly. Empty/duplicate finals are dropped before
    /// ever reaching language resolution; uncertain detection and
    /// Ukrainian speech both produce no turn. Everything from here that
    /// could plausibly be slow (translation, G2 display, reply generation)
    /// is handed off to an independent per-turn `Task` in
    /// `processTurn(_:text:languageCode:turnStartTime:)` — see this
    /// class's own doc comment for why that split is what fixes "hangs on
    /// one phrase and never continues."
    private func prepareAndDispatch(final rawText: String) async {
        let turnStartTime = Date()
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        DiagnosticTrace.log("SHORT_UTTERANCE_TRACE", "RECEIVED raw=\"\(rawText)\" normalized=\"\(text)\"")

        // The final always ends whatever utterance was streaming partials
        // — reuse its already-claimed display-ordering slot (if any) so
        // the eventual translation display participates in the SAME
        // newest-wins ordering as any partial that already showed on
        // screen (see `utteranceSequence`'s doc comment), then clear all
        // partial-streaming state so the NEXT utterance starts fresh.
        let reusedSequence = utteranceSequence
        let finalUtteranceID = utteranceID
        // Whether THIS utterance's provisional page is what G2 shows right
        // now — if the utterance is then dropped (no turn), whatever it
        // covered must come back (see `restoreAskAnswerHiddenByDroppedUtterance`).
        let droppedPageWasOnScreen = finalUtteranceID.map { currentTurnDisplayState == .streaming(utteranceID: $0) } ?? false
        resetUtteranceState()

        guard !text.isEmpty else {
            DiagnosticTrace.log("SHORT_UTTERANCE_TRACE", "REJECTED reason=emptyAfterTrim")
            await restoreAskAnswerHiddenByDroppedUtterance(droppedPageWasOnScreen, reason: "emptyAfterTrim")
            return
        }

        // Root cause of "hello often dropped, retrying never helps": this
        // dedup used to compare against `lastRecognizedPhrase` with no
        // time bound at all — so the FIRST time a short phrase failed
        // downstream, `lastRecognizedPhrase` had already been set to that
        // exact text, and every later, genuinely new attempt at saying the
        // SAME short word was silently treated as "just a duplicate of
        // last time" — forever, since nothing else ever reset it. A real
        // STT double-emission glitch (the actual thing this check exists
        // to catch) always arrives within a second or two of the
        // original; a deliberate new utterance of the same short word
        // minutes (or even seconds) later does not. Bounding the window
        // fixes the false-forever-rejection case while still catching
        // true rapid double-emission.
        let now = Date()
        if let last = lastFinalReceived, last.text.caseInsensitiveCompare(text) == .orderedSame,
           now.timeIntervalSince(last.at) < duplicateSuppressionWindow {
            DiagnosticTrace.log("SHORT_UTTERANCE_TRACE", "DEDUPE_REJECTED text=\"\(text)\" secondsSinceLast=\(now.timeIntervalSince(last.at))")
            await restoreAskAnswerHiddenByDroppedUtterance(droppedPageWasOnScreen, reason: "duplicate")
            return
        }
        DiagnosticTrace.log("SHORT_UTTERANCE_TRACE", "DEDUPE_PASSED text=\"\(text)\"")
        lastFinalReceived = (text, now)
        // Belt-and-suspenders for a transcriber that emits `.final(_:)`
        // with no preceding `.partial(_:)` (`handlePartial(_:)`'s own
        // hook covers the normal streaming case) — genuinely new,
        // non-duplicate speech must reclaim the live display from reply-
        // browsing here too.
        reclaimLiveDisplayIfBrowsingReplies(reason: "newSpeechFinal")

        // Single-tap "Ask Personal AI" — one-shot consumption. Read AND
        // clear together, right here, so this finalized utterance is the
        // ONLY thing that can ever consume an armed tap (a partial never
        // reaches this function at all — see `handlePartial(_:)` vs.
        // `prepareAndDispatch(final:)`). Deliberately BEFORE language
        // resolution: an Ask AI question is very often spoken in the
        // wearer's own language (commonly Ukrainian, which Conversation
        // mode correctly ignores below) — the explicit tap is the intent,
        // not the detected source language.
        //
        // Except the final of speech that was already in progress when the
        // tap arrived (`askPersonalAIPreTapUtteranceID`) — that is the
        // conversation, not the question; it's routed as ordinary speech
        // and the arm stays for the question that follows.
        // A final starting inside the pre-tap-tail window (with or without
        // partials) may be that same remainder — collected, but marked (see
        // `askPersonalAIPreTapTailDeadline`).
        let isUnstreamedPreTapTail = finalUtteranceID == nil && (askPersonalAIPreTapTailDeadline.map { turnStartTime < $0 } ?? false)
        if finalUtteranceID == nil { askPersonalAIPreTapTailDeadline = nil }
        let isPossibleTail = askPersonalAIArmed && ((finalUtteranceID != nil && finalUtteranceID == askPersonalAIPossibleTailUtteranceID) || isUnstreamedPreTapTail)
        if isPossibleTail { askPersonalAIPossibleTailUtteranceID = nil }
        let startedBeforeTap = askPersonalAIArmed && finalUtteranceID != nil && finalUtteranceID == askPersonalAIPreTapUtteranceID
        let isAskAITurn = askPersonalAIArmed && !startedBeforeTap
        let askID = askPersonalAIArmID
        if startedBeforeTap {
            askPersonalAIPreTapUtteranceID = nil
            DiagnosticTrace.log("G2_ASK_AI_UTTERANCE_SKIPPED", "askID=\(askID?.uuidString ?? "none") transcript=final reason=startedBeforeTap textHash=\(DiagnosticTrace.safeHash(text)) textLen=\(text.count)")
        }
        if isAskAITurn {
            DiagnosticTrace.log("G2_ASK_AI_UTTERANCE_ACCEPTED", "askID=\(askID?.uuidString ?? "none") transcript=final hadPartials=\(finalUtteranceID != nil ? "yes" : "no") textHash=\(DiagnosticTrace.safeHash(text)) textLen=\(text.count)")
            // A question asked with a pause arrives as several finals —
            // collected and sent as one (see `collectAskPersonalAIQuestionFragment`).
            collectAskPersonalAIQuestionFragment(text, turnStartTime: turnStartTime, reusedSequence: reusedSequence, possibleTail: isPossibleTail)
            return
        }
        guard sessionPurpose == .liveTranslation else {
            DiagnosticTrace.log("G2_ASK_AI_UTTERANCE_SKIPPED", "transcript=final reason=personalAISessionNotTranslating textHash=\(DiagnosticTrace.safeHash(text))")
            return
        }

        // (An Ask AI question never reaches here: it bypasses
        // `resolveSourceLanguage`/the Auto-lock entirely — see
        // `finishAskPersonalAIQuestion` and `askPersonalAILanguageCode`.)
        let languageCode: String
        do {
            guard let resolved = await resolveSourceLanguage(for: text) else {
                DiagnosticTrace.log("SHORT_UTTERANCE_TRACE", "REJECTED reason=languageUndetectable text=\"\(text)\"")
                await restoreAskAnswerHiddenByDroppedUtterance(droppedPageWasOnScreen, reason: "languageUndetectable")
                return
            }
            lastRecognizedPhrase = text
            DiagnosticTrace.log("SHORT_UTTERANCE_TRACE", "LANGUAGE_ACCEPTED text=\"\(text)\" language=\(resolved)")
            DiagnosticTrace.log("UPSTREAM_TRACE", "LANGUAGE_DETECTED language=\(resolved)")
            guard resolved != Self.ukrainianLanguageCode else {
                DiagnosticTrace.log("UPSTREAM_TRACE", "UKRAINIAN_IGNORED")
                DiagnosticTrace.log("SHORT_UTTERANCE_TRACE", "HANDOFF_REJECTED reason=ukrainian text=\"\(text)\"")
                #if DEBUG
                // Physical G2 trace (structural only — a category label and a
                // one-way hash, never the transcript itself). This is the
                // FIRST possible point of failure in the whole pipeline: a
                // turn rejected here never reaches `generateSuggestedReplies`
                // at all, so NO reply — direct or generic — can ever appear.
                DiagnosticTrace.log("G2_TURN", "rejected reason=ukrainianSource textHash=\(DiagnosticTrace.safeHash(text))")
                #endif
                await restoreAskAnswerHiddenByDroppedUtterance(droppedPageWasOnScreen, reason: "ukrainianSource")
                return
            }
            languageCode = resolved
            DiagnosticTrace.log("UPSTREAM_TRACE", "FOREIGN_LANGUAGE_ACCEPTED language=\(languageCode)")
            DiagnosticTrace.log("SHORT_UTTERANCE_TRACE", "HANDOFF_ACCEPTED text=\"\(text)\" language=\(languageCode)")
        }
        commitTurn(text: text, languageCode: languageCode, isAskAITurn: false, askID: nil, turnStartTime: turnStartTime, reusedSequence: reusedSequence)
    }

    /// **Live Translation: why an answer "needed a double tap".** Every
    /// utterance's partials go to G2 at once (`displayPartial`), before
    /// anyone knows whether its final will be kept. When the final is then
    /// dropped — Ukrainian, undetectable language, duplicate, empty — no
    /// turn is created, so nothing ever replaced that provisional page: G2
    /// stayed on it and the Personal AI answer it had covered came back
    /// only with a double tap (`returnToLive` → `redisplayLiveContent`,
    /// which shows the latest turn — still the answered question). Now the
    /// answer is restored the moment its cover turns out to be nothing.
    /// Scoped to a Personal AI answer: ordinary translation display is
    /// unchanged.
    private func restoreAskAnswerHiddenByDroppedUtterance(_ droppedPageWasOnScreen: Bool, reason: String) async {
        guard droppedPageWasOnScreen, sessionPurpose == .liveTranslation, followLive,
              !askPersonalAIArmed,   // a new question is being asked — never put an old answer up
              let latest = agentContextStore.session.latestTurn,
              latest.isAskPersonalAIQuery, latest.suggestedReplies.contains(where: \.isDirectAnswer)
        else { return }
        DiagnosticTrace.log("G2_ASK_AI_ANSWER_RESTORED", "turnID=\(latest.id) coveredBy=droppedUtterance reason=\(reason)")
        await redisplayLiveContent()
        currentTurnDisplayState = .withReplies(turnID: latest.id, replyCount: latest.suggestedReplies.count)
    }

    /// Creates, records and dispatches one turn — shared by ordinary speech
    /// (`prepareAndDispatch(final:)`) and a completed Personal AI question
    /// (`finishAskPersonalAIQuestion`).
    private func commitTurn(text: String, languageCode: String, isAskAITurn: Bool, askID: UUID?, turnStartTime: Date, reusedSequence: Int?) {
        // Turn id assigned NOW, before any async work, and the turn
        // appended immediately with no translation yet (filled in later
        // via agentContextStore.updateTurn(_:) once the translation task
        // completes). This is what keeps agentContextStore.session.turns
        // in true chronological (spoken) order even though translations
        // can complete out of order under real concurrency, and gives
        // every trace line for this turn a stable id from the very first
        // checkpoint.
        let turn = ConversationTurn.liveConversationTurn(
            originalText: text,
            detectedLanguage: languageCode,
            ukrainianTranslation: nil,
            isAskPersonalAIQuery: isAskAITurn
        )
        DiagnosticTrace.log("TURN_RECEIVED", "id=\(turn.id) text=\"\(text.prefix(60))\" language=\(languageCode)")
        if isAskAITurn {
            DiagnosticTrace.log("G2_ASK_AI_TURN", "askID=\(askID?.uuidString ?? "none") turnID=\(turn.id)")
        }
        DiagnosticTrace.log("AI_CONVERSATION_FINAL", "turnID=\(turn.id) text=\"\(text.prefix(60))\" language=\(languageCode)")
        DiagnosticTrace.log("FINAL_TRANSCRIPT_RECEIVED", "turnID=\(turn.id) text=\"\(text.prefix(60))\"")
        sessionMetrics.finalTranscriptCount += 1
        DiagnosticTrace.log("FINAL_TRANSCRIPT_COUNT", "value=\(sessionMetrics.finalTranscriptCount)")
        DiagnosticTrace.log("LATENCY_TRACE", "STT_FINAL id=\(turn.id) timestamp=\(turnStartTime.timeIntervalSince1970)")
        DiagnosticTrace.log("LATENCY_TRACE", "FINAL_TRANSCRIPT_TS id=\(turn.id) value=\(turnStartTime.timeIntervalSince1970)")
        DiagnosticTrace.log("REAL_TURN_TRACE", "TURN_CREATED id=\(turn.id) originalText=\"\(text.prefix(60))\"")
        DiagnosticTrace.log("UPSTREAM_TRACE", "TURN_CREATED id=\(turn.id)")
        DiagnosticTrace.log("POST_STT_TRACE", "TURN_CREATED id=\(turn.id)")
        agentContextStore.appendTurn(turn)
        // Confirms the listener/dispatch path itself is healthy at the
        // moment this turn was accepted — independent of whether this
        // turn's own translation/replies ever succeed. See
        // `NEXT_TRANSCRIPT_ACCEPTED` (in `consume(_:)`) for the
        // complementary proof that the STT stream itself keeps producing.
        DiagnosticTrace.log("LISTENER_STILL_ACTIVE", "turnID=\(turn.id) sessionState=\(state)")

        let sequence: Int
        if let reusedSequence {
            sequence = reusedSequence
        } else {
            // No partial ever streamed for this utterance (a transcriber
            // that doesn't emit partials, or the very first final of a
            // session) — claim a fresh slot exactly as before.
            turnSequenceCounter += 1
            sequence = turnSequenceCounter
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.processTurn(turn, text: text, languageCode: languageCode, turnStartTime: turnStartTime, sequence: sequence)
        }
        turnTasks.append(task)
    }

    /// Clears every piece of state associated with the utterance currently
    /// streaming partials — called both when that utterance's own final
    /// arrives (it's done, the next one starts fresh) and on `stop()`
    /// (nothing should survive a stopped session). See `utteranceID`'s and
    /// `partialDebounceTask`'s own doc comments for why each field exists.
    private func resetUtteranceState() {
        utteranceTickTask?.cancel()
        utteranceTickTask = nil
        streamingTranslateTask?.cancel()
        streamingTranslateTask = nil
        latestDispatchedStreamingRevision = 0
        streamingBuffer.endUtterance()
        utteranceID = nil
        utteranceSequence = nil
        utteranceLanguageCode = nil
        currentPartialTranscript = nil
        currentPartialTranslation = nil
    }

    /// Language for a JUST-STARTED utterance's partials — deliberately
    /// never runs real detection (`translator.detectedLanguageCode`):
    /// a growing partial's first few words carry too little/unreliable
    /// signal, and detection itself has real latency that would undercut
    /// the entire point of streaming translation. Explicit modes resolve
    /// instantly, as always; Auto mode reuses whatever this session has
    /// already locked onto (`nil` if not locked yet — that utterance's
    /// partials simply show source text only, with no translation, until
    /// its OWN final runs the full `resolveSourceLanguage(for:)` path,
    /// which can lock the session for every utterance after it).
    private func resolveLanguageForNewUtterance() -> String? {
        if let explicitCode = sourceLanguageMode.explicitLanguageCode {
            DiagnosticTrace.log("PARTIAL_LANGUAGE_RESOLVED", "mode=explicit source=\(explicitCode)")
            return explicitCode
        }
        DiagnosticTrace.log("PARTIAL_LANGUAGE_RESOLVED", "mode=auto source=\(autoLockedLanguage ?? "nil")")
        return autoLockedLanguage
    }

    /// Handles one `.partial(_:)` update — see this class's own doc
    /// comment ("Streaming translation") and `AdaptiveStreamingTranslationBuffer`'s
    /// own doc comment for the full design. Entirely synchronous and
    /// cheap: updates `currentPartialTranscript` immediately (local
    /// state, no I/O), feeds the text into `streamingBuffer`, and only if
    /// THAT decides a chunk is ready right now does any translate/display
    /// work get dispatched — most partials, especially during fast
    /// continuous speech, simply update local state and return. Never
    /// awaited by `consume(_:)`'s loop.
    private func handlePartial(_ rawText: String) {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text != currentPartialTranscript else { return }

        if !hasLoggedFirstPartialThisSession {
            hasLoggedFirstPartialThisSession = true
            DiagnosticTrace.log("AI_CONVERSATION_FIRST_PARTIAL", "value=\(Date().timeIntervalSince1970)")
        }

        let now = Date()
        lastPartialAt = now
        if utteranceID == nil {
            // New speech starting: if the user was browsing reply pages
            // for the previous turn, reclaim the live display right now
            // — see this method's own reasoning in
            // `reclaimLiveDisplayIfBrowsingReplies(reason:)`'s doc
            // comment. A deliberate look back through history
            // (`.browsingHistory`) is untouched.
            reclaimLiveDisplayIfBrowsingReplies(reason: "newSpeechPartial")
            let newUtteranceID = UUID()
            utteranceID = newUtteranceID
            if let tailDeadline = askPersonalAIPreTapTailDeadline {
                askPersonalAIPreTapTailDeadline = nil
                if askPersonalAIArmed, now < tailDeadline {
                    // Speech resumed right after the restart: possibly the
                    // rest of the phrase that was being spoken at the tap.
                    askPersonalAIPossibleTailUtteranceID = newUtteranceID
                    DiagnosticTrace.log("G2_ASK_AI_PRE_TAP_TAIL", "askID=\(askPersonalAIArmID?.uuidString ?? "none") utteranceID=\(newUtteranceID.uuidString) handling=heldAsPossibleTail")
                }
            }
            sessionMetrics.utteranceCount += 1
            DiagnosticTrace.log("UTTERANCE_COUNT", "value=\(sessionMetrics.utteranceCount)")
            turnSequenceCounter += 1
            utteranceSequence = turnSequenceCounter
            utteranceLanguageCode = resolveLanguageForNewUtterance()
            currentPartialTranslation = nil
            streamingBuffer.beginUtterance(id: newUtteranceID, now: now)
            utteranceTickTask = Task { [weak self] in
                await self?.runUtteranceTicker(utteranceID: newUtteranceID)
            }
            DiagnosticTrace.log(
                "UTTERANCE_STARTED",
                "id=\(newUtteranceID.uuidString) language=\(utteranceLanguageCode ?? "unresolved")"
            )
        }
        currentPartialTranscript = text
        DiagnosticTrace.log("PARTIAL_TRANSCRIPT_RECEIVED", "text=\"\(text.prefix(60))\"")
        DiagnosticTrace.log("STREAM_BUFFER_UPDATE", "text=\"\(text.prefix(60))\" length=\(text.count)")

        let decision = streamingBuffer.receivePartial(text, now: now)
        handleStreamingDecision(decision, arrivedAt: now)
    }

    /// Runs for the lifetime of one utterance, re-evaluating
    /// `streamingBuffer` every `tickInterval` — the only way a genuine
    /// pause or the max-latency budget can fire a chunk when no NEW
    /// partial has arrived (see `AdaptiveStreamingTranslationBuffer
    /// .tick(now:)`'s doc comment). Exits the moment `utteranceID`
    /// no longer matches (the utterance finalized or was superseded) —
    /// also cancelled directly by `resetUtteranceState()`, this exit
    /// condition is the belt-and-suspenders backstop.
    private func runUtteranceTicker(utteranceID: UUID) async {
        while !Task.isCancelled, self.utteranceID == utteranceID {
            try? await Task.sleep(for: Self.tickInterval)
            guard !Task.isCancelled, self.utteranceID == utteranceID else { return }
            let decision = streamingBuffer.tick(now: Date())
            handleStreamingDecision(decision, arrivedAt: Date())
        }
    }

    /// The one place a `.ready` decision from `streamingBuffer` turns
    /// into actual work — synchronous itself (dispatches a `Task`, never
    /// awaits translation here), so it's safe to call from both
    /// `handlePartial(_:)` (immediate reaction to a new partial) and
    /// `runUtteranceTicker()` (periodic reaction to elapsed time) without
    /// either one blocking. `.wait` is a no-op — most calls, especially
    /// during fast continuous speech, land here.
    private func handleStreamingDecision(_ decision: AdaptiveStreamingTranslationBuffer.Decision, arrivedAt: Date) {
        guard case .ready(let text, let revision) = decision else { return }
        guard let utteranceID, let utteranceSequence else { return }
        // **Personal AI session: no provisional pages.** Root cause of "the
        // answer appears only after a double tap": every utterance's
        // partial was put on G2 as a streaming page (Live Translation's
        // behaviour). In a Personal AI session most speech is then ignored
        // (not addressed to Personal AI) or is the next question — no turn
        // replaced that page, so it covered the answer until a double tap
        // (`returnToLive` → `redisplayLiveContent`) re-sent the latest turn.
        // G2 here shows only Personal AI outcomes; nothing is translated.
        guard sessionPurpose == .liveTranslation else {
            DiagnosticTrace.log("G2_PA_PARTIAL_NOT_DISPLAYED", "session=\(sessionGeneration) utteranceID=\(utteranceID.uuidString) revision=\(revision) displayState=\(currentTurnDisplayState)")
            return
        }
        DiagnosticTrace.log("STREAM_CHUNK_READY", "utteranceID=\(utteranceID.uuidString) revision=\(revision) text=\"\(text.prefix(60))\"")

        // Backpressure favors recency: at most one streaming translate
        // call outstanding per utterance. A newer chunk becoming ready
        // cancels whatever the previous chunk's call was doing — it is
        // never left to keep running unobserved, and it is never queued
        // behind this one either.
        streamingTranslateTask?.cancel()
        latestDispatchedStreamingRevision = revision
        let languageCode = utteranceLanguageCode
        streamingTranslateTask = Task { [weak self] in
            await self?.settleStreamingChunk(
                text: text,
                languageCode: languageCode,
                utteranceID: utteranceID,
                utteranceSequence: utteranceSequence,
                revision: revision,
                chunkReadyAt: arrivedAt
            )
        }
    }

    /// Translates one ready chunk and updates G2 in place — but only
    /// after confirming, BOTH before and after the network round trip,
    /// that nothing newer (a later chunk of the SAME utterance, or that
    /// utterance's own final) has already superseded it. `revision`
    /// (from `AdaptiveStreamingTranslationBuffer`) compared against
    /// `latestDispatchedStreamingRevision` is the authoritative staleness
    /// key within one utterance; `utteranceID` is the authoritative key
    /// across utterances — together they're what
    /// `STREAM_RESULT_DISCARDED_STALE` traces. This is deliberately NOT
    /// `Task.isCancelled` alone: cancelling `streamingTranslateTask` only
    /// marks it cancelled going forward — it can't retroactively un-
    /// happen a translate call whose own delay/network round trip had
    /// already finished microseconds before the newer chunk's
    /// cancellation landed (confirmed by a real test failure during
    /// development: an older, artificially-slow chunk's result still
    /// arrived and was accepted, because the newer chunk hadn't been
    /// dispatched — and hadn't cancelled anything — yet). The revision
    /// comparison has no such timing gap: it's a plain, synchronous
    /// equality check against whatever the LATEST dispatch actually was,
    /// at the exact moment each guard runs.
    private func settleStreamingChunk(
        text: String,
        languageCode: String?,
        utteranceID: UUID,
        utteranceSequence: Int,
        revision: Int,
        chunkReadyAt: Date
    ) async {
        guard self.utteranceID == utteranceID, revision == latestDispatchedStreamingRevision else {
            DiagnosticTrace.log("STREAM_RESULT_DISCARDED_STALE", "reason=supersededBeforeStart utteranceID=\(utteranceID.uuidString) revision=\(revision)")
            return
        }

        guard let languageCode, languageCode != Self.ukrainianLanguageCode else {
            // No language known yet for this utterance (Auto, unlocked)
            // or Ukrainian speech — show the source chunk alone; there is
            // nothing to translate.
            await displayPartial(source: text, translation: nil, utteranceID: utteranceID, utteranceSequence: utteranceSequence)
            return
        }

        let requestStart = Date()
        DiagnosticTrace.log(
            "STREAM_TRANSLATION_REQUEST",
            "utteranceID=\(utteranceID.uuidString) revision=\(revision) language=\(languageCode) text=\"\(text.prefix(60))\""
        )
        DiagnosticTrace.log(
            "LATENCY_TRACE",
            "PARTIAL_TO_TRANSLATION_REQUEST_MS value=\(Int(requestStart.timeIntervalSince(chunkReadyAt) * 1000))"
        )
        var translated: String?
        do {
            translated = try await translateWithTimeout(text, from: languageCode)
            DiagnosticTrace.log(
                "STREAM_TRANSLATION_RESULT",
                "utteranceID=\(utteranceID.uuidString) revision=\(revision) text=\"\(translated?.prefix(60) ?? "nil")\""
            )
        } catch {
            // A failed/timed-out chunk translation is not worth
            // surfacing as an error — this chunk simply shows source-
            // only; the next chunk (or the eventual, always-retried
            // final) tries again. A streaming chunk never blocks on or
            // retries its own failure.
            translated = nil
            DiagnosticTrace.log("LIVE_TRACE", "streaming chunk translation failed/timed out for \"\(text.prefix(60))\": \(error)")
        }
        let translationDoneAt = Date()
        DiagnosticTrace.log(
            "LATENCY_TRACE",
            "PARTIAL_TRANSLATION_LATENCY_MS value=\(Int(translationDoneAt.timeIntervalSince(requestStart) * 1000))"
        )

        guard self.utteranceID == utteranceID, revision == latestDispatchedStreamingRevision else {
            DiagnosticTrace.log("STREAM_RESULT_DISCARDED_STALE", "reason=supersededDuringTranslation utteranceID=\(utteranceID.uuidString) revision=\(revision)")
            return
        }

        currentPartialTranslation = translated
        await displayPartial(source: text, translation: translated, utteranceID: utteranceID, utteranceSequence: utteranceSequence)
        DiagnosticTrace.log(
            "LATENCY_TRACE",
            "PARTIAL_TO_G2_MS value=\(Int(Date().timeIntervalSince(chunkReadyAt) * 1000))"
        )
    }

    /// Updates G2 in place with a provisional (source-only, or source +
    /// partial translation) page — never a `ConversationTurn`, never
    /// persisted anywhere, never sent to Glasses Chat (see this class's
    /// own doc comment on that requirement). Gated by the SAME
    /// sequence-based "has anything newer already displayed" guard the
    /// final-turn pipeline uses (`highestDisplayedTurnSequence`), so a
    /// late-settling partial for an utterance that's already been
    /// superseded — by a newer utterance's own partials, or by its final
    /// — can never clobber what's already on screen.
    private func displayPartial(source: String, translation: String?, utteranceID: UUID, utteranceSequence: Int) async {
        guard utteranceSequence >= highestDisplayedTurnSequence else {
            DiagnosticTrace.log("PARTIAL_DISPLAY_SKIPPED", "reason=staleUtterance(newerAlreadyDisplayed)")
            return
        }
        highestDisplayedTurnSequence = utteranceSequence
        // A newer utterance is now the live display — any older turn's
        // still-held local reply (Phase 3) is stale and must be dropped,
        // exactly as its translation-stage counterpart would be.
        pruneReplyPresentationsOlderThan(utteranceSequence)
        // Conversation Mode: the user has manually navigated G2 away
        // from the live page to review history — never yank it back or
        // overwrite what they're reading with a provisional update.
        // History/state bookkeeping above is untouched; only the actual
        // send to G2 is skipped. `redisplayLiveContent()` catches the
        // display up once they return.
        guard followLive else {
            DiagnosticTrace.log("FOLLOW_LIVE_DISPLAY_SKIPPED", "stage=partial utteranceID=\(utteranceID.uuidString)")
            return
        }
        let page = GlassesPresentationLayer.streamingPage(source: source, translation: translation)
        do {
            try await glassesTransport.displayPages([page])
            currentTurnDisplayState = .streaming(utteranceID: utteranceID)
        } catch {
            sessionMetrics.displayFailureCount += 1
            DiagnosticTrace.log("LIVE_TRACE", "displayPages (partial) failed: \(error)")
        }
    }

    /// Ask Personal AI's own, much shorter counterpart to `processTurn` —
    /// no translation, no translation-only header display. Mirrors exactly
    /// the staleness-claim discipline `processTurn` uses right before
    /// dispatching `generateSuggestedReplies` (claim `highestDisplayedTurnSequence`
    /// synchronously, before any `await`, so two turns racing each other
    /// can't both decide they're the newest), then hands the question to
    /// `personalAIAnswerer` — the shared JARVIS pipeline — and to nothing
    /// else. Unlike an ordinary turn, losing the staleness race to
    /// someone else's speech does not drop it — the wearer explicitly
    /// asked, and the answer is still wanted.
    private func processAskPersonalAITurn(_ turn: ConversationTurn, sequence: Int, turnStartTime: Date) async {
        let turnID = turn.id
        // This is now the newest question: any earlier question's answer
        // that is still being generated will not be shown over it.
        latestAskPersonalAISequence = max(latestAskPersonalAISequence, sequence)
        DiagnosticTrace.log("G2_ASK_AI_CYCLE", "started turnID=\(turnID) sequence=\(sequence) generation=\(sessionGeneration)")
        // An explicit question is never dropped because someone else's
        // speech displayed first — its answer is gated on newer Ask AI
        // answers only (`highestDisplayedAskAISequence`).
        if sequence >= highestDisplayedTurnSequence {
            highestDisplayedTurnSequence = sequence
            pruneReplyPresentationsOlderThan(sequence)
        } else {
            DiagnosticTrace.log("REAL_TURN_TRACE", "ASK_AI_DISPATCH turnID=\(turnID) newerSpeechDisplayed=yes")
        }

        if let personalAIAnswerer {
            let generation = sessionGeneration
            let answerTask = Task { [weak self] in
                guard let self else { return }
                await self.answerAskPersonalAITurn(turn, answerer: personalAIAnswerer, sequence: sequence, turnStartTime: turnStartTime, generation: generation)
            }
            turnTasks.append(answerTask)
            DiagnosticTrace.log("TURN_PIPELINE_RELEASED", "id=\(turnID) reason=askAIDispatchedToPipeline")
            return
        }

        // No Personal AI wired: say so on G2. A suggested-reply generator
        // never answers a Personal AI question in its place.
        DiagnosticTrace.log("G2_PERSONAL_AI_PIPELINE", "noAnswerer turnID=\(turnID)")
        let noAnswerTask = Task { [weak self] in
            guard let self else { return }
            await self.showAskPersonalAINoAnswer(turn: turn, sequence: sequence, reason: "noAnswerer", sessionContinues: false)
            guard !Task.isCancelled else { return }
            self.endPersonalAISessionSoon(reason: "personalAINoAnswerer")
        }
        turnTasks.append(noAnswerTask)
        DiagnosticTrace.log("TURN_PIPELINE_RELEASED", "id=\(turnID) reason=askAINoAnswerer")
    }

    /// **G2 Personal AI → JARVIS pipeline.** The question goes to
    /// `personalAIAnswerer` (the shared `JarvisTurnPipeline`) and its answer
    /// is shown through the SAME presentation as before
    /// (`displayReplyRegion`, a "Personal AI:" block). No suggested-reply
    /// generator runs for this turn and nothing is written to Glasses Chat
    /// — the exchange lives in Personal AI's own "Even G2" conversation.
    ///
    /// The pipeline runs in its own task: a timeout or `stop()` never
    /// cancels it, so the question and its answer are always recorded in
    /// history and memory. What the timeout/stop decide is only whether the
    /// answer is SHOWN: after `repliesTimeout` G2 shows "no answer", and an
    /// answer arriving after its session ended (or a new one began) is not
    /// displayed.
    private func answerAskPersonalAITurn(
        _ turn: ConversationTurn,
        answerer: any PersonalAIQuestionAnswering,
        sequence: Int,
        turnStartTime: Date,
        generation: Int
    ) async {
        let turnID = turn.id
        DiagnosticTrace.log("G2_PERSONAL_AI_PIPELINE", "dispatched turnID=\(turnID) textHash=\(DiagnosticTrace.safeHash(turn.originalText))")
        let question = turn.originalText
        // `textHash` equals the pipeline's own `PERSONAL_AI_G2 … turnHash=`,
        // which carries retrieval (retrieved/semantic counts), facts given to
        // the generator and the provider that actually answered.
        DiagnosticTrace.log("G2_PA_REQUEST", "requestID=\(turnID) session=\(generation) recognized=\"\(question.prefix(160))\"")
        Self.paLog("G2_PA_REQUEST", "stage=begin requestID=\(turnID) textHash=\(DiagnosticTrace.safeHash(question.trimmingCharacters(in: .whitespacesAndNewlines))) textLen=\(question.count) \(personalAIListeningSnapshot)")
        personalAIAnswersInFlight += 1
        defer {
            // Only this session's count — a late answer from an ended
            // session never touches the next one's idle timeout.
            if generation == sessionGeneration {
                personalAIAnswersInFlight = max(0, personalAIAnswersInFlight - 1)
                lastPersonalAIOutcomeAt = Date()
            }
            Self.paLog("G2_PA_LISTENING_STATE", "afterRequestID=\(turnID) \(personalAIListeningSnapshot)")
        }
        let work = Task { await answerer.answerG2Question(question) }
        let outcome = await Self.awaitPersonalAIAnswer(work, timeout: askPersonalAIAnswerTimeout)

        let outcomeLabel: String
        switch outcome {
        case .timedOut: outcomeLabel = "timedOut"
        case .answered(nil): outcomeLabel = "noAnswer"
        case .answered(let answer?): outcomeLabel = "answered provider=\(answer.provider.rawValue) answerLen=\(answer.text.count) answerHash=\(DiagnosticTrace.safeHash(answer.text))"
        }
        Self.paLog("G2_PA_REQUEST", "stage=end requestID=\(turnID) session=\(generation) outcome=\(outcomeLabel)")
        let isCurrentSession = !Task.isCancelled && generation == sessionGeneration && isEnabledIntent
        guard isCurrentSession else {
            DiagnosticTrace.log("G2_PERSONAL_AI_PIPELINE", "notDisplayed turnID=\(turnID) reason=sessionEnded")
            return
        }
        guard sequence >= latestAskPersonalAISequence else {
            DiagnosticTrace.log("G2_PERSONAL_AI_PIPELINE", "notDisplayed turnID=\(turnID) reason=newerQuestionAsked")
            return
        }

        switch outcome {
        case .timedOut:
            DiagnosticTrace.log("G2_PERSONAL_AI_PIPELINE", "timedOut turnID=\(turnID) pipelineContinues=yes")
            await showAskPersonalAINoAnswer(turn: turn, sequence: sequence, reason: "timeout")
        case .answered(nil):
            DiagnosticTrace.log("G2_PERSONAL_AI_PIPELINE", "noAnswer turnID=\(turnID)")
            await showAskPersonalAINoAnswer(turn: turn, sequence: sequence, reason: "emptyAnswer")
        case .answered(let answer?):
            DiagnosticTrace.log("G2_PERSONAL_AI_PIPELINE", "answered turnID=\(turnID) provider=\(answer.provider.rawValue) answerLen=\(answer.text.count)")
            var updatedTurn = turn
            updatedTurn.suggestedReplies = [
                SuggestedReply(originalLanguageText: answer.text, ukrainianText: answer.text, ordering: 0, isDirectAnswer: true)
            ]
            agentContextStore.updateTurn(updatedTurn)
            DiagnosticTrace.log("G2_PA_ANSWER_DISPLAY", "stage=begin requestID=\(turnID) session=\(generation) purpose=\(sessionPurpose.rawValue) automatic=\(isAutomaticPersonalAISession) followLive=\(followLive) displayState=\(currentTurnDisplayState) sequence=\(sequence) highestDisplayed=\(highestDisplayedTurnSequence)")
            let displayed = await displayReplyRegion(
                turn: updatedTurn, sequence: sequence, source: .local,
                isMeeting: effectiveDisplayProfile == .meeting, turnStartTime: turnStartTime,
                graceElapsed: true
            )
            DiagnosticTrace.log("G2_PA_ANSWER_DISPLAY", "stage=end requestID=\(turnID) session=\(generation) result=\(displayed ? "sentToG2" : "notSent") displayState=\(currentTurnDisplayState)")
        }
        // A Personal AI session does NOT end here: it was re-armed for the
        // next question when this one was sent (`armNextPersonalAIQuestion`)
        // and ends on its idle timeout.
    }

    enum PersonalAIAnswerWait: Equatable {
        case answered(PersonalAIQuestionAnswer?)
        case timedOut
    }

    /// Waits for `work` up to `timeout` WITHOUT cancelling it — whichever
    /// comes first resumes the caller; `work` always runs to completion.
    static func awaitPersonalAIAnswer(
        _ work: Task<PersonalAIQuestionAnswer?, Never>,
        timeout: Duration
    ) async -> PersonalAIAnswerWait {
        await withCheckedContinuation { (continuation: CheckedContinuation<PersonalAIAnswerWait, Never>) in
            let once = ResumeOnce(continuation)
            Task { @MainActor in once.resume(.answered(await work.value)) }
            Task { @MainActor in
                try? await Task.sleep(for: timeout)
                once.resume(.timedOut)
            }
        }
    }

    @MainActor
    private final class ResumeOnce {
        private var continuation: CheckedContinuation<PersonalAIAnswerWait, Never>?
        init(_ continuation: CheckedContinuation<PersonalAIAnswerWait, Never>) { self.continuation = continuation }
        func resume(_ value: PersonalAIAnswerWait) {
            continuation?.resume(returning: value)
            continuation = nil
        }
    }

    /// An Ask Personal AI question that ended with nothing to show says so
    /// on G2 — unless a newer Ask AI answer is already up. No-op for an
    /// ordinary turn (no replies there just means the translation stays).
    private func showAskPersonalAINoAnswer(turn: ConversationTurn, sequence: Int, reason: String, sessionContinues: Bool = true) async {
        guard turn.isAskPersonalAIQuery, !Task.isCancelled, sequence > highestDisplayedAskAISequence,
              sequence >= latestAskPersonalAISequence else { return }
        highestDisplayedAskAISequence = sequence
        DiagnosticTrace.log("G2_ASK_AI_NO_ANSWER", "turnID=\(turn.id) reason=\(reason)")
        // This note replaces the screen like the answer would; the display
        // is live again, not still "browsing" under it.
        if !followLive {
            displayMode = .followLive
            DiagnosticTrace.log("DISPLAY_MODE_CHANGED", "mode=followLive reason=askAINoAnswer turnID=\(turn.id)")
        }
        do {
            try await glassesTransport.sendText(sessionContinues && sessionPurpose == .personalAI ? Self.personalAISessionNoAnswerFeedback : Self.askPersonalAINoAnswerFeedback)
        } catch {
            DiagnosticTrace.log("G2_ASK_AI_NO_ANSWER", "turnID=\(turn.id) displayFailed error=\(type(of: error))")
        }
    }

    /// The independent, per-turn pipeline: translation (bounded by
    /// `translationTimeout`) → G2 display (skipped if a newer turn has
    /// already superseded this one) → Glasses Chat persistence (best-
    /// effort, untracked, see below) → suggested-reply generation,
    /// started concurrently with display rather than after it (translation
    /// display must never wait on replies, and replies don't need display
    /// to have finished — they only need the translated turn itself).
    /// Never awaited by `consume(_:)`'s loop — a stuck or slow turn here
    /// can only ever block itself, never any later turn.
    private func processTurn(_ turn: ConversationTurn, text: String, languageCode: String, turnStartTime: Date, sequence: Int) async {
        let turnID = turn.id
        DiagnosticTrace.log("TURN_PROCESSING_STARTED", "turnID=\(turnID) sequence=\(sequence)")

        // Ask Personal AI turns skip translation entirely — translating a
        // question the wearer already understands (very often already in
        // Ukrainian) into Ukrainian is meaningless, and the direct-answer
        // presentation lane doesn't need it: `GlassesPresentationLayer
        // .pages(for:)`'s `isDirectAnswer` branch renders independently of
        // `turn.ukrainianTranslation`. Reply generation (the actual
        // Personal AI answer) is dispatched exactly like an ordinary
        // turn's — same staleness bookkeeping, same `generateSuggestedReplies`.
        if turn.isAskPersonalAIQuery {
            await processAskPersonalAITurn(turn, sequence: sequence, turnStartTime: turnStartTime)
            return
        }

        DiagnosticTrace.log("UPSTREAM_TRACE", "TRANSLATION_START text=\"\(text.prefix(60))\"")
        DiagnosticTrace.log("POST_STT_TRACE", "TRANSLATION_REQUEST_SENT language=\(languageCode)")
        DiagnosticTrace.log("TRANSLATION_TASK_START", "id=\(turnID)")
        let translationStart = Date()
        DiagnosticTrace.log("LATENCY_TRACE", "TRANSLATION_START id=\(turnID)")
        DiagnosticTrace.log("LATENCY_TRACE", "TRANSLATION_START_TS id=\(turnID) value=\(translationStart.timeIntervalSince1970)")
        DiagnosticTrace.log(
            "LATENCY_TRACE",
            "STT_TO_TRANSLATION_START_MS id=\(turnID) value=\(Int(translationStart.timeIntervalSince(turnStartTime) * 1000))"
        )

        let translated: String
        do {
            translated = try await translateWithTimeout(text, from: languageCode)
            let translationDoneAt = Date()
            let translationLatencyMs = Int(translationDoneAt.timeIntervalSince(translationStart) * 1000)
            DiagnosticTrace.log("LATENCY_TRACE", "TRANSLATION_END id=\(turnID)")
            DiagnosticTrace.log("LATENCY_TRACE", "TRANSLATION_DONE_TS id=\(turnID) value=\(translationDoneAt.timeIntervalSince1970)")
            DiagnosticTrace.log("LATENCY_TRACE", "TRANSLATION_LATENCY_MS id=\(turnID) value=\(translationLatencyMs)")
            DiagnosticTrace.log("TRANSLATION_TASK_END", "id=\(turnID)")
            DiagnosticTrace.log("POST_STT_TRACE", "TRANSLATION_RESPONSE_RECEIVED length=\(translated.count)")
            DiagnosticTrace.log("UPSTREAM_TRACE", "TRANSLATION_RESULT text=\"\(translated.prefix(60))\"")
        } catch is CancellationError {
            DiagnosticTrace.log("TRANSLATION_TASK_CANCELLED", "id=\(turnID)")
            // A cancelled turn's pipeline never ran (stop() cancels every
            // tracked task) — leaving its draft turn behind would show a
            // permanently-untranslated entry in history for a session the
            // user explicitly ended.
            agentContextStore.removeTurn(id: turnID)
            DiagnosticTrace.log("TURN_PIPELINE_RELEASED", "id=\(turnID) reason=translationCancelled")
            return
        } catch is TranslationTimeoutError {
            sessionMetrics.translationFailureCount += 1
            DiagnosticTrace.log("TRANSLATION_TASK_TIMEOUT", "id=\(turnID)")
            DiagnosticTrace.log("LIVE_TRACE", "translation timed out for \"\(text.prefix(60))\"")
            DiagnosticTrace.log("UPSTREAM_TRACE", "TRANSLATION_ERROR timeout")
            DiagnosticTrace.log("POST_STT_TRACE", "TRANSLATION_ERROR type=timeout")
            // A failed/timed-out translation leaves no trace in history or
            // on G2 — matches what a fully-synchronous "only append once
            // translation succeeds" pipeline would have done; the early
            // append (see prepareAndDispatch(final:)) exists for ordering
            // and staleness-tracking purposes, not to expose a permanently
            // blank translation to the user.
            agentContextStore.removeTurn(id: turnID)
            DiagnosticTrace.log("TURN_PIPELINE_RELEASED", "id=\(turnID) reason=translationTimeout")
            return
        } catch {
            // Deliberately still logged in full: a translation failure
            // has no other visibility anywhere in this class — `state`
            // stays `.listening` either way, since one failed phrase
            // shouldn't interrupt an otherwise-healthy session.
            sessionMetrics.translationFailureCount += 1
            DiagnosticTrace.log("LIVE_TRACE", "translation failed for \"\(text.prefix(60))\": \(error)")
            DiagnosticTrace.log("UPSTREAM_TRACE", "TRANSLATION_ERROR \(error)")
            DiagnosticTrace.log("POST_STT_TRACE", "TRANSLATION_ERROR type=\(type(of: error)) message=\(error)")
            agentContextStore.removeTurn(id: turnID)
            DiagnosticTrace.log("TURN_PIPELINE_RELEASED", "id=\(turnID) reason=translationFailed")
            return
        }

        let displayText = translated.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !displayText.isEmpty else {
            agentContextStore.removeTurn(id: turnID)
            DiagnosticTrace.log("TURN_PIPELINE_RELEASED", "id=\(turnID) reason=emptyTranslation")
            return
        }

        lastTranslation = displayText
        DiagnosticTrace.log("REAL_TURN_TRACE", "TRANSLATION original=\"\(text.prefix(60))\" lang=\(languageCode) translation=\"\(displayText.prefix(60))\"")
        if !hasLoggedFirstTranslationThisSession {
            hasLoggedFirstTranslationThisSession = true
            DiagnosticTrace.log("AI_CONVERSATION_FIRST_TRANSLATION", "turnID=\(turnID) value=\(Date().timeIntervalSince1970)")
        }

        var translatedTurn = turn
        translatedTurn.ukrainianTranslation = displayText
        agentContextStore.updateTurn(translatedTurn)

        // "Glasses Chat" — persists this turn as a real, LOCAL-FIRST Chat
        // message (see `GlassesChatProvider.appendTurn(originalText:translation:)`
        // — SwiftData-backed, no network call, never blocked by Railway
        // being offline), entirely independent of G2 display: never
        // awaited by this pipeline, never allowed to delay or fail the
        // display below, and deliberately NOT tracked in `turnTasks` (so
        // it isn't cancelled by `stop()` either) — an already-translated
        // turn should still make it into history even if the user stops
        // Live Translation a moment later. `glassesChatProvider` being
        // `nil` (no production wiring, e.g. in a test) means this is
        // simply never attempted — not a failure.
        if let glassesChatProvider {
            Task {
                do {
                    DiagnosticTrace.log("GLASSES_CHAT_TRACE", "APPEND_START turnID=\(turnID)")
                    let chat = try await glassesChatProvider.findOrCreateGlassesChat()
                    _ = try await glassesChatProvider.appendTurn(originalText: text, translation: displayText)
                    DiagnosticTrace.log("GLASSES_CHAT_TRACE", "APPEND_DONE turnID=\(turnID) chatID=\(chat.id)")
                } catch {
                    DiagnosticTrace.log("GLASSES_CHAT_TRACE", "APPEND_FAILED turnID=\(turnID) error=\(error)")
                }
            }
        }

        // Newest-DISPLAYED-turn-wins: deliberately NOT a check against
        // `agentContextStore.session.latestTurn` ("has a newer turn been
        // *spoken*") — under real concurrency, several turns can all be
        // mid-translation at once (each appended the instant its final
        // transcript arrived, well before any of them finish translating),
        // so "a newer turn was spoken" is true almost immediately after
        // ANY rapid back-to-back utterances, even before that newer turn
        // has displayed anything itself. Gating on that would mean an
        // OLDER turn's perfectly legitimate translation gets silently
        // skipped just because a NEWER turn also happens to be in flight
        // — the user could end up seeing NEITHER, worse than the
        // original bug. The correct check is "has a newer turn *already
        // displayed*": `sequence` (assigned in true arrival order) is
        // compared against `highestDisplayedTurnSequence`, which only
        // advances once a turn actually reaches this point. A turn that
        // finishes translating before any newer one has displayed always
        // gets to display; a turn that finishes after a newer one already
        // has correctly defers to it. Claiming the slot synchronously
        // BEFORE awaiting the display call itself (not after it
        // succeeds) is what prevents two turns racing each other into
        // this block from both deciding they're the newest.
        guard sequence >= highestDisplayedTurnSequence else {
            DiagnosticTrace.log("REAL_TURN_TRACE", "DISPLAY_REQUEST skipped turnID=\(turnID) reason=staleTurn(newerTurnAlreadyDisplayed)")
            DiagnosticTrace.log("TURN_PIPELINE_RELEASED", "id=\(turnID) reason=staleBeforeDisplay")
            return
        }
        highestDisplayedTurnSequence = sequence
        pruneReplyPresentationsOlderThan(sequence)

        // Suggested-reply generation starts now, concurrently with the G2
        // display call below — translation display must never wait on
        // replies, and replies don't need display to have finished, only
        // the translated turn itself. `sequence` is threaded through so
        // the reply stage's own staleness guard uses the exact same
        // "has anything newer already displayed" comparison as this one
        // (see `generateSuggestedReplies`'s doc comment for why that
        // consistency matters). Tracked in `turnTasks` so `stop()` can
        // cancel it.
        let replyTask = Task { [weak self] in
            guard let self else { return }
            await self.generateSuggestedReplies(for: translatedTurn, sequence: sequence, turnStartTime: turnStartTime)
        }
        turnTasks.append(replyTask)

        DiagnosticTrace.log("UPSTREAM_TRACE", "DISPLAY_CALLBACK text=\"\(displayText.prefix(60))\"")
        // Header-only pages, plus one bounded page of look-back context
        // (the turn immediately before this one, if any) — see
        // `GlassesPresentationLayer.conversationPages(for:previousTurn:)`'s
        // doc comment for the conversation-timeline design this is part
        // of. `translatedTurn.suggestedReplies` is still empty at this
        // point, so page 0 is just the Source+Ukrainian header.
        let translationPages = GlassesPresentationLayer.conversationPages(
            for: translatedTurn,
            previousTurn: previousTurn(before: turnID)
        )
        DiagnosticTrace.log("REAL_TURN_TRACE", "PAGES stage=translationOnly turnID=\(turnID) count=\(translationPages.count)")
        DiagnosticTrace.log("POST_STT_TRACE", "PRESENTATION_PAGES_CREATED count=\(translationPages.count)")
        DiagnosticTrace.log("DISPLAY_START", "id=\(turnID)")
        let displayCallStart = Date()
        DiagnosticTrace.log("LATENCY_TRACE", "DISPLAY_CALL_START id=\(turnID)")
        // Conversation Mode: never overwrite what the user is manually
        // reviewing — see `displayPartial`'s identical guard.
        guard followLive else {
            DiagnosticTrace.log("FOLLOW_LIVE_DISPLAY_SKIPPED", "stage=translationOnly turnID=\(turnID)")
            DiagnosticTrace.log("TURN_PIPELINE_RELEASED", "id=\(turnID) reason=followLiveDisabled")
            return
        }
        do {
            DiagnosticTrace.log("REAL_TURN_TRACE", "DISPLAY_REQUEST stage=translationOnly turnID=\(turnID)")
            DiagnosticTrace.log("POST_STT_TRACE", "DISPLAY_REQUEST turnID=\(turnID)")
            try await glassesTransport.displayPages(translationPages)
            currentTurnDisplayState = .translated(turnID: turnID)
            DiagnosticTrace.log("AI_CONVERSATION_DISPLAY", "turnID=\(turnID) value=\(Date().timeIntervalSince1970)")
            DiagnosticTrace.log("REAL_TURN_TRACE", "DISPLAY_DONE stage=translationOnly turnID=\(turnID)")
            DiagnosticTrace.log("DISPLAY_END", "id=\(turnID)")
            DiagnosticTrace.log("TURN_TRANSLATION_DISPLAYED", "turnID=\(turnID)")
            // The final always wins over any provisional streaming chunk
            // — by this point `resetUtteranceState()` (called at the top
            // of `prepareAndDispatch(final:)`) has already cancelled any
            // in-flight streaming translate/ticker work for this
            // utterance, so this is the authoritative, terminal display
            // for it.
            DiagnosticTrace.log("STREAM_FINAL_COMMIT", "turnID=\(turnID) text=\"\(displayText.prefix(60))\"")
            let now = Date()
            DiagnosticTrace.log("LATENCY_TRACE", "DISPLAY_CALL_END id=\(turnID)")
            DiagnosticTrace.log("LATENCY_TRACE", "TRANSLATION_DISPLAY_TS id=\(turnID) value=\(now.timeIntervalSince1970)")
            DiagnosticTrace.log(
                "LATENCY_TRACE",
                "TRANSLATION_TO_DISPLAY_MS id=\(turnID) value=\(Int(now.timeIntervalSince(translationStart) * 1000))"
            )
            DiagnosticTrace.log(
                "LATENCY_TRACE",
                "TRANSLATION_DISPLAY_LATENCY_MS id=\(turnID) value=\(Int(now.timeIntervalSince(displayCallStart) * 1000))"
            )
            let endToEndMs = Int(now.timeIntervalSince(turnStartTime) * 1000)
            DiagnosticTrace.log("LATENCY_TRACE", "END_TO_END_TRANSLATION_MS id=\(turnID) value=\(endToEndMs)")
            sessionMetrics.recordFirstUsefulTranslationSample(endToEndMs)
        } catch {
            // Same reasoning as the translation catch above — displaying
            // this has no other visibility.
            sessionMetrics.displayFailureCount += 1
            DiagnosticTrace.log("LIVE_TRACE", "displayPages failed for \"\(displayText.prefix(60))\": \(error)")
            DiagnosticTrace.log("REAL_TURN_TRACE", "DISPLAY_REQUEST failed stage=translationOnly turnID=\(turnID) error=\(error)")
        }
        DiagnosticTrace.log("TURN_PIPELINE_RELEASED", "id=\(turnID) reason=translationDisplayComplete")
    }

    /// Resolves the source language for one final transcript — the single
    /// choke point `prepareAndDispatch(final:)` calls instead of
    /// `translator.detectedLanguageCode(for:)` directly, so every mode
    /// (explicit and Auto, locked and unlocked) goes through one place.
    ///
    /// - Explicit (`.en`/`.de`/`.pl`): returns the selected code
    ///   immediately — no detection call at all, hence no detection
    ///   latency, and no chance of a short phrase being misdetected: the
    ///   user has told us what language this is.
    /// - Auto, not yet locked this session: runs real detection and, if it
    ///   confidently lands on one of the primary languages, locks the
    ///   session to it. A confident detection of some other language (or
    ///   Ukrainian) still translates that one turn normally but does not
    ///   start a lock — only detections of en/de/pl are treated as strong
    ///   enough evidence to anchor an entire session's language.
    /// - Auto, locked: text matching `CommonShortUtterances` (the same
    ///   curated "hello"/"yes"/"no"/"okay"-class table
    ///   `AppleLanguageTranslator` uses, measured against the real
    ///   recognizer to carry weak/misleading signal) always reuses the
    ///   lock, skipping detection entirely — both correctness (matches
    ///   the product requirement that these must never flip the
    ///   session's language) and latency (nothing to gain from running
    ///   detection on a word confirmed too weak to trust anyway).
    ///   Deliberately NOT a generic "is this text short" heuristic: e.g.
    ///   "Guten Tag" is only two words but a perfectly confident,
    ///   unambiguous detection (~0.97 confidence) that a locked session
    ///   legitimately needs to be able to switch to — only text that's
    ///   actually in the curated table counts as "ambiguous" here.
    ///
    ///   Anything else runs real detection, and — critically — a
    ///   *confident, non-nil* result is always trusted for what it
    ///   actually says, never silently forced back onto the lock: a
    ///   result of `nil` (undetectable) falls back to the lock (nothing
    ///   else to go on); a result equal to the lock is a no-op; a result
    ///   that's a *different primary* language (en/de/pl) switches the
    ///   session's lock; a result that's anything else — Ukrainian, or a
    ///   genuinely different language entirely — is returned as-is
    ///   without touching the lock at all. That last case is what keeps
    ///   Ukrainian speech correctly filtered downstream even mid-session.
    private func resolveSourceLanguage(for text: String) async -> String? {
        let result = await computeSourceLanguage(for: text)
        // Single, unavoidable exit point for the trace the product asked
        // for — every one of `computeSourceLanguage(for:)`'s several
        // return statements funnels through here, so this can't be
        // accidentally skipped by a future return added to that function.
        let mode = sourceLanguageMode.explicitLanguageCode != nil ? "explicit" : "auto"
        DiagnosticTrace.log("FINAL_LANGUAGE_RESOLVED", "mode=\(mode) source=\(result ?? "nil")")
        return result
    }

    private func computeSourceLanguage(for text: String) async -> String? {
        if let explicitCode = sourceLanguageMode.explicitLanguageCode {
            DiagnosticTrace.log("LANGUAGE_EXPLICIT_USED", "language=\(explicitCode) text=\"\(text.prefix(60))\"")
            return explicitCode
        }

        guard let locked = autoLockedLanguage else {
            let detected = await translator.detectedLanguageCode(for: text)
            DiagnosticTrace.log("LANGUAGE_AUTO_DETECTED", "detected=\(detected ?? "nil") text=\"\(text.prefix(60))\"")
            if let detected, Self.primarySourceLanguages.contains(detected) {
                autoLockedLanguage = detected
                DiagnosticTrace.log("LANGUAGE_AUTO_LOCKED", "language=\(detected) text=\"\(text.prefix(60))\"")
            }
            return detected
        }

        if CommonShortUtterances.isAmbiguous(text) {
            DiagnosticTrace.log("LANGUAGE_AUTO_REUSED", "language=\(locked) reason=ambiguousShortUtterance text=\"\(text.prefix(60))\"")
            return locked
        }

        let detected = await translator.detectedLanguageCode(for: text)
        DiagnosticTrace.log("LANGUAGE_AUTO_DETECTED", "detected=\(detected ?? "nil") text=\"\(text.prefix(60))\"")

        guard let detected else {
            // Physical G2 trace fix (STEP 1): `NLLanguageRecognizer`'s
            // confidence can genuinely fall under threshold for a short
            // Cyrillic phrase (proven physically: "Як тебе звати" — see
            // this file's own investigation notes on the physical-retest
            // pipeline). Reusing a non-Cyrillic locked language here is
            // exactly that bug: a Ukrainian utterance silently inheriting
            // an earlier English/German/Polish lock and being processed
            // under the wrong language for the rest of the pipeline.
            // Cyrillic script alone is a cheap, unambiguous signal the
            // locked language (always en/de/pl — see `primarySourceLanguages`)
            // cannot be right, independent of the recognizer's own
            // confidence. Mirrors the "confident non-primary detection"
            // branch below exactly: trusted for THIS turn only, the lock
            // itself is left untouched — never "uk" as a NEW lock, since
            // Ukrainian must never anchor an Auto session (there is
            // nothing to translate Ukrainian into Ukrainian for).
            if CyrillicScript.isPresent(in: text) {
                DiagnosticTrace.log("LANGUAGE_AUTO_CYRILLIC_OVERRIDE", "from=\(locked) reason=undetectableButCyrillic text=\"\(text.prefix(60))\"")
                return Self.ukrainianLanguageCode
            }
            DiagnosticTrace.log("LANGUAGE_AUTO_REUSED", "language=\(locked) reason=undetectable text=\"\(text.prefix(60))\"")
            return locked
        }
        if detected == locked {
            DiagnosticTrace.log("LANGUAGE_AUTO_REUSED", "language=\(locked) reason=sameLanguage text=\"\(text.prefix(60))\"")
            return locked
        }
        if Self.primarySourceLanguages.contains(detected) {
            autoLockedLanguage = detected
            DiagnosticTrace.log("LANGUAGE_AUTO_SWITCHED", "from=\(locked) to=\(detected) text=\"\(text.prefix(60))\"")
            return detected
        }
        // A confident detection of something other than a primary source
        // language (most commonly Ukrainian) — trust it for this turn,
        // leave the session's lock untouched.
        return detected
    }

    /// Best-effort — runs independently of every other turn's processing,
    /// concurrently with that same turn's own G2 display call (see
    /// `processTurn(_:text:languageCode:turnStartTime:)`). `turn` was
    /// already appended (and updated with its translation) in
    /// `agentContextStore` before this is ever called; a thrown error, a
    /// timeout, or cancellation here just leaves `suggestedReplies` empty,
    /// per the product requirement that a reply-generation failure must
    /// never hide the turn's own translation.
    ///
    /// `recentTurns` excludes `turn` by id (not by array position — this
    /// runs concurrently with later turns' own processing, so a later
    /// turn may already have been appended by the time this reads
    /// `agentContextStore.session.turns`) and is oldest-first, matching
    /// `SuggestedReplyContext`'s documented convention — the same ordering
    /// `agentContextStore.session.turns` is now guaranteed to hold at all
    /// times, since turns are appended in `prepareAndDispatch(final:)`,
    /// strictly in arrival order, independent of how fast any individual
    /// turn's translation completes.
    ///
    /// Automatically updates G2 with the suggested replies once generation
    /// completes — this used to require the user to swipe/press a button
    /// on the glasses to ever see them at all. `GlassesPresentationLayer
    /// .pages(for:)` (unified — see that type's doc comment) now produces
    /// one page per reply, each one carrying the SAME Source+Ukrainian
    /// header the initial translation-only display already showed, so
    /// this update adds a reply section below the header without ever
    /// making the translation itself disappear.
    ///
    /// Guards, right before updating G2's display, using the exact same
    /// sequence-based "has anything newer already displayed" comparison
    /// `processTurn(_:text:languageCode:turnStartTime:sequence:)` uses for
    /// the translation stage — deliberately NOT
    /// `agentContextStore.session.latestTurn?.id == turn.id` (what this
    /// used to compare against): that compares against "has a newer turn
    /// been *spoken*", which is too aggressive here for the same reason it
    /// was for translation display — a newer turn B can already be
    /// `latestTurn` while still mid-translation (or after B's own
    /// translation fails/times out and is removed), in which case turn A's
    /// perfectly good, already-generated replies would be silently
    /// discarded even though B never displayed anything at all, leaving
    /// the user looking at A's translation with no replies forever. The
    /// sequence comparison only defers to B once B has *actually
    /// displayed* something. The turn's own `suggestedReplies` are still
    /// recorded in `agentContextStore` either way (visible in Chat/
    /// history), only the G2 *display* update is skipped when stale.
    private func generateSuggestedReplies(for turn: ConversationTurn, sequence: Int, turnStartTime: Date) async {
        guard !Task.isCancelled else { return }
        // A G2 Personal AI question is answered only by the JARVIS pipeline
        // (`answerAskPersonalAITurn`) — never by a suggested-reply
        // generator. Checked before anything (including
        // `REPLIES_GENERATION_STARTED`) so no generator can start for it.
        guard !turn.isAskPersonalAIQuery else {
            DiagnosticTrace.log("G2_PERSONAL_AI_PIPELINE", "suggestedRepliesBlocked turnID=\(turn.id)")
            return
        }
        let turnID = turn.id
        DiagnosticTrace.log("REPLIES_GENERATION_STARTED", "turnID=\(turnID)")
        #if DEBUG
        // Physical G2 trace — proves the turn actually reached reply
        // generation at all (the complementary "rejected" marker lives at
        // the Ukrainian-source gate in `handleFinalTranscript`, the only
        // earlier point a turn can be dropped before this). Structural
        // only: language code and a one-way hash, never the transcript.
        DiagnosticTrace.log("G2_TURN", "received turnID=\(turnID) detectedLanguage=\(turn.detectedLanguage ?? "nil") textHash=\(DiagnosticTrace.safeHash(turn.originalText))")
        // Multi-turn lifecycle forensic (restored-baseline acceptance
        // investigation) — content-free: turn identity and its display
        // ordering revision only. Lets four consecutive physical turns be
        // proven independent (four START/REQUEST/RESULT triples, four
        // distinct turnIDs, never a repeated or skipped one) directly from
        // a device console capture, without relying on reply wording.
        DiagnosticTrace.log("G2_TURN_START", "turnID=\(turnID) revision=\(sequence)")
        #endif

        DiagnosticTrace.log("POST_STT_TRACE", "SUGGESTED_REPLIES_START turnID=\(turnID)")
        DiagnosticTrace.log("SUGGESTED_REPLIES_START", "turnID=\(turnID)")
        DiagnosticTrace.log("REPLIES_TASK_START", "id=\(turnID)")
        DiagnosticTrace.log("AI_CONVERSATION_REPLY_START", "turnID=\(turnID) value=\(Date().timeIntervalSince1970)")
        let repliesStart = Date()
        DiagnosticTrace.log("LATENCY_TRACE", "REPLIES_START id=\(turnID)")
        DiagnosticTrace.log("LATENCY_TRACE", "REPLIES_REQUEST_START_TS id=\(turnID) value=\(repliesStart.timeIntervalSince1970)")
        // Bounded to the minimum history genuinely useful for reply
        // relevance (matches the backend's own MAX_RECENT_TURNS/
        // MAX_CONTEXT_ITEMS caps — see suggestedReplies/routes.js) —
        // trimmed further than "everything ever spoken" specifically to
        // keep the request small (and therefore fast): reply relevance
        // depends overwhelmingly on the last few turns, not the full
        // session history.
        let context = SuggestedReplyContext(
            recentTurns: Array(agentContextStore.session.turns.filter { $0.id != turnID }.suffix(4)),
            contextItems: agentContextStore.session.contextItems
        )
        #if DEBUG
        // Multi-turn lifecycle forensic — see `G2_TURN_START`'s own
        // comment. `requestID` is currently always `turnID` itself (one
        // local generation attempt per turn); kept as its own field so a
        // future multi-request-per-turn tier (e.g. a re-enabled remote
        // pass) can populate it distinctly without changing this schema.
        DiagnosticTrace.log("G2_GENERATION_REQUEST", "turnID=\(turnID) requestID=\(turnID) tier=local")
        #endif
        let replies: [SuggestedReply]
        do {
            replies = try await generateRepliesWithTimeout(for: turn, context: context)
            let repliesDoneAt = Date()
            let repliesLatencyMs = Int(repliesDoneAt.timeIntervalSince(repliesStart) * 1000)
            DiagnosticTrace.log("LATENCY_TRACE", "REPLIES_END id=\(turnID)")
            DiagnosticTrace.log("LATENCY_TRACE", "REPLIES_RESPONSE_TS id=\(turnID) value=\(repliesDoneAt.timeIntervalSince1970)")
            DiagnosticTrace.log("LATENCY_TRACE", "REPLIES_LATENCY_MS id=\(turnID) value=\(repliesLatencyMs)")
            DiagnosticTrace.log("LATENCY_TRACE", "REPLIES_GENERATION_LATENCY_MS id=\(turnID) value=\(repliesLatencyMs)")
            DiagnosticTrace.log("REPLIES_TASK_END", "id=\(turnID)")
            DiagnosticTrace.log("REPLIES_GENERATION_FINISHED", "turnID=\(turnID) count=\(replies.count)")
            DiagnosticTrace.log("AI_CONVERSATION_REPLY_RESULT", "turnID=\(turnID) outcome=success count=\(replies.count)")
            #if DEBUG
            DiagnosticTrace.log("G2_GENERATION_RESULT", "turnID=\(turnID) requestID=\(turnID) tier=local accepted=yes reason=current")
            #endif
        } catch is CancellationError {
            DiagnosticTrace.log("REPLIES_TASK_CANCELLED", "id=\(turnID)")
            DiagnosticTrace.log("REPLIES_GENERATION_FINISHED", "turnID=\(turnID) reason=cancelled")
            DiagnosticTrace.log("AI_CONVERSATION_REPLY_RESULT", "turnID=\(turnID) outcome=cancelled")
            DiagnosticTrace.log("TURN_PIPELINE_RELEASED", "id=\(turnID) reason=repliesCancelled")
            #if DEBUG
            DiagnosticTrace.log("G2_GENERATION_RESULT", "turnID=\(turnID) requestID=\(turnID) tier=local accepted=no reason=cancelled")
            #endif
            return
        } catch is RepliesTimeoutError {
            DiagnosticTrace.log("REPLIES_TASK_TIMEOUT", "id=\(turnID)")
            DiagnosticTrace.log("LIVE_TRACE", "suggested-reply generation timed out for turnID=\(turnID)")
            DiagnosticTrace.log("REPLIES_GENERATION_FINISHED", "turnID=\(turnID) reason=timeout")
            DiagnosticTrace.log("AI_CONVERSATION_REPLY_RESULT", "turnID=\(turnID) outcome=timeout")
            DiagnosticTrace.log("TURN_PIPELINE_RELEASED", "id=\(turnID) reason=repliesTimeout")
            #if DEBUG
            DiagnosticTrace.log("G2_GENERATION_RESULT", "turnID=\(turnID) requestID=\(turnID) tier=local accepted=no reason=timeout")
            #endif
            await showAskPersonalAINoAnswer(turn: turn, sequence: sequence, reason: "timeout")
            return
        } catch let unavailable as LocalReplyUnavailableError {
            // Distinct from every other failure below: the local
            // provider itself isn't usable right now (device ineligible,
            // Apple Intelligence disabled, model not ready, or — pre-iOS
            // 26 — not supported at all). Never a session error, never a
            // fallback to any backend — just a truthful UI notice, and
            // this turn simply has no replies.
            repliesUnavailableReason = unavailable.userFacingMessage
            DiagnosticTrace.log("REPLIES_LOCAL_PROVIDER_UNAVAILABLE", "turnID=\(turnID) reason=\(unavailable.reason)")
            DiagnosticTrace.log("REPLIES_GENERATION_FINISHED", "turnID=\(turnID) reason=localUnavailable")
            DiagnosticTrace.log("AI_CONVERSATION_REPLY_RESULT", "turnID=\(turnID) outcome=localUnavailable reason=\(unavailable.reason)")
            DiagnosticTrace.log("TURN_PIPELINE_RELEASED", "id=\(turnID) reason=repliesLocalUnavailable")
            #if DEBUG
            DiagnosticTrace.log("G2_GENERATION_RESULT", "turnID=\(turnID) requestID=\(turnID) tier=local accepted=no reason=localUnavailable(\(unavailable.reason))")
            #endif
            await showAskPersonalAINoAnswer(turn: turn, sequence: sequence, reason: "localUnavailable")
            return
        } catch {
            DiagnosticTrace.log("LIVE_TRACE", "suggested-reply generation failed: \(error)")
            DiagnosticTrace.log("REAL_TURN_TRACE", "REPLIES failed turnID=\(turnID) error=\(error)")
            DiagnosticTrace.log("POST_STT_TRACE", "SUGGESTED_REPLIES_RESULT turnID=\(turnID) error type=\(type(of: error)) message=\(error)")
            DiagnosticTrace.log("SUGGESTED_REPLIES_RESULT", "turnID=\(turnID) error type=\(type(of: error)) message=\(error)")
            #if DEBUG
            DiagnosticTrace.log("G2_GENERATION_RESULT", "turnID=\(turnID) requestID=\(turnID) tier=local accepted=no reason=error(\(type(of: error)))")
            #endif
            DiagnosticTrace.log("REPLIES_GENERATION_FINISHED", "turnID=\(turnID) reason=error")
            DiagnosticTrace.log("AI_CONVERSATION_REPLY_RESULT", "turnID=\(turnID) outcome=error errorType=\(type(of: error))")
            DiagnosticTrace.log("TURN_PIPELINE_RELEASED", "id=\(turnID) reason=repliesFailed")
            await showAskPersonalAINoAnswer(turn: turn, sequence: sequence, reason: "error")
            return
        }
        guard !Task.isCancelled else {
            DiagnosticTrace.log("REPLIES_TASK_CANCELLED", "id=\(turnID)")
            DiagnosticTrace.log("TURN_PIPELINE_RELEASED", "id=\(turnID) reason=repliesCancelledAfterCompletion")
            return
        }
        // A successful generation proves the local provider IS usable
        // right now — clears any stale "unavailable" notice from an
        // earlier turn this session (e.g. the model finished downloading
        // mid-session).
        repliesUnavailableReason = nil

        var updatedTurn = turn
        // Capped here regardless of what the generator returned — G2's
        // display constraint is enforced at this one choke point, not
        // trusted to every possible generator.
        updatedTurn.suggestedReplies = Array(replies.prefix(3))
        DiagnosticTrace.log("REAL_TURN_TRACE", "REPLIES turnID=\(turnID) rawCount=\(replies.count) cappedCount=\(updatedTurn.suggestedReplies.count)")
        DiagnosticTrace.log("POST_STT_TRACE", "SUGGESTED_REPLIES_RESULT turnID=\(turnID) count=\(updatedTurn.suggestedReplies.count)")
        DiagnosticTrace.log("SUGGESTED_REPLIES_RESULT", "id=\(turnID) count=\(updatedTurn.suggestedReplies.count)")
        agentContextStore.updateTurn(updatedTurn)

        let isCurrentAskAIAnswer = turn.isAskPersonalAIQuery && sequence > highestDisplayedAskAISequence
        guard sequence >= highestDisplayedTurnSequence || isCurrentAskAIAnswer else {
            DiagnosticTrace.log("REAL_TURN_TRACE", "DISPLAY_REQUEST skipped turnID=\(turnID) reason=staleTurn(newerTurnAlreadyDisplayed)")
            DiagnosticTrace.log("SUGGESTED_REPLIES_DISPLAY_ERROR", "turnID=\(turnID) reason=staleTurn(newerTurnAlreadyDisplayed) — a newer turn has already displayed, this update is intentionally discarded")
            DiagnosticTrace.log("TURN_PIPELINE_RELEASED", "id=\(turnID) reason=staleAfterReplies")
            #if DEBUG
            DiagnosticTrace.log("G2_RESULT", "rejected turnID=\(turnID) reason=staleTurn")
            #endif
            return
        }
        // No replies to add — the translation already on screen is
        // already correct, so there's nothing to redisplay.
        guard !updatedTurn.suggestedReplies.isEmpty else {
            DiagnosticTrace.log("REAL_TURN_TRACE", "DISPLAY_REQUEST skipped turnID=\(turnID) reason=emptyReplies")
            #if DEBUG
            DiagnosticTrace.log("G2_RESULT", "rejected turnID=\(turnID) reason=emptyReplies")
            #endif
            DiagnosticTrace.log("SUGGESTED_REPLIES_EMPTY", "turnID=\(turnID)")
            DiagnosticTrace.log("TURN_PIPELINE_RELEASED", "id=\(turnID) reason=noRepliesToShow")
            await showAskPersonalAINoAnswer(turn: turn, sequence: sequence, reason: "emptyAnswer")
            return
        }
        #if DEBUG
        DiagnosticTrace.log("G2_RESULT", "accepted turnID=\(turnID) replyCount=\(updatedTurn.suggestedReplies.count) directAnswer=\(updatedTurn.suggestedReplies.contains(where: \.isDirectAnswer))")
        #endif

        // "Glasses Chat" — persists the replies alongside their turn,
        // local-first exactly like the turn's own translation (see
        // `GlassesChatProvider.appendReplies(originalText:replies:)`):
        // never awaited by this pipeline, never gated on G2
        // staleness/followLive below (those guards are about what's
        // ACTIVELY shown, not about history), no network involved.
        // `glassesChatProvider` being `nil` (e.g. in a test) simply means
        // this is never attempted, same as the turn-append in `processTurn`.
        // Happens regardless of the remote/immediate branch below — history
        // records the local replies now; a better remote set is appended
        // later by `enhanceRepliesRemotely` if it lands.
        if let glassesChatProvider {
            let repliesForChat = updatedTurn.suggestedReplies
            let originalTextForChat = updatedTurn.originalText
            Task {
                do {
                    DiagnosticTrace.log("GLASSES_CHAT_TRACE", "APPEND_REPLIES_START turnID=\(turnID)")
                    _ = try await glassesChatProvider.appendReplies(originalText: originalTextForChat, replies: repliesForChat)
                    DiagnosticTrace.log("GLASSES_CHAT_TRACE", "APPEND_REPLIES_DONE turnID=\(turnID)")
                } catch {
                    DiagnosticTrace.log("GLASSES_CHAT_TRACE", "APPEND_REPLIES_FAILED turnID=\(turnID) error=\(error)")
                }
            }
        }

        let isMeetingDisplay = effectiveDisplayProfile == .meeting

        // Ask Personal AI: the reply generator already ran the full
        // provider router (Apple → remote → heuristic) for this answer.
        // Holding it for the remote grace window and running the remote
        // pass again only delayed it and let a second, different answer
        // replace it — shown now, once.
        //
        // Same for a grounded direct answer to a question the other person
        // asked the wearer (`isDirectAnswer`, from shared Personal AI memory):
        // the remote pass drafts generic suggestions and must never replace
        // a correct personal answer with an ungrounded one.
        if turn.isAskPersonalAIQuery || updatedTurn.suggestedReplies.contains(where: \.isDirectAnswer) {
            #if DEBUG
            DiagnosticTrace.log("G2_FINAL_REPLY", "turnID=\(turnID) winningTier=\(turn.isAskPersonalAIQuery ? "askPersonalAI" : "groundedDirectAnswer") suggestionCount=\(updatedTurn.suggestedReplies.count)")
            #endif
            await displayReplyRegion(
                turn: updatedTurn, sequence: sequence, source: .local,
                isMeeting: isMeetingDisplay, turnStartTime: turnStartTime,
                graceElapsed: true
            )
            DiagnosticTrace.log("TURN_PIPELINE_RELEASED", "id=\(turnID) reason=askAIAnswerComplete")
            return
        }

        guard remoteReplyGenerator != nil else {
            // No DEBUG remote path — display the local replies immediately,
            // byte-for-byte the behaviour that shipped before Phase 3's
            // presentation gate.
            #if DEBUG
            DiagnosticTrace.log("G2_FINAL_REPLY", "turnID=\(turnID) winningTier=local suggestionCount=\(updatedTurn.suggestedReplies.count)")
            #endif
            await displayReplyRegion(
                turn: updatedTurn, sequence: sequence, source: .local,
                isMeeting: isMeetingDisplay, turnStartTime: turnStartTime,
                graceElapsed: true
            )
            DiagnosticTrace.log("TURN_PIPELINE_RELEASED", "id=\(turnID) reason=repliesComplete")
            return
        }

        // DEBUG remote path. Generation is done (the local replies are
        // recorded in `agentContextStore` above). PRESENTATION is deferred:
        // hold the local replies as the fallback, start the grace window,
        // and give remote enrichment a chance to land first so the user
        // never sees a generic local suggestion flash before it. Translation
        // is already on G2 — only the reply region waits, and only for
        // `replyPresentationGrace`.
        replyPresentationByTurn[turnID] = ReplyPresentationState(
            sequence: sequence,
            turnStartTime: turnStartTime,
            isMeeting: isMeetingDisplay,
            localTurn: updatedTurn
        )
        DiagnosticTrace.log(
            "REPLIES_PRESENTATION",
            "turnSequence=\(sequence) localHeld=yes graceMs=\(Int(replyPresentationGrace.milliseconds)) reason=remoteEligible"
        )
        scheduleRemoteReplyEnrichment(for: updatedTurn, sequence: sequence, turnStartTime: turnStartTime)

        let graceTask = Task { [weak self] in
            try? await Task.sleep(for: self?.replyPresentationGrace ?? .zero)
            guard let self else { return }
            await self.replyPresentationGraceElapsed(turnID: turnID, sequence: sequence)
        }
        turnTasks.append(graceTask)
        DiagnosticTrace.log("TURN_PIPELINE_RELEASED", "id=\(turnID) reason=repliesHeldForRemote")
    }

    /// The grace window for a held local reply has elapsed — if remote
    /// enrichment hasn't already displayed (or superseded the turn), the
    /// held local reply is now shown. A no-op if the entry is gone (newer
    /// turn / session stop) or remote already won.
    private func replyPresentationGraceElapsed(turnID: ConversationTurn.ID, sequence: Int) async {
        guard var state = replyPresentationByTurn[turnID], state.sequence == sequence else { return }
        guard !state.graceElapsed else { return }
        state.graceElapsed = true
        replyPresentationByTurn[turnID] = state
        DiagnosticTrace.log("REPLIES_PRESENTATION", "turnSequence=\(sequence) source=local action=graceElapsed")
        await presentReplyRegion(turnID: turnID)
    }

    /// Publishes the best currently-available reply source for `turnID` to
    /// G2 — remote if it has landed, otherwise the held local reply once the
    /// grace window is over. Idempotent (never re-publishes the same
    /// source), stale-safe (same sequence gate as every other stage), and
    /// deterministic under the local/remote race: because it always prefers
    /// `remoteTurn` when present and `remoteTurn` is only ever set (never
    /// cleared), a remote answer that lands while a local publish is still
    /// in flight is re-published right after and wins.
    private func presentReplyRegion(turnID: ConversationTurn.ID) async {
        guard var state = replyPresentationByTurn[turnID] else { return }

        let source: ReplySource
        let turn: ConversationTurn
        if let remoteTurn = state.remoteTurn {
            source = .remote
            turn = remoteTurn
        } else if state.graceElapsed {
            source = .local
            turn = state.localTurn
        } else {
            return // still inside the grace window; remote may yet arrive
        }

        guard state.shownSource != source else { return }
        guard !turn.suggestedReplies.isEmpty else { return }
        guard state.sequence >= highestDisplayedTurnSequence else {
            DiagnosticTrace.log("REPLIES_PRESENTATION", "turnSequence=\(state.sequence) source=\(source.rawValue) action=skipStale")
            replyPresentationByTurn.removeValue(forKey: turnID)
            return
        }

        // Never push over a deliberate look-back through history. Browsing
        // THIS turn's own reply region is fine — a local→remote upgrade for
        // the page the user is already on is wanted, not an interruption.
        let browsingThisTurnsReplies: Bool = {
            if case .browsingReplies(let browsedTurnID, _) = displayMode { return browsedTurnID == turnID }
            return false
        }()
        guard followLive || browsingThisTurnsReplies else {
            DiagnosticTrace.log(
                "REPLIES_PRESENTATION",
                "turnSequence=\(state.sequence) source=\(source.rawValue) action=storeOnly reason=userBrowsingElsewhere"
            )
            return
        }

        let replyPages = state.isMeeting
            ? GlassesPresentationLayer.meetingConversationPages(for: turn, previousTurn: previousTurn(before: turnID))
            : GlassesPresentationLayer.conversationPages(for: turn, previousTurn: previousTurn(before: turnID))
        let replyRegionPages = GlassesPresentationLayer.replyRegionPageCount(for: turn, meeting: state.isMeeting)
        let glossPages = max(0, replyRegionPages - 1)
        let hadShownBefore = state.shownSource != nil

        state.shownSource = source
        replyPresentationByTurn[turnID] = state // commit BEFORE the await

        let replyDisplayStart = Date()
        do {
            try await glassesTransport.displayPages(replyPages)
            currentTurnDisplayState = .withReplies(turnID: turnID, replyCount: turn.suggestedReplies.count)
            if browsingThisTurnsReplies && !followLive {
                displayMode = .followLive
                DiagnosticTrace.log("DISPLAY_MODE_CHANGED", "mode=followLive reason=replyRegionRefreshed")
            }
            let action: String
            switch source {
            case .remote: action = hadShownBefore ? "replaceFallback" : "displayBeforeFallback"
            case .local: action = state.graceElapsed ? "displayAfterGrace" : "displayImmediate"
            }
            let now = Date()
            DiagnosticTrace.log("REPLIES_PRESENTATION", "turnSequence=\(state.sequence) source=\(source.rawValue) action=\(action)")
            #if DEBUG
            // Multi-turn lifecycle forensic — see `G2_TURN_START`'s own
            // comment. The DEBUG remote-enrichment presentation chokepoint,
            // kept schema-consistent with `displayReplyRegion`'s own marker.
            DiagnosticTrace.log("G2_PRESENTATION", "turnID=\(turnID) requestID=\(turnID) sourceTier=\(source.rawValue)")
            #endif
            DiagnosticTrace.log(
                "G2_REPLY_PAGES",
                "pageCount=\(replyPages.count) replyRegionPages=\(replyRegionPages) glossPages=\(glossPages) published=yes source=\(source.rawValue)"
            )
            DiagnosticTrace.log("REPLIES_DISPLAYED", "turnID=\(turnID) replyCount=\(turn.suggestedReplies.count) source=\(source.rawValue)")
            DiagnosticTrace.log(
                "LATENCY_TRACE",
                "REPLIES_DISPLAY_LATENCY_MS id=\(turnID) value=\(Int(now.timeIntervalSince(replyDisplayStart) * 1000))"
            )
            DiagnosticTrace.log(
                "LATENCY_TRACE",
                "TOTAL_REPLIES_LATENCY_MS id=\(turnID) value=\(Int(now.timeIntervalSince(state.turnStartTime) * 1000))"
            )
        } catch {
            sessionMetrics.displayFailureCount += 1
            DiagnosticTrace.log(
                "REPLIES_PRESENTATION",
                "turnSequence=\(state.sequence) source=\(source.rawValue) action=displayFailed error=\(error)"
            )
        }
    }

    /// Directly builds and publishes one turn's reply pages — the immediate,
    /// non-deferred path (no `remoteReplyGenerator` wired), and the shared
    /// page-building the deferred `presentReplyRegion(turnID:)` mirrors.
    /// `graceElapsed` here is always `true` (this call *is* the decision to
    /// show); it only shapes the diagnostic.
    @discardableResult
    private func displayReplyRegion(
        turn: ConversationTurn, sequence: Int, source: ReplySource,
        isMeeting: Bool, turnStartTime: Date, graceElapsed: Bool
    ) async -> Bool {
        let turnID = turn.id
        let replyPages = isMeeting
            ? GlassesPresentationLayer.meetingConversationPages(for: turn, previousTurn: previousTurn(before: turnID))
            : GlassesPresentationLayer.conversationPages(for: turn, previousTurn: previousTurn(before: turnID))
        let replyRegionPages = GlassesPresentationLayer.replyRegionPageCount(for: turn, meeting: isMeeting)
        let glossPages = max(0, replyRegionPages - 1)
        DiagnosticTrace.log("REAL_TURN_TRACE", "PAGES stage=withReplies turnID=\(turnID) count=\(replyPages.count) mode=\(conversationProfile.rawValue)")
        DiagnosticTrace.log(
            "SUGGESTED_REPLIES_PAGES_CREATED",
            "id=\(turnID) count=\(replyPages.count) replyRegionPages=\(replyRegionPages) glossOnPage0=\(replyRegionPages == 1 ? "yes" : "no") source=\(source.rawValue)"
        )
        let isCurrentAskAIAnswer = turn.isAskPersonalAIQuery && sequence > highestDisplayedAskAISequence
        guard sequence >= highestDisplayedTurnSequence || isCurrentAskAIAnswer else {
            DiagnosticTrace.log("REPLIES_PRESENTATION", "turnSequence=\(sequence) source=\(source.rawValue) action=skipStale")
            return false
        }
        // A Personal AI answer the wearer explicitly asked for is shown as
        // soon as it is ready — even while they browse history/replies — and
        // the display returns to live, exactly what G2's double tap
        // (`returnToLive`) used to be needed for. Ordinary turns keep the
        // "never yank the display back while browsing" rule.
        if !followLive {
            guard isCurrentAskAIAnswer else {
                DiagnosticTrace.log("FOLLOW_LIVE_DISPLAY_SKIPPED", "stage=withReplies turnID=\(turnID)")
                return false
            }
            displayMode = .followLive
            DiagnosticTrace.log("DISPLAY_MODE_CHANGED", "mode=followLive reason=askAIAnswer turnID=\(turnID)")
        }
        if turn.isAskPersonalAIQuery {
            if sequence < highestDisplayedTurnSequence {
                DiagnosticTrace.log("REPLIES_PRESENTATION", "turnSequence=\(sequence) source=\(source.rawValue) action=askAIAnswerOverNewerSpeech")
            }
            highestDisplayedAskAISequence = sequence
        }
        let replyDisplayStart = Date()
        do {
            DiagnosticTrace.log("SUGGESTED_REPLIES_AUTO_DISPLAY_START", "id=\(turnID)")
            try await glassesTransport.displayPages(replyPages)
            currentTurnDisplayState = .withReplies(turnID: turnID, replyCount: turn.suggestedReplies.count)
            let now = Date()
            DiagnosticTrace.log("SUGGESTED_REPLIES_AUTO_DISPLAY_DONE", "id=\(turnID)")
            DiagnosticTrace.log("REPLIES_PRESENTATION", "turnSequence=\(sequence) source=\(source.rawValue) action=displayImmediate")
            #if DEBUG
            // Multi-turn lifecycle forensic — see `G2_TURN_START`'s own
            // comment. This is the one chokepoint every accepted reply
            // set actually reaches `glassesTransport` through, so it is
            // the definitive "what did G2 actually show, for which turn"
            // marker — independent of whichever earlier stage produced it.
            DiagnosticTrace.log("G2_PRESENTATION", "turnID=\(turnID) requestID=\(turnID) sourceTier=\(source.rawValue)")
            #endif
            DiagnosticTrace.log(
                "G2_REPLY_PAGES",
                "pageCount=\(replyPages.count) replyRegionPages=\(replyRegionPages) glossPages=\(glossPages) published=yes source=\(source.rawValue)"
            )
            DiagnosticTrace.log("REPLIES_DISPLAYED", "turnID=\(turnID) replyCount=\(turn.suggestedReplies.count) source=\(source.rawValue)")
            DiagnosticTrace.log(
                "LATENCY_TRACE",
                "REPLIES_DISPLAY_LATENCY_MS id=\(turnID) value=\(Int(now.timeIntervalSince(replyDisplayStart) * 1000))"
            )
            DiagnosticTrace.log(
                "LATENCY_TRACE",
                "TOTAL_REPLIES_LATENCY_MS id=\(turnID) value=\(Int(now.timeIntervalSince(turnStartTime) * 1000))"
            )
            return true
        } catch {
            sessionMetrics.displayFailureCount += 1
            DiagnosticTrace.log("LIVE_TRACE", "displayPages (suggested replies) failed: \(error)")
            DiagnosticTrace.log("SUGGESTED_REPLIES_DISPLAY_ERROR", "turnID=\(turnID) error=\(error)")
            return false
        }
    }

    /// Drops every held reply presentation for a turn older than `sequence`
    /// — a newer turn has displayed, so an older turn's still-pending local
    /// fallback must never now appear.
    private func pruneReplyPresentationsOlderThan(_ sequence: Int) {
        for (id, state) in replyPresentationByTurn where state.sequence < sequence {
            replyPresentationByTurn.removeValue(forKey: id)
            DiagnosticTrace.log("REPLIES_PRESENTATION", "turnSequence=\(state.sequence) action=discardedNewerTurnDisplayed")
        }
    }

    // MARK: - Phase 3: asynchronous remote reply enrichment

    /// Schedules (never awaits) the optional remote reply enrichment for one
    /// turn. An immediate no-op unless `remoteReplyGenerator` is wired (DEBUG
    /// dev flag only) and this turn is still the newest to have displayed. The
    /// spawned task is tracked in `turnTasks` so `stop()` cancels it; it is
    /// deliberately not awaited, so the local reply display and every other
    /// pipeline stage are unaffected by how long remote reasoning takes.
    private func scheduleRemoteReplyEnrichment(for turn: ConversationTurn, sequence: Int, turnStartTime: Date) {
        guard let remoteReplyGenerator else { return }
        guard !turn.suggestedReplies.isEmpty else { return }
        guard sequence >= highestDisplayedTurnSequence else {
            DiagnosticTrace.log("REPLIES_REMOTE_ENRICH", "skip turnID=\(turn.id) reason=alreadyStale")
            return
        }
        DiagnosticTrace.log("REPLIES_REMOTE_ENRICH", "scheduled turnID=\(turn.id) sequence=\(sequence)")
        let task = Task { [weak self] in
            guard let self else { return }
            await self.enhanceRepliesRemotely(
                for: turn,
                sequence: sequence,
                turnStartTime: turnStartTime,
                generator: remoteReplyGenerator
            )
        }
        turnTasks.append(task)
    }

    /// Runs the injected remote reply generator for one turn and — only if
    /// that turn is *still* the newest displayed when the answer lands —
    /// replaces its suggested replies on G2. Every failure mode (the generator
    /// declining because there is nothing to personalise with, a timeout,
    /// cancellation by a newer utterance, an answer it rejects, unparseable or
    /// oversized output, a transport error) silently leaves the immediate
    /// local replies exactly as they already are on the glasses. Never awaits
    /// the transcriber, the translator, or any other turn.
    private func enhanceRepliesRemotely(
        for turn: ConversationTurn,
        sequence: Int,
        turnStartTime: Date,
        generator: SuggestedReplyGenerating
    ) async {
        let turnID = turn.id
        guard !Task.isCancelled else { return }

        // The same bounded, recent-history context the local phase builds —
        // read fresh, excluding this turn by id. Windowed to the last 4 turns
        // (recency-weighted — trimmed from 6 after physical testing showed
        // replies over-anchoring on an early turn). Any personalisation /
        // memory retrieval is entirely the injected `generator`'s own
        // business, added by whatever decorator the composition root wrapped
        // it in; the engine passes no memory of its own and never sees a raw
        // record.
        let historyTurns = Array(agentContextStore.session.turns.filter { $0.id != turnID }.suffix(4))
        let context = SuggestedReplyContext(
            recentTurns: historyTurns,
            contextItems: agentContextStore.session.contextItems
        )

        let startedAt = Date()
        DiagnosticTrace.log(
            "REPLIES_REMOTE_ENRICH",
            "request turnID=\(turnID) mode=\(effectiveDisplayProfile.rawValue) currentTurnPresent=yes historyTurns=\(historyTurns.count) contextItems=\(context.contextItems.count)"
        )
        #if DEBUG
        // Multi-turn lifecycle forensic — see `G2_TURN_START`'s own
        // comment. Schema-consistent with the local path's own
        // `G2_GENERATION_REQUEST`/`G2_GENERATION_RESULT` markers.
        DiagnosticTrace.log("G2_GENERATION_REQUEST", "turnID=\(turnID) requestID=\(turnID) tier=remote")
        #endif

        let remoteReplies: [SuggestedReply]
        do {
            remoteReplies = try await remoteRepliesWithTimeout(for: turn, context: context, generator: generator)
            #if DEBUG
            DiagnosticTrace.log("G2_GENERATION_RESULT", "turnID=\(turnID) requestID=\(turnID) tier=remote accepted=yes reason=current")
            #endif
        } catch is CancellationError {
            // Session teardown (the only source of cancellation here) — the
            // held entry is cleared wholesale by teardown; do not force a
            // local display into a session that is ending.
            DiagnosticTrace.log("REPLIES_REMOTE_ENRICH", "cancelled turnID=\(turnID)")
            #if DEBUG
            DiagnosticTrace.log("G2_GENERATION_RESULT", "turnID=\(turnID) requestID=\(turnID) tier=remote accepted=no reason=cancelled")
            #endif
            return
        } catch is RemoteRepliesTimeoutError {
            DiagnosticTrace.log("REPLIES_REMOTE_ENRICH", "timeout turnID=\(turnID) budget=\(remoteRepliesTimeout)")
            #if DEBUG
            DiagnosticTrace.log("G2_GENERATION_RESULT", "turnID=\(turnID) requestID=\(turnID) tier=remote accepted=no reason=timeout")
            #endif
            await remoteReplyEnrichmentConcluded(turnID: turnID, sequence: sequence, reason: "Timeout")
            return
        } catch {
            DiagnosticTrace.log("REPLIES_REMOTE_ENRICH", "failed turnID=\(turnID) reason=\(type(of: error))")
            #if DEBUG
            DiagnosticTrace.log("G2_GENERATION_RESULT", "turnID=\(turnID) requestID=\(turnID) tier=remote accepted=no reason=error(\(type(of: error)))")
            #endif
            await remoteReplyEnrichmentConcluded(turnID: turnID, sequence: sequence, reason: "Failure")
            return
        }

        guard !Task.isCancelled else {
            DiagnosticTrace.log("REPLIES_REMOTE_ENRICH", "cancelledAfterResponse turnID=\(turnID)")
            return
        }

        // Final engine choke point — drop-empty and cap to what the active
        // G2 layout shows (Conversation is glanceable: 2 primary
        // suggestions, both visible without a swipe; Meeting: up to 3
        // swipeable). Independent of what the remote generator returned.
        let replyCountCap = effectiveDisplayProfile == .meeting ? 3 : 2
        let capped = Array(
            remoteReplies
                .filter { !$0.originalLanguageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .prefix(replyCountCap)
        )
        guard !capped.isEmpty else {
            DiagnosticTrace.log("REPLIES_REMOTE_ENRICH", "emptyAfterCap turnID=\(turnID)")
            await remoteReplyEnrichmentConcluded(turnID: turnID, sequence: sequence, reason: "EmptyResult")
            return
        }

        // Stale-turn protection — the SAME comparison the translation stage
        // and the local-reply stage use. A newer turn that has already
        // displayed wins; this remote result is discarded, never written
        // over it. (`pruneReplyPresentationsOlderThan(_:)` will already have
        // dropped the held entry too.)
        guard sequence >= highestDisplayedTurnSequence else {
            DiagnosticTrace.log("REPLIES_REMOTE_ENRICH", "stale turnID=\(turnID) sequence=\(sequence) highestDisplayed=\(highestDisplayedTurnSequence) — discarded")
            return
        }

        var enrichedTurn = turn
        enrichedTurn.suggestedReplies = capped.enumerated().map { index, reply in
            SuggestedReply(
                originalLanguageText: reply.originalLanguageText,
                ukrainianText: reply.ukrainianText,
                ordering: index
            )
        }
        agentContextStore.updateTurn(enrichedTurn)
        let now = Date()
        DiagnosticTrace.log(
            "REPLIES_REMOTE_ENRICH",
            "applied turnID=\(turnID) count=\(enrichedTurn.suggestedReplies.count) remoteMs=\(Int(now.timeIntervalSince(startedAt) * 1000)) sinceUtteranceMs=\(Int(now.timeIntervalSince(turnStartTime) * 1000))"
        )
        #if DEBUG
        DiagnosticTrace.log("G2_FINAL_REPLY", "turnID=\(turnID) winningTier=remote suggestionCount=\(enrichedTurn.suggestedReplies.count)")
        #endif

        // Persist the improved replies to Glasses Chat history — best-effort,
        // never awaited, no network, same as the local phase.
        if let glassesChatProvider {
            let repliesForChat = enrichedTurn.suggestedReplies
            let originalTextForChat = enrichedTurn.originalText
            Task {
                do {
                    _ = try await glassesChatProvider.appendReplies(originalText: originalTextForChat, replies: repliesForChat)
                    DiagnosticTrace.log("GLASSES_CHAT_TRACE", "APPEND_REPLIES_DONE turnID=\(turnID) source=remote")
                } catch {
                    DiagnosticTrace.log("GLASSES_CHAT_TRACE", "APPEND_REPLIES_FAILED turnID=\(turnID) source=remote error=\(error)")
                }
            }
        }

        // Hand the enriched turn to the presentation gate. It becomes the
        // preferred source for this turn from now on: if the held local
        // reply was never shown the user sees only this; if the grace
        // window already elapsed and the local fallback is on screen, this
        // replaces it (`action=replaceFallback`). Stale / follow-live /
        // browsing rules all live in `presentReplyRegion(turnID:)`.
        if replyPresentationByTurn[turnID] != nil {
            replyPresentationByTurn[turnID]?.remoteTurn = enrichedTurn
        } else {
            // Defensive: the held entry was pruned (a newer turn displayed)
            // between the stale guard above and here. Recreate it only to
            // carry the remote result through the same stale-safe path —
            // `presentReplyRegion` will re-check the sequence and skip.
            replyPresentationByTurn[turnID] = ReplyPresentationState(
                sequence: sequence, turnStartTime: turnStartTime,
                isMeeting: effectiveDisplayProfile == .meeting,
                localTurn: enrichedTurn, remoteTurn: enrichedTurn, graceElapsed: true
            )
        }
        await presentReplyRegion(turnID: turnID)
    }

    /// Remote enrichment for `turnID` ended without a usable result (timed
    /// out, failed, or came back empty). If remote never displayed, stop
    /// waiting on the grace window and show the held local fallback now —
    /// so an offline / no-personalisation turn gets its local replies with
    /// no artificial delay.
    private func remoteReplyEnrichmentConcluded(turnID: ConversationTurn.ID, sequence: Int, reason: String) async {
        guard var state = replyPresentationByTurn[turnID], state.sequence == sequence else { return }
        guard state.remoteTurn == nil else { return }
        if !state.graceElapsed {
            state.graceElapsed = true
            replyPresentationByTurn[turnID] = state
        }
        DiagnosticTrace.log("REPLIES_PRESENTATION", "turnSequence=\(sequence) source=local action=displayAfterRemote\(reason)")
        #if DEBUG
        DiagnosticTrace.log("G2_FINAL_REPLY", "turnID=\(turnID) winningTier=local suggestionCount=\(state.localTurn.suggestedReplies.count) reason=remote\(reason)")
        #endif
        await presentReplyRegion(turnID: turnID)
    }

    struct RemoteRepliesTimeoutError: Error, CustomStringConvertible, Equatable {
        var description: String { "remote reply enrichment timed out" }
    }

    /// Same race pattern as `generateRepliesWithTimeout`, for the remote
    /// enrichment generator, with its own shorter bound (`remoteRepliesTimeout`).
    private func remoteRepliesWithTimeout(
        for turn: ConversationTurn,
        context: SuggestedReplyContext,
        generator: SuggestedReplyGenerating
    ) async throws -> [SuggestedReply] {
        let timeout = self.remoteRepliesTimeout
        return try await withThrowingTaskGroup(of: [SuggestedReply].self) { group in
            group.addTask { try await generator.generateReplies(for: turn, context: context) }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw RemoteRepliesTimeoutError()
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    /// Bounds `translator.translateToUkrainian(_:from:)` for THIS caller —
    /// see this class's own doc comment (and `AppleLanguageTranslator`'s
    /// own, separate, deeper fix) for why a caller-side timeout alone
    /// isn't sufficient for `AppleLanguageTranslator` specifically, but is
    /// still the right general-purpose safety net here regardless of which
    /// `LanguageTranslating` implementation is wired in: a translation
    /// call that hangs (for whatever reason) degrades to "no translation
    /// for this turn" instead of leaving this turn's pipeline task running
    /// forever.
    private func translateWithTimeout(_ text: String, from languageCode: String) async throws -> String {
        // Captured by value (both `Sendable`) rather than `self`, so the
        // child tasks below have no actor-isolation ambiguity at all.
        let translator = self.translator
        let timeout = self.translationTimeout
        return try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask { try await translator.translateToUkrainian(text, from: languageCode) }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw TranslationTimeoutError()
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    /// Same pattern as `translateWithTimeout(_:from:)`, for reply
    /// generation — see `repliesTimeout`'s own doc comment.
    private func generateRepliesWithTimeout(for turn: ConversationTurn, context: SuggestedReplyContext) async throws -> [SuggestedReply] {
        let generator = self.replyGenerator
        let timeout = self.repliesTimeout
        return try await withThrowingTaskGroup(of: [SuggestedReply].self) { group in
            group.addTask { try await generator.generateReplies(for: turn, context: context) }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw RepliesTimeoutError()
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    struct TranslationTimeoutError: Error, CustomStringConvertible, Equatable {
        var description: String { "translation timed out" }
    }

    struct RepliesTimeoutError: Error, CustomStringConvertible, Equatable {
        var description: String { "suggested-reply generation timed out" }
    }
}

private extension Duration {
    /// Whole milliseconds — for content-free presentation-timing diagnostics
    /// only (never a control-flow value).
    var milliseconds: Int64 {
        let (seconds, attoseconds) = components
        return seconds * 1_000 + attoseconds / 1_000_000_000_000_000
    }
}
