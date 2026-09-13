// R2 Durability V1 — Stage 1: App Attest + Recovery-Code-v2 ownership
// adoption (POST /adopt/register, /adopt/challenge, /adopt/confirm). Local
// Miniflare only (KV simulated in memory; ALLOW_DEV_ATTESTATION="true" only
// in this test pool's vitest.config.ts — never set in wrangler.jsonc /
// production). No real Cloudflare resource, no real Apple App Attest, no
// network.
//
// The dev App Attest path (DevAppAttestVerifier) is deliberately
// asymmetric — Ed25519 — exactly mirroring `FakeAppAttestProvider` (Swift):
// the Worker verifies a signature against a public key the "device" sent in
// its one-time attestation object; it never receives or needs a device
// secret. Real cryptographic verification runs on both proofs in every test
// here — nothing is mocked away.
import { SELF, env } from "cloudflare:test";
import { describe, it, expect, vi } from "vitest";
import { deriveOwnerTagV1 } from "../src/ownerTag";

// MARK: - crypto helpers (mirror RecoveryOwnershipKey.swift / FakeAppAttestProvider)

const ATTEST_TAG = new TextEncoder().encode("FAKE-ATTEST-V1");
const ASSERT_TAG = new TextEncoder().encode("FAKE-ASSERT-V1");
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
  const raw = (await crypto.subtle.exportKey("raw", pair.publicKey)) as ArrayBuffer;
  return new Uint8Array(raw);
}
async function sign(privateKey: CryptoKey, message: Uint8Array): Promise<Uint8Array> {
  return new Uint8Array(await crypto.subtle.sign("Ed25519", privateKey, message));
}

/** Simulates `RecoveryOwnershipKey.signAdoption` — the client-side proof
 * that this caller holds the recovery secret for `ownerTag`, over the
 * server-issued `challenge`. */
async function ownershipProof(pair: CryptoKeyPair, challenge: Uint8Array, ownerTag: string): Promise<Uint8Array> {
  const message = concatBytes(OWNERSHIP_DOMAIN, challenge, new TextEncoder().encode(ownerTag));
  return sign(pair.privateKey, message);
}

/** Simulates `FakeAppAttestProvider.attestKey` — a one-time attestation
 * object over `clientDataHash`. */
async function fakeAttestationObject(devicePair: CryptoKeyPair, clientDataHash: Uint8Array): Promise<Uint8Array> {
  const pub = await rawPublicKey(devicePair);
  const sig = await sign(devicePair.privateKey, clientDataHash);
  return concatBytes(ATTEST_TAG, pub, sig);
}
/** Simulates `FakeAppAttestProvider.generateAssertion`. */
async function fakeAssertion(devicePair: CryptoKeyPair, clientDataHash: Uint8Array): Promise<Uint8Array> {
  const sig = await sign(devicePair.privateKey, clientDataHash);
  return concatBytes(ASSERT_TAG, sig);
}
async function clientDataHash(challenge: Uint8Array): Promise<Uint8Array> {
  return new Uint8Array(await crypto.subtle.digest("SHA-256", challenge));
}

// MARK: - HTTP helpers

async function post(path: string, body: Record<string, unknown>, authorization?: string): Promise<Response> {
  return SELF.fetch(`https://worker.invalid${path}`, {
    method: "POST",
    headers: { "Content-Type": "application/json", ...(authorization ? { Authorization: authorization } : {}) },
    body: JSON.stringify(body),
  });
}

async function registerAccount(): Promise<{ subject: string; token: string; tag: string; pair: CryptoKeyPair }> {
  const subject = `acct-${crypto.randomUUID()}`;
  const token = `Bearer dev-test:${subject}`;
  const tag = await deriveOwnerTagV1(`dev:${subject}`);
  const pair = await genEd25519();
  const resp = await post("/adopt/register", { ownerTag: tag, ownershipPublicKey: toBase64(await rawPublicKey(pair)) }, token);
  expect(resp.status).toBe(200);
  return { subject, token, tag, pair };
}

async function challengeFor(tag: string): Promise<Uint8Array> {
  const resp = await post("/adopt/challenge", { ownerTag: tag });
  expect(resp.status).toBe(200);
  const body = (await resp.json()) as { challenge: string; expiresInSeconds: number };
  expect(body.expiresInSeconds).toBeGreaterThan(0);
  return fromBase64(body.challenge);
}

describe("POST /adopt/register", () => {
  it("publishes the ownership public key for the authenticated caller's own namespace", async () => {
    const a = await registerAccount(); // throws (via expect) if this fails
    expect(a.tag).toHaveLength(64);
  });

  it("refuses a claimed ownerTag that does not match the authenticated identity", async () => {
    const pair = await genEd25519();
    const resp = await post(
      "/adopt/register",
      { ownerTag: "0".repeat(64), ownershipPublicKey: toBase64(await rawPublicKey(pair)) },
      "Bearer dev-test:someone-else"
    );
    expect(resp.status).toBe(403);
  });

  it("rejects a different key re-registered for an already-registered tag (V1: first registration wins)", async () => {
    const a = await registerAccount();
    const otherPair = await genEd25519();
    const resp = await post(
      "/adopt/register",
      { ownerTag: a.tag, ownershipPublicKey: toBase64(await rawPublicKey(otherPair)) },
      a.token
    );
    expect(resp.status).toBe(409);
  });

  it("re-registering the SAME key is a harmless no-op", async () => {
    const a = await registerAccount();
    const resp = await post(
      "/adopt/register",
      { ownerTag: a.tag, ownershipPublicKey: toBase64(await rawPublicKey(a.pair)) },
      a.token
    );
    expect(resp.status).toBe(200);
  });
});

describe("POST /adopt/confirm — the full new-device adoption flow", () => {
  it("valid attested app + valid adopt proof succeeds and issues a scoped, short-lived session", async () => {
    const a = await registerAccount();
    const challenge = await challengeFor(a.tag);
    const hash = await clientDataHash(challenge);
    const devicePair = await genEd25519(); // this "new device"'s App Attest key
    const proof = await ownershipProof(a.pair, challenge, a.tag);

    const resp = await post("/adopt/confirm", {
      ownerTag: a.tag,
      challenge: toBase64(challenge),
      appAttestKeyID: "new-device-key-1",
      attestationObject: toBase64(await fakeAttestationObject(devicePair, hash)),
      ownershipPublicKey: toBase64(await rawPublicKey(a.pair)),
      ownershipProof: toBase64(proof),
    });
    expect(resp.status).toBe(200);
    const body = (await resp.json()) as { token: string; ownerTag: string; expiresInSeconds: number };
    expect(body.ownerTag).toBe(a.tag);
    expect(body.token.length).toBeGreaterThan(10);
    expect(body.expiresInSeconds).toBeGreaterThan(0);
  });

  it("a previously-attested key can confirm again with a cheap assertion (no attestationObject)", async () => {
    const a = await registerAccount();
    const devicePair = await genEd25519();
    const keyID = `device-${crypto.randomUUID()}`;

    // first confirm: attests the key
    const c1 = await challengeFor(a.tag);
    const h1 = await clientDataHash(c1);
    const first = await post("/adopt/confirm", {
      ownerTag: a.tag,
      challenge: toBase64(c1),
      appAttestKeyID: keyID,
      attestationObject: toBase64(await fakeAttestationObject(devicePair, h1)),
      ownershipPublicKey: toBase64(await rawPublicKey(a.pair)),
      ownershipProof: toBase64(await ownershipProof(a.pair, c1, a.tag)),
    });
    expect(first.status).toBe(200);

    // second confirm: cheap assertion only, no attestation object
    const c2 = await challengeFor(a.tag);
    const h2 = await clientDataHash(c2);
    const second = await post("/adopt/confirm", {
      ownerTag: a.tag,
      challenge: toBase64(c2),
      appAttestKeyID: keyID,
      appAttestAssertion: toBase64(await fakeAssertion(devicePair, h2)),
      ownershipPublicKey: toBase64(await rawPublicKey(a.pair)),
      ownershipProof: toBase64(await ownershipProof(a.pair, c2, a.tag)),
    });
    expect(second.status).toBe(200);
  });

  it("invalid App Attest proof fails — a bad attestation signature is refused", async () => {
    const a = await registerAccount();
    const challenge = await challengeFor(a.tag);
    const hash = await clientDataHash(challenge);
    const devicePair = await genEd25519();
    const badAttestation = await fakeAttestationObject(devicePair, hash);
    badAttestation[badAttestation.length - 1] ^= 0xff; // flip a signature byte

    const resp = await post("/adopt/confirm", {
      ownerTag: a.tag,
      challenge: toBase64(challenge),
      appAttestKeyID: "bad-attest-device",
      attestationObject: toBase64(badAttestation),
      ownershipPublicKey: toBase64(await rawPublicKey(a.pair)),
      ownershipProof: toBase64(await ownershipProof(a.pair, challenge, a.tag)),
    });
    expect(resp.status).toBe(403);
    expect(((await resp.json()) as { error: { code: string } }).error.code).toBe("attestation_failed");
  });

  it("unsupported / absent App Attest proof fails safely (no attestation object, unattested key)", async () => {
    const a = await registerAccount();
    const challenge = await challengeFor(a.tag);
    const resp = await post("/adopt/confirm", {
      ownerTag: a.tag,
      challenge: toBase64(challenge),
      appAttestKeyID: "never-attested",
      // no attestationObject, no appAttestAssertion
      ownershipPublicKey: toBase64(await rawPublicKey(a.pair)),
      ownershipProof: toBase64(await ownershipProof(a.pair, challenge, a.tag)),
    });
    expect(resp.status).toBe(403);
    expect(((await resp.json()) as { error: { code: string } }).error.code).toBe("attestation_failed");
  });

  it("forged adopt proof fails — a signature from a random, unregistered keypair is refused", async () => {
    const a = await registerAccount();
    const challenge = await challengeFor(a.tag);
    const hash = await clientDataHash(challenge);
    const devicePair = await genEd25519();
    const forgedPair = await genEd25519(); // NOT the registered key

    const resp = await post("/adopt/confirm", {
      ownerTag: a.tag,
      challenge: toBase64(challenge),
      appAttestKeyID: "forger-device",
      attestationObject: toBase64(await fakeAttestationObject(devicePair, hash)),
      ownershipPublicKey: toBase64(await rawPublicKey(forgedPair)),
      ownershipProof: toBase64(await ownershipProof(forgedPair, challenge, a.tag)),
    });
    expect(resp.status).toBe(403);
    expect(((await resp.json()) as { error: { code: string } }).error.code).toBe("owner_mismatch");
  });

  it("wrong Recovery-Code-derived proof fails — the registered key signs, but over the wrong message", async () => {
    const a = await registerAccount();
    const challenge = await challengeFor(a.tag);
    const hash = await clientDataHash(challenge);
    const devicePair = await genEd25519();
    // Sign a DIFFERENT ownerTag than the one being claimed — simulates a
    // stale/mismatched proof (e.g. from an old Recovery Code payload).
    const wrongProof = await ownershipProof(a.pair, challenge, "0".repeat(64));

    const resp = await post("/adopt/confirm", {
      ownerTag: a.tag,
      challenge: toBase64(challenge),
      appAttestKeyID: "wrong-proof-device",
      attestationObject: toBase64(await fakeAttestationObject(devicePair, hash)),
      ownershipPublicKey: toBase64(await rawPublicKey(a.pair)),
      ownershipProof: toBase64(wrongProof),
    });
    expect(resp.status).toBe(403);
    expect(((await resp.json()) as { error: { code: string } }).error.code).toBe("proof_invalid");
  });

  it("owner A cannot adopt/access owner B's namespace with A's own valid proof", async () => {
    const a = await registerAccount();
    const b = await registerAccount();
    const challenge = await challengeFor(b.tag); // a challenge issued FOR B
    const hash = await clientDataHash(challenge);
    const devicePair = await genEd25519();

    // A tries to claim B's ownerTag using A's OWN registered key + a proof
    // A can genuinely produce (A really does hold A's recovery key) — but
    // A's public key was never registered for B's tag.
    const resp = await post("/adopt/confirm", {
      ownerTag: b.tag,
      challenge: toBase64(challenge),
      appAttestKeyID: "a-trying-for-b",
      attestationObject: toBase64(await fakeAttestationObject(devicePair, hash)),
      ownershipPublicKey: toBase64(await rawPublicKey(a.pair)),
      ownershipProof: toBase64(await ownershipProof(a.pair, challenge, b.tag)),
    });
    expect(resp.status).toBe(403);
    expect(((await resp.json()) as { error: { code: string } }).error.code).toBe("owner_mismatch");
  });

  it("a claim against a namespace with NO registered ownership key is refused (nothing to adopt into)", async () => {
    const subject = `acct-${crypto.randomUUID()}`;
    const tag = await deriveOwnerTagV1(`dev:${subject}`); // never registered
    const challenge = await challengeFor(tag);
    const hash = await clientDataHash(challenge);
    const devicePair = await genEd25519();
    const somePair = await genEd25519();

    const resp = await post("/adopt/confirm", {
      ownerTag: tag,
      challenge: toBase64(challenge),
      appAttestKeyID: "no-such-owner-device",
      attestationObject: toBase64(await fakeAttestationObject(devicePair, hash)),
      ownershipPublicKey: toBase64(await rawPublicKey(somePair)),
      ownershipProof: toBase64(await ownershipProof(somePair, challenge, tag)),
    });
    expect(resp.status).toBe(403);
    expect(((await resp.json()) as { error: { code: string } }).error.code).toBe("owner_mismatch");
  });

  it("replayed adopt-confirm request fails — the same challenge cannot be consumed twice", async () => {
    const a = await registerAccount();
    const challenge = await challengeFor(a.tag);
    const hash = await clientDataHash(challenge);
    const devicePair = await genEd25519();
    const payload = {
      ownerTag: a.tag,
      challenge: toBase64(challenge),
      appAttestKeyID: "replay-device",
      attestationObject: toBase64(await fakeAttestationObject(devicePair, hash)),
      ownershipPublicKey: toBase64(await rawPublicKey(a.pair)),
      ownershipProof: toBase64(await ownershipProof(a.pair, challenge, a.tag)),
    };

    const first = await post("/adopt/confirm", payload);
    expect(first.status).toBe(200);

    const replay = await post("/adopt/confirm", payload);
    expect(replay.status).toBe(409);
    expect(((await replay.json()) as { error: { code: string } }).error.code).toBe("challenge_replayed");
  });

  it("expired (no longer live) challenge fails safely", async () => {
    const a = await registerAccount();
    const resp0 = await post("/adopt/challenge", { ownerTag: a.tag });
    const { challenge: challengeB64 } = (await resp0.json()) as { challenge: string };
    // Simulate expiry directly (Miniflare doesn't fast-forward KV TTLs in a
    // unit test) — delete the KV entry the same way a TTL sweep would.
    await env.OWNERSHIP_STATE.delete(`adopt:challenge:${a.tag}:${challengeB64}`);

    const challenge = fromBase64(challengeB64);
    const hash = await clientDataHash(challenge);
    const devicePair = await genEd25519();
    const resp = await post("/adopt/confirm", {
      ownerTag: a.tag,
      challenge: challengeB64,
      appAttestKeyID: "expired-device",
      attestationObject: toBase64(await fakeAttestationObject(devicePair, hash)),
      ownershipPublicKey: toBase64(await rawPublicKey(a.pair)),
      ownershipProof: toBase64(await ownershipProof(a.pair, challenge, a.tag)),
    });
    expect(resp.status).toBe(403);
    expect(((await resp.json()) as { error: { code: string } }).error.code).toBe("challenge_expired");
  });

  it("a tampered ownerTag (challenge issued for A, confirm claims B) fails safely", async () => {
    const a = await registerAccount();
    const b = await registerAccount();
    const challenge = await challengeFor(a.tag); // issued for A only

    const resp = await post("/adopt/confirm", {
      ownerTag: b.tag, // tampered — claims B's tag with A's challenge
      challenge: toBase64(challenge),
      appAttestKeyID: "tamper-device",
      attestationObject: toBase64(await fakeAttestationObject(await genEd25519(), await clientDataHash(challenge))),
      ownershipPublicKey: toBase64(await rawPublicKey(b.pair)),
      ownershipProof: toBase64(await ownershipProof(b.pair, challenge, b.tag)),
    });
    expect(resp.status).toBe(403);
    expect(((await resp.json()) as { error: { code: string } }).error.code).toBe("challenge_expired");
  });

  it("a malformed request body is rejected with 400, before any crypto runs", async () => {
    const resp = await post("/adopt/confirm", { ownerTag: "x" });
    expect(resp.status).toBe(400);
  });
});

describe("privacy: /adopt logs never carry a secret, a proof, or plaintext", () => {
  it("adopt_confirm success/failure logs carry only ownerTag/outcome/code — never the proof, key, assertion, or session token", async () => {
    const logSpy = vi.spyOn(console, "log").mockImplementation(() => {});
    try {
      const a = await registerAccount();
      const challenge = await challengeFor(a.tag);
      const hash = await clientDataHash(challenge);
      const devicePair = await genEd25519();
      const attestationB64 = toBase64(await fakeAttestationObject(devicePair, hash));
      const proofB64 = toBase64(await ownershipProof(a.pair, challenge, a.tag));
      const pubB64 = toBase64(await rawPublicKey(a.pair));

      const resp = await post("/adopt/confirm", {
        ownerTag: a.tag,
        challenge: toBase64(challenge),
        appAttestKeyID: "log-check-device",
        attestationObject: attestationB64,
        ownershipPublicKey: pubB64,
        ownershipProof: proofB64,
      });
      expect(resp.status).toBe(200);
      const token = ((await resp.json()) as { token: string }).token;

      const logged = logSpy.mock.calls.map((c) => JSON.stringify(c)).join("\n");
      expect(logged).not.toContain(attestationB64);
      expect(logged).not.toContain(proofB64);
      expect(logged).not.toContain(pubB64);
      expect(logged).not.toContain(token);
      expect(logged).not.toContain(a.subject);
      expect(logged).toContain(a.tag); // the non-reversible tag IS expected
    } finally {
      logSpy.mockRestore();
    }
  });
});
