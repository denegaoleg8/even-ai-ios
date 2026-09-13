// Stage D/E/G synthetic tests — the OR-gated ownership/adoption model
// (Recovery-Code-v2 branch vs. Sign-in-with-Apple convenience branch) and
// the resulting `BackupAuthorizationSession`'s enforcement at /presign and
// /delete-all. ZERO real network calls anywhere in this file: the Apple
// branch is exercised either via a trivial fake `AppleIdentityVerifying`
// (branch-logic tests, where the JWT crypto itself is not the point — that
// is appleAuth.test.ts's job) or via a real `AppleJWTVerifier` fed a
// synthetic, in-process-generated JWKS (the one full-integration test,
// proving the real pieces actually fit together).
//
// KV is the real Miniflare-simulated `OWNERSHIP_STATE` binding (imported
// from `cloudflare:test`, same as every other test file here) — never a
// real Cloudflare namespace. App Attest uses the real `DevAppAttestVerifier`
// (Ed25519, no Apple server contact), gated in this test pool by
// `ALLOW_DEV_ATTESTATION="true"` (vitest.config.ts only — never set in
// wrangler.jsonc/production).
import { SELF, env } from "cloudflare:test";
import { describe, it, expect, beforeAll } from "vitest";
import { confirmAdoption, issueAdoptChallenge, registerOwnershipKey, resolveSession, AdoptError } from "../src/adopt";
import { DevAppAttestVerifier } from "../src/appAttest";
import { deriveOwnerTagV1 } from "../src/ownerTag";
import { resolveOpaqueOwnerID, canonicalAppleOwnerID } from "../src/identityMapping";
import { AppleJWTVerifier, InMemoryJWKSCache, type AppleIdentityVerifying, type JWKSProvider, type JWKSSet } from "../src/appleAuth";

// MARK: - crypto helpers (mirror RecoveryOwnershipKey.swift / FakeAppAttestProvider —
// duplicated from adopt.test.ts's own helpers, matching this codebase's
// existing per-file convention rather than sharing test-only utilities).

const ATTEST_TAG = new TextEncoder().encode("FAKE-ATTEST-V1");
const OWNERSHIP_DOMAIN = new TextEncoder().encode("evenai.personal-ai.backup.ownership-key.v1");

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
async function genEd25519(): Promise<CryptoKeyPair> {
  return (await crypto.subtle.generateKey({ name: "Ed25519" }, true, ["sign", "verify"])) as CryptoKeyPair;
}
async function rawPublicKey(pair: CryptoKeyPair): Promise<Uint8Array> {
  return new Uint8Array((await crypto.subtle.exportKey("raw", pair.publicKey)) as ArrayBuffer);
}
async function sign(privateKey: CryptoKey, message: Uint8Array): Promise<Uint8Array> {
  return new Uint8Array(await crypto.subtle.sign("Ed25519", privateKey, message));
}
async function recoveryOwnershipProof(pair: CryptoKeyPair, challenge: Uint8Array, ownerTag: string): Promise<Uint8Array> {
  const message = concatBytes(OWNERSHIP_DOMAIN, challenge, new TextEncoder().encode(ownerTag));
  return sign(pair.privateKey, message);
}
async function fakeAttestationObject(devicePair: CryptoKeyPair, hash: Uint8Array): Promise<Uint8Array> {
  const pub = await rawPublicKey(devicePair);
  const sig = await sign(devicePair.privateKey, hash);
  return concatBytes(ATTEST_TAG, pub, sig);
}
async function clientDataHashOf(challenge: Uint8Array): Promise<Uint8Array> {
  return new Uint8Array(await crypto.subtle.digest("SHA-256", challenge));
}

// MARK: - RSA / Apple JWT helpers (mirror appleAuth.test.ts's own helpers)

function base64UrlEncode(bytes: Uint8Array): string {
  let binary = "";
  for (const b of bytes) binary += String.fromCharCode(b);
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}
function base64UrlEncodeString(s: string): string {
  return base64UrlEncode(new TextEncoder().encode(s));
}
async function generateRSAKeyPair(): Promise<CryptoKeyPair> {
  return (await crypto.subtle.generateKey(
    { name: "RSASSA-PKCS1-v1_5", modulusLength: 2048, publicExponent: new Uint8Array([1, 0, 1]), hash: "SHA-256" },
    true,
    ["sign", "verify"]
  )) as CryptoKeyPair;
}
async function jwkFor(pair: CryptoKeyPair, kid: string) {
  const jwk = (await crypto.subtle.exportKey("jwk", pair.publicKey)) as JsonWebKey;
  return { kid, kty: jwk.kty as string, n: jwk.n as string, e: jwk.e as string, alg: "RS256" };
}
async function signRS256(privateKey: CryptoKey, header: Record<string, unknown>, payload: Record<string, unknown>): Promise<string> {
  const headerB64 = base64UrlEncodeString(JSON.stringify(header));
  const payloadB64 = base64UrlEncodeString(JSON.stringify(payload));
  const signingInput = new TextEncoder().encode(`${headerB64}.${payloadB64}`);
  const signature = new Uint8Array(await crypto.subtle.sign("RSASSA-PKCS1-v1_5", privateKey, signingInput));
  return `${headerB64}.${payloadB64}.${base64UrlEncode(signature)}`;
}
function now(): number {
  return Math.floor(Date.now() / 1000);
}

/** A trivial fake for tests that exercise adoption BRANCH logic, not JWT
 * crypto (already fully covered in appleAuth.test.ts). Configurable to
 * succeed with a fixed `sub`, or to throw (simulating a token that failed
 * Apple verification for any reason). */
function fakeAppleVerifier(outcome: { sub: string } | "reject"): AppleIdentityVerifying {
  return {
    async verify() {
      if (outcome === "reject") throw new Error("simulated Apple verification failure");
      return outcome;
    },
  };
}

// MARK: - HTTP helpers (for the session-enforcement / /presign / /delete-all tests)

async function post(path: string, body: Record<string, unknown>, authorization?: string): Promise<Response> {
  return SELF.fetch(`https://worker.invalid${path}`, {
    method: "POST",
    headers: { "Content-Type": "application/json", ...(authorization ? { Authorization: authorization } : {}) },
    body: JSON.stringify(body),
  });
}

async function challengeFor(tag: string): Promise<Uint8Array> {
  const { challenge } = await issueAdoptChallenge(env.OWNERSHIP_STATE, tag);
  return fromBase64(challenge);
}

describe("adopt.ts — Recovery-Code-v2 branch, called directly (regression: unaffected by the new Apple branch)", () => {
  it("still succeeds exactly as before, with no appleIdentityToken present at all", async () => {
    const recoveryPair = await genEd25519();
    const tag = await deriveOwnerTagV1(`eai-device:${crypto.randomUUID()}`);
    await registerOwnershipKey(env.OWNERSHIP_STATE, tag, toBase64(await rawPublicKey(recoveryPair)));

    const challenge = await challengeFor(tag);
    const hash = await clientDataHashOf(challenge);
    const devicePair = await genEd25519();
    const proof = await recoveryOwnershipProof(recoveryPair, challenge, tag);

    const result = await confirmAdoption(env.OWNERSHIP_STATE, new DevAppAttestVerifier(), {
      ownerTag: tag,
      challenge: toBase64(challenge),
      appAttestKeyID: `device-${crypto.randomUUID()}`,
      attestationObject: toBase64(await fakeAttestationObject(devicePair, hash)),
      ownershipPublicKey: toBase64(await rawPublicKey(recoveryPair)),
      ownershipProof: toBase64(proof),
    });

    expect(result.ownerTag).toBe(tag);
    expect(result.token.length).toBeGreaterThan(10);
  });
});

describe("adopt.ts — Apple convenience branch (Stage D)", () => {
  it("Apple-identity convenience adoption succeeds for a brand-new (never Recovery-Code-registered) namespace", async () => {
    const sub = `apple-sub-${crypto.randomUUID()}`;
    const opaqueOwnerID = await resolveOpaqueOwnerID(env.OWNERSHIP_STATE, sub);
    const tag = await deriveOwnerTagV1(canonicalAppleOwnerID(opaqueOwnerID));

    const challenge = await challengeFor(tag);
    const hash = await clientDataHashOf(challenge);
    const devicePair = await genEd25519();

    const result = await confirmAdoption(
      env.OWNERSHIP_STATE,
      new DevAppAttestVerifier(),
      {
        ownerTag: tag,
        challenge: toBase64(challenge),
        appAttestKeyID: `device-${crypto.randomUUID()}`,
        attestationObject: toBase64(await fakeAttestationObject(devicePair, hash)),
        appleIdentityToken: "irrelevant-for-this-fake",
      },
      fakeAppleVerifier({ sub })
    );

    expect(result.ownerTag).toBe(tag);
  });

  it("REAL Apple JWT, via a real AppleJWTVerifier and a synthetic JWKS — full-chain integration, zero network", async () => {
    class FakeJWKSProvider implements JWKSProvider {
      constructor(private set: JWKSSet) {}
      async fetchKeys(): Promise<JWKSSet> {
        return this.set;
      }
    }
    const rsaPair = await generateRSAKeyPair();
    const jwk = await jwkFor(rsaPair, "prod-key-1");
    const appleVerifier = new AppleJWTVerifier(new FakeJWKSProvider({ keys: [jwk] }), new InMemoryJWKSCache(), {
      expectedAudience: "com.evenai.app.test",
    });

    const sub = `apple-sub-real-${crypto.randomUUID()}`;
    const opaqueOwnerID = await resolveOpaqueOwnerID(env.OWNERSHIP_STATE, sub);
    const tag = await deriveOwnerTagV1(canonicalAppleOwnerID(opaqueOwnerID));

    const challenge = await challengeFor(tag);
    const expectedNonce = toBase64(challenge); // the contract adopt.ts documents for appleNonce
    const idToken = await signRS256(
      rsaPair.privateKey,
      { alg: "RS256", kid: "prod-key-1" },
      { iss: "https://appleid.apple.com", aud: "com.evenai.app.test", exp: now() + 300, iat: now() - 5, sub, nonce: expectedNonce }
    );

    const hash = await clientDataHashOf(challenge);
    const devicePair = await genEd25519();

    const result = await confirmAdoption(
      env.OWNERSHIP_STATE,
      new DevAppAttestVerifier(),
      {
        ownerTag: tag,
        challenge: toBase64(challenge),
        appAttestKeyID: `device-${crypto.randomUUID()}`,
        attestationObject: toBase64(await fakeAttestationObject(devicePair, hash)),
        appleIdentityToken: idToken,
        appleNonce: expectedNonce,
      },
      appleVerifier
    );

    expect(result.ownerTag).toBe(tag);
  });

  it("is unavailable (apple_identity_not_configured) when no appleVerifier is supplied, even with a token present", async () => {
    const tag = await deriveOwnerTagV1(`eai-account:${crypto.randomUUID()}`);
    const challenge = await challengeFor(tag);
    const hash = await clientDataHashOf(challenge);
    const devicePair = await genEd25519();

    await expect(
      confirmAdoption(
        env.OWNERSHIP_STATE,
        new DevAppAttestVerifier(),
        {
          ownerTag: tag,
          challenge: toBase64(challenge),
          appAttestKeyID: `device-${crypto.randomUUID()}`,
          attestationObject: toBase64(await fakeAttestationObject(devicePair, hash)),
          appleIdentityToken: "some-token",
        }
        // no appleVerifier argument at all
      )
    ).rejects.toMatchObject({ code: "apple_identity_not_configured" });
  });

  it("HTTP-level: the SAME 'not configured' posture holds through /adopt/confirm by default (production/test-default env has no APPLE_EXPECTED_AUDIENCE)", async () => {
    const tag = await deriveOwnerTagV1(`eai-account:${crypto.randomUUID()}`);
    const challenge = await challengeFor(tag);
    const hash = await clientDataHashOf(challenge);
    const devicePair = await genEd25519();

    const resp = await post("/adopt/confirm", {
      ownerTag: tag,
      challenge: toBase64(challenge),
      appAttestKeyID: `device-${crypto.randomUUID()}`,
      attestationObject: toBase64(await fakeAttestationObject(devicePair, hash)),
      appleIdentityToken: "some-token",
    });
    expect(resp.status).toBe(501);
    const body = (await resp.json()) as { error: { code: string } };
    expect(body.error.code).toBe("apple_identity_not_configured");
  });

  it("no ownership proof of EITHER kind is rejected", async () => {
    const tag = await deriveOwnerTagV1(`eai-account:${crypto.randomUUID()}`);
    const challenge = await challengeFor(tag);
    const hash = await clientDataHashOf(challenge);
    const devicePair = await genEd25519();

    await expect(
      confirmAdoption(env.OWNERSHIP_STATE, new DevAppAttestVerifier(), {
        ownerTag: tag,
        challenge: toBase64(challenge),
        appAttestKeyID: `device-${crypto.randomUUID()}`,
        attestationObject: toBase64(await fakeAttestationObject(devicePair, hash)),
      })
    ).rejects.toMatchObject({ code: "proof_invalid" });
  });
});

describe("adopt.ts — Apple branch NEVER overrides or replaces Recovery-Code-v2 ownership (Stage D critical requirement)", () => {
  it("a namespace with a REGISTERED Recovery-Code-v2 key is untouched by an (unrelated) Apple-branch adoption attempt for a DIFFERENT namespace", async () => {
    const recoveryPair = await genEd25519();
    const recoveryTag = await deriveOwnerTagV1(`eai-device:${crypto.randomUUID()}`);
    await registerOwnershipKey(env.OWNERSHIP_STATE, recoveryTag, toBase64(await rawPublicKey(recoveryPair)));

    // An unrelated Apple identity attempts to claim recoveryTag — its own
    // mapped ownerTag will never coincidentally equal recoveryTag.
    const sub = `apple-sub-${crypto.randomUUID()}`;
    const challenge = await challengeFor(recoveryTag);
    const hash = await clientDataHashOf(challenge);
    const devicePair = await genEd25519();

    await expect(
      confirmAdoption(
        env.OWNERSHIP_STATE,
        new DevAppAttestVerifier(),
        {
          ownerTag: recoveryTag,
          challenge: toBase64(challenge),
          appAttestKeyID: `device-${crypto.randomUUID()}`,
          attestationObject: toBase64(await fakeAttestationObject(devicePair, hash)),
          appleIdentityToken: "irrelevant-for-this-fake",
        },
        fakeAppleVerifier({ sub })
      )
    ).rejects.toMatchObject({ code: "owner_mismatch" });

    // The Recovery-Code-v2 registration itself is provably untouched: the
    // ORIGINAL recovery key can still adopt it normally afterwards.
    const challenge2 = await challengeFor(recoveryTag);
    const hash2 = await clientDataHashOf(challenge2);
    const proof2 = await recoveryOwnershipProof(recoveryPair, challenge2, recoveryTag);
    const result = await confirmAdoption(env.OWNERSHIP_STATE, new DevAppAttestVerifier(), {
      ownerTag: recoveryTag,
      challenge: toBase64(challenge2),
      appAttestKeyID: `device-${crypto.randomUUID()}`,
      attestationObject: toBase64(await fakeAttestationObject(devicePair, hash2)),
      ownershipPublicKey: toBase64(await rawPublicKey(recoveryPair)),
      ownershipProof: toBase64(proof2),
    });
    expect(result.ownerTag).toBe(recoveryTag);
  });
});

describe("adopt.ts — cross-user / conflicting-binding / replay / tampering (Stage D critical requirements)", () => {
  it("cross-user adoption fails: Apple sub A cannot claim the ownerTag that Apple sub B's mapping resolves to", async () => {
    const subA = `apple-sub-a-${crypto.randomUUID()}`;
    const subB = `apple-sub-b-${crypto.randomUUID()}`;
    const opaqueB = await resolveOpaqueOwnerID(env.OWNERSHIP_STATE, subB);
    const tagB = await deriveOwnerTagV1(canonicalAppleOwnerID(opaqueB));

    const challenge = await challengeFor(tagB);
    const hash = await clientDataHashOf(challenge);
    const devicePair = await genEd25519();

    await expect(
      confirmAdoption(
        env.OWNERSHIP_STATE,
        new DevAppAttestVerifier(),
        {
          ownerTag: tagB, // A is trying to claim B's tag
          challenge: toBase64(challenge),
          appAttestKeyID: `device-${crypto.randomUUID()}`,
          attestationObject: toBase64(await fakeAttestationObject(devicePair, hash)),
          appleIdentityToken: "irrelevant-for-this-fake",
        },
        fakeAppleVerifier({ sub: subA })
      )
    ).rejects.toMatchObject({ code: "owner_mismatch" });
  });

  it("conflicting Apple binding is rejected: an already-mapped sub cannot later claim a DIFFERENT ownerTag than its own mapping", async () => {
    const sub = `apple-sub-${crypto.randomUUID()}`;
    await resolveOpaqueOwnerID(env.OWNERSHIP_STATE, sub); // first touch, establishes the mapping
    const someOtherTag = await deriveOwnerTagV1(`eai-device:${crypto.randomUUID()}`);

    const challenge = await challengeFor(someOtherTag);
    const hash = await clientDataHashOf(challenge);
    const devicePair = await genEd25519();

    await expect(
      confirmAdoption(
        env.OWNERSHIP_STATE,
        new DevAppAttestVerifier(),
        {
          ownerTag: someOtherTag,
          challenge: toBase64(challenge),
          appAttestKeyID: `device-${crypto.randomUUID()}`,
          attestationObject: toBase64(await fakeAttestationObject(devicePair, hash)),
          appleIdentityToken: "irrelevant-for-this-fake",
        },
        fakeAppleVerifier({ sub })
      )
    ).rejects.toMatchObject({ code: "owner_mismatch" });
  });

  it("replay fails: the SAME challenge cannot be consumed twice, regardless of branch", async () => {
    const sub = `apple-sub-${crypto.randomUUID()}`;
    const opaqueOwnerID = await resolveOpaqueOwnerID(env.OWNERSHIP_STATE, sub);
    const tag = await deriveOwnerTagV1(canonicalAppleOwnerID(opaqueOwnerID));

    const challenge = await challengeFor(tag);
    const hash = await clientDataHashOf(challenge);
    const devicePair = await genEd25519();
    const input = {
      ownerTag: tag,
      challenge: toBase64(challenge),
      appAttestKeyID: `device-${crypto.randomUUID()}`,
      attestationObject: toBase64(await fakeAttestationObject(devicePair, hash)),
      appleIdentityToken: "irrelevant-for-this-fake",
    };

    const first = await confirmAdoption(env.OWNERSHIP_STATE, new DevAppAttestVerifier(), input, fakeAppleVerifier({ sub }));
    expect(first.ownerTag).toBe(tag);

    await expect(
      confirmAdoption(env.OWNERSHIP_STATE, new DevAppAttestVerifier(), input, fakeAppleVerifier({ sub }))
    ).rejects.toMatchObject({ code: "challenge_replayed" });
  });

  it("tampered proof fails: a rejected Apple verification (forged/expired/wrong-signature token) never grants adoption", async () => {
    const tag = await deriveOwnerTagV1(`eai-account:${crypto.randomUUID()}`);
    const challenge = await challengeFor(tag);
    const hash = await clientDataHashOf(challenge);
    const devicePair = await genEd25519();

    await expect(
      confirmAdoption(
        env.OWNERSHIP_STATE,
        new DevAppAttestVerifier(),
        {
          ownerTag: tag,
          challenge: toBase64(challenge),
          appAttestKeyID: `device-${crypto.randomUUID()}`,
          attestationObject: toBase64(await fakeAttestationObject(devicePair, hash)),
          appleIdentityToken: "a-token-that-fails-verification",
        },
        fakeAppleVerifier("reject")
      )
    ).rejects.toMatchObject({ code: "proof_invalid" });
  });

  it("App Attest gate is unconditional: a valid Apple proof STILL fails without a valid App Attest attestation", async () => {
    const sub = `apple-sub-${crypto.randomUUID()}`;
    const opaqueOwnerID = await resolveOpaqueOwnerID(env.OWNERSHIP_STATE, sub);
    const tag = await deriveOwnerTagV1(canonicalAppleOwnerID(opaqueOwnerID));
    const challenge = await challengeFor(tag);

    await expect(
      confirmAdoption(
        env.OWNERSHIP_STATE,
        new DevAppAttestVerifier(),
        {
          ownerTag: tag,
          challenge: toBase64(challenge),
          appAttestKeyID: `device-${crypto.randomUUID()}`,
          attestationObject: toBase64(new TextEncoder().encode("not-a-real-attestation-object")),
          appleIdentityToken: "irrelevant-for-this-fake",
        },
        fakeAppleVerifier({ sub })
      )
    ).rejects.toMatchObject({ code: "attestation_failed" });
  });
});

describe("BackupAuthorizationSession — enforcement is identical regardless of which adoption branch minted it (Stage E)", () => {
  async function mintSessionViaAppleBranch(): Promise<{ token: string; tag: string }> {
    const sub = `apple-sub-${crypto.randomUUID()}`;
    const opaqueOwnerID = await resolveOpaqueOwnerID(env.OWNERSHIP_STATE, sub);
    const tag = await deriveOwnerTagV1(canonicalAppleOwnerID(opaqueOwnerID));
    const challenge = await challengeFor(tag);
    const hash = await clientDataHashOf(challenge);
    const devicePair = await genEd25519();
    const result = await confirmAdoption(
      env.OWNERSHIP_STATE,
      new DevAppAttestVerifier(),
      {
        ownerTag: tag,
        challenge: toBase64(challenge),
        appAttestKeyID: `device-${crypto.randomUUID()}`,
        attestationObject: toBase64(await fakeAttestationObject(devicePair, hash)),
        appleIdentityToken: "irrelevant-for-this-fake",
      },
      fakeAppleVerifier({ sub })
    );
    return { token: result.token, tag: result.ownerTag };
  }

  it("valid session → /presign succeeds, scoped to exactly this owner's namespace", async () => {
    const { token, tag } = await mintSessionViaAppleBranch();
    const resp = await post(
      "/presign",
      { operation: "put", key: `backup/v1/${tag}/objects/1-daily-x.eapb`, ownerTag: tag },
      `Bearer sess:${token}`
    );
    expect(resp.status).toBe(200);
  });

  it("no session (no Authorization header) is rejected", async () => {
    const resp = await post("/presign", { operation: "get", key: "backup/v1/whatever/catalog.json", ownerTag: "whatever" });
    expect(resp.status).toBe(401);
  });

  it("expired session is rejected (KV entry reclaimed/removed)", async () => {
    const { token, tag } = await mintSessionViaAppleBranch();
    await env.OWNERSHIP_STATE.delete(`adopt:session:${token}`); // simulates TTL expiry
    const resp = await post("/presign", { operation: "get", key: `backup/v1/${tag}/catalog.json`, ownerTag: tag }, `Bearer sess:${token}`);
    expect(resp.status).toBe(401);
  });

  it("owner mismatch is rejected: a session cannot be used to touch a DIFFERENT owner's namespace", async () => {
    const { token } = await mintSessionViaAppleBranch();
    const someoneElsesTag = await deriveOwnerTagV1(`eai-device:${crypto.randomUUID()}`);
    const resp = await post(
      "/presign",
      { operation: "get", key: `backup/v1/${someoneElsesTag}/catalog.json`, ownerTag: someoneElsesTag },
      `Bearer sess:${token}`
    );
    expect(resp.status).toBe(403);
  });

  it("tampered session token is rejected", async () => {
    const { tag } = await mintSessionViaAppleBranch();
    const resp = await post(
      "/presign",
      { operation: "get", key: `backup/v1/${tag}/catalog.json`, ownerTag: tag },
      "Bearer sess:not-a-real-token-at-all"
    );
    expect(resp.status).toBe(401);
  });

  it("/delete-all has equivalent scoped-session authorization (parity with /presign)", async () => {
    const { token, tag } = await mintSessionViaAppleBranch();
    const ok = await post("/delete-all", { ownerTag: tag }, `Bearer sess:${token}`);
    expect(ok.status).toBe(200);

    const { token: otherToken } = await mintSessionViaAppleBranch();
    const someoneElsesTag = await deriveOwnerTagV1(`eai-device:${crypto.randomUUID()}`);
    const mismatched = await post("/delete-all", { ownerTag: someoneElsesTag }, `Bearer sess:${otherToken}`);
    expect(mismatched.status).toBe(403);
  });
});

describe("resolveSession — sessions minted by the Apple branch carry the same shape/guarantees as Recovery-Code-v2-minted ones", () => {
  it("resolves to exactly the scoped ownerTag, nothing else", async () => {
    const sub = `apple-sub-${crypto.randomUUID()}`;
    const opaqueOwnerID = await resolveOpaqueOwnerID(env.OWNERSHIP_STATE, sub);
    const tag = await deriveOwnerTagV1(canonicalAppleOwnerID(opaqueOwnerID));
    const challenge = await challengeFor(tag);
    const hash = await clientDataHashOf(challenge);
    const devicePair = await genEd25519();
    const result = await confirmAdoption(
      env.OWNERSHIP_STATE,
      new DevAppAttestVerifier(),
      {
        ownerTag: tag,
        challenge: toBase64(challenge),
        appAttestKeyID: `device-${crypto.randomUUID()}`,
        attestationObject: toBase64(await fakeAttestationObject(devicePair, hash)),
        appleIdentityToken: "irrelevant-for-this-fake",
      },
      fakeAppleVerifier({ sub })
    );

    const resolved = await resolveSession(env.OWNERSHIP_STATE, result.token);
    expect(resolved).toEqual({ ownerTag: tag });
  });

  it("an unknown token resolves to null (indistinguishable from expired/tampered)", async () => {
    const resolved = await resolveSession(env.OWNERSHIP_STATE, "definitely-not-a-real-token");
    expect(resolved).toBeNull();
  });
});
