// Assembles a full, synthetic, Apple-App-Attest-shaped certificate chain +
// attestation/assertion object — TEST-ONLY. Every key is generated
// in-process via WebCrypto; nothing here ever touches a real Apple server
// or device. This is what lets `test/appAttestProduction.test.ts` exercise
// the REAL `verifyAppAttestAttestation`/`verifyAppAttestAssertion` pipeline
// end to end, including the negative paths a genuine Apple device could
// never be coaxed into producing (wrong root, tampered nonce, forged
// signature, etc.).
import { buildFakeCertificate, buildAppleNonceExtension, generateECKeyPair, rawPublicKey } from "./derEncode";
import { encodeCOSEP256PublicKey, buildAttestationAuthData, buildAssertionAuthData, encodeAttestationObject, encodeAssertionObject } from "./cborEncode";
import type { ECCurve } from "../../src/x509";

export const AAGUID_PRODUCTION = (() => {
  const out = new Uint8Array(16);
  out.set(new TextEncoder().encode("appattest"), 0);
  return out;
})();
export const AAGUID_DEVELOPMENT = new TextEncoder().encode("appattestdevelop");

async function sha256(data: Uint8Array): Promise<Uint8Array> {
  return new Uint8Array(await crypto.subtle.digest("SHA-256", data));
}
function toBase64(bytes: Uint8Array): string {
  let binary = "";
  for (const b of bytes) binary += String.fromCharCode(b);
  return btoa(binary);
}

export interface SyntheticChain {
  rootDER: Uint8Array;
  rootKeyPair: CryptoKeyPair;
  rootCurve: ECCurve;
  intermediateDER: Uint8Array;
  intermediateKeyPair: CryptoKeyPair;
  intermediateCurve: ECCurve;
}

/** Builds a fresh fake root + intermediate — mimicking Apple's real shape
 * (P-384 CAs) but entirely independent keys, so `trustAnchorDER` in tests
 * is never Apple's actual root (see `appAttestProduction.test.ts`'s "wrong
 * root" tests for what happens when a chain is presented against the REAL
 * Apple root instead of this synthetic one — that's a different,
 * complementary negative-path test). */
export async function buildSyntheticChain(): Promise<SyntheticChain> {
  const rootKeyPair = await generateECKeyPair("P-384");
  const rootPub = await rawPublicKey(rootKeyPair);
  const rootDER = await buildFakeCertificate({
    subjectCN: "Fake App Attest Root",
    issuerCN: "Fake App Attest Root",
    publicKeyRaw: rootPub,
    publicKeyCurve: "P-384",
    signWith: rootKeyPair.privateKey,
    signCurve: "P-384",
    isCA: true,
  });

  const intermediateKeyPair = await generateECKeyPair("P-384");
  const intermediatePub = await rawPublicKey(intermediateKeyPair);
  const intermediateDER = await buildFakeCertificate({
    subjectCN: "Fake App Attest Intermediate",
    issuerCN: "Fake App Attest Root",
    publicKeyRaw: intermediatePub,
    publicKeyCurve: "P-384",
    signWith: rootKeyPair.privateKey,
    signCurve: "P-384",
    isCA: true,
  });

  return { rootDER, rootKeyPair, rootCurve: "P-384", intermediateDER, intermediateKeyPair, intermediateCurve: "P-384" };
}

export interface BuildAttestationOptions {
  chain: SyntheticChain;
  challenge: Uint8Array;
  appleAppID: string;
  aaguid?: Uint8Array;
  counter?: number;
  leafKeyPair?: CryptoKeyPair;
  /** Sign the leaf with a DIFFERENT key than the chain's intermediate —
   * simulates a broken/invalid chain link. */
  signLeafWith?: { privateKey: CryptoKey; curve: ECCurve };
  /** Overrides the nonce baked into the leaf certificate's extension,
   * independent of what the computed nonce actually is — simulates a
   * mismatch. */
  nonceOverride?: Uint8Array;
  omitNonceExtension?: boolean;
  credentialIdOverride?: Uint8Array;
  keyIDOverride?: string;
  leafNotBefore?: Date;
  leafNotAfter?: Date;
}

export interface BuiltAttestation {
  attestationObject: Uint8Array;
  clientDataHash: Uint8Array;
  keyIDBase64: string;
  leafKeyPair: CryptoKeyPair;
  credentialId: Uint8Array;
}

export async function buildAttestation(opts: BuildAttestationOptions): Promise<BuiltAttestation> {
  const leafKeyPair = opts.leafKeyPair ?? (await generateECKeyPair("P-256"));
  const leafPub = await rawPublicKey(leafKeyPair);
  const credentialId = opts.credentialIdOverride ?? (await sha256(leafPub));
  const clientDataHash = await sha256(opts.challenge);
  const rpIdHash = await sha256(new TextEncoder().encode(opts.appleAppID));
  const cosePublicKey = encodeCOSEP256PublicKey(leafPub.subarray(1, 33), leafPub.subarray(33, 65));

  const authData = buildAttestationAuthData({
    rpIdHash,
    counter: opts.counter ?? 0,
    aaguid: opts.aaguid ?? AAGUID_PRODUCTION,
    credentialId,
    cosePublicKey,
  });

  const computedNonce = await sha256(concat(authData, clientDataHash));
  const nonce = opts.nonceOverride ?? computedNonce;

  const extraExtensions = opts.omitNonceExtension ? [] : [buildAppleNonceExtension(nonce)];
  const signer = opts.signLeafWith ?? { privateKey: opts.chain.intermediateKeyPair.privateKey, curve: opts.chain.intermediateCurve };

  const leafDER = await buildFakeCertificate({
    subjectCN: "Fake App Attest Leaf",
    issuerCN: "Fake App Attest Intermediate",
    publicKeyRaw: leafPub,
    publicKeyCurve: "P-256",
    signWith: signer.privateKey,
    signCurve: signer.curve,
    notBefore: opts.leafNotBefore,
    notAfter: opts.leafNotAfter,
    extraExtensions,
  });

  const attestationObject = encodeAttestationObject({
    x5c: [leafDER, opts.chain.intermediateDER],
    receipt: new TextEncoder().encode("fake-receipt-not-validated-by-this-implementation"),
    authData,
  });

  return {
    attestationObject,
    clientDataHash,
    keyIDBase64: opts.keyIDOverride ?? toBase64(credentialId),
    leafKeyPair,
    credentialId,
  };
}

export interface BuildAssertionOptions {
  signWith: CryptoKey; // P-256 private key
  appleAppID: string;
  challenge: Uint8Array;
  counter: number;
  rpIdHashOverride?: Uint8Array;
}

export async function buildAssertion(opts: BuildAssertionOptions): Promise<{ assertion: Uint8Array; clientDataHash: Uint8Array }> {
  const clientDataHash = await sha256(opts.challenge);
  const rpIdHash = opts.rpIdHashOverride ?? (await sha256(new TextEncoder().encode(opts.appleAppID)));
  const authenticatorData = buildAssertionAuthData({ rpIdHash, counter: opts.counter });
  const nonce = await sha256(concat(authenticatorData, clientDataHash));
  const signature = new Uint8Array(await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, opts.signWith, nonce));
  const assertion = encodeAssertionObject({ signature, authenticatorData });
  return { assertion, clientDataHash };
}

function concat(...parts: Uint8Array[]): Uint8Array {
  const total = parts.reduce((n, p) => n + p.length, 0);
  const out = new Uint8Array(total);
  let offset = 0;
  for (const p of parts) {
    out.set(p, offset);
    offset += p.length;
  }
  return out;
}
