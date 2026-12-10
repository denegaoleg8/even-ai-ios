// Stage A synthetic tests — Apple identity-token (JWT) verification against
// a JWKS. ZERO real network calls: every JWKS key set here is generated
// in-process and handed to `AppleJWTVerifier` via the injectable
// `JWKSProvider`/`JWKSCache` seams — `AppleJWKSHttpProvider` (the only
// conformer that ever calls `fetch`) is never constructed anywhere in this
// file. Every token is a real, correctly-shaped RS256 JWT, signed in-process
// with a real generated RSA keypair — no shortcuts on the crypto.
import { describe, it, expect, beforeAll } from "vitest";
import {
  AppleJWTVerifier,
  AppleIdentityVerificationError,
  InMemoryJWKSCache,
  type JWKSProvider,
  type JWKSSet,
} from "../src/appleAuth";

const AUDIENCE = "com.evenai.app.test";

class FakeJWKSProvider implements JWKSProvider {
  calls = 0;
  constructor(private source: () => JWKSSet) {}
  async fetchKeys(): Promise<JWKSSet> {
    this.calls += 1;
    return this.source();
  }
}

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

function validPayload(overrides: Record<string, unknown> = {}) {
  return {
    iss: "https://appleid.apple.com",
    aud: AUDIENCE,
    exp: now() + 300,
    iat: now() - 5,
    sub: "apple-sub-000111222",
    ...overrides,
  };
}

async function expectRejects(promise: Promise<unknown>, code: string) {
  await expect(promise).rejects.toBeInstanceOf(AppleIdentityVerificationError);
  try {
    await promise;
    expect.fail("expected rejection");
  } catch (e) {
    expect((e as AppleIdentityVerificationError).code).toBe(code);
  }
}

describe("AppleJWTVerifier", () => {
  let keyPair: CryptoKeyPair;
  let otherKeyPair: CryptoKeyPair;

  beforeAll(async () => {
    keyPair = await generateRSAKeyPair();
    otherKeyPair = await generateRSAKeyPair();
  });

  it("valid Apple token → verified Apple subject (sub), nothing else", async () => {
    const jwk = await jwkFor(keyPair, "key-1");
    const provider = new FakeJWKSProvider(() => ({ keys: [jwk] }));
    const verifier = new AppleJWTVerifier(provider, new InMemoryJWKSCache(), { expectedAudience: AUDIENCE });

    const token = await signRS256(keyPair.privateKey, { alg: "RS256", kid: "key-1" }, validPayload({ email: "should-be-ignored@example.com" }));
    const identity = await verifier.verify(token);

    expect(identity).toEqual({ sub: "apple-sub-000111222" });
    expect(Object.keys(identity)).toEqual(["sub"]); // email never surfaces, even if the token carries it
  });

  it("wrong issuer is rejected", async () => {
    const jwk = await jwkFor(keyPair, "key-1");
    const provider = new FakeJWKSProvider(() => ({ keys: [jwk] }));
    const verifier = new AppleJWTVerifier(provider, new InMemoryJWKSCache(), { expectedAudience: AUDIENCE });
    const token = await signRS256(keyPair.privateKey, { alg: "RS256", kid: "key-1" }, validPayload({ iss: "https://evil.example.com" }));
    await expectRejects(verifier.verify(token), "invalid_issuer");
  });

  it("wrong audience is rejected", async () => {
    const jwk = await jwkFor(keyPair, "key-1");
    const provider = new FakeJWKSProvider(() => ({ keys: [jwk] }));
    const verifier = new AppleJWTVerifier(provider, new InMemoryJWKSCache(), { expectedAudience: AUDIENCE });
    const token = await signRS256(keyPair.privateKey, { alg: "RS256", kid: "key-1" }, validPayload({ aud: "com.someone.else" }));
    await expectRejects(verifier.verify(token), "invalid_audience");
  });

  it("expired token is rejected", async () => {
    const jwk = await jwkFor(keyPair, "key-1");
    const provider = new FakeJWKSProvider(() => ({ keys: [jwk] }));
    const verifier = new AppleJWTVerifier(provider, new InMemoryJWKSCache(), { expectedAudience: AUDIENCE });
    const token = await signRS256(
      keyPair.privateKey,
      { alg: "RS256", kid: "key-1" },
      validPayload({ exp: now() - 1000, iat: now() - 1300 })
    );
    await expectRejects(verifier.verify(token), "expired_token");
  });

  it("implausible issued-at (absurdly long asserted lifetime) is rejected", async () => {
    const jwk = await jwkFor(keyPair, "key-1");
    const provider = new FakeJWKSProvider(() => ({ keys: [jwk] }));
    const verifier = new AppleJWTVerifier(provider, new InMemoryJWKSCache(), { expectedAudience: AUDIENCE });
    const token = await signRS256(
      keyPair.privateKey,
      { alg: "RS256", kid: "key-1" },
      validPayload({ iat: now() - 86400 * 400, exp: now() + 300 })
    );
    await expectRejects(verifier.verify(token), "invalid_issued_at");
  });

  it("issued-at in the future is rejected", async () => {
    const jwk = await jwkFor(keyPair, "key-1");
    const provider = new FakeJWKSProvider(() => ({ keys: [jwk] }));
    const verifier = new AppleJWTVerifier(provider, new InMemoryJWKSCache(), { expectedAudience: AUDIENCE });
    const token = await signRS256(keyPair.privateKey, { alg: "RS256", kid: "key-1" }, validPayload({ iat: now() + 10_000 }));
    await expectRejects(verifier.verify(token), "invalid_issued_at");
  });

  it("malformed token (not a 3-part JWT) is rejected", async () => {
    const provider = new FakeJWKSProvider(() => ({ keys: [] }));
    const verifier = new AppleJWTVerifier(provider, new InMemoryJWKSCache(), { expectedAudience: AUDIENCE });
    await expectRejects(verifier.verify("this-is-not-a-jwt"), "malformed_token");
    await expectRejects(verifier.verify("only.two-parts"), "malformed_token");
  });

  it("malformed token (header/payload not valid JSON) is rejected", async () => {
    const provider = new FakeJWKSProvider(() => ({ keys: [] }));
    const verifier = new AppleJWTVerifier(provider, new InMemoryJWKSCache(), { expectedAudience: AUDIENCE });
    const garbage = base64UrlEncodeString("not json at all");
    await expectRejects(verifier.verify(`${garbage}.${garbage}.sig`), "malformed_token");
  });

  it("wrong/disallowed algorithm is rejected before any signature check", async () => {
    const jwk = await jwkFor(keyPair, "key-1");
    const provider = new FakeJWKSProvider(() => ({ keys: [jwk] }));
    const verifier = new AppleJWTVerifier(provider, new InMemoryJWKSCache(), { expectedAudience: AUDIENCE });
    // Signed with the same RSA key, but the header CLAIMS a different
    // algorithm — this must be rejected purely on the header's say-so,
    // never given the benefit of the doubt via an actual verify attempt
    // (the classic "alg confusion" downgrade class).
    const token = await signRS256(keyPair.privateKey, { alg: "none", kid: "key-1" }, validPayload());
    await expectRejects(verifier.verify(token), "unsupported_algorithm");
    expect(provider.calls).toBe(0); // never even looked at the JWKS
  });

  it("forged signature (wrong signing key for the claimed kid) is rejected", async () => {
    const jwk = await jwkFor(keyPair, "key-1"); // JWKS publishes keyPair's public key under "key-1"
    const provider = new FakeJWKSProvider(() => ({ keys: [jwk] }));
    const verifier = new AppleJWTVerifier(provider, new InMemoryJWKSCache(), { expectedAudience: AUDIENCE });
    // ...but the token is signed with a DIFFERENT private key while still
    // claiming kid "key-1" — a forged/substituted signature.
    const token = await signRS256(otherKeyPair.privateKey, { alg: "RS256", kid: "key-1" }, validPayload());
    await expectRejects(verifier.verify(token), "invalid_signature");
  });

  it("unknown kid triggers exactly one JWKS refresh, and a rotated-in key then verifies", async () => {
    const oldJwk = await jwkFor(keyPair, "old-key");
    const newJwk = await jwkFor(otherKeyPair, "new-key");
    let rotated = false;
    const provider = new FakeJWKSProvider(() => (rotated ? { keys: [oldJwk, newJwk] } : { keys: [oldJwk] }));
    const cache = new InMemoryJWKSCache();
    const verifier = new AppleJWTVerifier(provider, cache, { expectedAudience: AUDIENCE });

    // First call: cache is empty, fetches {old-key} (call #1), verifies fine.
    const oldToken = await signRS256(keyPair.privateKey, { alg: "RS256", kid: "old-key" }, validPayload({ sub: "sub-old-device" }));
    const first = await verifier.verify(oldToken);
    expect(first.sub).toBe("sub-old-device");
    expect(provider.calls).toBe(1);

    // Apple rotates: publishes new-key alongside old-key.
    rotated = true;
    const newToken = await signRS256(otherKeyPair.privateKey, { alg: "RS256", kid: "new-key" }, validPayload({ sub: "sub-new-device" }));
    const second = await verifier.verify(newToken);
    expect(second.sub).toBe("sub-new-device");
    // Cache had old-key only and was still within TTL, so "new-key" being
    // absent from the cached set forced exactly one more refetch.
    expect(provider.calls).toBe(2);
  });

  it("unknown kid that is STILL absent after a forced refresh is rejected (not endlessly retried)", async () => {
    const jwk = await jwkFor(keyPair, "key-1");
    const provider = new FakeJWKSProvider(() => ({ keys: [jwk] }));
    const verifier = new AppleJWTVerifier(provider, new InMemoryJWKSCache(), { expectedAudience: AUDIENCE });
    const token = await signRS256(keyPair.privateKey, { alg: "RS256", kid: "totally-bogus-kid" }, validPayload());
    await expectRejects(verifier.verify(token), "unknown_key");
    expect(provider.calls).toBe(1); // one refetch attempt, not a retry storm
  });

  it("nonce mismatch is rejected when a nonce is expected", async () => {
    const jwk = await jwkFor(keyPair, "key-1");
    const provider = new FakeJWKSProvider(() => ({ keys: [jwk] }));
    const verifier = new AppleJWTVerifier(provider, new InMemoryJWKSCache(), { expectedAudience: AUDIENCE });
    const token = await signRS256(keyPair.privateKey, { alg: "RS256", kid: "key-1" }, validPayload({ nonce: "abc" }));
    await expectRejects(verifier.verify(token, "xyz"), "nonce_mismatch");
  });

  it("matching nonce succeeds", async () => {
    const jwk = await jwkFor(keyPair, "key-1");
    const provider = new FakeJWKSProvider(() => ({ keys: [jwk] }));
    const verifier = new AppleJWTVerifier(provider, new InMemoryJWKSCache(), { expectedAudience: AUDIENCE });
    const token = await signRS256(keyPair.privateKey, { alg: "RS256", kid: "key-1" }, validPayload({ nonce: "abc" }));
    const identity = await verifier.verify(token, "abc");
    expect(identity.sub).toBe("apple-sub-000111222");
  });

  it("a fresh, populated cache is reused without refetching", async () => {
    const jwk = await jwkFor(keyPair, "key-1");
    const provider = new FakeJWKSProvider(() => ({ keys: [jwk] }));
    const verifier = new AppleJWTVerifier(provider, new InMemoryJWKSCache(), { expectedAudience: AUDIENCE });
    const token1 = await signRS256(keyPair.privateKey, { alg: "RS256", kid: "key-1" }, validPayload());
    const token2 = await signRS256(keyPair.privateKey, { alg: "RS256", kid: "key-1" }, validPayload());
    await verifier.verify(token1);
    await verifier.verify(token2);
    expect(provider.calls).toBe(1); // second call hit the warm cache
  });
});
