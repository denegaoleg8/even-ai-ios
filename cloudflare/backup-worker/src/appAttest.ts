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

import { verifyAppAttestAttestation, verifyAppAttestAssertion, establishCounterBaseline, AppAttestVerificationDetailError } from "./appAttestVerification";
import { APPLE_APP_ATTEST_ROOT_CA_DER } from "./appleAppAttestRoot";
import { UnavailableAppAttestCounterStore, type AppAttestCounterStore } from "./appAttestCounterStore";
import { DurableObjectAppAttestCounterStore, type AppAttestReplayNamespace } from "./appAttestReplayDurableObject";

export class AppAttestVerificationError extends Error {
  /** The specific failure reason, when known (see
   * `AppAttestVerificationDetailError`'s `.code` values) — never exposed to
   * the HTTP caller beyond the generic `attestation_failed`/`assertion_failed`
   * codes `index.ts`/`adopt.ts` already map every App Attest failure to;
   * useful only for this Worker's own `console.log` audit trail. */
  code?: string;
  constructor(message: string, code?: string) {
    super(message);
    this.code = code;
  }
}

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
 * **PRODUCTION VERIFIER — real cryptographic verification.**
 *
 * Validates Apple's attestation certificate chain (leaf → intermediate →
 * this Worker's own hardcoded Apple App Attest root, `appleAppAttestRoot.ts`),
 * the nonce extension (binding the attestation to the server-issued
 * challenge), the RP ID hash (derived from the injected `appleAppID` —
 * `"<TeamID>.<BundleID>"`, never hardcoded), the credential id / aaguid /
 * attestation counter, and — for assertions — the signature plus a
 * persistent, strictly-increasing counter check (replay protection). See
 * `appAttestVerification.ts` for the actual protocol implementation this
 * class wires together.
 *
 * **Fails closed, unconditionally, whenever `appleAppID` is not
 * configured** — mirrors `auth.ts`'s `verifyIdentity` and
 * `appleAuth.ts`'s `selectAppleIdentityVerifier` "absent means dormant"
 * pattern exactly: an unset `APP_ATTEST_APP_ID` env var (true in every
 * deployment today — see `types.ts`) means every call throws, never a
 * fake "verified" result. `selectAppAttestVerifier` still constructs this
 * type unconditionally (so the code path exists and is exercised by
 * tests), but it is functionally inert without that one config value —
 * exactly the same posture `WorkerBackupCredentialProvider`/
 * `configuredWorkerEndpoint == nil` already establish for the R2 side.
 *
 * The counter store is caller-injected (see `selectAppAttestVerifier`):
 * production wiring uses `DurableObjectAppAttestCounterStore` when the
 * `APP_ATTEST_REPLAY` Durable Object binding exists, and
 * `UnavailableAppAttestCounterStore` (fails every call closed) when it
 * doesn't — never a Workers-KV-backed store, which was evaluated and
 * rejected for this specific invariant (see `appAttestCounterStore.ts`'s
 * header comment): KV's `get`-then-`put` offers no atomic compare-and-swap,
 * so two concurrent requests for the same App Attest key could both pass a
 * check for the same or a replayed counter. A Durable Object's per-instance
 * request serialization closes that race structurally.
 */
export class ProductionAppAttestVerifier implements AppAttestVerifying {
  private readonly appleAppID?: string;
  private readonly trustAnchorDER: Uint8Array;
  private readonly counterStore: AppAttestCounterStore;

  constructor(options: { appleAppID?: string; counterStore: AppAttestCounterStore; trustAnchorDER?: Uint8Array }) {
    this.appleAppID = options.appleAppID;
    this.counterStore = options.counterStore;
    this.trustAnchorDER = options.trustAnchorDER ?? APPLE_APP_ATTEST_ROOT_CA_DER;
  }

  async verifyAttestation(params: { keyID: string; clientDataHash: Uint8Array; attestationObject: Uint8Array }): Promise<Uint8Array> {
    if (!this.appleAppID) throw new AppAttestVerificationError("App Attest is not configured on this Worker (APP_ATTEST_APP_ID unset)", "not_configured");
    try {
      const publicKey = await verifyAppAttestAttestation({
        attestationObject: params.attestationObject,
        clientDataHash: params.clientDataHash,
        keyIDBase64: params.keyID,
        appleAppID: this.appleAppID,
        trustAnchorDER: this.trustAnchorDER,
      });
      // Only after every check has passed: establish this key's counter
      // baseline so the FIRST assertion is checked against a real prior
      // value, never against "nothing recorded yet".
      await establishCounterBaseline(this.counterStore, params.keyID);
      return publicKey;
    } catch (e) {
      if (e instanceof AppAttestVerificationDetailError) throw new AppAttestVerificationError(e.message, e.code);
      throw e;
    }
  }

  async verifyAssertion(params: { keyID: string; clientDataHash: Uint8Array; assertion: Uint8Array; publicKey: Uint8Array }): Promise<void> {
    if (!this.appleAppID) throw new AppAttestVerificationError("App Attest is not configured on this Worker (APP_ATTEST_APP_ID unset)", "not_configured");
    try {
      await verifyAppAttestAssertion({
        assertion: params.assertion,
        clientDataHash: params.clientDataHash,
        publicKeyRaw: params.publicKey,
        appleAppID: this.appleAppID,
        keyID: params.keyID,
        counterStore: this.counterStore,
      });
    } catch (e) {
      if (e instanceof AppAttestVerificationDetailError) throw new AppAttestVerificationError(e.message, e.code);
      throw e;
    }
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
 * `ALLOW_DEV_ATTESTATION`) always gets `ProductionAppAttestVerifier` — real
 * verification code, but functionally inert (fails closed on every call)
 * until `APP_ATTEST_APP_ID` is configured, which this pass never does.
 * There is no code path that reaches `DevAppAttestVerifier` without an
 * operator consciously setting `ALLOW_DEV_ATTESTATION`, which this pass
 * never does either.
 *
 * Counter store selection: `APP_ATTEST_REPLAY` (the Durable Object
 * binding) present → `DurableObjectAppAttestCounterStore` (production-grade,
 * atomic). Absent (true in every deployment today — no Durable Object
 * namespace has been created) → `UnavailableAppAttestCounterStore`, which
 * fails every assertion closed. There is NO third path that falls back to
 * Workers KV or to an in-memory store for production traffic — either the
 * real, atomic backing store exists, or nothing is authorized. */
export function selectAppAttestVerifier(env: {
  ALLOW_DEV_ATTESTATION?: string;
  APP_ATTEST_APP_ID?: string;
  APP_ATTEST_REPLAY?: AppAttestReplayNamespace;
}): AppAttestVerifying {
  if (env.ALLOW_DEV_ATTESTATION === "true") return new DevAppAttestVerifier();
  return new ProductionAppAttestVerifier({
    appleAppID: env.APP_ATTEST_APP_ID,
    counterStore: env.APP_ATTEST_REPLAY
      ? new DurableObjectAppAttestCounterStore(env.APP_ATTEST_REPLAY)
      : new UnavailableAppAttestCounterStore(),
  });
}
