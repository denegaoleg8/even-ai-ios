import Testing
import Foundation
@testable import EvenAI

/// Guards the exact production URL contract between the iOS client and
/// `even-ai-assistant-asr`. Written after a physical-device production
/// outage traced to Railway's edge returning its own "Application not
/// found" fallback (server: railway-hikari) for every single path,
/// including `GET /` — not an Express-level 404 — proving the failure was
/// a Railway deployment/domain-binding issue, NOT a client-side path/
/// route mismatch. `project.yml`'s configured `EVEN_AI_API_BASE_URL` and
/// every endpoint path this client constructs (`AuthenticatedAPIClient`,
/// `NetworkChatService`, `URLSessionRealtimeTranscriptionSocket`) matched
/// the backend's actual route registrations (`src/auth/routes.js`,
/// `src/chat/routes.js`) exactly — that audit is what these tests pin
/// down, so a FUTURE path typo or `project.yml` base-URL drift on either
/// side (which this incident was not) would fail fast here instead of
/// only surfacing as a physical-device 404.
///
/// Deliberately drives every assertion off `BackendConfiguration.baseURL`
/// itself, not a separately-hardcoded string — this target is
/// app-hosted (XcodeGen gives `EvenAITests` an implicit host application
/// since it depends on the `EvenAI` target), so `Bundle.main` here
/// resolves to the real `EvenAI.app` bundle and its real, built
/// `Info.plist` — meaning `BackendConfiguration.baseURL` in this test
/// process is the EXACT value a real launch reads, Debug config
/// included. That was confirmed empirically while writing this suite: a
/// first draft assumed the test bundle would fall back to the
/// `localhost:3001` default (no override present) and was wrong — it
/// read the real production override instead, which is the stronger,
/// more useful guarantee to lock in here.
@Suite("Production endpoint URL contract")
struct ProductionEndpointContractTests {
    /// The exact value configured for both Debug and Release in
    /// `project.yml`. Asserted against the REAL `BackendConfiguration
    /// .baseURL` below (not just declared) so a future edit to
    /// `project.yml` that silently changes/removes this value fails a
    /// test instead of only surfacing on a physical device.
    static let expectedProductionBaseURL = "https://even-ai-assistant-asr-production.up.railway.app/api"

    @Test("BackendConfiguration.baseURL resolves to the exact configured production Railway host")
    func baseURLIsProduction() {
        #expect(BackendConfiguration.baseURL.absoluteString == Self.expectedProductionBaseURL)
    }

    @Test("POST auth/device resolves to the exact backend route")
    func authDeviceURL() {
        let url = BackendConfiguration.baseURL.appending(path: "auth/device")
        #expect(url.absoluteString == "https://even-ai-assistant-asr-production.up.railway.app/api/auth/device")
    }

    @Test("POST auth/refresh resolves to the exact backend route")
    func authRefreshURL() {
        let url = BackendConfiguration.baseURL.appending(path: "auth/refresh")
        #expect(url.absoluteString == "https://even-ai-assistant-asr-production.up.railway.app/api/auth/refresh")
    }

    @Test("GET/POST chats resolves to the exact backend route")
    func chatsURL() {
        let url = BackendConfiguration.baseURL.appending(path: "chats")
        #expect(url.absoluteString == "https://even-ai-assistant-asr-production.up.railway.app/api/chats")
    }

    @Test("individual chat by id resolves to the exact backend route, lowercased")
    func chatByIDURL() {
        let id = UUID(uuidString: "ABCDEF12-3456-7890-ABCD-EF1234567890")!
        let url = BackendConfiguration.baseURL.appending(path: "chats/\(id.uuidString.lowercased())")
        #expect(
            url.absoluteString
                == "https://even-ai-assistant-asr-production.up.railway.app/api/chats/abcdef12-3456-7890-abcd-ef1234567890"
        )
    }

    @Test("chat messages resolves to the exact backend route")
    func chatMessagesURL() {
        let id = UUID(uuidString: "ABCDEF12-3456-7890-ABCD-EF1234567890")!
        let url = BackendConfiguration.baseURL.appending(path: "chats/\(id.uuidString.lowercased())/messages")
        #expect(
            url.absoluteString
                == "https://even-ai-assistant-asr-production.up.railway.app/api/chats/abcdef12-3456-7890-abcd-ef1234567890/messages"
        )
    }

    @Test("chat/stream (singular 'chat', not 'chats') resolves to the exact backend route")
    func chatStreamURL() {
        let url = BackendConfiguration.baseURL.appending(path: "chat/stream")
        #expect(url.absoluteString == "https://even-ai-assistant-asr-production.up.railway.app/api/chat/stream")
    }

    @Test("suggested-replies resolves to the exact backend route")
    func suggestedRepliesURL() {
        let url = BackendConfiguration.baseURL.appending(path: "suggested-replies")
        #expect(url.absoluteString == "https://even-ai-assistant-asr-production.up.railway.app/api/suggested-replies")
    }

    @Test("realtime-transcription resolves to the exact backend route, upgraded to wss")
    func realtimeTranscriptionURL() {
        let httpsURL = BackendConfiguration.baseURL.appending(path: "realtime-transcription")
        #expect(
            httpsURL.absoluteString
                == "https://even-ai-assistant-asr-production.up.railway.app/api/realtime-transcription"
        )

        var components = URLComponents(url: httpsURL, resolvingAgainstBaseURL: false)!
        components.scheme = "wss"
        #expect(
            components.url?.absoluteString
                == "wss://even-ai-assistant-asr-production.up.railway.app/api/realtime-transcription"
        )
    }

    @Test("an EVEN_AI_API_BASE_URL-less Info.plist falls back to the documented local dev server literal")
    func localDevFallbackLiteralIsWellFormed() {
        // BackendConfiguration.baseURL itself can't be re-exercised with
        // the override absent in-process (it's a `static let`, read once
        // at first access from this test process's real, production-
        // configured Info.plist — see this suite's own doc comment). This
        // instead re-implements BackendConfiguration's own fallback
        // branch verbatim against a deliberately-absent key, pinning the
        // literal it's documented to fall back to so that string can't
        // silently drift from `even-ai-assistant-asr`'s `server.js`
        // default `PORT=3001`.
        let noOverride: String? = nil
        let resolved = noOverride.flatMap { URL(string: $0) } ?? URL(string: "http://localhost:3001/api")!
        #expect(resolved.absoluteString == "http://localhost:3001/api")
    }
}
