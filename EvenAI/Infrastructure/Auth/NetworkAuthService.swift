import Foundation

/// Real backend-backed implementation of `AuthServicing`. Holds no
/// mutable state of its own — every session mutation (installing a new
/// access/refresh token pair, clearing one) is delegated to the shared
/// `AuthenticatedAPIClient`, which is what makes it safe for this to be
/// a plain `Sendable` struct rather than an actor.
struct NetworkAuthService: AuthServicing {
    private let apiClient: AuthenticatedAPIClient
    private let deviceIdentityStore: DeviceIdentityStoring
    private let platform = "ios"

    init(
        apiClient: AuthenticatedAPIClient,
        deviceIdentityStore: DeviceIdentityStoring = KeychainDeviceIdentityStore()
    ) {
        self.apiClient = apiClient
        self.deviceIdentityStore = deviceIdentityStore
    }

    func restoreSession() async throws -> User {
        do {
            return try await apiClient.recoverSession()
        } catch {
            throw Self.mapError(error)
        }
    }

    /// Overrides the protocol's default (`restoreSession()`) to call
    /// through to `AuthenticatedAPIClient.retrySessionRecovery()` instead
    /// of `recoverSession()` — the one call that bypasses the cooldown a
    /// recent failed recovery leaves in place, since this is only ever
    /// reached via a deliberate human tap (see both methods' own doc
    /// comments).
    func retrySession() async throws -> User {
        do {
            return try await apiClient.retrySessionRecovery()
        } catch {
            throw Self.mapError(error)
        }
    }

    func signUp(email: String, password: String, displayName: String?) async throws -> User {
        var payload: [String: String] = ["email": email, "password": password]
        if let displayName { payload["displayName"] = displayName }

        do {
            let body = try JSONEncoder.evenAI.encode(payload)
            let data = try await apiClient.post("auth/signup", body: body)
            let user = try JSONDecoder.evenAI.decode(SignupResponseDTO.self, from: data).account.toDomain()
            Self.trace(stage: "signup", outcome: "ok", error: nil)
            return user
        } catch {
            Self.trace(stage: "signup", outcome: "failed", error: error)
            throw Self.mapError(error)
        }
    }

    /// Privacy-safe auth diagnostic — endpoint-configured yes/no, HTTP status,
    /// and the mapped error category ONLY. Never an email, password, token,
    /// display name, response body, or the backend URL.
    private static func trace(stage: String, outcome: String, error: Error?) {
        var line = "stage=\(stage) outcome=\(outcome) endpointConfigured=\(BackendConfiguration.isEndpointConfigured ? "yes" : "no")"
        if let error {
            if let client = error as? AuthenticatedAPIClientError {
                switch client {
                case .http(let status, let code):
                    line += " httpStatus=\(status) backendCode=\(code ?? "none")"
                case .rateLimited(let s):
                    line += " httpStatus=429 retryAfter=\(s)"
                case .offline:
                    line += " transport=offline"
                case .invalidResponse:
                    line += " transport=invalidResponse"
                case .underlying:
                    line += " transport=underlying"
                case .notAuthenticated, .sessionExpired:
                    line += " auth=rejected"
                }
            }
            line += " category=\(mapError(error))"
        }
        DiagnosticTrace.log("AUTH", line)
    }

    func signIn(email: String, password: String) async throws -> AuthResult {
        let deviceID = deviceIdentityStore.currentDeviceID()
        let payload: [String: String] = [
            "email": email,
            "password": password,
            "deviceId": deviceID.uuidString,
            "platform": platform,
            "appVersion": Self.appVersion,
        ]

        do {
            let body = try JSONEncoder.evenAI.encode(payload)
            // recoverOn401: false — a 401 here always means wrong
            // credentials (login doesn't depend on any existing
            // session), never "no session established yet," so
            // attempting recovery would just waste a round trip before
            // surfacing the same invalid-credentials error.
            let data = try await apiClient.post("auth/login", body: body, recoverOn401: false)
            let decoded = try JSONDecoder.evenAI.decode(LoginResponseDTO.self, from: data)
            await apiClient.installSession(accessToken: decoded.accessToken, refreshToken: decoded.refreshToken)
            return AuthResult(
                user: decoded.account.toDomain(),
                mergeAvailableFrom: decoded.mergeAvailableFrom,
                mergeToken: decoded.mergeToken
            )
        } catch {
            throw Self.mapError(error)
        }
    }

    // Deliberately never throws, regardless of the protocol's `throws`
    // signature: signing out must always succeed locally — clearing the
    // session is what "the app must never break because authentication
    // fails" means here. The server-side revoke is best-effort; if it
    // fails (offline, server down), the local session still clears.
    func signOut() async throws {
        if let refreshToken = await apiClient.currentRefreshToken() {
            let body = try? JSONEncoder.evenAI.encode(["refreshToken": refreshToken])
            _ = try? await apiClient.post("auth/logout", body: body)
        }
        await apiClient.clearSession()
    }

    func signOutEverywhere() async throws {
        _ = try? await apiClient.post("auth/logout-all", body: nil)
        await apiClient.clearSession()
    }

    func sessionChanges() async -> AsyncStream<User> {
        await apiClient.sessionChanges()
    }

    func mergeAccount(fromAccountID: User.ID, mergeToken: String?) async throws -> Int {
        do {
            var payload: [String: String] = ["fromAccountId": fromAccountID.uuidString]
            if let mergeToken { payload["mergeToken"] = mergeToken }
            let body = try JSONEncoder.evenAI.encode(payload)
            let data = try await apiClient.post("auth/merge", body: body)
            return try JSONDecoder.evenAI.decode(MergeResponseDTO.self, from: data).mergedChatCount
        } catch {
            throw Self.mapError(error)
        }
    }

    // MARK: - Private

    private static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
    }

    private static func mapError(_ error: Error) -> AuthError {
        guard let clientError = error as? AuthenticatedAPIClientError else { return .unknown }
        switch clientError {
        case .offline:
            return .offline
        case .sessionExpired, .notAuthenticated:
            return .sessionExpired
        case .rateLimited(let retryAfterSeconds):
            return .rateLimited(retryAfterSeconds: retryAfterSeconds)
        case .invalidResponse, .underlying:
            return .serverUnavailable
        case .http(let status, let code):
            switch code {
            case "INVALID_CREDENTIALS": return .invalidCredentials
            case "EMAIL_ALREADY_EXISTS": return .emailAlreadyExists
            case "ACCOUNT_ALREADY_CLAIMED": return .accountAlreadyClaimed
            case "ACCOUNT_NOT_FOUND": return .accountNotFound
            case "CANNOT_MERGE_CLAIMED_ACCOUNT": return .cannotMergeClaimedAccount
            case "INVALID_MERGE_TOKEN": return .invalidMergeToken
            case "UNAUTHORIZED": return .sessionExpired
            default: return status >= 500 ? .serverUnavailable : .unknown
            }
        }
    }
}
