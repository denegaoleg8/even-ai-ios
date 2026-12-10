import Foundation
import OSLog

/// The remote-capable tier of the Personal AI provider router. Talks to
/// `transport` (a `PersonalAIRemoteTransport`) using a credential from
/// `auth` (`PersonalAIRemoteAuthorizing`) — never a vendor SDK, never a
/// hardcoded secret. No conformer of either protocol in this codebase is
/// "live" yet: wiring a real vendor is a separate, later, explicitly
/// approved change to `PersonalAIContainer.live` only.
///
/// Like `OnDevicePersonalAIModelProvider`, this type does not fall back to
/// anything itself — it either answers or throws, and the router
/// (`FallbackPersonalAIModelProvider`) decides what happens next.
struct RemotePersonalAIModelProvider: PersonalAIModelProviding {
    /// Neutral label for *which* remote vendor this is — a plain string
    /// (e.g. a future "openai"), never a Domain-level per-vendor type.
    /// Used only for diagnostics.
    let providerID: String
    let auth: any PersonalAIRemoteAuthorizing
    let transport: any PersonalAIRemoteTransport
    /// How long a single remote call is allowed before it's treated as a
    /// transient failure and the router moves on to the next tier.
    let timeout: Duration

    init(
        providerID: String,
        auth: any PersonalAIRemoteAuthorizing,
        transport: any PersonalAIRemoteTransport,
        timeout: Duration = .seconds(20)
    ) {
        self.providerID = providerID
        self.auth = auth
        self.transport = transport
        self.timeout = timeout
    }

    func generate(_ request: PersonalAIGenerationRequest) async throws -> PersonalAIGenerationResult {
        // Diagnostic-only fields (all content-free): `credentialPresent`
        // and `failureStage` are the ones that distinguish "the dev
        // app→proxy credential never reached the process" (pre-request)
        // from "the credential exists, HTTP was attempted, and the proxy
        // rejected it" (see `PERSONAL_AI_REMOTE_TRANSPORT` for the HTTP
        // status). `endpointConfigured` is structurally always `yes` here
        // — `PersonalAIProviderComposition` only builds this tier when a
        // transport is wired — but logged for completeness.
        //
        // The credential is trimmed of surrounding whitespace/newlines and
        // an empty-after-trim value is treated as *no* credential — same
        // fail-closed outcome as a missing one. This keeps the emitted
        // `Authorization: Bearer <token>` header a valid instance of the
        // proxy's contract (a non-empty token after `Bearer `); an empty
        // value would otherwise transmit as `Authorization: Bearer `,
        // whose trailing space the platform strips, leaving `Bearer` —
        // which the Worker rejects on scheme (`authSchemeInvalid`) before
        // any comparison. Trimming also removes stray paste whitespace
        // from an otherwise-correct value so it matches the Worker's
        // exact `===` (the wire layer already normalizes the header value
        // the Worker compares against).
        let rawToken = await auth.currentToken()
        let token = rawToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !token.isEmpty else {
            let reason = rawToken == nil ? "missingCredential" : "emptyCredential"
            Self.log(providerID: providerID, outcome: "failed failureStage=credentialCheck credentialPresent=no endpointConfigured=yes category=unavailable reason=\(reason)")
            throw PersonalAIProviderOutcome.unavailable(reason: "no usable remote credential")
        }

        let remoteRequest = Self.remoteRequest(from: request)

        // Content-free request fingerprint — proves each physical turn builds
        // a fresh, distinct remote request (a stale/cached request across
        // turns would show identical hashes). Hashes are one-way SHA-256
        // prefixes; lengths and counts are metadata. Never the message text,
        // the rendered context, or the token.
        Self.log(
            providerID: providerID,
            outcome: "request userHash=\(DiagnosticTrace.safeHash(remoteRequest.userMessage)) userLen=\(remoteRequest.userMessage.count) "
                + "ctxHash=\(DiagnosticTrace.safeHash(remoteRequest.contextText)) ctxLen=\(remoteRequest.contextText.count) "
                + "recentCount=\(remoteRequest.recentMessages.count)"
        )

        do {
            let response = try await Self.withTimeout(timeout) {
                try await transport.generate(remoteRequest, authorization: token)
            }
            Self.log(providerID: providerID, outcome: "success failureStage=none credentialPresent=yes endpointConfigured=yes respHash=\(DiagnosticTrace.safeHash(response.text)) respLen=\(response.text.count)")
            return PersonalAIGenerationResult(
                text: response.text,
                provider: .cloud,
                usedPersonalization: request.personalContext.hasPersonalization
            )
        } catch is CancellationError {
            Self.log(providerID: providerID, outcome: "cancelled failureStage=transport credentialPresent=yes endpointConfigured=yes")
            throw CancellationError()
        } catch let outcome as PersonalAIProviderOutcome {
            Self.log(providerID: providerID, outcome: "failed failureStage=transport credentialPresent=yes endpointConfigured=yes category=\(Self.category(outcome))")
            throw outcome
        } catch {
            Self.log(providerID: providerID, outcome: "failed failureStage=transport credentialPresent=yes endpointConfigured=yes category=transientFailure underlyingErrorType=\(type(of: error))")
            throw PersonalAIProviderOutcome.transientFailure(reason: "remote transport failed")
        }
    }

    /// Maps the Domain generation request down to the narrow, provider-
    /// neutral wire shape — the one place that decides what a remote tier
    /// is allowed to see. `contextText` is exactly
    /// `personalContext.systemPromptText` (already-rendered, already-
    /// budgeted by `PersonalAIContextBuilder`) — never
    /// `personalContext.relevantMemories`/`relevantProjects`/
    /// `relevantPeople`/`historicalExcerpts` (the raw, structured records),
    /// which this function never reads. Recent conversation is bounded to
    /// the same last-8-turns window `FoundationModelsPersonalAIProvider`
    /// already uses, so the remote tier never receives more history than
    /// the on-device tier does.
    static func remoteRequest(from request: PersonalAIGenerationRequest) -> PersonalAIRemoteRequest {
        let recent = request.messages.suffix(8).map {
            PersonalAIRemoteMessage(role: $0.role == .user ? .user : .assistant, text: $0.text)
        }
        return PersonalAIRemoteRequest(
            contextText: request.statedPersonalFactsNote.isEmpty
                ? request.personalContext.systemPromptText
                : request.personalContext.systemPromptText + "\n\n" + request.statedPersonalFactsNote,
            recentMessages: Array(recent),
            userMessage: request.userMessage,
            maxOutputTokens: request.maxOutputTokens
        )
    }

    private static func category(_ outcome: PersonalAIProviderOutcome) -> String {
        switch outcome {
        case .unavailable: return "unavailable"
        case .transientFailure: return "transientFailure"
        case .hardFailure: return "hardFailure"
        case .unsupported: return "unsupported"
        }
    }

    /// Content-free: `providerID` is a neutral label chosen by whoever
    /// composed this provider, never request/response content, and never
    /// the authorization token.
    private static func log(providerID: String, outcome: String) {
        DiagnosticTrace.log("PERSONAL_AI_REMOTE_PROVIDER", "providerID=\(providerID) \(outcome)")
        // Same content-free line in the system log, so a physical run shows
        // whether the remote request was built, refused before sending, or
        // failed — not only when the debugger captures stdout.
        AppLogger.personalAI.notice("PERSONAL_AI_REMOTE_PROVIDER providerID=\(providerID, privacy: .public) \(outcome, privacy: .public)")
    }

    /// Races the real call against a timeout, cancelling whichever loses.
    /// A timeout is reported as `.transientFailure` — nothing proves a
    /// slow vendor won't answer quickly next time.
    private static func withTimeout<T: Sendable>(
        _ duration: Duration,
        _ work: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await work() }
            group.addTask {
                try await Task.sleep(for: duration)
                throw PersonalAIProviderOutcome.transientFailure(reason: "remote call timed out")
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }
}
