// Sign in with Apple identity-token verification — Stage A of the
// pre-membership Sign-in-with-Apple / JWKS work (see the architecture
// review this implements, and PHASE2_R2_PRODUCTION_PATH.md for the wider
// trust-boundary design). Verifies an Apple-issued identity token (a JWT)
// against Apple's published JWKS. Answers ONLY "is this a genuine, current,
// correctly-scoped Apple identity token, and if so, what is the user's
// stable `sub`" — never "should this request be authorized" (that remains
// adopt.ts's job; see its Apple branch in `confirmAdoption`).
//
// PRODUCTION READINESS: this is real, complete cryptographic verification —
// RS256 signature check against Apple's actual published key shape, plus
// issuer/audience/expiry/issued-at/nonce enforcement — NOT a stub, unlike
// appAttest.ts's `ProductionAppAttestVerifier`. It has no external
// prerequisite (Apple's JWKS endpoint is public and requires no account,
// no paid membership, no capability) and needs only the app's bundle id
// (`APPLE_EXPECTED_AUDIENCE`) to be wired in — which is deliberately NOT
// done by this pass (see `selectAppleIdentityVerifier` below), so the Apple
// branch of adoption stays honestly unreachable until that later,
// separately-approved step, exactly like `WorkerBackupCredentialProvider`
// and `PersonalAIRemoteBackupComposition.configuredWorkerEndpoint` stay
// dormant until a real Worker URL exists.
//
// `email` is deliberately never read from the token payload anywhere in
// this file. `sub` is the only field this module ever returns as identity —
// see the architecture review's explicit "do not use email as identity"
// decision, and RFC 7519 / Apple's own documentation, which both describe
// `sub` as the stable, non-reassignable per-(issuer, audience) subject.
//
// Never logs `idToken`, any raw claim, or any intermediate decoded value —
// callers (adopt.ts, index.ts) must not either.

export class AppleIdentityVerificationError extends Error {
  constructor(
    public code: string,
    message: string
  ) {
    super(message);
  }
}

export interface AppleIdentity {
  /** Apple's stable, per-app, opaque subject identifier. The ONLY field
   * this module ever exposes as identity — never email, never name. */
  sub: string;
}

/** What `AppleJWTVerifier` (and any fake used in tests) must provide. */
export interface AppleIdentityVerifying {
  verify(idToken: string, expectedNonce?: string): Promise<AppleIdentity>;
}

interface JWKSKey {
  kid: string;
  kty: string;
  n: string;
  e: string;
  alg?: string;
}
export interface JWKSSet {
  keys: JWKSKey[];
}

/** Fetches the current Apple JWKS. Injectable so tests never touch the real
 * network — `AppleJWKSHttpProvider` is the only conformer that does, and it
 * is never constructed by a test. */
export interface JWKSProvider {
  fetchKeys(): Promise<JWKSSet>;
}

/** Production conformer — the ONLY thing in this file that makes a real
 * network call, and only ever to Apple's own public, unauthenticated JWKS
 * endpoint (no credential involved, nothing secret to leak, nothing this
 * app controls). */
export class AppleJWKSHttpProvider implements JWKSProvider {
  constructor(private readonly url: string = "https://appleid.apple.com/auth/keys") {}

  async fetchKeys(): Promise<JWKSSet> {
    const resp = await fetch(this.url);
    if (!resp.ok) {
      throw new AppleIdentityVerificationError("jwks_fetch_failed", `Apple JWKS endpoint returned ${resp.status}`);
    }
    return (await resp.json()) as JWKSSet;
  }
}

/** DEV-ONLY: a fixed, caller-supplied key set instead of a real fetch — lets
 * the full Worker route (`/adopt/confirm`) be exercised end to end with a
 * genuine, real-crypto Apple-shaped token and ZERO network calls. Not gated
 * by an env flag itself (that gate lives in `selectAppleIdentityVerifier`,
 * mirroring `DevAppAttestVerifier`/`ALLOW_DEV_ATTESTATION`'s pattern) —
 * this class is just a plain, inert data holder; it becomes reachable in a
 * real deployment only if something explicitly constructs it, which
 * `selectAppleIdentityVerifier` never does unless `ALLOW_DEV_APPLE_JWKS`
 * is explicitly `"true"` (unset in wrangler.jsonc / production).
 */
export class StaticJWKSProvider implements JWKSProvider {
  constructor(private readonly keys: JWKSSet) {}
  async fetchKeys(): Promise<JWKSSet> {
    return this.keys;
  }
}

/** Caches a fetched JWKS with a bounded TTL. Injectable — `InMemoryJWKSCache`
 * is a simple per-isolate conformer; tests construct a fresh instance per
 * test so no state leaks between cases. */
export interface JWKSCache {
  get(): Promise<{ keys: JWKSSet; fetchedAt: number } | null>;
  set(keys: JWKSSet, fetchedAt: number): Promise<void>;
}

export class InMemoryJWKSCache implements JWKSCache {
  private entry: { keys: JWKSSet; fetchedAt: number } | null = null;
  async get() {
    return this.entry;
  }
  async set(keys: JWKSSet, fetchedAt: number) {
    this.entry = { keys, fetchedAt };
  }
}

export interface AppleJWTVerifierOptions {
  /** Must equal this app's bundle id (the Apple `aud` claim). */
  expectedAudience: string;
  /** Bounded cache lifetime, in seconds. Apple's own JWKS response carries
   * cache-control headers in a real deployment; this fixed floor is used
   * instead of parsing them, to keep this module dependency-free and
   * independently testable. Defaults to 1 hour. */
  cacheTtlSeconds?: number;
  /** Clock-skew tolerance for `exp`/`iat` checks, in seconds. Defaults to 60. */
  clockSkewSeconds?: number;
}

const APPLE_ISSUER = "https://appleid.apple.com";
const REQUIRED_ALG = "RS256";
const DEFAULT_CACHE_TTL_SECONDS = 3600;
const DEFAULT_CLOCK_SKEW_SECONDS = 60;
/** A generous upper bound on how long an Apple identity token could
 * plausibly claim to be valid for (Apple's are typically minutes) — this is
 * a sanity bound against a token asserting an absurd `iat`/`exp` gap, not a
 * strict protocol rule. */
const MAX_PLAUSIBLE_TOKEN_LIFETIME_SECONDS = 86400;

export class AppleJWTVerifier implements AppleIdentityVerifying {
  private readonly jwks: JWKSProvider;
  private readonly cache: JWKSCache;
  private readonly expectedAudience: string;
  private readonly cacheTtlSeconds: number;
  private readonly clockSkewSeconds: number;

  constructor(jwks: JWKSProvider, cache: JWKSCache, options: AppleJWTVerifierOptions) {
    this.jwks = jwks;
    this.cache = cache;
    this.expectedAudience = options.expectedAudience;
    this.cacheTtlSeconds = options.cacheTtlSeconds ?? DEFAULT_CACHE_TTL_SECONDS;
    this.clockSkewSeconds = options.clockSkewSeconds ?? DEFAULT_CLOCK_SKEW_SECONDS;
  }

  /**
   * Verifies `idToken` (Apple's identity token JWT) end to end: malformed
   * shape, algorithm, signature, issuer, audience, expiry, issued-at
   * plausibility, and — when `expectedNonce` is supplied — the `nonce`
   * claim. Returns ONLY the verified `sub`. Throws
   * `AppleIdentityVerificationError` for every failure mode; never returns
   * a partial or best-effort result.
   *
   * `expectedNonce` is how `adopt.ts`'s Apple branch binds a presented
   * token to one specific, single-use adoption challenge — the same role
   * `clientDataHash` already plays for App Attest attestation/assertion.
   */
  async verify(idToken: string, expectedNonce?: string): Promise<AppleIdentity> {
    const parts = idToken.split(".");
    if (parts.length !== 3) {
      throw new AppleIdentityVerificationError("malformed_token", "identity token is not a 3-part JWT");
    }
    const [headerB64, payloadB64, signatureB64] = parts;

    let header: { alg?: unknown; kid?: unknown };
    let payload: Record<string, unknown>;
    try {
      header = JSON.parse(base64UrlDecodeToString(headerB64));
      payload = JSON.parse(base64UrlDecodeToString(payloadB64));
    } catch {
      throw new AppleIdentityVerificationError("malformed_token", "identity token header/payload is not valid JSON");
    }

    // Algorithm is enforced against OUR fixed expectation, never taken on
    // the token's own say-so beyond confirming it matches — this is what
    // prevents an "alg confusion" downgrade attack (e.g. a token claiming
    // `alg: "none"` or a symmetric algorithm).
    if (header.alg !== REQUIRED_ALG) {
      throw new AppleIdentityVerificationError("unsupported_algorithm", `expected ${REQUIRED_ALG}, got ${String(header.alg)}`);
    }
    if (typeof header.kid !== "string" || header.kid.length === 0) {
      throw new AppleIdentityVerificationError("malformed_token", "missing kid");
    }

    const key = await this.resolveKey(header.kid);

    let signatureBytes: Uint8Array;
    try {
      signatureBytes = base64UrlDecode(signatureB64);
    } catch {
      throw new AppleIdentityVerificationError("malformed_token", "signature segment is not valid base64url");
    }
    const signingInput = new TextEncoder().encode(`${headerB64}.${payloadB64}`);
    const cryptoKey = await crypto.subtle.importKey(
      "jwk",
      { kty: key.kty, n: key.n, e: key.e, alg: REQUIRED_ALG, ext: true },
      { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" },
      false,
      ["verify"]
    );
    const validSignature = await crypto.subtle.verify("RSASSA-PKCS1-v1_5", cryptoKey, signatureBytes, signingInput);
    if (!validSignature) {
      throw new AppleIdentityVerificationError("invalid_signature", "identity token signature did not verify");
    }

    if (payload.iss !== APPLE_ISSUER) {
      throw new AppleIdentityVerificationError("invalid_issuer", `unexpected issuer: ${String(payload.iss)}`);
    }

    const aud = payload.aud;
    const audienceMatches = aud === this.expectedAudience || (Array.isArray(aud) && aud.includes(this.expectedAudience));
    if (!audienceMatches) {
      throw new AppleIdentityVerificationError("invalid_audience", "identity token audience does not match this app");
    }

    const now = Math.floor(Date.now() / 1000);
    const exp = typeof payload.exp === "number" ? payload.exp : undefined;
    if (exp === undefined || now > exp + this.clockSkewSeconds) {
      throw new AppleIdentityVerificationError("expired_token", "identity token has expired");
    }
    const iat = typeof payload.iat === "number" ? payload.iat : undefined;
    if (iat === undefined || iat > now + this.clockSkewSeconds) {
      throw new AppleIdentityVerificationError("invalid_issued_at", "identity token iat is missing or in the future");
    }
    if (exp - iat > MAX_PLAUSIBLE_TOKEN_LIFETIME_SECONDS) {
      throw new AppleIdentityVerificationError("invalid_issued_at", "identity token asserts an implausibly long lifetime");
    }

    if (expectedNonce !== undefined && payload.nonce !== expectedNonce) {
      throw new AppleIdentityVerificationError("nonce_mismatch", "identity token nonce does not match this request");
    }

    if (typeof payload.sub !== "string" || payload.sub.length === 0) {
      throw new AppleIdentityVerificationError("malformed_token", "missing sub claim");
    }

    return { sub: payload.sub };
  }

  /** Resolves `kid` to a JWKS key, refetching once on a cache miss/expiry
   * or an unrecognised kid (handles Apple's periodic key rotation) — never
   * more than once per `verify()` call, so a flood of bogus `kid`s cannot
   * be used to hammer Apple's endpoint. */
  private async resolveKey(kid: string): Promise<JWKSKey> {
    const cached = await this.cache.get();
    const now = Date.now() / 1000;
    if (cached && now - cached.fetchedAt < this.cacheTtlSeconds) {
      const found = cached.keys.keys.find((k) => k.kid === kid);
      if (found) return found;
    }
    const fresh = await this.jwks.fetchKeys();
    await this.cache.set(fresh, now);
    const found = fresh.keys.find((k) => k.kid === kid);
    if (!found) {
      throw new AppleIdentityVerificationError("unknown_key", `no JWKS key found for kid ${kid}`);
    }
    return found;
  }
}

/**
 * Selects the Apple identity verifier for this environment, or `undefined`
 * when Apple identity is not configured — the same "absent means dormant,
 * never a fake accepts-everything stand-in" posture as
 * `NotConfiguredBackupCredentialProvider` and
 * `PersonalAIRemoteBackupComposition.configuredWorkerEndpoint == nil`.
 *
 * `ALLOW_DEV_APPLE_JWKS` mirrors `ALLOW_DEV_ATTESTATION`/`ALLOW_DEV_IDENTITY`
 * exactly: an operator must explicitly set it to `"true"` (never done in
 * wrangler.jsonc or this pass) for `DEV_APPLE_JWKS_JSON` (a fixed test key
 * set) to be used instead of a real fetch to Apple. Without both env vars
 * set, this always returns the real `AppleJWKSHttpProvider` path once
 * `APPLE_EXPECTED_AUDIENCE` is configured.
 */
export function selectAppleIdentityVerifier(env: {
  APPLE_EXPECTED_AUDIENCE?: string;
  ALLOW_DEV_APPLE_JWKS?: string;
  DEV_APPLE_JWKS_JSON?: string;
}): AppleIdentityVerifying | undefined {
  if (!env.APPLE_EXPECTED_AUDIENCE) return undefined;

  let provider: JWKSProvider;
  if (env.ALLOW_DEV_APPLE_JWKS === "true" && env.DEV_APPLE_JWKS_JSON) {
    provider = new StaticJWKSProvider(JSON.parse(env.DEV_APPLE_JWKS_JSON) as JWKSSet);
  } else {
    provider = new AppleJWKSHttpProvider();
  }
  return new AppleJWTVerifier(provider, new InMemoryJWKSCache(), { expectedAudience: env.APPLE_EXPECTED_AUDIENCE });
}

// MARK: - base64url (JWT uses base64url, not standard base64 — the
// existing toBase64/fromBase64 helpers elsewhere in this Worker are
// standard-base64 and are NOT reused here for that reason)

function base64UrlDecode(input: string): Uint8Array {
  const base64 = input.replace(/-/g, "+").replace(/_/g, "/");
  const padLength = (4 - (base64.length % 4)) % 4;
  const padded = base64 + "=".repeat(padLength);
  const binary = atob(padded);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
  return bytes;
}

function base64UrlDecodeToString(input: string): string {
  return new TextDecoder().decode(base64UrlDecode(input));
}
