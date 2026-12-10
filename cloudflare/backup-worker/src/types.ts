// Wire types mirroring EvenAI/Infrastructure/PersonalAI/Backup/BackupCredentialProviders.swift's
// PresignRequestBody / PresignResponseBody exactly. This Worker is the server
// half of that existing, already-audited Swift contract — it must not invent
// a second, incompatible shape.

export type BackupObjectOperation = "put" | "get" | "delete" | "head" | "list";

export interface PresignRequestBody {
  operation: BackupObjectOperation;
  key: string;
  ownerTag: string;
  /** Optional client-supplied single-use token. When present, the replay
   * dedupe keys on `(subject, nonce)` — so re-sending a captured request body
   * is rejected regardless of the operation/key. When absent (older client),
   * the Worker falls back to the coarser `(subject, operation, key)` dedupe.
   * Mirrors the additive `nonce` field on the Swift `PresignRequestBody`. */
  nonce?: string;
}

/** `POST /delete-all` — remove every backup object for the authenticated
 * owner. No presigned URLs: the Worker deletes via its own R2 binding, so a
 * client never receives a delete capability for a whole namespace. */
export interface DeleteAllRequestBody {
  /** Unverified claim, cross-checked only; the owner acted on is always the
   * one derived from the verified identity. */
  ownerTag: string;
  nonce?: string;
}

export interface DeleteAllResponseBody {
  ok: true;
  /** How many objects were removed under the owner's namespace. */
  deleted: number;
}

export interface GrantScope {
  ownerTag: string;
  objectKey: string;
  operation: BackupObjectOperation;
}

export interface PresignResponseBody {
  url: string;
  headers?: Record<string, string>;
  expiresInSeconds: number;
  grantID?: string;
  scope?: GrantScope;
}

export interface ErrorBody {
  error: { code: string; message: string };
}

// Bindings + secrets this Worker expects. None of these values are created
// or set by this pass — see wrangler.jsonc's comments and
// PHASE2_R2_PRODUCTION_PATH.md § 11 for what remains a deployment gate.
export interface Env {
  BACKUP_BUCKET: R2Bucket;
  REPLAY_NONCES: KVNamespace;

  // NOTE: owner-tag derivation uses NO secret. It is `ownerTag v1` — a fixed,
  // compiled-in, domain-separated SHA-256 identical to the iOS client (see
  // ownerTag.ts and PHASE2_R2_DEPLOYMENT_READINESS.md §4). A Worker-only
  // secret salt here would only guarantee client/Worker DISAGREEMENT, so there
  // is deliberately no `OWNER_TAG_SALT` binding.

  // R2 S3-compatible API credentials, scoped to exactly the
  // evenai-personal-ai-backups bucket (Object Read & Write only). Required
  // because presigned URLs — the existing client contract — can only be
  // minted via AWS SigV4 signing against R2's S3 API; a binding alone cannot
  // produce a URL usable by an external client. Never set in this pass.
  R2_ACCESS_KEY_ID?: string;
  R2_SECRET_ACCESS_KEY?: string;
  // Account-scoped S3 API endpoint, e.g.
  // https://<account-id>.r2.cloudflarestorage.com
  R2_S3_ENDPOINT?: string;

  // DEV-ONLY test identity mechanism (see auth.ts). Must never be "true" in
  // a real deployment; documented here, not enabled anywhere by this pass.
  ALLOW_DEV_IDENTITY?: string;

  // Ownership-adoption state (see adopt.ts): registered ownership public
  // keys, single-use adopt challenges, and the App-Attest-attested-key
  // record. A SEPARATE KV namespace from REPLAY_NONCES so the two concerns
  // (presign replay vs. ownership adoption) never share key space. NOT
  // created by this pass — same placeholder-only posture as REPLAY_NONCES;
  // see wrangler.jsonc.
  OWNERSHIP_STATE: KVNamespace;

  // DEV-ONLY App Attest verification mechanism (see appAttest.ts). Must
  // never be "true" in a real deployment; documented here, not enabled
  // anywhere by this pass. A SEPARATE flag from ALLOW_DEV_IDENTITY —
  // App Attest (device legitimacy) and the `/presign` identity check
  // (which user) are different trust boundaries and must be independently
  // toggleable.
  ALLOW_DEV_ATTESTATION?: string;

  // Production App Attest verification (see appAttest.ts /
  // appAttestVerification.ts) — the App Attest "application identifier"
  // Apple's authData.rpIdHash is checked against, in the exact form Apple
  // defines: "<TeamID>.<BundleID>". Unset in this pass: `ProductionAppAttestVerifier`
  // is real, complete verification code, but stays functionally inert
  // (fails closed on every call) until this is configured — a real Team ID
  // does not exist until Apple Developer Program enrollment (a LATER,
  // separately-approved, paid step). Never hardcoded here or anywhere else
  // in this Worker.
  APP_ATTEST_APP_ID?: string;

  // Durable Object backing App Attest assertion replay protection (see
  // appAttestReplayDurableObject.ts / appAttestCounterStore.ts) — the
  // production-grade replacement for a rejected Workers-KV-based counter
  // store (KV cannot provide the atomic compare-and-swap this invariant
  // needs; a Durable Object's per-instance request serialization can).
  // Optional/absent in this pass: no Durable Object namespace has been
  // created and `wrangler.jsonc`'s binding here is local dev/test
  // simulation configuration only, never deployed. Absent means
  // `selectAppAttestVerifier` wires `UnavailableAppAttestCounterStore`
  // (fails closed on every assertion) rather than any fallback.
  APP_ATTEST_REPLAY?: DurableObjectNamespace<import("./appAttestReplayDurableObject").AppAttestReplayDurableObject>;

  // Sign-in-with-Apple identity verification (see appleAuth.ts) — the
  // pre-membership Stage A/C/D/E work. Unset in this pass: the Apple
  // convenience branch of /adopt/confirm stays unavailable
  // (`selectAppleIdentityVerifier` returns `undefined`) until a real bundle
  // id is wired here, a LATER, separately-approved step. Apple's JWKS
  // endpoint itself needs no secret/account/paid membership — only this
  // audience value needs configuring.
  APPLE_EXPECTED_AUDIENCE?: string;

  // DEV-ONLY: swaps AppleJWKSHttpProvider's real fetch for a fixed,
  // env-supplied key set (see appleAuth.ts's StaticJWKSProvider), so
  // /adopt/confirm's Apple branch can be exercised end to end with real
  // JWT/RS256 cryptography and ZERO real network calls to Apple. Must never
  // be "true" in a real deployment — mirrors ALLOW_DEV_ATTESTATION /
  // ALLOW_DEV_IDENTITY exactly. A THIRD independent dev flag: Apple identity
  // verification is a third, separate trust boundary from App Attest and
  // from the legacy dev-identity path.
  ALLOW_DEV_APPLE_JWKS?: string;
  DEV_APPLE_JWKS_JSON?: string;
}

// MARK: - /adopt wire types — mirror
// EvenAI/Infrastructure/PersonalAI/Backup/R2ProductionBackupAdapter.swift's
// WorkerOwnershipAdoptionClient private wire shapes exactly.

export interface AdoptRegisterRequestBody {
  ownerTag: string;
  /** base64 Ed25519 public key — see RecoveryOwnershipKey.swift. Never the
   * recovery key, never the recovery code. */
  ownershipPublicKey: string;
}
export interface AdoptRegisterResponseBody {
  ok: true;
}

export interface AdoptChallengeRequestBody {
  ownerTag: string;
}
export interface AdoptChallengeResponseBody {
  challenge: string; // base64
  expiresInSeconds: number;
}

export interface AdoptConfirmRequestBody {
  ownerTag: string;
  challenge: string; // base64, echoed back verbatim
  appAttestKeyID: string;
  /** base64 — present once a key is already attested. */
  appAttestAssertion?: string;
  /** base64 — present ONLY the first time a given App Attest key is used. */
  attestationObject?: string;
  /** Recovery-Code-v2 branch — both present together, or neither. */
  ownershipPublicKey?: string; // base64
  ownershipProof?: string; // base64
  /** Apple convenience branch — mutually exclusive with the pair above; see
   * adopt.ts's ConfirmInput doc comment for the exact OR-gate contract. */
  appleIdentityToken?: string;
  appleNonce?: string;
}
export interface AdoptConfirmResponseBody {
  token: string;
  ownerTag: string;
  expiresInSeconds: number;
}
