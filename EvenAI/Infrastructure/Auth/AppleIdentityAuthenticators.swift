import Foundation
#if canImport(AuthenticationServices)
import AuthenticationServices
import UIKit
#endif
import CryptoKit

// MARK: - Sign in with Apple — real (AuthenticationServices)

/// Real `AppleIdentityAuthenticating` — thin wrapper over
/// `ASAuthorizationController` / `ASAuthorizationAppleIDProvider`. Compiled
/// unconditionally; behaves correctly wherever it runs:
///
/// - **This project's current free "Personal Team" signing** (no Sign in
///   with Apple entitlement configured — the same external prerequisite
///   already tracked for CloudKit and App Attest): `isAvailable()` returns
///   `false`, and every other call throws `.notConfigured`/`.authorizationFailed`
///   rather than attempting a real interactive flow that cannot succeed.
/// - **A real device with the capability configured** (a future, separately
///   approved step — B6/B7 in the architecture review): works for real.
///
/// **Not instantiated with any special "production" ceremony** —
/// `PersonalAIContainer.live` always constructs this type (mirroring
/// `DeviceAppAttestProvider`'s always-constructed-but-runtime-dormant
/// pattern), but it reaches no user-visible capability, no App ID change,
/// and no real Apple network call unless the capability already exists.
/// Holds no key material of its own; the identity token it returns is
/// exactly what Apple's SDK hands back, held only in memory for the single
/// call that needs it (see `PersonalAIService.linkAppleIdentity()`).
struct DeviceAppleIdentityAuthenticator: AppleIdentityAuthenticating {

    #if canImport(AuthenticationServices)

    func isAvailable() async -> Bool {
        // Unlike `DCAppAttestService.isSupported`, iOS exposes NO public,
        // synchronous "does this app have the Sign in with Apple
        // entitlement" capability check — `ASAuthorizationController`
        // requests simply fail at runtime (via the delegate's error
        // callback) when the entitlement is absent, rather than reporting
        // "unsupported" up front. Rather than reach for an undocumented/
        // private API to approximate one, this is honestly hardcoded to
        // `false` until B6 (capability activation) — at which point this
        // single line flips to `true` (or reads a build setting), with no
        // other change required anywhere in this file or its callers. This
        // is a deliberate, documented default, never a disguised "always
        // works" stand-in: every other method in this type still fails
        // correctly (via `.notConfigured`/`.authorizationFailed`) even if
        // this were somehow bypassed.
        false
    }

    @MainActor
    func requestSignIn(nonce: String) async throws -> AppleIdentityCredential {
        guard await isAvailable() else { throw AppleIdentityError.notConfigured }
        let hashedNonce = Data(SHA256.hash(data: Data(nonce.utf8))).map { String(format: "%02x", $0) }.joined()

        let provider = ASAuthorizationAppleIDProvider()
        let request = provider.createRequest()
        // Deliberately NO requested scopes (`.fullName`/`.email` both
        // omitted) — see this type's own doc comment and the architecture
        // review's Section 3: requesting nothing means Apple never returns
        // real name/email data in the first place, so there is nothing to
        // discard later. `sub` (via `.user`) is sufficient identity.
        request.requestedScopes = []
        request.nonce = hashedNonce

        let controller = ASAuthorizationController(authorizationRequests: [request])
        let delegate = SignInDelegate()
        controller.delegate = delegate
        controller.presentationContextProvider = delegate
        // `delegate` is kept alive by being captured in this closure (and by
        // `controller.delegate`/`.presentationContextProvider` for the
        // duration of the call) — no extra lifetime management needed.
        return try await withCheckedThrowingContinuation { continuation in
            delegate.continuation = continuation
            controller.performRequests()
        }
    }

    @MainActor
    func credentialState(forUserID appleUserID: String) async -> AppleCredentialState {
        await withCheckedContinuation { continuation in
            ASAuthorizationAppleIDProvider().getCredentialState(forUserID: appleUserID) { state, _ in
                switch state {
                case .authorized: continuation.resume(returning: .authorized)
                case .revoked: continuation.resume(returning: .revoked)
                case .notFound: continuation.resume(returning: .notFound)
                case .transferred: continuation.resume(returning: .transferred)
                @unknown default: continuation.resume(returning: .notFound)
                }
            }
        }
    }

    /// Bridges `ASAuthorizationControllerDelegate`'s callback API to
    /// `async`/`await` — the same continuation-wrapping shape
    /// `DeviceAppAttestProvider` already uses for `DCAppAttestService`.
    private final class SignInDelegate: NSObject, ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding, @unchecked Sendable {
        var continuation: CheckedContinuation<AppleIdentityCredential, Error>?

        func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
            guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential else {
                continuation?.resume(throwing: AppleIdentityError.malformedCredential)
                continuation = nil
                return
            }
            guard let tokenData = credential.identityToken else {
                continuation?.resume(throwing: AppleIdentityError.missingIdentityToken)
                continuation = nil
                return
            }
            guard let token = String(data: tokenData, encoding: .utf8), !token.isEmpty else {
                continuation?.resume(throwing: AppleIdentityError.malformedCredential)
                continuation = nil
                return
            }
            continuation?.resume(returning: AppleIdentityCredential(appleUserID: credential.user, identityToken: token))
            continuation = nil
        }

        func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: Error) {
            let mapped: AppleIdentityError
            if let authError = error as? ASAuthorizationError {
                switch authError.code {
                case .canceled: mapped = .userCancelled
                default: mapped = .authorizationFailed
                }
            } else {
                mapped = .authorizationFailed
            }
            // Never logs `error`'s raw description — it could, in principle,
            // echo request content back. Only the mapped, non-sensitive
            // case is ever surfaced further up (see PersonalAIService).
            continuation?.resume(throwing: mapped)
            continuation = nil
        }

        func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
            // The active key window's scene, if any. A `nil`/empty fallback
            // window is only reachable in a headless/test context, which
            // never calls this real adapter (tests use the fake).
            let scene = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive }
            return scene?.windows.first { $0.isKeyWindow } ?? scene?.windows.first ?? ASPresentationAnchor()
        }
    }

    #else
    // A platform with no AuthenticationServices at all (should not occur
    // for an iOS target, kept only so this type always compiles everywhere).
    func isAvailable() async -> Bool { false }
    func requestSignIn(nonce: String) async throws -> AppleIdentityCredential { throw AppleIdentityError.notConfigured }
    func credentialState(forUserID appleUserID: String) async -> AppleCredentialState { .notFound }
    #endif
}


// MARK: - Sign in with Apple — fake (DEBUG only)

#if DEBUG
/// Test/dev double for `AppleIdentityAuthenticating` — **no Apple server
/// contact, no `ASAuthorizationController`.** `#if DEBUG` only, matching
/// `FakeAppAttestProvider`'s existing dev-only pattern — does not exist in
/// a Release binary, so it can never silently become a Release
/// authorization path (the Worker's own verification independently rejects
/// anything that isn't a genuinely Apple-signed token regardless of what an
/// iOS client claims, which is the actual security backstop — this gate is
/// defense in depth on top of that).
final class FakeAppleIdentityAuthenticator: AppleIdentityAuthenticating, @unchecked Sendable {
    /// What `requestSignIn` should do on its next call.
    enum SignInOutcome: Sendable, Equatable {
        case success(appleUserID: String, identityToken: String)
        case userCancelled
        case authorizationFailed
        case missingIdentityToken
        case malformedCredential
    }

    private let lock = NSLock()
    private var _available = true
    private var _signInOutcome: SignInOutcome = .success(appleUserID: "fake.apple.user.001", identityToken: "fake-identity-token")
    private var _credentialStateOverride: AppleCredentialState = .authorized
    private(set) var requestSignInCallCount = 0
    private(set) var lastNonce: String?

    var available: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _available }
        set { lock.lock(); _available = newValue; lock.unlock() }
    }
    var signInOutcome: SignInOutcome {
        get { lock.lock(); defer { lock.unlock() }; return _signInOutcome }
        set { lock.lock(); _signInOutcome = newValue; lock.unlock() }
    }
    var credentialStateOverride: AppleCredentialState {
        get { lock.lock(); defer { lock.unlock() }; return _credentialStateOverride }
        set { lock.lock(); _credentialStateOverride = newValue; lock.unlock() }
    }

    /// Synchronous — Swift's concurrency checker disallows calling
    /// `NSLock.lock()`/`.unlock()` directly inside an `async` function body
    /// (holding a lock across a suspension point is unsafe); routing
    /// through a plain sync helper, called FROM the async function, is the
    /// standard fix (mirrors `FakeAppAttestProvider`'s `store(_:for:)` /
    /// `storedKey(for:)` helpers, which exist for the same reason).
    private func recordSignInCall(nonce: String) {
        lock.lock(); requestSignInCallCount += 1; lastNonce = nonce; lock.unlock()
    }

    func isAvailable() async -> Bool { available }

    func requestSignIn(nonce: String) async throws -> AppleIdentityCredential {
        recordSignInCall(nonce: nonce)
        guard available else { throw AppleIdentityError.notConfigured }
        switch signInOutcome {
        case .success(let appleUserID, let identityToken):
            return AppleIdentityCredential(appleUserID: appleUserID, identityToken: identityToken)
        case .userCancelled: throw AppleIdentityError.userCancelled
        case .authorizationFailed: throw AppleIdentityError.authorizationFailed
        case .missingIdentityToken: throw AppleIdentityError.missingIdentityToken
        case .malformedCredential: throw AppleIdentityError.malformedCredential
        }
    }

    func credentialState(forUserID appleUserID: String) async -> AppleCredentialState {
        credentialStateOverride
    }
}
#endif
