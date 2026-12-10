// Apple-sub → opaque EvenAI owner-id mapping — Stage C of the pre-membership
// Sign-in-with-Apple work.
//
// This is the ONLY place a verified Apple `sub` is ever looked at
// server-side beyond `appleAuth.ts`'s verification step. It exists so that:
//
//  (a) the R2-facing `ownerTag` is never derived from Apple's own subject
//      identifier directly — an extra layer of indirection on top of
//      `ownerTag`'s own salted-hash derivation, so even a compromised
//      mapping table only ever reveals an app-internal opaque id, never
//      Apple's own subject identifier;
//  (b) a future non-Apple identity provider could map into the SAME
//      opaque-id space without changing `ownerTag` derivation, the R2
//      object-key layout, or anything downstream of it;
//  (c) linking is naturally idempotent and requires no separate
//      "registration" step for the Apple branch of adoption (see
//      `resolveOpaqueOwnerID`'s doc comment) — unlike the Recovery-Code-v2
//      branch, which needs `registerOwnershipKey` because a recovery key's
//      derived public key has no other way to get pinned to a namespace
//      first.
//
// This mapping is a CONVENIENCE BINDING ONLY. It grants no authorization by
// itself — `adopt.ts`'s Apple branch still requires a valid App Attest
// proof unconditionally — and it never touches, invalidates, or overrides a
// Recovery-Code-v2-registered ownership key for any `ownerTag`. Losing or
// resetting this mapping never invalidates a Recovery Code v2 or the data
// it can recover; it only affects the convenience of "sign in with the same
// Apple account, reach the same namespace automatically."

const IDENTITY_DOMAIN = new TextEncoder().encode("evenai.personal-ai.identity.apple-sub.v1");

/** Same `eai-account:` scheme prefix `PersonalAIIdentityProvider` (Swift)
 * already reserves for a durable account identity (see
 * `DeviceIdentityStore.swift`'s `PersonalAIIdentityProvider.accountScheme`)
 * — keeps the canonical-id shape identical regardless of which identity
 * mechanism eventually supplies it. */
const ACCOUNT_SCHEME_PREFIX = "eai-account:";

/** The minimal KV surface this module needs — the same shape as
 * `adopt.ts`'s `OwnershipKV` (a subset of it, in fact), so callers can pass
 * the very same `OWNERSHIP_STATE` binding without a second namespace. */
export interface IdentityMappingKV {
  get(key: string): Promise<string | null>;
  put(key: string, value: string): Promise<void>;
}

function mappingKey(appleSubHash: string): string {
  return `identity:apple-sub:${appleSubHash}`;
}

/** Salted SHA-256 of the raw Apple `sub` — the raw value is never used
 * directly as a KV key (and never logged anywhere in this Worker). Mirrors
 * `ownerTag.ts`'s domain-separated construction exactly, with an
 * independent domain string so the two hashes can never collide or be
 * confused with each other. */
export async function hashAppleSub(sub: string): Promise<string> {
  const id = new TextEncoder().encode(sub);
  const preimage = new Uint8Array(IDENTITY_DOMAIN.length + id.length);
  preimage.set(IDENTITY_DOMAIN, 0);
  preimage.set(id, IDENTITY_DOMAIN.length);
  const digest = await crypto.subtle.digest("SHA-256", preimage);
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

/**
 * Resolves (or, on first touch, mints) the opaque EvenAI owner id for a
 * verified Apple `sub`. **First-touch-wins and idempotent** — exactly like
 * `adopt.ts`'s `registerOwnershipKey`: the SAME `sub` always resolves to
 * the SAME `opaqueOwnerID`, on any device, forever, and this single act of
 * "the first successful resolution for this sub" already IS this identity's
 * registration — no separate `/adopt/register`-equivalent step is needed
 * for the Apple branch.
 *
 * This is what lets a fresh install signing into the same Apple account
 * reach the same backup namespace automatically (see
 * `canonicalAppleOwnerID` + `deriveOwnerTagV1`), and what makes "first
 * Apple sign-in on an existing local user LINKS rather than replaces" a
 * property of the caller's own choice (adopt.ts's Apple branch only ever
 * tells the caller which `ownerTag` the verified identity maps to; it is
 * the CLIENT's decision — out of this Worker's scope in this pass, since
 * it requires the not-yet-built iOS Sign-in-with-Apple seam — whether to
 * adopt that mapped id as its new canonical owner or keep its existing one).
 */
export async function resolveOpaqueOwnerID(kv: IdentityMappingKV, sub: string): Promise<string> {
  const subHash = await hashAppleSub(sub);
  const key = mappingKey(subHash);
  const existing = await kv.get(key);
  if (existing !== null) return existing;
  const minted = crypto.randomUUID();
  await kv.put(key, minted);
  return minted;
}

/** The canonical identity string an Apple-mapped owner resolves to.
 * `deriveOwnerTagV1` (`ownerTag.ts`) is then applied to THIS string,
 * exactly as it already is for the device-identity (`eai-device:<uuid>`)
 * and Recovery-Code-v2-carried owner-id strings — no change to `ownerTag`
 * derivation itself, and no new namespace-layout concept introduced. */
export function canonicalAppleOwnerID(opaqueOwnerID: string): string {
  return ACCOUNT_SCHEME_PREFIX + opaqueOwnerID;
}
