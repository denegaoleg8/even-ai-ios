import Foundation

// MARK: - R2 Durability V1 — Stage B: Sign in with Apple (iOS seam)
//
// Sign in with Apple here is an OPTIONAL identity-linking CONVENIENCE for
// off-device backup — never app-wide authentication. Personal AI Chat,
// memory, G2, Live Translation, and Recovery Code v2 all work with ZERO
// dependency on anything in this file ever being called. This mirrors
// `AppAttestProviding`'s own posture exactly: App Attest proves "legitimate
// app instance," Sign in with Apple (this file) proves "same real-world
// user across devices" — neither is, or ever becomes, the disaster-recovery
// root. That root remains the user-held Recovery Code v2 (see
// `PersonalAIRecoveryKey.swift`'s own doc comment on the trust split).
//
// Provider-neutral by design (deliberately not `ASAuthorizationController`
// directly), so the whole linking flow is testable without Apple's servers
// or a real device, and a future non-Apple identity provider could conform
// without touching any caller. `DeviceAppleIdentityAuthenticator` (real,
// `AuthenticationServices`-backed) and `FakeAppleIdentityAuthenticator`
// (`#if DEBUG`) are the two conformers — see
// `EvenAI/Infrastructure/Auth/AppleIdentityAuthenticators.swift`.

/// Whether a previously-linked Apple identity is still usable. Recomputed
/// live on demand — never cached as a stored "last known state", since a
/// stale cache would be actively wrong exactly when it matters most (right
/// after a revocation).
enum AppleCredentialState: Sendable, Equatable {
    case authorized
    case revoked
    case notFound
    /// Apple's rare account-migration case — its own state so a caller
    /// can't mistake it for `.authorized`.
    case transferred
}

/// What one successful interactive Sign-in-with-Apple attempt yields.
/// Deliberately narrow: nothing here is ever persisted verbatim except
/// `appleUserID` (see `KeychainAppleIdentityStore`) — no email, no name,
/// no authorization code. `identityToken` is held only long enough to reach
/// the Worker once; never logged, never written to disk, never passed to
/// any call site other than the one adoption/link call that needs it (see
/// `PersonalAIService.linkAppleIdentity()`).
struct AppleIdentityCredential: Sendable, Equatable {
    /// Apple's stable, per-app, opaque subject identifier ("sub"). Safe to
    /// persist — never an email, never a display name, never PII.
    let appleUserID: String
    /// The identity token (a JWT) to send to the Worker for verification.
    /// Treat like a bearer credential: never logged, never persisted.
    let identityToken: String
}

/// Every case is a **fail-closed** signal — none of them are ever treated
/// as "proceed anyway". Mirrors `AppAttestError`'s posture exactly.
///
/// `userCancelled` and the "not available/not configured" family are
/// expected, unremarkable states an honest UI should never alarm the user
/// over (see `PersonalAIService.AppleIdentityStatus` / Settings copy).
enum AppleIdentityError: Error, Equatable, Sendable {
    /// The user dismissed the Sign in with Apple sheet. Not a failure.
    case userCancelled
    /// A previously-linked Apple identity is no longer valid (the user
    /// revoked it, removed the app, or removed their Apple ID entirely).
    case credentialRevoked
    /// A generic `AuthenticationServices` failure that isn't cancellation.
    case authorizationFailed
    /// Apple returned a credential with no usable identity token.
    case missingIdentityToken
    /// The returned credential could not be decoded into
    /// `AppleIdentityCredential` (e.g. the identity token wasn't valid UTF-8).
    case malformedCredential
    /// The Worker rejected the identity token (bad signature, wrong
    /// issuer/audience, expired, or any other verification failure) —
    /// collapsed into one case; the specific claim that failed is never
    /// surfaced to the user or logged (see `AppleJWTVerifier`'s own
    /// doc comment on the Worker side).
    case workerRejectedIdentity
    /// A verified Apple identity maps to a DIFFERENT ownerTag than the one
    /// this device currently claims — resolving this is an explicit user
    /// decision (see the architecture review's Section 7 Scenario A),
    /// never something this layer auto-resolves.
    case identityConflict
    /// No Worker endpoint is configured (`configuredWorkerEndpoint == nil`)
    /// — the honest, expected default today. Never surfaced as an error;
    /// the UI hides the whole feature in this state (see Section 4 of the
    /// architecture review).
    case remoteUnavailable
    /// App Attest is unsupported/unconfigured on this device/build — same
    /// "hide, don't alarm" treatment as `.remoteUnavailable`.
    case appAttestUnavailable
    /// Sign in with Apple itself isn't available (capability not
    /// configured, simulator, or `isAvailable()` otherwise returns
    /// `false`) — same "hide, don't alarm" treatment.
    case notConfigured
}

/// What the "Memory & Cloud" screen's optional Apple-identity row shows —
/// a plain state, no secret. Mirrors `PersonalAIRecoveryProtectionStatus`'s
/// role for Recovery Code v2.
enum PersonalAIAppleIdentityStatus: Sendable, Equatable {
    /// No Apple identity linked yet — the default, unremarkable state.
    case notLinked
    /// Linked; `appleUserID` is Apple's opaque subject id (safe to display
    /// only as "linked", never rendered verbatim — see the Settings copy).
    case linked(appleUserID: String)
    /// A previously-linked identity's credential is no longer valid.
    case credentialRevoked
    /// Sign in with Apple / the Worker / App Attest isn't available yet —
    /// the section should HIDE in this state, never show a disabled button
    /// or an error (see the architecture review's Section 4).
    case unavailable

    var isLinked: Bool { if case .linked = self { return true } else { return false } }
}

/// Provider-neutral seam over Sign in with Apple.
protocol AppleIdentityAuthenticating: Sendable {
    /// Whether this build/device can even attempt Sign in with Apple right
    /// now (capability configured, real device/OS support, etc.). Checked
    /// before every other call; `false` must short-circuit to
    /// `.notConfigured`, never a silent skip of the check.
    func isAvailable() async -> Bool

    /// Runs ONE interactive Sign-in-with-Apple attempt, bound to `nonce`.
    /// `nonce` must be the SAME base64 adoption challenge
    /// `BackupOwnershipAdopting.beginAppleIdentityAdoption(ownerTag:)`
    /// returns — this is what lets the Worker's `AppleJWTVerifier` bind the
    /// resulting identity token to one specific, single-use adoption
    /// attempt (the same role `clientDataHash` already plays for App
    /// Attest). Only ever called from an explicit user tap — never
    /// automatically, never on launch.
    func requestSignIn(nonce: String) async throws -> AppleIdentityCredential

    /// Non-interactive: resolves whether a previously-linked Apple user id
    /// is still valid. Safe to call on every relaunch / cold start —
    /// never blocks app usability while it resolves.
    func credentialState(forUserID appleUserID: String) async -> AppleCredentialState
}
