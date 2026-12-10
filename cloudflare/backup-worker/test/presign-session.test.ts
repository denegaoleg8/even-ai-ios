// R2 Durability V1 — Stage 1 (continued): connects `/adopt/confirm`'s
// `BackupAuthorizationSession` to `/presign` (and `/delete-all`). Local
// Miniflare only (KV simulated in memory; ALLOW_DEV_ATTESTATION="true" only
// in this test pool — never set in production). Proves the session — not a
// raw client-claimed ownerTag — is what actually authorizes backup access,
// end to end: register → challenge → confirm → `Bearer sess:<token>` →
// /presign succeeds, scoped to exactly the adopted namespace.
import { SELF, env } from "cloudflare:test";
import { describe, it, expect } from "vitest";
import { deriveOwnerTagV1 } from "../src/ownerTag";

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
  const raw = (await crypto.subtle.exportKey("raw", pair.publicKey)) as ArrayBuffer;
  return new Uint8Array(raw);
}
async function sign(privateKey: CryptoKey, message: Uint8Array): Promise<Uint8Array> {
  return new Uint8Array(await crypto.subtle.sign("Ed25519", privateKey, message));
}
async function ownershipProof(pair: CryptoKeyPair, challenge: Uint8Array, ownerTag: string): Promise<Uint8Array> {
  const message = concatBytes(OWNERSHIP_DOMAIN, challenge, new TextEncoder().encode(ownerTag));
  return sign(pair.privateKey, message);
}
async function fakeAttestationObject(devicePair: CryptoKeyPair, clientDataHash: Uint8Array): Promise<Uint8Array> {
  const pub = await rawPublicKey(devicePair);
  const sig = await sign(devicePair.privateKey, clientDataHash);
  return concatBytes(ATTEST_TAG, pub, sig);
}
async function clientDataHash(challenge: Uint8Array): Promise<Uint8Array> {
  return new Uint8Array(await crypto.subtle.digest("SHA-256", challenge));
}

async function post(path: string, body: Record<string, unknown>, authorization?: string): Promise<Response> {
  return SELF.fetch(`https://worker.invalid${path}`, {
    method: "POST",
    headers: { "Content-Type": "application/json", ...(authorization ? { Authorization: authorization } : {}) },
    body: JSON.stringify(body),
  });
}

/** Runs a full register → challenge → confirm cycle for a brand-new owner
 * and returns the issued session token + the owner's ownerTag. */
async function adoptedSession(): Promise<{ token: string; ownerTag: string; pair: CryptoKeyPair }> {
  const subject = `acct-${crypto.randomUUID()}`;
  const ownerTag = await deriveOwnerTagV1(`dev:${subject}`);
  const pair = await genEd25519();

  const reg = await post(
    "/adopt/register",
    { ownerTag, ownershipPublicKey: toBase64(await rawPublicKey(pair)) },
    `Bearer dev-test:${subject}`
  );
  expect(reg.status).toBe(200);

  const chal = await post("/adopt/challenge", { ownerTag });
  const { challenge: challengeB64 } = (await chal.json()) as { challenge: string };
  const challenge = fromBase64(challengeB64);
  const hash = await clientDataHash(challenge);
  const devicePair = await genEd25519();

  const confirm = await post("/adopt/confirm", {
    ownerTag,
    challenge: challengeB64,
    appAttestKeyID: `device-${crypto.randomUUID()}`,
    attestationObject: toBase64(await fakeAttestationObject(devicePair, hash)),
    ownershipPublicKey: toBase64(await rawPublicKey(pair)),
    ownershipProof: toBase64(await ownershipProof(pair, challenge, ownerTag)),
  });
  expect(confirm.status).toBe(200);
  const { token } = (await confirm.json()) as { token: string };
  return { token, ownerTag, pair };
}

describe("POST /presign accepts a scoped adoption session (Bearer sess:<token>)", () => {
  it("a valid session authorizes a presign grant for its OWN namespace", async () => {
    const { token, ownerTag } = await adoptedSession();
    const resp = await post(
      "/presign",
      { operation: "put", key: `${ownerTag}/objects/1-daily-abc.eapb`, ownerTag },
      `Bearer sess:${token}`
    );
    expect(resp.status).toBe(200);
    const body = (await resp.json()) as { scope?: { ownerTag: string } };
    expect(body.scope?.ownerTag).toBe(ownerTag);
  });

  it("no Authorization header at all is rejected", async () => {
    const resp = await post("/presign", { operation: "get", key: "x", ownerTag: "x" });
    expect(resp.status).toBe(401);
  });

  it("an unknown / fabricated session token is rejected", async () => {
    const resp = await post(
      "/presign",
      { operation: "get", key: "any/objects/x.eapb", ownerTag: "any" },
      `Bearer sess:${toBase64(crypto.getRandomValues(new Uint8Array(32)))}`
    );
    expect(resp.status).toBe(401);
  });

  it("a tampered session token (one character flipped) is rejected", async () => {
    const { token, ownerTag } = await adoptedSession();
    const chars = token.split("");
    chars[0] = chars[0] === "A" ? "B" : "A";
    const tampered = chars.join("");
    const resp = await post(
      "/presign",
      { operation: "get", key: `${ownerTag}/catalog.json`, ownerTag },
      `Bearer sess:${tampered}`
    );
    expect(resp.status).toBe(401);
  });

  it("an EXPIRED session (KV entry aged out) is rejected", async () => {
    const { token, ownerTag } = await adoptedSession();
    // Simulate expiry the same way adopt.test.ts does for challenges — the
    // KV TTL sweep is not fast-forwardable in a unit test, so this deletes
    // the entry directly, exactly what a real expiry leaves behind.
    await env.OWNERSHIP_STATE.delete(`adopt:session:${token}`);
    const resp = await post(
      "/presign",
      { operation: "get", key: `${ownerTag}/catalog.json`, ownerTag },
      `Bearer sess:${token}`
    );
    expect(resp.status).toBe(401);
  });

  it("owner A's session cannot presign a key under owner B's namespace", async () => {
    const a = await adoptedSession();
    const b = await adoptedSession();
    const resp = await post(
      "/presign",
      { operation: "get", key: `${b.ownerTag}/catalog.json`, ownerTag: b.ownerTag },
      `Bearer sess:${a.token}`
    );
    expect(resp.status).toBe(403);
  });

  it("a session cannot be stretched to claim a DIFFERENT ownerTag than the one it was adopted for, even via the body", async () => {
    const { token, ownerTag } = await adoptedSession();
    const foreignTag = "0".repeat(64);
    // The body's `ownerTag` is intent-only and never authoritative — the key
    // itself (built from the foreign tag) is what actually gets checked
    // against the SESSION's real, server-bound ownerTag.
    const resp = await post(
      "/presign",
      { operation: "get", key: `${foreignTag}/catalog.json`, ownerTag: foreignTag },
      `Bearer sess:${token}`
    );
    expect(resp.status).toBe(403);
    void ownerTag;
  });

  it("a replayed mutating presign request (same session, operation, key, nonce) is rejected", async () => {
    const { token, ownerTag } = await adoptedSession();
    const key = `${ownerTag}/objects/1-daily-replay.eapb`;
    const nonce = crypto.randomUUID();
    const first = await post("/presign", { operation: "put", key, ownerTag, nonce }, `Bearer sess:${token}`);
    expect(first.status).toBe(200);
    const replay = await post("/presign", { operation: "put", key, ownerTag, nonce }, `Bearer sess:${token}`);
    expect(replay.status).toBe(409);
  });

  it("the pre-existing dev-identity bearer path is completely unaffected", async () => {
    const tagA = await deriveOwnerTagV1("dev:still-works");
    const resp = await post(
      "/presign",
      { operation: "put", key: `${tagA}/objects/x.eapb`, ownerTag: tagA },
      "Bearer dev-test:still-works"
    );
    expect(resp.status).toBe(200);
  });
});

describe("POST /delete-all also accepts a scoped adoption session", () => {
  it("a valid session authorizes delete-all for its own namespace only", async () => {
    const { token, ownerTag } = await adoptedSession();
    const resp = await post("/delete-all", { ownerTag }, `Bearer sess:${token}`);
    expect(resp.status).toBe(200);
  });

  it("owner A's session cannot delete-all owner B's namespace", async () => {
    const a = await adoptedSession();
    const b = await adoptedSession();
    const resp = await post("/delete-all", { ownerTag: b.ownerTag }, `Bearer sess:${a.token}`);
    expect(resp.status).toBe(403);
  });
});

describe("privacy: session-path logs never carry the token, the proof, or plaintext", () => {
  it("presign_issued logs carry only ownerTag/operation/keySuffix/grantID — never the session token", async () => {
    const { token, ownerTag } = await adoptedSession();
    const logs: string[] = [];
    const originalLog = console.log;
    console.log = (...args: unknown[]) => {
      logs.push(args.map((a) => String(a)).join(" "));
    };
    try {
      const resp = await post(
        "/presign",
        { operation: "get", key: `${ownerTag}/catalog.json`, ownerTag },
        `Bearer sess:${token}`
      );
      expect(resp.status).toBe(200);
    } finally {
      console.log = originalLog;
    }
    const joined = logs.join("\n");
    expect(joined).not.toContain(token);
    expect(joined).toContain(ownerTag);
  });
});
