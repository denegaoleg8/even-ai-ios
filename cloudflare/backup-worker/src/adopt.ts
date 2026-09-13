// Ownership adoption — the server half of the Recovery-Code-v2 + App Attest
// trust layer (Stage 1 of the R2 pre-deployment audit's staged plan). Lets a
// brand-new device, holding nothing but the user's Recovery Code v2, securely
// adopt an EXISTING `ownerTag` namespace after proving (a) it is a genuine
// EvenAI app instance (App Attest — see appAttest.ts) and (b) it holds the
// matching recovery secret (an Ed25519 signature under a key deterministically
// derived from that secret — see RecoveryOwnershipKey.swift). Neither the raw
// Recovery Code nor the raw recovery key is ever present in any request this
// module handles — only a public key and per-challenge signatures.
//
// This Worker never learns anything that would let it decrypt a single byte
// of a backup: the ownership keypair is unrelated to the encryption keys, and
// even a compromised `OwnershipKV` reveals only public keys + which
// `ownerTag` each attested device is currently bound to.

import { verifyEd25519 } from "./appAttest";
import type { AppAttestVerifying } from "./appAttest";

const CHALLENGE_BYTES = 32;
const CHALLENGE_TTL_SECONDS = 300; // matches the /presign grant TTL
const SESSION_TTL_SECONDS = 900; // short-lived, scoped — not a long-lived credential
const OWNERSHIP_DOMAIN = new TextEncoder().encode("evenai.personal-ai.backup.ownership-key.v1");

export class AdoptError extends Error {
  constructor(
    public code: string,
    message: string
  ) {
    super(message);
  }
}

/** The minimal KV surface this module needs — lets tests supply an in-memory
 * fake without pulling in a real Cloudflare KV namespace. */
export interface OwnershipKV {
  get(key: string): Promise<string | null>;
  put(key: string, value: string, options?: { expirationTtl?: number }): Promise<void>;
  delete(key: string): Promise<void>;
}

function pubkeyKey(ownerTag: string): string {
  return `adopt:pubkey:${ownerTag}`;
}
function challengeKey(ownerTag: string, challengeB64: string): string {
  return `adopt:challenge:${ownerTag}:${challengeB64}`;
}
function attestedKey(keyID: string): string {
  return `adopt:attested:${keyID}`;
}
function attestedPubkeyKey(keyID: string): string {
  return `adopt:attested-pubkey:${keyID}`;
}
function sessionKey(token: string): string {
  return `adopt:session:${token}`;
}

/**
 * `POST /adopt/register` — publish the ownership public key for `ownerTag`.
 * Run by the device that **already owns** the namespace, immediately after
 * "Create Recovery Code" succeeds. **V1 policy: first registration wins.**
 * Re-registering the identical key is a harmless no-op (idempotent); a
 * request to register a DIFFERENT key for an already-registered tag is
 * refused — key *rotation* (e.g. co-signed by the old key) is a documented
 * future hardening step, not built here, exactly like `ownerTag v2` is
 * documented but not built in `ownerTag.ts`.
 */
export async function registerOwnershipKey(
  kv: OwnershipKV,
  ownerTag: string,
  publicKeyB64: string
): Promise<void> {
  const existing = await kv.get(pubkeyKey(ownerTag));
  if (existing !== null && existing !== publicKeyB64) {
    throw new AdoptError("owner_mismatch", "ownerTag already has a different registered ownership key");
  }
  await kv.put(pubkeyKey(ownerTag), publicKeyB64);
}

/** `POST /adopt/challenge` — a fresh, single-use nonce bound to `ownerTag`. */
export async function issueAdoptChallenge(
  kv: OwnershipKV,
  ownerTag: string
): Promise<{ challenge: string; expiresInSeconds: number }> {
  const bytes = new Uint8Array(CHALLENGE_BYTES);
  crypto.getRandomValues(bytes);
  const challenge = toBase64(bytes);
  await kv.put(challengeKey(ownerTag, challenge), "issued", { expirationTtl: CHALLENGE_TTL_SECONDS });
  return { challenge, expiresInSeconds: CHALLENGE_TTL_SECONDS };
}

export interface ConfirmInput {
  ownerTag: string;
  challenge: string;
  appAttestKeyID: string;
  appAttestAssertion?: string;
  attestationObject?: string;
  ownershipPublicKey: string;
  ownershipProof: string;
}

export interface ConfirmResult {
  token: string;
  ownerTag: string;
  expiresInSeconds: number;
}

/**
 * `POST /adopt/confirm` — the one route that actually grants namespace
 * access. Every check below is a hard, ordered gate; the first failure wins
 * and nothing is bound/issued.
 */
export async function confirmAdoption(
  kv: OwnershipKV,
  verifier: AppAttestVerifying,
  input: ConfirmInput
): Promise<ConfirmResult> {
  // 1. The challenge must be a LIVE, unconsumed one issued for THIS exact
  //    ownerTag — binds the proof to the namespace being claimed and closes
  //    the naive replay / tampered-ownerTag paths before any crypto runs.
  //    (get-then-put, not atomic compare-and-swap — the same documented KV
  //    heuristic `replay.ts` already uses; acceptable for V1's volume.)
  const cKey = challengeKey(input.ownerTag, input.challenge);
  const state = await kv.get(cKey);
  if (state === null) {
    throw new AdoptError("challenge_expired", "no live challenge for this ownerTag");
  }
  if (state === "consumed") {
    throw new AdoptError("challenge_replayed", "this challenge has already been used");
  }
  await kv.put(cKey, "consumed", { expirationTtl: CHALLENGE_TTL_SECONDS });

  const challengeBytes = fromBase64(input.challenge);
  const clientDataHash = new Uint8Array(await crypto.subtle.digest("SHA-256", challengeBytes));

  // 2. App Attest legitimacy — proves a genuine app instance, NOT ownership.
  let attestedPublicKey: Uint8Array;
  const alreadyAttested = await kv.get(attestedKey(input.appAttestKeyID));
  if (alreadyAttested !== null) {
    if (!input.appAttestAssertion) {
      throw new AdoptError("assertion_failed", "no assertion supplied for an already-attested key");
    }
    const storedPubB64 = await kv.get(attestedPubkeyKey(input.appAttestKeyID));
    if (!storedPubB64) throw new AdoptError("attestation_failed", "attested key has no stored public key");
    attestedPublicKey = fromBase64(storedPubB64);
    try {
      await verifier.verifyAssertion({
        keyID: input.appAttestKeyID,
        clientDataHash,
        assertion: fromBase64(input.appAttestAssertion),
        publicKey: attestedPublicKey,
      });
    } catch {
      throw new AdoptError("assertion_failed", "App Attest assertion did not verify");
    }
  } else {
    if (!input.attestationObject) {
      throw new AdoptError("attestation_failed", "no attestation object for an unattested key");
    }
    try {
      attestedPublicKey = await verifier.verifyAttestation({
        keyID: input.appAttestKeyID,
        clientDataHash,
        attestationObject: fromBase64(input.attestationObject),
      });
    } catch {
      throw new AdoptError("attestation_failed", "App Attest attestation did not verify");
    }
    await kv.put(attestedKey(input.appAttestKeyID), "1");
    await kv.put(attestedPubkeyKey(input.appAttestKeyID), toBase64(attestedPublicKey));
  }

  // 3. Recovery-Code-v2 ownership proof — verified ONLY against the
  //    REGISTERED public key for this ownerTag, never a self-asserted one a
  //    caller invented on the spot. This is the step that makes "owner A
  //    cannot adopt owner B's namespace" and "a forged / wrong-code proof
  //    fails" both true: an attacker without A's recovery key can produce a
  //    valid-*looking* keypair and a valid signature under IT, but that
  //    public key will never match what A registered.
  const registeredB64 = await kv.get(pubkeyKey(input.ownerTag));
  if (registeredB64 === null) {
    throw new AdoptError("owner_mismatch", "ownerTag has no registered ownership key — nothing to adopt into");
  }
  if (registeredB64 !== input.ownershipPublicKey) {
    throw new AdoptError("owner_mismatch", "supplied ownership key does not match the registered one");
  }
  const message = concatBytes(OWNERSHIP_DOMAIN, challengeBytes, new TextEncoder().encode(input.ownerTag));
  const proofOK = await verifyEd25519(fromBase64(registeredB64), fromBase64(input.ownershipProof), message);
  if (!proofOK) {
    throw new AdoptError("proof_invalid", "ownership proof did not verify");
  }

  // 4. Every gate passed — issue a scoped, short-lived session. Not a
  //    long-lived credential: it expires in minutes, exactly like a
  //    `/presign` grant.
  const tokenBytes = new Uint8Array(32);
  crypto.getRandomValues(tokenBytes);
  const token = toBase64(tokenBytes);
  await kv.put(sessionKey(token), JSON.stringify({ ownerTag: input.ownerTag }), { expirationTtl: SESSION_TTL_SECONDS });
  return { token, ownerTag: input.ownerTag, expiresInSeconds: SESSION_TTL_SECONDS };
}

/**
 * Resolves a `sess:<token>` bearer (see `index.ts`'s `resolveCaller`) to the
 * `ownerTag` it was scoped to at `/adopt/confirm` time — this is what makes
 * the session `/presign`'s actual authorization, not just a label. `null`
 * for an unknown, expired (KV TTL already reclaimed it), or tampered token —
 * indistinguishable from each other by design (a caller must not be able to
 * tell "wrong token" apart from "right token, expired" by probing).
 */
export async function resolveSession(kv: OwnershipKV, token: string): Promise<{ ownerTag: string } | null> {
  if (token.length === 0) return null;
  const raw = await kv.get(sessionKey(token));
  if (raw === null) return null;
  try {
    const parsed = JSON.parse(raw) as { ownerTag?: unknown };
    if (typeof parsed.ownerTag !== "string" || parsed.ownerTag.length === 0) return null;
    return { ownerTag: parsed.ownerTag };
  } catch {
    return null;
  }
}

// MARK: - encoding helpers (Workers runtime has no Buffer by default)

function toBase64(bytes: Uint8Array): string {
  let binary = "";
  for (const b of bytes) binary += String.fromCharCode(b);
  return btoa(binary);
}

function fromBase64(b64: string): Uint8Array {
  const binary = atob(b64);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
  return bytes;
}

function concatBytes(...parts: Uint8Array[]): Uint8Array {
  const total = parts.reduce((n, p) => n + p.length, 0);
  const out = new Uint8Array(total);
  let offset = 0;
  for (const p of parts) {
    out.set(p, offset);
    offset += p.length;
  }
  return out;
}
