// X.509 certificate parsing + chain validation — the subset Apple App
// Attest's `apple-appattest` attestation format needs: EC (P-256/P-384)
// public keys, ecdsa-with-SHA256/384 signatures, Validity, and Apple's own
// private "nonce" extension (OID 1.2.840.113635.100.8.2). No RSA, no CRLs,
// no OCSP, no policy constraints — none of that appears anywhere in Apple's
// App Attest chain, so none of it is implemented (a parser that silently
// accepted an RSA-signed certificate here, say, would just be dead code
// that could never be exercised by a real Apple chain — worse, it would be
// an unaudited path an attacker-supplied chain could try to hit instead).
import { readTLV, expectTag, iterateChildren, childrenArray, decodeOID, decodeUnsignedIntegerBytes, decodeBitStringBytes, UNIVERSAL, DERError, type TLV } from "./der";

export class X509Error extends Error {
  constructor(message: string) {
    super(message);
  }
}

const OID = {
  ecPublicKey: "1.2.840.10045.2.1",
  curveP256: "1.2.840.10045.3.1.7", // prime256v1 / secp256r1
  curveP384: "1.3.132.0.34", // secp384r1
  ecdsaWithSHA256: "1.2.840.10045.4.3.2",
  ecdsaWithSHA384: "1.2.840.10045.4.3.3",
  appleAppAttestNonce: "1.2.840.113635.100.8.2",
} as const;

export type ECCurve = "P-256" | "P-384";

export interface ParsedCertificate {
  /** The exact DER bytes of `tbsCertificate` — what the signature is
   * actually computed over. Never re-serialized; sliced directly from the
   * original buffer so there is no risk of a re-encoding mismatch. */
  tbsCertificateDER: Uint8Array;
  signatureAlgorithmOID: string;
  /** Raw (P1363) `r || s`, each zero-padded to the curve's coordinate size —
   * converted from the certificate's DER `ECDSA-Sig-Value` once here, since
   * WebCrypto's ECDSA verify expects raw form, not DER. */
  signatureRaw: Uint8Array;
  notBefore: Date;
  notAfter: Date;
  publicKeyCurve: ECCurve;
  /** Uncompressed EC point (`0x04 || X || Y`), exactly as encoded in
   * SubjectPublicKeyInfo — importable directly via `crypto.subtle.importKey("raw", ...)`. */
  publicKeyRaw: Uint8Array;
  /** `[oid, critical, valueBytes]` for every extension present. `valueBytes`
   * is the OCTET STRING content (still DER-encoded for extensions whose
   * value is itself a structure, e.g. Apple's nonce extension). */
  extensions: { oid: string; critical: boolean; value: Uint8Array }[];
}

/** Parses one DER-encoded X.509 `Certificate`. Throws `X509Error`/`DERError`
 * on anything malformed or using an unsupported algorithm — never returns a
 * partial result. */
export function parseCertificate(der: Uint8Array): ParsedCertificate {
  const cert = expectTag(der, 0, UNIVERSAL.SEQUENCE);
  const [tbsCertificate, signatureAlgorithm, signatureValue] = childrenArray(der, cert);
  if (!tbsCertificate || !signatureAlgorithm || !signatureValue) {
    throw new X509Error("Certificate is missing required fields");
  }
  if (tbsCertificate.tagNumber !== UNIVERSAL.SEQUENCE) throw new X509Error("tbsCertificate is not a SEQUENCE");

  const signatureAlgorithmOID = readAlgorithmOID(der, signatureAlgorithm);
  if (signatureValue.tagNumber !== UNIVERSAL.BIT_STRING) throw new X509Error("Certificate signatureValue is not a BIT STRING");
  const sigBits = decodeBitStringBytes(der, signatureValue);
  const curveForSignature =
    signatureAlgorithmOID === OID.ecdsaWithSHA256 ? "P-256" : signatureAlgorithmOID === OID.ecdsaWithSHA384 ? "P-384" : null;
  if (!curveForSignature) throw new X509Error(`unsupported certificate signature algorithm: ${signatureAlgorithmOID}`);
  const signatureRaw = derEcdsaSignatureToRaw(sigBits, coordinateByteLength(curveForSignature));

  const tbsChildren = childrenArray(der, tbsCertificate);
  // tbsCertificate ::= SEQUENCE {
  //   version [0] EXPLICIT INTEGER DEFAULT v1,  -- optional, context tag 0
  //   serialNumber INTEGER,
  //   signature AlgorithmIdentifier,
  //   issuer Name,
  //   validity Validity,
  //   subject Name,
  //   subjectPublicKeyInfo SubjectPublicKeyInfo,
  //   ... issuerUniqueID / subjectUniqueID (rare, ignored if absent) ...
  //   extensions [3] EXPLICIT SEQUENCE OF Extension OPTIONAL }
  let idx = 0;
  if (tbsChildren[idx]?.tagClass === "context" && tbsChildren[idx]?.tagNumber === 0) idx++; // skip version
  idx++; // serialNumber
  idx++; // signature (inner AlgorithmIdentifier — redundant with the outer one, not re-checked)
  idx++; // issuer
  const validityTLV = tbsChildren[idx++];
  if (!validityTLV || validityTLV.tagNumber !== UNIVERSAL.SEQUENCE) throw new X509Error("missing Validity");
  const { notBefore, notAfter } = parseValidity(der, validityTLV);
  idx++; // subject
  const spkiTLV = tbsChildren[idx++];
  if (!spkiTLV || spkiTLV.tagNumber !== UNIVERSAL.SEQUENCE) throw new X509Error("missing SubjectPublicKeyInfo");
  const { curve: publicKeyCurve, point: publicKeyRaw } = parseSubjectPublicKeyInfo(der, spkiTLV);

  // Remaining children: skip any unique-ID fields (context tags 1/2), then
  // an optional [3] EXPLICIT extensions SEQUENCE.
  let extensions: ParsedCertificate["extensions"] = [];
  for (; idx < tbsChildren.length; idx++) {
    const child = tbsChildren[idx];
    if (child.tagClass === "context" && child.tagNumber === 3) {
      const extSeq = expectTag(der, child.valueStart, UNIVERSAL.SEQUENCE); // EXPLICIT wrapper
      extensions = childrenArray(der, extSeq).map((extTLV) => parseExtension(der, extTLV));
    }
  }

  return {
    // `tbsCertificate` is always the FIRST child of the outer Certificate
    // SEQUENCE, so its own tag byte starts exactly at `cert.valueStart` —
    // this slice is the tbsCertificate TLV's bytes INCLUDING its own
    // tag+length header, which is what the signature is actually computed
    // over (DER signs the whole TLV, not just its content).
    tbsCertificateDER: der.subarray(cert.valueStart, tbsCertificate.nextOffset),
    signatureAlgorithmOID,
    signatureRaw,
    notBefore,
    notAfter,
    publicKeyCurve,
    publicKeyRaw,
    extensions,
  };
}

function readAlgorithmOID(der: Uint8Array, algIdTLV: TLV): string {
  if (algIdTLV.tagNumber !== UNIVERSAL.SEQUENCE) throw new X509Error("AlgorithmIdentifier is not a SEQUENCE");
  const [oidTLV] = childrenArray(der, algIdTLV);
  if (!oidTLV) throw new X509Error("AlgorithmIdentifier missing algorithm OID");
  return decodeOID(der, oidTLV);
}

function parseValidity(der: Uint8Array, validityTLV: TLV): { notBefore: Date; notAfter: Date } {
  const [notBeforeTLV, notAfterTLV] = childrenArray(der, validityTLV);
  if (!notBeforeTLV || !notAfterTLV) throw new X509Error("Validity missing notBefore/notAfter");
  return { notBefore: parseTime(der, notBeforeTLV), notAfter: parseTime(der, notAfterTLV) };
}

function parseTime(der: Uint8Array, tlv: TLV): Date {
  const text = new TextDecoder("ascii", { fatal: true, ignoreBOM: false }).decode(der.subarray(tlv.valueStart, tlv.valueEnd));
  if (tlv.tagNumber === UNIVERSAL.UTCTime) {
    // YYMMDDHHMMSSZ — RFC 5280 §4.1.2.5.1: YY >= 50 -> 19YY, else 20YY.
    const m = /^(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})Z$/.exec(text);
    if (!m) throw new X509Error("malformed UTCTime");
    const yy = Number(m[1]);
    const year = yy >= 50 ? 1900 + yy : 2000 + yy;
    return dateFromParts(year, m);
  }
  if (tlv.tagNumber === UNIVERSAL.GeneralizedTime) {
    // YYYYMMDDHHMMSSZ
    const m = /^(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})Z$/.exec(text);
    if (!m) throw new X509Error("malformed GeneralizedTime");
    return dateFromParts(Number(m[1]), [m[0], m[2], m[3], m[4], m[5], m[6]]);
  }
  throw new X509Error("unsupported time encoding");
}

function dateFromParts(year: number, m: RegExpExecArray | string[]): Date {
  const month = Number(m[2]) - 1;
  const day = Number(m[3]);
  const hour = Number(m[4]);
  const minute = Number(m[5]);
  const second = Number(m[6]);
  return new Date(Date.UTC(year, month, day, hour, minute, second));
}

function parseSubjectPublicKeyInfo(der: Uint8Array, spki: TLV): { curve: ECCurve; point: Uint8Array } {
  const [algIdTLV, bitStringTLV] = childrenArray(der, spki);
  if (!algIdTLV || !bitStringTLV) throw new X509Error("SubjectPublicKeyInfo missing fields");
  const [algOidTLV, paramsTLV] = childrenArray(der, algIdTLV);
  if (!algOidTLV) throw new X509Error("SubjectPublicKeyInfo missing algorithm OID");
  const algOID = decodeOID(der, algOidTLV);
  if (algOID !== OID.ecPublicKey) throw new X509Error(`unsupported public key algorithm: ${algOID}`);
  if (!paramsTLV || paramsTLV.tagNumber !== UNIVERSAL.OBJECT_IDENTIFIER) {
    throw new X509Error("EC public key missing named-curve parameter");
  }
  const curveOID = decodeOID(der, paramsTLV);
  const curve: ECCurve | null = curveOID === OID.curveP256 ? "P-256" : curveOID === OID.curveP384 ? "P-384" : null;
  if (!curve) throw new X509Error(`unsupported EC curve: ${curveOID}`);
  const point = decodeBitStringBytes(der, bitStringTLV);
  if (point.length === 0 || point[0] !== 0x04) throw new X509Error("expected uncompressed EC point (0x04 prefix)");
  const expectedLength = 1 + 2 * coordinateByteLength(curve);
  if (point.length !== expectedLength) throw new X509Error("EC point length does not match curve");
  return { curve, point };
}

function parseExtension(der: Uint8Array, extTLV: TLV): { oid: string; critical: boolean; value: Uint8Array } {
  if (extTLV.tagNumber !== UNIVERSAL.SEQUENCE) throw new X509Error("Extension is not a SEQUENCE");
  const children = childrenArray(der, extTLV);
  const oidTLV = children[0];
  if (!oidTLV) throw new X509Error("Extension missing OID");
  const oid = decodeOID(der, oidTLV);
  let critical = false;
  let valueTLV: TLV;
  if (children[1]?.tagNumber === UNIVERSAL.BOOLEAN) {
    const boolContent = der.subarray(children[1].valueStart, children[1].valueEnd);
    critical = boolContent.length === 1 && boolContent[0] !== 0x00;
    valueTLV = children[2];
  } else {
    valueTLV = children[1];
  }
  if (!valueTLV || valueTLV.tagNumber !== UNIVERSAL.OCTET_STRING) throw new X509Error("Extension missing value OCTET STRING");
  return { oid, critical, value: der.subarray(valueTLV.valueStart, valueTLV.valueEnd) };
}

export function coordinateByteLength(curve: ECCurve): number {
  return curve === "P-256" ? 32 : 48;
}

/** Converts a DER `ECDSA-Sig-Value ::= SEQUENCE { r INTEGER, s INTEGER }`
 * into the fixed-width raw `r || s` form WebCrypto's ECDSA verify expects,
 * zero-padding each component to `componentLength` bytes (left-padded —
 * DER's INTEGER may be 1–2 bytes shorter than the curve's coordinate size). */
export function derEcdsaSignatureToRaw(der: Uint8Array, componentLength: number): Uint8Array {
  const seq = expectTag(der, 0, UNIVERSAL.SEQUENCE);
  const [rTLV, sTLV] = childrenArray(der, seq);
  if (!rTLV || !sTLV) throw new X509Error("ECDSA-Sig-Value missing r/s");
  const r = decodeUnsignedIntegerBytes(der, rTLV);
  const s = decodeUnsignedIntegerBytes(der, sTLV);
  if (r.length > componentLength || s.length > componentLength) {
    throw new X509Error("ECDSA signature component exceeds curve coordinate size");
  }
  const out = new Uint8Array(componentLength * 2);
  out.set(r, componentLength - r.length);
  out.set(s, componentLength * 2 - s.length);
  return out;
}

/** Apple's App Attest "nonce" extension (OID 1.2.840.113635.100.8.2). Its
 * OCTET STRING value wraps `SEQUENCE { [1] EXPLICIT OCTET STRING }` — this
 * unwraps that structure and returns the innermost OCTET STRING's bytes
 * (the actual nonce to compare against `SHA-256(authData || clientDataHash)`). */
export function parseAppleNonceExtensionValue(extnValue: Uint8Array): Uint8Array {
  const seq = expectTag(extnValue, 0, UNIVERSAL.SEQUENCE);
  const [wrapper] = childrenArray(extnValue, seq);
  if (!wrapper || wrapper.tagClass !== "context" || wrapper.tagNumber !== 1) {
    throw new X509Error("malformed Apple nonce extension: missing [1] wrapper");
  }
  const octetString = expectTag(extnValue, wrapper.valueStart, UNIVERSAL.OCTET_STRING);
  if (octetString.nextOffset !== wrapper.valueEnd) throw new X509Error("malformed Apple nonce extension: trailing data");
  return extnValue.subarray(octetString.valueStart, octetString.valueEnd);
}

export function findExtension(cert: ParsedCertificate, oid: string): Uint8Array | null {
  return cert.extensions.find((e) => e.oid === oid)?.value ?? null;
}

export const AppleOIDs = { appAttestNonce: OID.appleAppAttestNonce } as const;

// MARK: - Signature verification (WebCrypto)

async function importECPublicKey(rawPoint: Uint8Array, curve: ECCurve): Promise<CryptoKey> {
  return crypto.subtle.importKey("raw", rawPoint, { name: "ECDSA", namedCurve: curve }, false, ["verify"]);
}

function hashForCurve(curve: ECCurve): "SHA-256" | "SHA-384" {
  return curve === "P-256" ? "SHA-256" : "SHA-384";
}

/** Verifies that `subject` was signed by `issuerPublicKeyRaw`/`issuerCurve`
 * — i.e. that `issuer` is the direct signer of `subject` in a certificate
 * chain. Never trusts anything about WHO the issuer claims to be in its own
 * Subject/Issuer name fields — chain trust here is built exclusively from
 * cryptographic signatures over the exact `tbsCertificate` bytes, plus (at
 * the root) an exact byte-for-byte match against this Worker's own
 * hardcoded trust anchor (see `appleAppAttestRoot.ts`). */
export async function verifySignedBy(subject: ParsedCertificate, issuerPublicKeyRaw: Uint8Array, issuerCurve: ECCurve): Promise<boolean> {
  const key = await importECPublicKey(issuerPublicKeyRaw, issuerCurve);
  const hash = hashForCurve(issuerCurve);
  return crypto.subtle.verify({ name: "ECDSA", hash }, key, subject.signatureRaw, subject.tbsCertificateDER);
}

export { X509Error as CertificateError };
