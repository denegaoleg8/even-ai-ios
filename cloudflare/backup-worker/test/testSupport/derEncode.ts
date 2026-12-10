// Minimal DER ENCODING helpers — TEST-ONLY. Production code (`src/der.ts`,
// `src/x509.ts`) only ever READS DER; it never needs to write it. This file
// exists purely to build synthetic, self-signed certificate chains (a fake
// root → fake intermediate → fake leaf, mimicking Apple's exact App Attest
// structure) so the real parser/verifier can be exercised end to end with
// deterministic, in-process cryptography and zero network calls.
import { coordinateByteLength, type ECCurve } from "../../src/x509";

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

function encodeLength(n: number): Uint8Array {
  if (n < 128) return Uint8Array.of(n);
  const bytes: number[] = [];
  let v = n;
  while (v > 0) {
    bytes.unshift(v & 0xff);
    v = Math.floor(v / 256);
  }
  return concat(Uint8Array.of(0x80 | bytes.length), Uint8Array.from(bytes));
}

function tlv(tag: number, content: Uint8Array): Uint8Array {
  return concat(Uint8Array.of(tag), encodeLength(content.length), content);
}

export function sequence(...items: Uint8Array[]): Uint8Array {
  return tlv(0x30, concat(...items));
}
export function contextConstructed(tagNumber: number, content: Uint8Array): Uint8Array {
  return tlv(0xa0 | tagNumber, content);
}
export function integerFromBytes(bytesIn: Uint8Array): Uint8Array {
  let b = bytesIn;
  while (b.length > 1 && b[0] === 0x00 && (b[1] & 0x80) === 0) b = b.subarray(1);
  if (b.length === 0) b = Uint8Array.of(0);
  const content = b[0] & 0x80 ? concat(Uint8Array.of(0x00), b) : b;
  return tlv(0x02, content);
}
export function smallInteger(n: number): Uint8Array {
  if (n === 0) return tlv(0x02, Uint8Array.of(0));
  const bytes: number[] = [];
  let v = n;
  while (v > 0) {
    bytes.unshift(v & 0xff);
    v = Math.floor(v / 256);
  }
  return integerFromBytes(Uint8Array.from(bytes));
}
export function oid(dotted: string): Uint8Array {
  const parts = dotted.split(".").map(Number);
  const first = parts[0] * 40 + parts[1];
  const out: number[] = [first];
  for (const part of parts.slice(2)) {
    if (part === 0) {
      out.push(0);
      continue;
    }
    const chunk: number[] = [];
    let v = part;
    while (v > 0) {
      chunk.unshift(v & 0x7f);
      v = Math.floor(v / 128);
    }
    for (let i = 0; i < chunk.length - 1; i++) chunk[i] |= 0x80;
    out.push(...chunk);
  }
  return tlv(0x06, Uint8Array.from(out));
}
export function bitString(content: Uint8Array): Uint8Array {
  return tlv(0x03, concat(Uint8Array.of(0x00), content));
}
export function octetString(content: Uint8Array): Uint8Array {
  return tlv(0x04, content);
}
export function utf8String(s: string): Uint8Array {
  return tlv(0x0c, new TextEncoder().encode(s));
}
export function booleanTLV(v: boolean): Uint8Array {
  return tlv(0x01, Uint8Array.of(v ? 0xff : 0x00));
}
export function utcTime(date: Date): Uint8Array {
  const yy = String(date.getUTCFullYear() % 100).padStart(2, "0");
  const mm = String(date.getUTCMonth() + 1).padStart(2, "0");
  const dd = String(date.getUTCDate()).padStart(2, "0");
  const hh = String(date.getUTCHours()).padStart(2, "0");
  const mi = String(date.getUTCMinutes()).padStart(2, "0");
  const ss = String(date.getUTCSeconds()).padStart(2, "0");
  return tlv(0x17, new TextEncoder().encode(`${yy}${mm}${dd}${hh}${mi}${ss}Z`));
}

const OID = {
  ecPublicKey: "1.2.840.10045.2.1",
  curveP256: "1.2.840.10045.3.1.7",
  curveP384: "1.3.132.0.34",
  ecdsaWithSHA256: "1.2.840.10045.4.3.2",
  ecdsaWithSHA384: "1.2.840.10045.4.3.3",
  commonName: "2.5.4.3",
  appAttestNonce: "1.2.840.113635.100.8.2",
};
export { OID as TestOID };

function curveOID(curve: ECCurve): string {
  return curve === "P-256" ? OID.curveP256 : OID.curveP384;
}
function sigAlgOID(curve: ECCurve): string {
  return curve === "P-256" ? OID.ecdsaWithSHA256 : OID.ecdsaWithSHA384;
}
function hashForCurve(curve: ECCurve): "SHA-256" | "SHA-384" {
  return curve === "P-256" ? "SHA-256" : "SHA-384";
}

function rdnCommonName(cn: string): Uint8Array {
  return sequence(tlv(0x31, sequence(oid(OID.commonName), utf8String(cn))));
}

/** Converts a raw (P1363) `r || s` ECDSA signature into the DER
 * `ECDSA-Sig-Value ::= SEQUENCE { r INTEGER, s INTEGER }` form real
 * certificates store — the inverse of `src/x509.ts`'s `derEcdsaSignatureToRaw`. */
export function rawEcdsaSignatureToDER(raw: Uint8Array, componentLength: number): Uint8Array {
  const r = raw.subarray(0, componentLength);
  const s = raw.subarray(componentLength);
  return sequence(integerFromBytes(r), integerFromBytes(s));
}

export interface FakeCertOptions {
  subjectCN: string;
  issuerCN: string;
  publicKeyRaw: Uint8Array; // uncompressed point, this cert's OWN public key
  publicKeyCurve: ECCurve;
  signWith: CryptoKey; // issuer's PRIVATE key (self-signed if issuer === subject)
  signCurve: ECCurve; // issuer's curve (determines signature algorithm)
  notBefore?: Date;
  notAfter?: Date;
  serial?: number;
  /** Extra DER-encoded Extension SEQUENCE items (already fully formed) —
   * e.g. Apple's nonce extension for a leaf certificate. */
  extraExtensions?: Uint8Array[];
  isCA?: boolean;
}

/** Builds and signs one synthetic, Apple-shaped X.509 certificate. Test-only. */
export async function buildFakeCertificate(opts: FakeCertOptions): Promise<Uint8Array> {
  const notBefore = opts.notBefore ?? new Date(Date.now() - 3600_000);
  const notAfter = opts.notAfter ?? new Date(Date.now() + 3600_000);

  const spki = sequence(sequence(oid(OID.ecPublicKey), oid(curveOID(opts.publicKeyCurve))), bitString(opts.publicKeyRaw));

  const extensions: Uint8Array[] = [];
  if (opts.isCA) {
    extensions.push(
      sequence(oid("2.5.29.19"), booleanTLV(true), octetString(sequence(booleanTLV(true)))) // basicConstraints CA:TRUE
    );
  }
  if (opts.extraExtensions) extensions.push(...opts.extraExtensions);
  const extensionsBlock = extensions.length > 0 ? contextConstructed(3, sequence(...extensions)) : new Uint8Array(0);

  const tbs = sequence(
    contextConstructed(0, smallInteger(2)), // version v3
    smallInteger(opts.serial ?? 1),
    sequence(oid(sigAlgOID(opts.signCurve))),
    rdnCommonName(opts.issuerCN),
    sequence(utcTime(notBefore), utcTime(notAfter)),
    rdnCommonName(opts.subjectCN),
    spki,
    extensionsBlock
  );

  const signature = new Uint8Array(
    await crypto.subtle.sign({ name: "ECDSA", hash: hashForCurve(opts.signCurve) }, opts.signWith, tbs)
  );
  const sigDER = rawEcdsaSignatureToDER(signature, coordinateByteLength(opts.signCurve));

  return sequence(tbs, sequence(oid(sigAlgOID(opts.signCurve))), bitString(sigDER));
}

/** Builds Apple's App Attest nonce extension (OID 1.2.840.113635.100.8.2)
 * wrapping `nonce` — `SEQUENCE { [1] EXPLICIT OCTET STRING nonce }`,
 * itself wrapped in an OCTET STRING as an Extension's value, per
 * `src/x509.ts`'s `parseAppleNonceExtensionValue`. */
export function buildAppleNonceExtension(nonce: Uint8Array): Uint8Array {
  const inner = sequence(contextConstructed(1, octetString(nonce)));
  return sequence(oid(OID.appAttestNonce), octetString(inner));
}

export async function generateECKeyPair(curve: ECCurve): Promise<CryptoKeyPair> {
  return (await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: curve }, true, ["sign", "verify"])) as CryptoKeyPair;
}

export async function rawPublicKey(pair: CryptoKeyPair): Promise<Uint8Array> {
  return new Uint8Array((await crypto.subtle.exportKey("raw", pair.publicKey)) as ArrayBuffer);
}
