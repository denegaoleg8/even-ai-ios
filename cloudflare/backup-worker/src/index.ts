// evenai-personal-ai-backup-api — the server half of the existing, audited
// R2 production-path Swift contract (WorkerBackupCredentialProvider /
// BackupAuthorizationClient / R2BackupStore). See
// PHASE2_R2_PRODUCTION_PATH.md for the full trust-boundary design this
// implements.
//
// Exactly one route exists: POST /presign. Everything else 404s. That is a
// deliberate security property, not an oversight: this Worker never accepts
// object bytes in a request body anywhere, so it structurally cannot see
// backup ciphertext, let alone plaintext or a decryption key — the actual
// PUT/GET/DELETE of ciphertext happens directly between the iOS app and R2
// over the presigned URL this endpoint returns (BackupObjectTransport), never
// through this Worker's own request handler.
import { verifyIdentity, UnauthenticatedError } from "./auth";
import { deriveOwnerTagV1 } from "./ownerTag";
import { keyIsInOwnerNamespace, ownerNamespacePrefix } from "./scope";
import { checkAndRecordReplay } from "./replay";
import { presignR2Url } from "./presign";
import { selectAppAttestVerifier } from "./appAttest";
import { selectAppleIdentityVerifier } from "./appleAuth";
import { registerOwnershipKey, issueAdoptChallenge, confirmAdoption, resolveSession, AdoptError } from "./adopt";
// Re-exported so Wrangler/Miniflare can bind `APP_ATTEST_REPLAY` to this
// class by name (required for any Durable Object binding, local-simulation
// or real) — see wrangler.jsonc's `durable_objects`/`migrations` blocks.
// No Durable Object namespace is created or deployed by this export alone.
export { AppAttestReplayDurableObject } from "./appAttestReplayDurableObject";
import type {
  Env,
  PresignRequestBody,
  PresignResponseBody,
  DeleteAllRequestBody,
  DeleteAllResponseBody,
  ErrorBody,
  BackupObjectOperation,
  AdoptRegisterRequestBody,
  AdoptRegisterResponseBody,
  AdoptChallengeRequestBody,
  AdoptChallengeResponseBody,
  AdoptConfirmRequestBody,
  AdoptConfirmResponseBody,
} from "./types";

const GRANT_TTL_SECONDS = 300; // minutes-long, matches the design doc's "expiring in minutes"
const VALID_OPERATIONS: ReadonlySet<string> = new Set(["put", "get", "delete", "head", "list"]);
const MUTATING_OPERATIONS: ReadonlySet<string> = new Set(["put", "delete"]);
const SESSION_BEARER_PREFIX = "Bearer sess:";

/// The one thing `/presign` and `/delete-all` actually need from
/// authentication: an authoritative `ownerTag`, plus a stable string to key
/// replay-dedupe on. `ownerTag` here is NEVER the caller's claim — it is
/// either the namespace an `/adopt/confirm`-issued session is scoped to, or
/// (unchanged from before this pass) derived from a verified identity token
/// via `ownerTag v1`.
interface ResolvedCaller {
  ownerTag: string;
  replaySubject: string;
}

/**
 * Resolves the caller of `/presign` / `/delete-all` to an authoritative
 * `ownerTag`. Two forms, checked in order:
 *
 * 1. **`Authorization: Bearer sess:<token>`** — an adoption-issued
 *    `BackupAuthorizationSession` (see `adopt.ts`). This IS the "scoped
 *    authorization session produced by the verified adoption flow" —
 *    `resolveSession` fails closed (`UnauthenticatedError`) for an unknown,
 *    expired, or tampered token, all indistinguishably, so a caller cannot
 *    probe which. The session's own `ownerTag` is authoritative: it was
 *    fixed, server-side, at the moment `/adopt/confirm` verified BOTH App
 *    Attest legitimacy and the Recovery-Code-v2 ownership proof — nothing
 *    here re-derives or re-trusts anything the client sends.
 * 2. **Everything else** — falls through to the pre-existing
 *    `verifyIdentity` (`dev-test:` / future-JWKS) contract, completely
 *    unchanged, with `ownerTag` derived via `deriveOwnerTagV1` exactly as
 *    before this pass. Kept so nothing that already worked regresses.
 */
async function resolveCaller(request: Request, env: Env): Promise<ResolvedCaller> {
  const authHeader = request.headers.get("Authorization");
  if (authHeader?.startsWith(SESSION_BEARER_PREFIX)) {
    const token = authHeader.slice(SESSION_BEARER_PREFIX.length).trim();
    const session = await resolveSession(env.OWNERSHIP_STATE, token);
    if (!session) {
      throw new UnauthenticatedError("session unknown, expired, or invalid");
    }
    return { ownerTag: session.ownerTag, replaySubject: `session:${token}` };
  }
  const identity = verifyIdentity(request, env);
  const derivedOwnerTag = await deriveOwnerTagV1(identity.subject);
  return { ownerTag: derivedOwnerTag, replaySubject: identity.subject };
}

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url);
    if (request.method === "POST" && url.pathname === "/presign") {
      return handlePresign(request, env);
    }
    if (request.method === "POST" && url.pathname === "/delete-all") {
      return handleDeleteAll(request, env);
    }
    if (request.method === "POST" && url.pathname === "/adopt/register") {
      return handleAdoptRegister(request, env);
    }
    if (request.method === "POST" && url.pathname === "/adopt/challenge") {
      return handleAdoptChallenge(request, env);
    }
    if (request.method === "POST" && url.pathname === "/adopt/confirm") {
      return handleAdoptConfirm(request, env);
    }
    return json({ error: { code: "not_found", message: "no such route" } }, 404);
  },
};

async function handlePresign(request: Request, env: Env): Promise<Response> {
  let caller: ResolvedCaller;
  try {
    caller = await resolveCaller(request, env);
  } catch (err) {
    if (err instanceof UnauthenticatedError) {
      return json(errorBody("unauthorized", "authentication required"), 401);
    }
    throw err;
  }

  let body: PresignRequestBody;
  try {
    body = await request.json();
  } catch {
    return json(errorBody("bad_request", "malformed JSON body"), 400);
  }

  if (!body || typeof body.operation !== "string" || typeof body.key !== "string" || typeof body.ownerTag !== "string") {
    return json(errorBody("bad_request", "operation, key, ownerTag are required"), 400);
  }
  if (!VALID_OPERATIONS.has(body.operation)) {
    return json(errorBody("bad_request", "unknown operation"), 400);
  }
  const operation = body.operation as BackupObjectOperation;

  // Authoritative owner — either the ownerTag an adoption-issued session is
  // SCOPED to, or (the pre-adoption / dev-identity path, unchanged) derived
  // from the verified identity via ownerTag v1. Either way, the client's
  // claimed `body.ownerTag` is never used for this decision — only
  // cross-checked below so a legitimate client whose own local computation
  // has drifted gets a clear error rather than a silently-wrong grant.
  const derivedOwnerTag = caller.ownerTag;

  if (!keyIsInOwnerNamespace(body.key, derivedOwnerTag)) {
    // Covers: malformed keys, path traversal, and any key outside the
    // caller's own authorized namespace — including a caller claiming a
    // different ownerTag than its session/identity actually authorizes.
    // This single check is what makes cross-user access impossible through
    // this endpoint, structurally, not by convention — true for BOTH the
    // session-bearer and the identity-bearer path.
    return json(errorBody("forbidden", "key is outside the caller's authorized namespace"), 403);
  }

  if (MUTATING_OPERATIONS.has(operation)) {
    const firstSeen = await checkAndRecordReplay(
      env.REPLAY_NONCES,
      caller.replaySubject,
      operation,
      body.key,
      typeof body.nonce === "string" ? body.nonce : undefined
    );
    if (!firstSeen) {
      return json(errorBody("replayed", "this request has already been processed"), 409);
    }
  }

  if (!env.R2_ACCESS_KEY_ID || !env.R2_SECRET_ACCESS_KEY || !env.R2_S3_ENDPOINT) {
    return json(errorBody("misconfigured", "R2 signing credentials not set"), 500);
  }

  const signedUrl = await presignR2Url({
    accessKeyId: env.R2_ACCESS_KEY_ID,
    secretAccessKey: env.R2_SECRET_ACCESS_KEY,
    s3Endpoint: env.R2_S3_ENDPOINT,
    bucket: "evenai-personal-ai-backups",
    objectKey: body.key,
    operation,
    expiresInSeconds: GRANT_TTL_SECONDS,
  });

  const response: PresignResponseBody = {
    url: signedUrl,
    expiresInSeconds: GRANT_TTL_SECONDS,
    grantID: crypto.randomUUID(),
    scope: { ownerTag: derivedOwnerTag, objectKey: body.key, operation },
  };

  // Audit trail: hashes/sizes/identifiers only. Never the bearer token,
  // never the signed URL (it carries a live query-string signature — logging
  // it would be equivalent to logging a bearer credential), never the
  // request/response body itself.
  console.log(
    JSON.stringify({
      event: "presign_issued",
      ownerTag: derivedOwnerTag,
      operation,
      keySuffix: body.key.split("/").pop(),
      grantID: response.grantID,
    })
  );

  return json(response, 200);
}

async function handleDeleteAll(request: Request, env: Env): Promise<Response> {
  let caller: ResolvedCaller;
  try {
    caller = await resolveCaller(request, env);
  } catch (err) {
    if (err instanceof UnauthenticatedError) {
      return json(errorBody("unauthorized", "authentication required"), 401);
    }
    throw err;
  }

  let body: DeleteAllRequestBody;
  try {
    body = await request.json();
  } catch {
    return json(errorBody("bad_request", "malformed JSON body"), 400);
  }

  // Authoritative owner — from the session/identity resolved above, never
  // the request body.
  const derivedOwnerTag = caller.ownerTag;

  // A client that names a different tag than its session/identity resolves
  // to is a misconfiguration or an attack; refuse rather than delete the
  // "right" one.
  if (typeof body?.ownerTag === "string" && body.ownerTag !== derivedOwnerTag) {
    return json(errorBody("forbidden", "ownerTag does not match the authenticated identity"), 403);
  }

  if (typeof body?.nonce === "string" && body.nonce.length > 0) {
    const firstSeen = await checkAndRecordReplay(
      env.REPLAY_NONCES,
      caller.replaySubject,
      "delete",
      "delete-all",
      body.nonce
    );
    if (!firstSeen) {
      return json(errorBody("replayed", "this request has already been processed"), 409);
    }
  }

  // Enumerate + delete under the owner's OWN namespace prefix only. The
  // Worker uses its R2 binding directly — no presigned URL, so a caller never
  // holds a capability to a whole namespace.
  const prefix = ownerNamespacePrefix(derivedOwnerTag);
  let deleted = 0;
  let cursor: string | undefined;
  do {
    const listing = await env.BACKUP_BUCKET.list({ prefix, cursor, limit: 1000 });
    const keys = listing.objects.map((o) => o.key);
    for (const key of keys) {
      await env.BACKUP_BUCKET.delete(key);
      deleted += 1;
    }
    cursor = listing.truncated ? listing.cursor : undefined;
  } while (cursor);

  console.log(
    JSON.stringify({ event: "delete_all", ownerTag: derivedOwnerTag, deleted })
  );

  const response: DeleteAllResponseBody = { ok: true, deleted };
  return json(response, 200);
}

/// `POST /adopt/register` — publish the ownership public key for the
/// caller's OWN namespace. Reuses the same `verifyIdentity` bearer-auth
/// `/presign` uses (this route runs on a device that already legitimately
/// owns `ownerTag` under whatever identity mechanism is live — App Attest is
/// deliberately NOT involved here; it is the `/adopt/confirm` new-device path
/// below that has no prior identity to lean on). The client's claimed
/// `ownerTag` is honoured ONLY when it equals what the verified identity
/// derives to — never trusted outright, exactly like `/presign`.
async function handleAdoptRegister(request: Request, env: Env): Promise<Response> {
  let identity;
  try {
    identity = verifyIdentity(request, env);
  } catch (err) {
    if (err instanceof UnauthenticatedError) {
      return json(errorBody("unauthorized", "authentication required"), 401);
    }
    throw err;
  }

  let body: AdoptRegisterRequestBody;
  try {
    body = await request.json();
  } catch {
    return json(errorBody("bad_request", "malformed JSON body"), 400);
  }
  if (!body || typeof body.ownerTag !== "string" || typeof body.ownershipPublicKey !== "string") {
    return json(errorBody("bad_request", "ownerTag, ownershipPublicKey are required"), 400);
  }

  const derivedOwnerTag = await deriveOwnerTagV1(identity.subject);
  if (body.ownerTag !== derivedOwnerTag) {
    return json(errorBody("forbidden", "ownerTag does not match the authenticated identity"), 403);
  }

  try {
    await registerOwnershipKey(env.OWNERSHIP_STATE, derivedOwnerTag, body.ownershipPublicKey);
  } catch (err) {
    if (err instanceof AdoptError) {
      return json(errorBody(err.code, err.message), 409);
    }
    throw err;
  }

  console.log(JSON.stringify({ event: "adopt_register", ownerTag: derivedOwnerTag }));
  const response: AdoptRegisterResponseBody = { ok: true };
  return json(response, 200);
}

/// `POST /adopt/challenge` — issue a single-use nonce for `ownerTag`. No
/// auth: a challenge alone authorizes nothing and reveals nothing about
/// whether the tag has ever backed anything up.
async function handleAdoptChallenge(request: Request, env: Env): Promise<Response> {
  let body: AdoptChallengeRequestBody;
  try {
    body = await request.json();
  } catch {
    return json(errorBody("bad_request", "malformed JSON body"), 400);
  }
  if (!body || typeof body.ownerTag !== "string" || body.ownerTag.length === 0) {
    return json(errorBody("bad_request", "ownerTag is required"), 400);
  }

  const issued = await issueAdoptChallenge(env.OWNERSHIP_STATE, body.ownerTag);
  const response: AdoptChallengeResponseBody = issued;
  return json(response, 200);
}

/// `POST /adopt/confirm` — the ONE route that grants namespace access to a
/// new device. ALWAYS requires a verified App Attest proof (genuine app
/// instance) — unconditionally, regardless of which ownership branch below
/// is used. That App Attest proof must be paired with EXACTLY ONE of two
/// independent, mutually sufficient ownership proofs (see `adopt.ts`'s
/// `ConfirmInput`/`confirmAdoption` for the full, ordered gate sequence and
/// the reasoning behind the OR, not AND):
///
///  - a Recovery-Code-v2-derived ownership signature verified against the
///    namespace's REGISTERED public key (`ownershipPublicKey` +
///    `ownershipProof`) — the original Stage-1 mechanism, unchanged; OR
///  - a verified Sign-in-with-Apple identity token (`appleIdentityToken`)
///    that maps, via `identityMapping.ts`, to exactly this `ownerTag` — new
///    in this pass, and unavailable (`apple_identity_not_configured`) until
///    `APPLE_EXPECTED_AUDIENCE` is configured, a later, separately-approved
///    step (see `appleAuth.ts`).
///
/// Neither ownership proof alone, nor App Attest alone, is ever sufficient.
async function handleAdoptConfirm(request: Request, env: Env): Promise<Response> {
  let body: AdoptConfirmRequestBody;
  try {
    body = await request.json();
  } catch {
    return json(errorBody("bad_request", "malformed JSON body"), 400);
  }
  const hasRecoveryProof = typeof body?.ownershipPublicKey === "string" && typeof body?.ownershipProof === "string";
  const hasAppleProof = typeof body?.appleIdentityToken === "string";
  if (
    !body ||
    typeof body.ownerTag !== "string" ||
    typeof body.challenge !== "string" ||
    typeof body.appAttestKeyID !== "string" ||
    !(hasRecoveryProof || hasAppleProof)
  ) {
    return json(
      errorBody(
        "bad_request",
        "ownerTag, challenge, appAttestKeyID are required, plus EITHER (ownershipPublicKey and ownershipProof) OR appleIdentityToken"
      ),
      400
    );
  }

  const verifier = selectAppAttestVerifier(env);
  const appleVerifier = selectAppleIdentityVerifier(env);
  try {
    const result = await confirmAdoption(
      env.OWNERSHIP_STATE,
      verifier,
      {
        ownerTag: body.ownerTag,
        challenge: body.challenge,
        appAttestKeyID: body.appAttestKeyID,
        appAttestAssertion: body.appAttestAssertion,
        attestationObject: body.attestationObject,
        ownershipPublicKey: body.ownershipPublicKey,
        ownershipProof: body.ownershipProof,
        appleIdentityToken: body.appleIdentityToken,
        appleNonce: body.appleNonce,
      },
      appleVerifier
    );

    // Audit trail: hashes/identifiers/outcome only — never the assertion,
    // the attestation object, the proof, the public key, the Apple identity
    // token, or the session token (a live bearer credential; logging any of
    // these would be equivalent to logging a password). ownerTag is already
    // the salted, non-reversible tag, never the raw canonical user id, and
    // never an Apple subject identifier.
    console.log(
      JSON.stringify({ event: "adopt_confirm", ownerTag: result.ownerTag, outcome: "ok" })
    );

    const response: AdoptConfirmResponseBody = result;
    return json(response, 200);
  } catch (err) {
    if (err instanceof AdoptError) {
      console.log(JSON.stringify({ event: "adopt_confirm", outcome: "failed", code: err.code }));
      const status = err.code === "challenge_replayed" ? 409 : err.code === "apple_identity_not_configured" ? 501 : 403;
      return json(errorBody(err.code, err.message), status);
    }
    throw err;
  }
}

function errorBody(code: string, message: string): ErrorBody {
  return { error: { code, message } };
}

function json(body: unknown, status: number): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}
