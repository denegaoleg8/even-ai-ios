// App Attest verification abstraction — the Worker-side half of the client's
// `AppAttestProviding` seam (EvenAI/Core/Domain/PersonalAI/BackupProviderProtocols.swift
// + EvenAI/Infrastructure/PersonalAI/Backup/BackupCredentialProviders.swift).
//
// App Attest here is **authorization / abuse protection only** — it answers
// "is this a genuine EvenAI app instance", never "which user is this", and it
// never substitutes for the Recovery Code v2 ownership proof (see adopt.ts,
// which is the ONLY thing that ever authorizes access to a specific
// `ownerTag`). Losing/failing App Attest must never grant namespace access;
// holding a valid App Attest assertion with no matching Recovery-Code-v2
// ownership proof must never grant it either — both checks are required.

export class AppAttestVerificationError extends Error {}

export interface AppAttestVerifying {
  /**
   * One-time verification of a freshly generated key's attestation object,
   * over `clientDataHash` (`SHA-256(challenge)`). On success, returns the
   * key's now-trusted public key — the Worker's own record of "this keyID is
   * a genuine attested key", nothing more. Throws (never returns a
   * placeholder) on any failure.
   */
  verifyAttestation(params: {
    keyID: string;
    clientDataHash: Uint8Array;
    attestationObject: Uint8Array;
  }): Promise<Uint8Array>;

  /** A cheap per-request assertion for an already-attested key. Throws on
   * any failure — a bad signature, a key the Worker never attested, or a
   * `clientDataHash` that doesn't match the live challenge. */
  verifyAssertion(params: {
    keyID: string;
    clientDataHash: Uint8Array;
    assertion: Uint8Array;
    publicKey: Uint8Array;
  }): Promise<void>;
}

/**
 * **PRODUCTION VERIFIER — NOT IMPLEMENTED, FAILS CLOSED.**
 *
 * Real App Attest verification means validating Apple's attestation
 * certificate chain (Apple's App Attest root CA → intermediate → leaf), the
 * nonce/receipt extension, the RP ID hash (derived from the app's Team ID +
 * bundle ID), and per-assertion signature + monotonic-counter checks — a
 * real, separate implementation task requiring Apple's published root
 * certificate and this app's Team ID, **not invented here**. This mirrors
 * `auth.ts`'s existing `verifyIdentity` pattern exactly: an unconditional
 * failure, never a fake "verified" result, so this Worker can never be
 * deployed with a silently-broken (i.e. silently-open) attestation check.
 */
export class ProductionAppAttestVerifier implements AppAttestVerifying {
  async verifyAttestation(): Promise<Uint8Array> {
    throw new AppAttestVerificationError("production App Attest verification is not implemented");
  }
  async verifyAssertion(): Promise<void> {
    throw new AppAttestVerificationError("production App Attest verification is not implemented");
  }
}

// Byte-for-byte the same tags `FakeAppAttestProvider` (Swift) writes.
const ATTEST_TAG = new TextEncoder().encode("FAKE-ATTEST-V1"); // 14 bytes
const ASSERT_TAG = new TextEncoder().encode("FAKE-ASSERT-V1"); // 14 bytes
const PUBLIC_KEY_BYTES = 32; // Ed25519 raw public key
const SIGNATURE_BYTES = 64; // Ed25519 signature

/**
 * **DEV-ONLY verifier** — structurally incapable of running unless an
 * operator explicitly opts in via `env.ALLOW_DEV_ATTESTATION === "true"`
 * (never set by this pass — see `selectAppAttestVerifier`). Deliberately
 * **asymmetric** (Ed25519), mirroring `FakeAppAttestProvider`'s shape: this
 * Worker verifies a signature against a public key the device sent in its
 * one-time attestation object — it never receives, stores, or needs any
 * device secret to do so. A dev token this Worker did NOT itself attest is
 * refused exactly like a production token would be.
 */
export class DevAppAttestVerifier implements AppAttestVerifying {
  async verifyAttestation(params: {
    keyID: string;
    clientDataHash: Uint8Array;
    attestationObject: Uint8Array;
  }): Promise<Uint8Array> {
    const obj = params.attestationObject;
    if (
      !startsWith(obj, ATTEST_TAG) ||
      obj.length !== ATTEST_TAG.length + PUBLIC_KEY_BYTES + SIGNATURE_BYTES
    ) {
      throw new AppAttestVerificationError("malformed dev attestation object");
    }
    const publicKey = obj.slice(ATTEST_TAG.length, ATTEST_TAG.length + PUBLIC_KEY_BYTES);
    const signature = obj.slice(ATTEST_TAG.length + PUBLIC_KEY_BYTES);
    const ok = await verifyEd25519(publicKey, signature, params.clientDataHash);
    if (!ok) throw new AppAttestVerificationError("dev attestation signature invalid");
    return publicKey;
  }

  async verifyAssertion(params: {
    keyID: string;
    clientDataHash: Uint8Array;
    assertion: Uint8Array;
    publicKey: Uint8Array;
  }): Promise<void> {
    const obj = params.assertion;
    if (!startsWith(obj, ASSERT_TAG) || obj.length !== ASSERT_TAG.length + SIGNATURE_BYTES) {
      throw new AppAttestVerificationError("malformed dev assertion");
    }
    const signature = obj.slice(ASSERT_TAG.length);
    const ok = await verifyEd25519(params.publicKey, signature, params.clientDataHash);
    if (!ok) throw new AppAttestVerificationError("dev assertion signature invalid");
  }
}

/** Shared Ed25519 verification primitive — used both for the dev App Attest
 * path above and for the Recovery-Code-v2 ownership proof (`adopt.ts`), so
 * there is exactly one place this Worker calls into WebCrypto for it. */
export async function verifyEd25519(
  publicKey: Uint8Array,
  signature: Uint8Array,
  message: Uint8Array
): Promise<boolean> {
  try {
    const key = await crypto.subtle.importKey("raw", publicKey, { name: "Ed25519" }, false, ["verify"]);
    return await crypto.subtle.verify("Ed25519", key, signature, message);
  } catch {
    return false;
  }
}

function startsWith(data: Uint8Array, prefix: Uint8Array): boolean {
  if (data.length < prefix.length) return false;
  for (let i = 0; i < prefix.length; i++) {
    if (data[i] !== prefix[i]) return false;
  }
  return true;
}

/** Selects the verifier for this environment. Production (no
 * `ALLOW_DEV_ATTESTATION`) always gets the fail-closed verifier — there is no
 * code path that reaches `DevAppAttestVerifier` without an operator
 * consciously setting that var, which this pass never does. */
export function selectAppAttestVerifier(env: { ALLOW_DEV_ATTESTATION?: string }): AppAttestVerifying {
  if (env.ALLOW_DEV_ATTESTATION === "true") return new DevAppAttestVerifier();
  return new ProductionAppAttestVerifier();
}
