// Apple App Attest attestation/assertion verification — the actual
// cryptographic protocol, independent of the `AppAttestVerifying`
// interface shape (see `appAttest.ts`, which wires this into
// `ProductionAppAttestVerifier`). Implements Apple's own documented
// verification steps ("Validating apps that connect to your server"):
// CBOR-decode the attestation object, validate the x5c certificate chain
// up to Apple's App Attest root, verify the nonce extension binds it to
// THIS server challenge, verify the credential id / rpIdHash / aaguid /
// counter, and (for assertions) verify the signature plus enforce strict
// counter monotonicity.
import { decodeCBOR, CBORError } from "./cbor";
import { parseCertificate, verifySignedBy, parseAppleNonceExtensionValue, findExtension, AppleOIDs, type ECCurve } from "./x509";
import type { AppAttestCounterStore } from "./appAttestCounterStore";

export class AppAttestVerificationDetailError extends Error {
  constructor(
    public code: string,
    message: string
  ) {
    super(message);
  }
}

function fail(code: string, message: string): never {
  throw new AppAttestVerificationDetailError(code, message);
}

// MARK: - authData (WebAuthn authenticator data, as App Attest uses it)

interface AttestationAuthData {
  rpIdHash: Uint8Array;
  flags: number;
  counter: number;
  aaguid: Uint8Array;
  credentialId: Uint8Array;
  credentialPublicKeyRaw: Uint8Array; // uncompressed EC point, decoded from the embedded COSE_Key
}
interface AssertionAuthData {
  rpIdHash: Uint8Array;
  flags: number;
  counter: number;
}

function readUint32BE(bytes: Uint8Array, offset: number): number {
  return (bytes[offset] << 24) | (bytes[offset + 1] << 16) | (bytes[offset + 2] << 8) | bytes[offset + 3];
}

/** Assertion authData is ALWAYS exactly 37 bytes (rpIdHash + flags +
 * counter, nothing else) — a different length is rejected outright rather
 * than tolerated, since accepting extra trailing bytes here would blur the
 * assertion/attestation authData shapes into each other. */
function parseAssertionAuthData(bytes: Uint8Array): AssertionAuthData {
  if (bytes.length !== 37) fail("malformed_assertion_authdata", `assertion authData must be exactly 37 bytes, got ${bytes.length}`);
  return {
    rpIdHash: bytes.subarray(0, 32),
    flags: bytes[32],
    counter: readUint32BE(bytes, 33) >>> 0,
  };
}

function parseAttestationAuthData(bytes: Uint8Array): AttestationAuthData {
  if (bytes.length < 37 + 16 + 2) fail("malformed_attestation_authdata", "attestation authData is too short");
  const rpIdHash = bytes.subarray(0, 32);
  const flags = bytes[32];
  const counter = readUint32BE(bytes, 33) >>> 0;
  const aaguid = bytes.subarray(37, 53);
  const credentialIdLength = (bytes[53] << 8) | bytes[54];
  const credentialIdStart = 55;
  const credentialIdEnd = credentialIdStart + credentialIdLength;
  if (credentialIdEnd > bytes.length) fail("malformed_attestation_authdata", "credentialId length exceeds authData");
  const credentialId = bytes.subarray(credentialIdStart, credentialIdEnd);

  let cosePublicKey;
  try {
    const decoded = decodeCBOR(bytes.subarray(credentialIdEnd));
    if (decoded.bytesConsumed !== bytes.length - credentialIdEnd) {
      fail("malformed_attestation_authdata", "trailing bytes after COSE public key");
    }
    cosePublicKey = decoded.value;
  } catch (e) {
    if (e instanceof CBORError) fail("malformed_attestation_authdata", `COSE public key: ${e.message}`);
    throw e;
  }
  const credentialPublicKeyRaw = decodeCOSEP256PublicKey(cosePublicKey);

  return { rpIdHash, flags, counter, aaguid, credentialId, credentialPublicKeyRaw };
}

/** Decodes a COSE_Key CBOR map for an EC2/P-256 key (kty=2, crv=1, alg=-7 —
 * the only key type/algorithm App Attest ever uses) into an uncompressed
 * raw point (`0x04 || x || y`). Rejects anything else outright — this
 * decoder never "coerces" an unexpected key type into something usable. */
function decodeCOSEP256PublicKey(value: unknown): Uint8Array {
  if (!(value instanceof Map)) fail("unsupported_key_type", "COSE public key is not a CBOR map");
  const kty = value.get(1);
  const crv = value.get(-1);
  const alg = value.get(3);
  const x = value.get(-2);
  const y = value.get(-3);
  if (kty !== 2) fail("unsupported_key_type", `unsupported COSE kty: ${String(kty)}`); // 2 = EC2
  if (crv !== 1) fail("unsupported_key_type", `unsupported COSE curve: ${String(crv)}`); // 1 = P-256
  if (alg !== -7) fail("unsupported_key_type", `unsupported COSE algorithm: ${String(alg)}`); // -7 = ES256
  if (!(x instanceof Uint8Array) || x.length !== 32) fail("unsupported_key_type", "COSE key x-coordinate is not 32 bytes");
  if (!(y instanceof Uint8Array) || y.length !== 32) fail("unsupported_key_type", "COSE key y-coordinate is not 32 bytes");
  const point = new Uint8Array(65);
  point[0] = 0x04;
  point.set(x, 1);
  point.set(y, 33);
  return point;
}

// MARK: - AAGUID (App Attest environment identifier)

const AAGUID_DEVELOPMENT = new TextEncoder().encode("appattestdevelop"); // 16 bytes
const AAGUID_PRODUCTION = (() => {
  const out = new Uint8Array(16);
  out.set(new TextEncoder().encode("appattest"), 0); // 9 bytes + 7 zero bytes
  return out;
})();

function isKnownAAGUID(aaguid: Uint8Array): boolean {
  return constantTimeEqual(aaguid, AAGUID_DEVELOPMENT) || constantTimeEqual(aaguid, AAGUID_PRODUCTION);
}

function constantTimeEqual(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a[i] ^ b[i];
  return diff === 0;
}

// MARK: - shared helpers

async function sha256(data: Uint8Array): Promise<Uint8Array> {
  return new Uint8Array(await crypto.subtle.digest("SHA-256", data));
}

function base64ToBytes(b64: string): Uint8Array {
  const binary = atob(b64);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
  return bytes;
}

/** Parses the top-level `{fmt, attStmt: {x5c, receipt}, authData}` CBOR
 * structure common to both callers below. */
function decodeTopLevelAttestationObject(attestationObject: Uint8Array): { authDataBytes: Uint8Array; x5c: Uint8Array[] } {
  let decoded;
  try {
    decoded = decodeCBOR(attestationObject);
  } catch (e) {
    if (e instanceof CBORError) fail("malformed_cbor", e.message);
    throw e;
  }
  if (decoded.bytesConsumed !== attestationObject.length) fail("malformed_cbor", "trailing bytes after attestation object");
  const top = decoded.value;
  if (!(top instanceof Map)) fail("malformed_attestation_object", "top-level attestation object is not a CBOR map");
  const fmt = top.get("fmt");
  if (fmt !== "apple-appattest") fail("unsupported_format", `unsupported attestation format: ${String(fmt)}`);
  const attStmt = top.get("attStmt");
  if (!(attStmt instanceof Map)) fail("malformed_attestation_object", "attStmt is not a CBOR map");
  const x5cValue = attStmt.get("x5c");
  if (!Array.isArray(x5cValue) || x5cValue.length < 2) fail("malformed_certificate_chain", "x5c must contain at least [leaf, intermediate]");
  const x5c = x5cValue.map((c, i) => {
    if (!(c instanceof Uint8Array)) fail("malformed_certificate_chain", `x5c[${i}] is not a byte string`);
    return c;
  });
  const authDataBytes = top.get("authData");
  if (!(authDataBytes instanceof Uint8Array)) fail("malformed_attestation_object", "authData is not a byte string");
  return { authDataBytes, x5c };
}

export interface VerifyAttestationParams {
  attestationObject: Uint8Array;
  clientDataHash: Uint8Array;
  /** Base64 key identifier the client claims for this key (Apple's
   * `DCAppAttestService.generateKey` callback value) — cross-checked
   * against BOTH the authData's own `credentialId` AND
   * `SHA-256(leaf certificate's public key)`; a mismatch on either is
   * rejected, never silently accepted for whichever check happens to pass. */
  keyIDBase64: string;
  /** `"<TeamID>.<BundleID>"` — injected configuration, never hardcoded
   * here. Required; callers must fail closed themselves before reaching
   * this function if it is unset (see `appAttest.ts`). */
  appleAppID: string;
  /** DER bytes of this Worker's pinned Apple App Attest root — always the
   * real constant in `appleAppAttestRoot.ts` in production; overridable
   * ONLY at the code level (never from a request) so tests can substitute
   * a synthetic root. */
  trustAnchorDER: Uint8Array;
  /** Defaults to the current time; overridable for deterministic
   * expired/not-yet-valid certificate tests. */
  now?: Date;
}

/** Verifies a full Apple App Attest attestation per Apple's documented
 * algorithm. Returns the credential's raw P-256 public key point on
 * success. Throws `AppAttestVerificationDetailError` (with a specific
 * `.code`) on every failure mode — never a partial/best-effort result. */
export async function verifyAppAttestAttestation(params: VerifyAttestationParams): Promise<Uint8Array> {
  const now = params.now ?? new Date();
  const { authDataBytes, x5c } = decodeTopLevelAttestationObject(params.attestationObject);
  const authData = parseAttestationAuthData(authDataBytes);

  // 1. Certificate chain: leaf <- intermediate <- OUR OWN pinned root.
  //    The root is NEVER read from the presented chain — x5c contains only
  //    [leaf, intermediate]; trust terminates at this Worker's own hardcoded
  //    constant, never anything the client could influence.
  let leaf, intermediate, root;
  try {
    leaf = parseCertificate(x5c[0]);
    intermediate = parseCertificate(x5c[1]);
    root = parseCertificate(params.trustAnchorDER);
  } catch (e) {
    fail("malformed_certificate_chain", `certificate parse failure: ${e instanceof Error ? e.message : String(e)}`);
  }
  if (now < leaf.notBefore || now > leaf.notAfter) fail("certificate_expired", "leaf certificate is outside its validity period");
  if (now < intermediate.notBefore || now > intermediate.notAfter) {
    fail("certificate_expired", "intermediate certificate is outside its validity period");
  }
  const leafOK = await verifySignedBy(leaf, intermediate.publicKeyRaw, intermediate.publicKeyCurve);
  if (!leafOK) fail("invalid_certificate_chain", "leaf certificate is not signed by the intermediate");
  const intermediateOK = await verifySignedBy(intermediate, root.publicKeyRaw, root.publicKeyCurve);
  if (!intermediateOK) fail("untrusted_root", "intermediate certificate is not signed by this Worker's pinned Apple root");

  // 2. Nonce: SHA-256(authData || clientDataHash) must equal the value
  //    embedded in the leaf certificate's Apple nonce extension — this is
  //    what binds the WHOLE attestation to the server-issued challenge
  //    (via clientDataHash = SHA-256(challenge)); a client cannot select
  //    this value, since it depends on Apple's own signature over authData
  //    baked into the certificate at attestation time.
  const nonceExtensionValue = findExtension(leaf, AppleOIDs.appAttestNonce);
  if (!nonceExtensionValue) fail("missing_nonce_extension", "leaf certificate has no Apple App Attest nonce extension");
  let expectedNonceFromCert: Uint8Array;
  try {
    expectedNonceFromCert = parseAppleNonceExtensionValue(nonceExtensionValue);
  } catch (e) {
    fail("missing_nonce_extension", `malformed nonce extension: ${e instanceof Error ? e.message : String(e)}`);
  }
  const computedNonce = await sha256(concatBytes(authDataBytes, params.clientDataHash));
  if (!constantTimeEqual(computedNonce, expectedNonceFromCert)) fail("nonce_mismatch", "computed nonce does not match the certificate's nonce extension");

  // 3. credentialId must equal SHA-256(leaf certificate's public key) —
  //    binds authData's declared credential to the actual attested key —
  //    AND must equal the caller-claimed keyID, so a caller cannot claim a
  //    different keyID than the one this attestation actually proves.
  const leafKeyHash = await sha256(leaf.publicKeyRaw);
  if (!constantTimeEqual(authData.credentialId, leafKeyHash)) {
    fail("key_id_mismatch", "authData credentialId does not match SHA-256(leaf public key)");
  }
  let claimedKeyIDBytes: Uint8Array;
  try {
    claimedKeyIDBytes = base64ToBytes(params.keyIDBase64);
  } catch {
    fail("key_id_mismatch", "keyID is not valid base64");
  }
  if (!constantTimeEqual(claimedKeyIDBytes, leafKeyHash)) {
    fail("key_id_mismatch", "claimed keyID does not match this attestation's credential");
  }

  // 4. App identity: rpIdHash must equal SHA-256("<TeamID>.<BundleID>").
  const expectedRpIdHash = await sha256(new TextEncoder().encode(params.appleAppID));
  if (!constantTimeEqual(authData.rpIdHash, expectedRpIdHash)) fail("rpid_mismatch", "authData rpIdHash does not match the configured App ID");

  // 5. Counter must be exactly 0 at attestation time (Apple's own invariant).
  if (authData.counter !== 0) fail("invalid_counter", "attestation authData counter must be 0");

  // 6. aaguid must be one of Apple's two known App Attest environment values.
  if (!isKnownAAGUID(authData.aaguid)) fail("invalid_aaguid", "authData aaguid is not a recognised App Attest environment value");

  return authData.credentialPublicKeyRaw;
}

export interface VerifyAssertionParams {
  assertion: Uint8Array;
  clientDataHash: Uint8Array;
  /** The public key established by this key's ORIGINAL `verifyAppAttestAttestation`
   * call — never anything the caller of THIS function re-derives on its own. */
  publicKeyRaw: Uint8Array;
  appleAppID: string;
  /** Same opaque identifier used to scope this key's counter state — never
   * trusted as a claim about identity, only as a storage-partitioning key. */
  keyID: string;
  counterStore: AppAttestCounterStore;
}

/** Verifies a per-request Apple App Attest assertion: signature, app
 * identity, and strict counter monotonicity (replay protection). Throws
 * on any failure; returns nothing on success (the caller already knows
 * which key/owner this was for). */
export async function verifyAppAttestAssertion(params: VerifyAssertionParams): Promise<void> {
  let decoded;
  try {
    decoded = decodeCBOR(params.assertion);
  } catch (e) {
    if (e instanceof CBORError) fail("malformed_cbor", e.message);
    throw e;
  }
  if (decoded.bytesConsumed !== params.assertion.length) fail("malformed_assertion", "trailing bytes after assertion object");
  const top = decoded.value;
  if (!(top instanceof Map)) fail("malformed_assertion", "assertion is not a CBOR map");
  const signature = top.get("signature");
  const authDataBytes = top.get("authenticatorData");
  if (!(signature instanceof Uint8Array)) fail("malformed_assertion", "assertion missing signature");
  if (!(authDataBytes instanceof Uint8Array)) fail("malformed_assertion", "assertion missing authenticatorData");

  const authData = parseAssertionAuthData(authDataBytes);

  const expectedRpIdHash = await sha256(new TextEncoder().encode(params.appleAppID));
  if (!constantTimeEqual(authData.rpIdHash, expectedRpIdHash)) fail("rpid_mismatch", "assertion rpIdHash does not match the configured App ID");

  const nonce = await sha256(concatBytes(authDataBytes, params.clientDataHash));
  const key = await crypto.subtle.importKey("raw", params.publicKeyRaw, { name: "ECDSA", namedCurve: "P-256" satisfies ECCurve }, false, [
    "verify",
  ]);
  const sigOK = await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, key, signature, nonce);
  if (!sigOK) fail("invalid_signature", "assertion signature did not verify");

  const accepted = await params.counterStore.recordIfAcceptable(params.keyID, authData.counter);
  if (!accepted) fail("counter_replay", "assertion counter is not strictly greater than the last accepted value for this key");
}

/** Called once, after a successful `verifyAppAttestAttestation`, to
 * establish counter `0` as the baseline for this key — WITHOUT this, the
 * first-ever assertion would find no prior counter recorded and could
 * present any starting value, including a suspicious one, without being
 * checked against the attestation's own fixed `counter == 0` baseline. */
/**
 * Called once, after a successful `verifyAppAttestAttestation`. This is a
 * hard gate, not fire-and-forget: if the replay store cannot even accept
 * counter `0` as a baseline (whether because it threw, or — the
 * `UnavailableAppAttestCounterStore` / missing-Durable-Object-binding case
 * — because it returned `false`), the WHOLE attestation is treated as
 * failed. Returning a "verified" credential public key from an attestation
 * whose replay protection could never actually be established would be a
 * partial, misleading success: the credential would look attested, but no
 * assertion for it could ever legitimately succeed afterward either — far
 * better to fail the attestation itself up front than to leave the caller
 * holding a key that already can't do anything useful.
 */
export async function establishCounterBaseline(counterStore: AppAttestCounterStore, keyID: string): Promise<void> {
  const accepted = await counterStore.recordIfAcceptable(keyID, 0);
  if (!accepted) fail("counter_storage_unavailable", "could not establish a replay-protection baseline for this key");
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
