import Testing
import Foundation
import OSLog
@testable import EvenAI

/// Tests for the remote Personal AI provider seam: `RemotePersonalAIModelProvider`,
/// `PersonalAIRemoteTransport`, `PersonalAIRemoteAuthorizing`, and its
/// integration into `FallbackPersonalAIModelProvider`. No conformer used
/// anywhere here is "live" — `FakePersonalAIRemoteTransport`/
/// `FakePersonalAIRemoteAuth` only, never a vendor SDK, never a real
/// credential. `PersonalAIContainer.live` is untouched by this seam.
@Suite("Personal AI: remote provider seam")
struct RemotePersonalAIProviderTests {

    private func request(_ context: PersonalAIContext = .empty, userMessage: String = "hello", messages: [PersonalAIChatMessage] = []) -> PersonalAIGenerationRequest {
        PersonalAIGenerationRequest(personalContext: context, messages: messages, userMessage: userMessage)
    }

    // MARK: 1 — remote provider success

    @Test("a successful transport call answers with provider .cloud")
    func remoteProviderSuccess() async throws {
        let transport = FakePersonalAIRemoteTransport(reply: "hello from remote")
        let provider = RemotePersonalAIModelProvider(providerID: "fake", auth: FakePersonalAIRemoteAuth(), transport: transport)
        let result = try await provider.generate(request())
        #expect(result.text == "hello from remote")
        #expect(result.provider == .cloud)
    }

    // MARK: 2 — remote unavailable (no credential)

    @Test("no credential configured throws .unavailable and never calls the transport")
    func remoteUnavailableNoCredential() async throws {
        let transport = FakePersonalAIRemoteTransport(reply: "should never be reached")
        let provider = RemotePersonalAIModelProvider(providerID: "fake", auth: FakePersonalAIRemoteAuth(token: nil), transport: transport)
        await #expect(throws: PersonalAIProviderOutcome.self) {
            _ = try await provider.generate(request())
        }
        #expect(await transport.requests.isEmpty)
    }

    // MARK: 3 — remote transient failure

    @Test("an opaque transport error is classified as .transientFailure")
    func remoteTransientFailure() async throws {
        struct SomeNetworkError: Error {}
        let transport = FakePersonalAIRemoteTransport(error: SomeNetworkError())
        let provider = RemotePersonalAIModelProvider(providerID: "fake", auth: FakePersonalAIRemoteAuth(), transport: transport)
        do {
            _ = try await provider.generate(request())
            Issue.record("expected a thrown error")
        } catch let outcome as PersonalAIProviderOutcome {
            guard case .transientFailure = outcome else {
                Issue.record("expected .transientFailure, got \(outcome)")
                return
            }
        }
    }

    // MARK: 4 — cancellation preserved

    @Test("a cancellation from the transport propagates as CancellationError, not wrapped")
    func cancellationPreserved() async throws {
        let transport = FakePersonalAIRemoteTransport(error: CancellationError())
        let provider = RemotePersonalAIModelProvider(providerID: "fake", auth: FakePersonalAIRemoteAuth(), transport: transport)
        await #expect(throws: CancellationError.self) {
            _ = try await provider.generate(request())
        }
    }

    // MARK: 5 — timeout behavior

    @Test("a transport slower than the configured timeout is treated as .transientFailure, without waiting for it")
    func timeoutBehavior() async throws {
        let transport = FakePersonalAIRemoteTransport(reply: "too late", delay: .seconds(5))
        let provider = RemotePersonalAIModelProvider(
            providerID: "fake", auth: FakePersonalAIRemoteAuth(), transport: transport, timeout: .milliseconds(50)
        )
        let start = Date()
        do {
            _ = try await provider.generate(request())
            Issue.record("expected a timeout error")
        } catch let outcome as PersonalAIProviderOutcome {
            guard case .transientFailure = outcome else {
                Issue.record("expected .transientFailure, got \(outcome)")
                return
            }
        }
        #expect(Date().timeIntervalSince(start) < 2.0, "should not have waited for the full 5s delay")
    }

    // MARK: 6 — request mapping

    @Test("the request reaching the transport carries context, bounded recent messages, user message, and token budget")
    func requestMapping() async throws {
        let context = PersonalAIContext(
            activeRules: [], relevantMemories: [], relevantProjects: [], relevantPeople: [],
            historicalExcerpts: [], styleInstructions: "",
            systemPromptText: "rendered context block", memoryDisabled: false, buildTrace: []
        )
        var messages: [PersonalAIChatMessage] = []
        for i in 0..<12 {
            messages.append(PersonalAIChatMessage(role: i.isMultiple(of: 2) ? .user : .assistant, text: "turn \(i)"))
        }
        let transport = FakePersonalAIRemoteTransport()
        let provider = RemotePersonalAIModelProvider(providerID: "fake", auth: FakePersonalAIRemoteAuth(), transport: transport)
        _ = try await provider.generate(request(context, userMessage: "the question", messages: messages))

        let sent = try #require(await transport.lastRequest)
        #expect(sent.contextText == "rendered context block")
        #expect(sent.userMessage == "the question")
        #expect(sent.maxOutputTokens == 500)   // PersonalAIGenerationRequest's default
        // bounded to the same last-8 window the on-device tier uses
        #expect(sent.recentMessages.count == 8)
        #expect(sent.recentMessages.first?.text == "turn 4")
        #expect(sent.recentMessages.last?.text == "turn 11")
    }

    // MARK: 7 — response mapping

    @Test("the transport's response text and provider identity reach the generation result unchanged")
    func responseMapping() async throws {
        let transport = FakePersonalAIRemoteTransport(reply: "exact response text")
        let provider = RemotePersonalAIModelProvider(providerID: "fake", auth: FakePersonalAIRemoteAuth(), transport: transport)
        let result = try await provider.generate(request())
        #expect(result.text == "exact response text")
        #expect(result.provider == .cloud)
    }

    // MARK: 8 — selected memory context preserved

    @Test("a profile question's rendered context reaches the remote request exactly as built")
    func selectedMemoryContextPreserved() async throws {
        let store = InMemoryPersonalMemoryStore()
        _ = await MemoryCommandProcessor().process(message: "Запам'ятай: мене звати Олег.", conversationID: UUID(), messageID: UUID(), store: store)
        let context = await DefaultPersonalAIContextBuilder(store: store).buildContext(
            PersonalAIContextRequest(surface: .personalChat, userMessage: "What is my name?")
        )
        let transport = FakePersonalAIRemoteTransport()
        let provider = RemotePersonalAIModelProvider(providerID: "fake", auth: FakePersonalAIRemoteAuth(), transport: transport)
        _ = try await provider.generate(request(context, userMessage: "What is my name?"))

        let sent = try #require(await transport.lastRequest)
        #expect(sent.contextText == context.systemPromptText)
        #expect(sent.contextText.contains("Олег"))
    }

    // MARK: 9 — unrelated memories not transmitted

    @Test("an unrelated stored memory never appears in the remote request")
    func unrelatedMemoriesNotTransmitted() async throws {
        let store = InMemoryPersonalMemoryStore()
        _ = await MemoryCommandProcessor().process(message: "Запам'ятай: мене звати Олег.", conversationID: UUID(), messageID: UUID(), store: store)
        _ = await MemoryCommandProcessor().process(message: "Запам'ятай: я живу в Києві.", conversationID: UUID(), messageID: UUID(), store: store)
        // an unrelated question — no profile lookup, no project/person hint
        let context = await DefaultPersonalAIContextBuilder(store: store).buildContext(
            PersonalAIContextRequest(surface: .personalChat, userMessage: "What is the capital of France?")
        )
        let transport = FakePersonalAIRemoteTransport()
        let provider = RemotePersonalAIModelProvider(providerID: "fake", auth: FakePersonalAIRemoteAuth(), transport: transport)
        _ = try await provider.generate(request(context, userMessage: "What is the capital of France?"))

        let sent = try #require(await transport.lastRequest)
        #expect(sent.contextText.contains("Олег") == false)
        #expect(sent.contextText.localizedCaseInsensitiveContains("києв") == false)
        #expect(sent.userMessage.contains("Олег") == false)
    }

    // MARK: 10 — memoryDisabled respected

    @Test("memory disabled → the remote request carries no stored fact")
    func memoryDisabledRespected() async throws {
        let store = InMemoryPersonalMemoryStore()
        _ = await MemoryCommandProcessor().process(message: "Запам'ятай: мене звати Олег.", conversationID: UUID(), messageID: UUID(), store: store)
        await store.setMemoryEnabledGlobally(false)
        let context = await DefaultPersonalAIContextBuilder(store: store).buildContext(
            PersonalAIContextRequest(surface: .personalChat, userMessage: "What is my name?")
        )
        #expect(context.memoryDisabled)
        let transport = FakePersonalAIRemoteTransport()
        let provider = RemotePersonalAIModelProvider(providerID: "fake", auth: FakePersonalAIRemoteAuth(), transport: transport)
        _ = try await provider.generate(request(context, userMessage: "What is my name?"))

        let sent = try #require(await transport.lastRequest)
        #expect(sent.contextText.contains("Олег") == false)
    }

    // MARK: 11 — no raw provider credentials logged

    @Test("the diagnostic never contains the authorization token")
    func noRawCredentialsLogged() async throws {
        let distinctiveToken = "sk-ZebraQuokkaMarmosetDoNotLog"
        let transport = FakePersonalAIRemoteTransport(reply: "ok")
        let provider = RemotePersonalAIModelProvider(providerID: "fake", auth: FakePersonalAIRemoteAuth(token: distinctiveToken), transport: transport)
        let captured = await StdoutCapture.capture {
            _ = try? await provider.generate(request())
        }
        #expect(captured.contains("PERSONAL_AI_REMOTE_PROVIDER"))
        #expect(captured.contains("providerID=fake"))
        #expect(captured.contains(distinctiveToken) == false)
        // the fake, too, only ever receives the token as an opaque value —
        // proving the provider forwards it without echoing it anywhere else
        #expect(await transport.authorizationsSeen == [distinctiveToken])
    }

    // MARK: 12/13 — router order Apple → remote → heuristic; remote success prevents heuristic

    @Test("router: Apple unavailable → remote succeeds → heuristic is never invoked")
    func routerAppleFailsRemoteSucceedsHeuristicNotCalled() async throws {
        let apple = FakePersonalAIModelProvider(error: PersonalAIProviderOutcome.unavailable(reason: "no Apple Intelligence"))
        let remote = RemotePersonalAIModelProvider(
            providerID: "fake", auth: FakePersonalAIRemoteAuth(),
            transport: FakePersonalAIRemoteTransport(reply: "remote answered")
        )
        let heuristic = FakePersonalAIModelProvider(reply: "should never be reached", provider: .heuristic)
        let router = FallbackPersonalAIModelProvider(tiers: [
            .init(.onDeviceFoundationModel, apple),
            .init(.remoteCapableProvider, remote),
            .init(.heuristic, heuristic)
        ])
        let result = try await router.generate(request())
        #expect(result.text == "remote answered")
        #expect(result.provider == .cloud)
        #expect(await heuristic.requests.isEmpty)
    }

    // MARK: 14 — remote failure falls through to heuristic

    @Test("router: Apple unavailable → remote unavailable → heuristic answers")
    func routerAppleFailsRemoteFailsHeuristicAnswers() async throws {
        let apple = FakePersonalAIModelProvider(error: PersonalAIProviderOutcome.unavailable(reason: "no Apple Intelligence"))
        let remote = RemotePersonalAIModelProvider(
            providerID: "fake", auth: FakePersonalAIRemoteAuth(token: nil),   // no credential → unavailable
            transport: FakePersonalAIRemoteTransport(reply: "should never be reached")
        )
        let router = FallbackPersonalAIModelProvider(tiers: [
            .init(.onDeviceFoundationModel, apple),
            .init(.remoteCapableProvider, remote),
            .init(.heuristic, HeuristicPersonalAIModelProvider())
        ])
        let result = try await router.generate(request(userMessage: "hi there"))
        #expect(result.provider == .heuristic)
        #expect(result.text.isEmpty == false)
    }

    // MARK: 15 — provider metadata correct

    @Test("the router's final result names .cloud when the remote tier is the one that answered")
    func providerMetadataCorrectForRemote() async throws {
        let apple = FakePersonalAIModelProvider(error: FakePersonalAIError(message: "down"))
        let remote = RemotePersonalAIModelProvider(
            providerID: "fake", auth: FakePersonalAIRemoteAuth(),
            transport: FakePersonalAIRemoteTransport(reply: "ok")
        )
        let router = FallbackPersonalAIModelProvider(tiers: [
            .init(.onDeviceFoundationModel, apple), .init(.remoteCapableProvider, remote)
        ])
        let result = try await router.generate(request())
        #expect(result.provider == .cloud)
    }

    // MARK: 16 — no duplicate visible response

    @Test("a full service turn through the 3-tier router appends exactly one assistant message")
    @MainActor
    func noDuplicateVisibleResponse() async throws {
        let store = InMemoryPersonalMemoryStore()
        let apple = FakePersonalAIModelProvider(error: FakePersonalAIError(message: "down"))
        let remote = RemotePersonalAIModelProvider(
            providerID: "fake", auth: FakePersonalAIRemoteAuth(),
            transport: FakePersonalAIRemoteTransport(reply: "the one remote reply")
        )
        let router = FallbackPersonalAIModelProvider(tiers: [
            .init(.onDeviceFoundationModel, apple),
            .init(.remoteCapableProvider, remote),
            .init(.heuristic, HeuristicPersonalAIModelProvider())
        ])
        let svc = PersonalAIService(
            store: store,
            contextBuilder: DefaultPersonalAIContextBuilder(store: store),
            modelProvider: router,
            conversationStore: InMemoryPersonalAIConversationStore()
        )
        await svc.send("hello")
        let assistantMessages = svc.messages.filter { $0.role == .assistant }
        #expect(assistantMessages.count == 1)
        #expect(assistantMessages.first?.text == "the one remote reply")
    }

    // MARK: 17 — owner isolation / tombstones enforced upstream, unaffected by the remote tier

    @Test("owner isolation and tombstones still hold with the remote tier present in the router")
    @MainActor
    func ownerIsolationAndTombstonesUnaffectedByRemoteTier() async throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("remote-owner-iso-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let storeA = LocalPersonalMemoryStore(directory: dir, ownerID: "A")
        await storeA.upsert([MemoryRecord(category: .profile, canonicalContent: "Мене звати Олег.", importance: 0.65)])
        let recA = try #require(await storeA.allMemories().first)
        await storeA.setMemoryStatus(id: recA.id, status: .deleted)   // tombstoned even for its own owner

        let storeB = LocalPersonalMemoryStore(directory: dir, ownerID: "B")
        let router = FallbackPersonalAIModelProvider(tiers: [
            .init(.onDeviceFoundationModel, FakePersonalAIModelProvider(error: FakePersonalAIError(message: "down"))),
            .init(.remoteCapableProvider, RemotePersonalAIModelProvider(
                providerID: "fake", auth: FakePersonalAIRemoteAuth(), transport: FakePersonalAIRemoteTransport(reply: "no name known")
            )),
            .init(.heuristic, HeuristicPersonalAIModelProvider())
        ])
        let svcB = PersonalAIService(
            store: storeB,
            contextBuilder: DefaultPersonalAIContextBuilder(store: storeB),
            modelProvider: router,
            conversationStore: InMemoryPersonalAIConversationStore()
        )
        await svcB.send("What is my name?")
        let reply = svcB.messages.last { $0.role == .assistant }?.text ?? ""
        #expect(reply.contains("Олег") == false)

        // owner A's own (tombstoned) record is also gone even for A
        let svcA = PersonalAIService(
            store: storeA,
            contextBuilder: DefaultPersonalAIContextBuilder(store: storeA),
            modelProvider: router,
            conversationStore: InMemoryPersonalAIConversationStore()
        )
        await svcA.send("What is my name?")
        let replyA = svcA.messages.last { $0.role == .assistant }?.text ?? ""
        #expect(replyA.contains("Олег") == false)
    }

    // MARK: - remote diagnostic (content-free) — distinguishes "credential
    // never reached the process" from "credential exists, HTTP rejected it"

    private var diagProxyURL: URL { URL(string: "https://proxy.example.invalid/personal-ai/generate")! }

    @Test("diagnostic: missing credential logs credentialPresent=no failureStage=credentialCheck and never calls the transport")
    func diagMissingCredential() async throws {
        let http = FakeOpenAIProxyHTTPClient(status: 200)
        let provider = RemotePersonalAIModelProvider(
            providerID: "openai",
            auth: FakePersonalAIRemoteAuth(token: nil),
            transport: OpenAIResponsesTransport(proxyURL: diagProxyURL, httpClient: http)
        )
        let captured = await StdoutCapture.capture { _ = try? await provider.generate(request()) }
        #expect(captured.contains("PERSONAL_AI_REMOTE_PROVIDER"))
        #expect(captured.contains("credentialPresent=no"))
        #expect(captured.contains("failureStage=credentialCheck"))
        #expect(captured.contains("category=unavailable"))
        #expect(captured.contains("PERSONAL_AI_REMOTE_TRANSPORT") == false)
        #expect(await http.requests.isEmpty)
    }

    @Test("diagnostic: a configured credential logs only credentialPresent=yes — never the token value or a Bearer header")
    func diagConfiguredCredentialNeverLogsValue() async throws {
        let token = "sk-FAKE-QuokkaMarmoset-DoNotLog-0000"
        let http = FakeOpenAIProxyHTTPClient(
            status: 200,
            body: Data(#"{"output":[{"type":"message","content":[{"type":"output_text","text":"ok"}]}]}"#.utf8)
        )
        let provider = RemotePersonalAIModelProvider(
            providerID: "openai",
            auth: FakePersonalAIRemoteAuth(token: token),
            transport: OpenAIResponsesTransport(proxyURL: diagProxyURL, httpClient: http)
        )
        let captured = await StdoutCapture.capture { _ = try? await provider.generate(request()) }
        #expect(captured.contains("credentialPresent=yes"))
        #expect(captured.contains(token) == false)
        #expect(captured.contains("Bearer") == false)
    }

    @Test("diagnostic: HTTP 401 -> PERSONAL_AI_REMOTE_TRANSPORT reports stage=httpResponse httpStatus=401 safeReason=http401; provider reports failureStage=transport")
    func diagHTTP401() async throws {
        let http = FakeOpenAIProxyHTTPClient(status: 401)
        let provider = RemotePersonalAIModelProvider(
            providerID: "openai",
            auth: FakePersonalAIRemoteAuth(),
            transport: OpenAIResponsesTransport(proxyURL: diagProxyURL, httpClient: http)
        )
        let captured = await StdoutCapture.capture { _ = try? await provider.generate(request()) }
        #expect(captured.contains("PERSONAL_AI_REMOTE_TRANSPORT"))
        #expect(captured.contains("stage=httpResponse"))
        #expect(captured.contains("httpStatus=401"))
        #expect(captured.contains("safeReason=http401"))
        #expect(captured.contains("requestStarted=yes"))
        #expect(captured.contains("credentialPresent=yes"))
        #expect(captured.contains("failureStage=transport"))
        #expect(captured.contains("category=unavailable"))
    }

    @Test("diagnostic: a network URLError -> transport reports stage=network safeReason=networkError with a urlErrorCode integer; provider maps to transientFailure")
    func diagNetworkError() async throws {
        let http = FakeOpenAIProxyHTTPClient(error: URLError(.notConnectedToInternet))
        let provider = RemotePersonalAIModelProvider(
            providerID: "openai",
            auth: FakePersonalAIRemoteAuth(),
            transport: OpenAIResponsesTransport(proxyURL: diagProxyURL, httpClient: http)
        )
        let captured = await StdoutCapture.capture { _ = try? await provider.generate(request()) }
        #expect(captured.contains("PERSONAL_AI_REMOTE_TRANSPORT"))
        #expect(captured.contains("stage=network"))
        #expect(captured.contains("safeReason=networkError"))
        #expect(captured.range(of: #"urlErrorCode=-?\d+"#, options: .regularExpression) != nil)
        #expect(captured.contains("category=transientFailure"))
    }

    @Test("diagnostic: decode failure -> transport reports stage=decode safeReason=decodeFailure")
    func diagDecodeFailure() async throws {
        let http = FakeOpenAIProxyHTTPClient(status: 200, body: Data("not json at all {{{".utf8))
        let provider = RemotePersonalAIModelProvider(
            providerID: "openai",
            auth: FakePersonalAIRemoteAuth(),
            transport: OpenAIResponsesTransport(proxyURL: diagProxyURL, httpClient: http)
        )
        let captured = await StdoutCapture.capture { _ = try? await provider.generate(request()) }
        #expect(captured.contains("stage=decode"))
        #expect(captured.contains("safeReason=decodeFailure"))
        #expect(captured.contains("httpStatus=200"))
    }

    @Test("diagnostic: across a full failing run, no diagnostic line contains the supplied fake secret")
    func diagNoSecretInOutput() async throws {
        let secret = "sk-FAKE-ZebraOcelotFlamingo-NeverLogged"
        let http = FakeOpenAIProxyHTTPClient(status: 403)
        let provider = RemotePersonalAIModelProvider(
            providerID: "openai",
            auth: FakePersonalAIRemoteAuth(token: secret),
            transport: OpenAIResponsesTransport(proxyURL: diagProxyURL, httpClient: http)
        )
        let captured = await StdoutCapture.capture { _ = try? await provider.generate(request()) }
        #expect(captured.contains(secret) == false)
        #expect(captured.contains("safeReason=http403"))
    }

    @Test("diagnostic: no user message or memory/context text appears in the diagnostic output")
    func diagNoUserOrMemoryContent() async throws {
        let distinctiveUser = "ZebraQuokkaMarmoset what is my private question"
        let distinctiveContext = "PlatypusOcelot the user's name is Oleg and they live in Kyiv"
        let context = PersonalAIContext(
            activeRules: [], relevantMemories: [], relevantProjects: [], relevantPeople: [],
            historicalExcerpts: [], styleInstructions: "",
            systemPromptText: distinctiveContext, memoryDisabled: false, buildTrace: []
        )
        let http = FakeOpenAIProxyHTTPClient(status: 401)
        let provider = RemotePersonalAIModelProvider(
            providerID: "openai",
            auth: FakePersonalAIRemoteAuth(),
            transport: OpenAIResponsesTransport(proxyURL: diagProxyURL, httpClient: http)
        )
        let captured = await StdoutCapture.capture {
            _ = try? await provider.generate(request(context, userMessage: distinctiveUser))
        }
        #expect(captured.contains(distinctiveUser) == false)
        #expect(captured.contains(distinctiveContext) == false)
        #expect(captured.contains("Oleg") == false)
        #expect(captured.contains("Kyiv") == false)
    }

    @Test("diagnostic: behavior unchanged — a 401 still maps to .unavailable and the router still falls through to heuristic")
    func diagBehaviorUnchangedOn401() async throws {
        let apple = FakePersonalAIModelProvider(error: FakePersonalAIError(message: "apple down"))
        let remote = RemotePersonalAIModelProvider(
            providerID: "openai",
            auth: FakePersonalAIRemoteAuth(),
            transport: OpenAIResponsesTransport(proxyURL: diagProxyURL, httpClient: FakeOpenAIProxyHTTPClient(status: 401))
        )
        let heuristic = FakePersonalAIModelProvider(reply: "heuristic answer", provider: .heuristic)
        let router = FallbackPersonalAIModelProvider(tiers: [
            .init(.onDeviceFoundationModel, apple),
            .init(.remoteCapableProvider, remote),
            .init(.heuristic, heuristic)
        ])
        let result = try await router.generate(request())
        #expect(result.provider == .heuristic)
        #expect(result.text == "heuristic answer")
    }

    @Test("diagnostic: behavior unchanged — a missing credential still maps to .unavailable and the router still falls through")
    func diagBehaviorUnchangedOnMissingCredential() async throws {
        let apple = FakePersonalAIModelProvider(error: FakePersonalAIError(message: "apple down"))
        let remote = RemotePersonalAIModelProvider(
            providerID: "openai",
            auth: FakePersonalAIRemoteAuth(token: nil),
            transport: OpenAIResponsesTransport(proxyURL: diagProxyURL, httpClient: FakeOpenAIProxyHTTPClient(status: 200))
        )
        let heuristic = FakePersonalAIModelProvider(reply: "heuristic answer", provider: .heuristic)
        let router = FallbackPersonalAIModelProvider(tiers: [
            .init(.onDeviceFoundationModel, apple),
            .init(.remoteCapableProvider, remote),
            .init(.heuristic, heuristic)
        ])
        let result = try await router.generate(request())
        #expect(result.provider == .heuristic)
    }

    // MARK: - app→proxy auth header: exact canonical contract
    // (root cause of the physical `authSchemeInvalid` 401: an empty
    //  credential transmitted as `Authorization: Bearer ` → the platform
    //  strips the trailing space → the Worker sees `Bearer` and rejects on
    //  scheme before any comparison)

    private func authHeader(_ req: URLRequest?) -> String? {
        req?.value(forHTTPHeaderField: "Authorization")
    }

    @Test("a non-empty credential is sent as exactly one 'Bearer <token>' header, token preserved verbatim")
    func nonEmptyCredentialSentAsCanonicalBearer() async throws {
        let http = FakeOpenAIProxyHTTPClient(status: 200, body: Data(#"{"output":[{"type":"message","content":[{"type":"output_text","text":"ok"}]}]}"#.utf8))
        let provider = RemotePersonalAIModelProvider(
            providerID: "openai",
            auth: FakePersonalAIRemoteAuth(token: "abc123XYZ+/="),
            transport: OpenAIResponsesTransport(proxyURL: diagProxyURL, httpClient: http)
        )
        _ = try await provider.generate(request())
        let header = try #require(authHeader(await http.lastRequest))
        #expect(header == "Bearer abc123XYZ+/=")
        #expect(header.hasPrefix("Bearer Bearer") == false)   // no duplicate prefix
    }

    @Test("surrounding whitespace/newlines on the credential are trimmed before it is sent — the wire header matches the Worker's exact comparison")
    func credentialIsTrimmedBeforeSending() async throws {
        let http = FakeOpenAIProxyHTTPClient(status: 200, body: Data(#"{"output":[{"type":"message","content":[{"type":"output_text","text":"ok"}]}]}"#.utf8))
        let provider = RemotePersonalAIModelProvider(
            providerID: "openai",
            auth: FakePersonalAIRemoteAuth(token: "  the-real-secret\n"),
            transport: OpenAIResponsesTransport(proxyURL: diagProxyURL, httpClient: http)
        )
        _ = try await provider.generate(request())
        #expect(authHeader(await http.lastRequest) == "Bearer the-real-secret")
    }

    @Test("an empty credential ('') fails closed as .unavailable BEFORE any HTTP — reason=emptyCredential, credentialPresent=no, transport never called")
    func emptyCredentialFailsClosedBeforeHTTP() async throws {
        let http = FakeOpenAIProxyHTTPClient(status: 200)
        let provider = RemotePersonalAIModelProvider(
            providerID: "openai",
            auth: FakePersonalAIRemoteAuth(token: ""),
            transport: OpenAIResponsesTransport(proxyURL: diagProxyURL, httpClient: http)
        )
        let captured = await StdoutCapture.capture { _ = try? await provider.generate(request()) }
        #expect(captured.contains("failureStage=credentialCheck"))
        #expect(captured.contains("credentialPresent=no"))
        #expect(captured.contains("reason=emptyCredential"))
        #expect(captured.contains("PERSONAL_AI_REMOTE_TRANSPORT") == false)
        #expect(await http.requests.isEmpty)
    }

    @Test("a whitespace-only credential also fails closed as .unavailable before any HTTP")
    func whitespaceOnlyCredentialFailsClosedBeforeHTTP() async throws {
        let http = FakeOpenAIProxyHTTPClient(status: 200)
        let provider = RemotePersonalAIModelProvider(
            providerID: "openai",
            auth: FakePersonalAIRemoteAuth(token: "   \n\t "),
            transport: OpenAIResponsesTransport(proxyURL: diagProxyURL, httpClient: http)
        )
        let captured = await StdoutCapture.capture { _ = try? await provider.generate(request()) }
        #expect(captured.contains("reason=emptyCredential"))
        #expect(await http.requests.isEmpty)
    }

    @Test("a nil credential still classifies as reason=missingCredential (distinct from emptyCredential)")
    func nilCredentialClassifiesAsMissing() async throws {
        let http = FakeOpenAIProxyHTTPClient(status: 200)
        let provider = RemotePersonalAIModelProvider(
            providerID: "openai",
            auth: FakePersonalAIRemoteAuth(token: nil),
            transport: OpenAIResponsesTransport(proxyURL: diagProxyURL, httpClient: http)
        )
        let captured = await StdoutCapture.capture { _ = try? await provider.generate(request()) }
        #expect(captured.contains("reason=missingCredential"))
        #expect(captured.contains("reason=emptyCredential") == false)
        #expect(await http.requests.isEmpty)
    }

    @Test("behavior unchanged: an empty credential still ends with the router falling through to heuristic")
    func emptyCredentialRouterStillFallsThrough() async throws {
        let apple = FakePersonalAIModelProvider(error: FakePersonalAIError(message: "apple down"))
        let remote = RemotePersonalAIModelProvider(
            providerID: "openai",
            auth: FakePersonalAIRemoteAuth(token: ""),
            transport: OpenAIResponsesTransport(proxyURL: diagProxyURL, httpClient: FakeOpenAIProxyHTTPClient(status: 200))
        )
        let heuristic = FakePersonalAIModelProvider(reply: "heuristic answer", provider: .heuristic)
        let router = FallbackPersonalAIModelProvider(tiers: [
            .init(.onDeviceFoundationModel, apple),
            .init(.remoteCapableProvider, remote),
            .init(.heuristic, heuristic)
        ])
        let result = try await router.generate(request())
        #expect(result.provider == .heuristic)
        #expect(result.text == "heuristic answer")
    }

    @Test("no secret / no Bearer header value appears in the diagnostic output for the empty-credential path")
    func emptyCredentialDiagnosticIsContentFree() async throws {
        let http = FakeOpenAIProxyHTTPClient(status: 200)
        let provider = RemotePersonalAIModelProvider(
            providerID: "openai",
            auth: FakePersonalAIRemoteAuth(token: "  "),
            transport: OpenAIResponsesTransport(proxyURL: diagProxyURL, httpClient: http)
        )
        let captured = await StdoutCapture.capture { _ = try? await provider.generate(request()) }
        #expect(captured.contains("Bearer") == false)
        #expect(captured.contains("Authorization") == false)
    }
}

/// **Remote tier diagnostics in the system log.** A physical run launched
/// with the remote flag (`G2_COMPOSITION remoteDevFlagEnabled=true`) showed
/// no trace of whether the remote request was built, refused before
/// sending, or failed on the network — those lines went to stdout only.
/// These read the process's own unified log (`OSLogStore`) through the real
/// `RemotePersonalAIModelProvider` / `OpenAIResponsesTransport` /
/// `FallbackPersonalAIModelProvider`; only the HTTP client and the
/// credential are fakes, never the real network or a real secret.
@Suite("Personal AI: remote tier diagnostics reach the system log")
struct RemotePersonalAISystemLogTests {

    private let fakeToken = "fake-test-token-do-not-use"

    private func request(_ message: String) -> PersonalAIGenerationRequest {
        PersonalAIGenerationRequest(personalContext: .empty, messages: [], userMessage: message)
    }

    /// A per-test proxy host, so assertions never see lines logged by tests
    /// running in parallel.
    private func transport(host: String, error: Error? = nil, status: Int = 200) -> OpenAIResponsesTransport {
        OpenAIResponsesTransport(
            proxyURL: URL(string: "https://\(host)/personal-ai/generate")!,
            httpClient: FakeOpenAIProxyHTTPClient(status: status, error: error)
        )
    }

    /// `personalAI`-category lines logged by this process since `start`.
    private func systemLog(since start: Date) throws -> [String] {
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        return try store.getEntries(at: store.position(date: start))
            .compactMap { $0 as? OSLogEntryLog }
            .filter { $0.category == "personalAI" }
            .map(\.composedMessage)
    }

    @Test("no credential → the system log says the remote request was refused before sending")
    func missingCredentialLogged() async throws {
        let host = "nocred-\(UUID().uuidString.lowercased()).example.invalid"
        let start = Date().addingTimeInterval(-1)
        let provider = RemotePersonalAIModelProvider(
            providerID: "openai", auth: FakePersonalAIRemoteAuth(token: nil), transport: transport(host: host)
        )
        await #expect(throws: PersonalAIProviderOutcome.self) { _ = try await provider.generate(request("q")) }

        let lines = try systemLog(since: start)
        #expect(lines.contains { $0.contains("PERSONAL_AI_REMOTE_PROVIDER") && $0.contains("failureStage=credentialCheck") && $0.contains("reason=missingCredential") }, "\(lines)")
        #expect(!lines.contains { $0.contains("PERSONAL_AI_REMOTE_TRANSPORT") && $0.contains(host) }, "nothing may be sent without a credential")
    }

    @Test("DNS failure (-1003) → the system log shows the request was built, sent, and failed on the network with that code")
    func dnsFailureLogged() async throws {
        let marker = "remote-dns-\(UUID().uuidString)"
        let host = "dns-\(UUID().uuidString.lowercased()).example.invalid"
        let start = Date().addingTimeInterval(-1)
        let provider = RemotePersonalAIModelProvider(
            providerID: "openai", auth: FakePersonalAIRemoteAuth(token: fakeToken),
            transport: transport(host: host, error: URLError(.cannotFindHost))
        )
        await #expect(throws: PersonalAIProviderOutcome.self) { _ = try await provider.generate(request(marker)) }

        let lines = try systemLog(since: start)
        #expect(lines.contains { $0.contains("PERSONAL_AI_REMOTE_PROVIDER") && $0.contains("request userHash=") && $0.contains("userLen=\(marker.count)") }, "\(lines)")
        #expect(lines.contains { $0.contains("PERSONAL_AI_REMOTE_TRANSPORT") && $0.contains("host=\(host)") && $0.contains("urlErrorCode=-1003") }, "\(lines)")
        #expect(lines.contains { $0.contains("PERSONAL_AI_REMOTE_PROVIDER") && $0.contains("failed failureStage=transport") }, "\(lines)")
        #expect(!lines.contains { $0.contains(marker) || $0.contains(fakeToken) }, "question or credential reached the system log")
    }

    @Test("through the real router: FM fails, remote hits a DNS failure, heuristic answers — every step is in the system log")
    func routerFallbackChainLogged() async throws {
        let marker = "remote-chain-\(UUID().uuidString)"
        let host = "chain-\(UUID().uuidString.lowercased()).example.invalid"
        let start = Date().addingTimeInterval(-1)
        let router = FallbackPersonalAIModelProvider(tiers: PersonalAIProviderComposition.tiers(
            appleProvider: FakePersonalAIModelProvider(error: PersonalAIError.modelUnavailable(reason: "test")),
            remoteEnabled: true,
            remoteAuth: FakePersonalAIRemoteAuth(token: fakeToken),
            remoteTransport: transport(host: host, error: URLError(.cannotFindHost)),
            heuristicProvider: FakePersonalAIModelProvider(reply: "heuristic", provider: .heuristic)
        ))
        let result = try await router.generate(request(marker))
        #expect(result.provider == .heuristic)

        let lines = try systemLog(since: start)
        #expect(lines.contains { $0.contains("tier=onDeviceFoundationModel outcome=failed") }, "\(lines)")
        #expect(lines.contains { $0.contains("PERSONAL_AI_REMOTE_TRANSPORT") && $0.contains("host=\(host)") && $0.contains("urlErrorCode=-1003") }, "\(lines)")
        #expect(lines.contains { $0.contains("tier=remoteCapableProvider outcome=failed category=transientFailure") }, "\(lines)")
        #expect(lines.contains { $0.contains("tier=heuristic outcome=success") }, "\(lines)")
        #expect(!lines.contains { $0.contains(marker) || $0.contains(fakeToken) })
    }

    @Test("remote success → the system log shows the request and a successful response, without its text")
    func remoteSuccessLogged() async throws {
        let marker = "remote-ok-\(UUID().uuidString)"
        let start = Date().addingTimeInterval(-1)
        let provider = RemotePersonalAIModelProvider(
            providerID: "openai", auth: FakePersonalAIRemoteAuth(token: fakeToken),
            transport: FakePersonalAIRemoteTransport(reply: "reply-\(marker)")
        )
        _ = try await provider.generate(request(marker))

        let lines = try systemLog(since: start)
        #expect(lines.contains { $0.contains("PERSONAL_AI_REMOTE_PROVIDER") && $0.contains("success failureStage=none") && $0.contains("respLen=") }, "\(lines)")
        #expect(!lines.contains { $0.contains(marker) || $0.contains(fakeToken) })
    }
}
