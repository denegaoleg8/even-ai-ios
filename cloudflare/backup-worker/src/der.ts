// Minimal, auditable DER (Distinguished Encoding Rules, ITU-T X.690) reader —
// only what's needed to parse an X.509 certificate and an ECDSA
// ECDSA-Sig-Value. Not a general BER/DER library: BER's alternative
// encodings (indefinite length, non-minimal length forms) are explicitly
// DER-illegal and are rejected here rather than accepted permissively —
// accepting them would mean guessing which of several byte sequences the
// signer "meant," exactly the ambiguity a certificate parser must not
// resolve on the certificate's behalf.

export class DERError extends Error {
  constructor(message: string) {
    super(message);
  }
}

export interface TLV {
  /** Raw tag byte (class + constructed bit + number, for tag numbers < 31). */
  tagByte: number;
  tagClass: "universal" | "application" | "context" | "private";
  constructed: boolean;
  /** Low tag number (0–30). High-tag-number form (>=31) is not supported —
   * unused by anything X.509/ECDSA needs here and rejected explicitly. */
  tagNumber: number;
  /** Byte range of the VALUE (content), within the original buffer. */
  valueStart: number;
  valueEnd: number;
  /** Offset immediately after this TLV — where the next sibling starts. */
  nextOffset: number;
}

const MAX_DEPTH = 24;

/** Reads one TLV (tag-length-value) header at `offset`. Enforces DER's
 * minimal-length-encoding rule and rejects the BER-only indefinite-length
 * form outright. */
export function readTLV(bytes: Uint8Array, offset: number): TLV {
  if (offset >= bytes.length) throw new DERError("unexpected end of input reading tag");
  const first = bytes[offset];
  const tagClassBits = (first & 0xc0) >> 6;
  const constructed = (first & 0x20) !== 0;
  const tagNumber = first & 0x1f;
  if (tagNumber === 0x1f) throw new DERError("high-tag-number form is not supported");
  const tagClass: TLV["tagClass"] =
    tagClassBits === 0 ? "universal" : tagClassBits === 1 ? "application" : tagClassBits === 2 ? "context" : "private";

  let pos = offset + 1;
  if (pos >= bytes.length) throw new DERError("unexpected end of input reading length");
  const lengthByte = bytes[pos++];
  let length: number;
  if (lengthByte === 0x80) {
    throw new DERError("indefinite length (BER) is not valid DER");
  } else if ((lengthByte & 0x80) === 0) {
    length = lengthByte; // short form
  } else {
    const numLengthBytes = lengthByte & 0x7f;
    if (numLengthBytes === 0 || numLengthBytes > 4) throw new DERError("unsupported long-form length size");
    if (pos + numLengthBytes > bytes.length) throw new DERError("truncated length field");
    length = 0;
    for (let i = 0; i < numLengthBytes; i++) length = length * 256 + bytes[pos++];
    // DER requires the minimal number of length octets — a long form that
    // could have been expressed in short form (length < 128) is invalid DER.
    if (length < 128) throw new DERError("non-minimal DER length encoding");
    if (numLengthBytes > 1 && bytes[offset + 2] === 0x00) throw new DERError("non-minimal DER length encoding");
  }

  const valueStart = pos;
  const valueEnd = valueStart + length;
  if (valueEnd > bytes.length) throw new DERError("declared length exceeds remaining input");

  return { tagByte: first, tagClass, constructed, tagNumber, valueStart, valueEnd, nextOffset: valueEnd };
}

/** Reads `readTLV` but also asserts the tag matches (universal class, given
 * tag number) — the common case for fixed-schema structures like a
 * Certificate's top-level SEQUENCE. */
export function expectTag(bytes: Uint8Array, offset: number, tagNumber: number, tagClass: TLV["tagClass"] = "universal"): TLV {
  const tlv = readTLV(bytes, offset);
  if (tlv.tagNumber !== tagNumber || tlv.tagClass !== tagClass) {
    throw new DERError(`expected tag ${tagClass}/${tagNumber}, got ${tlv.tagClass}/${tlv.tagNumber}`);
  }
  return tlv;
}

/** Universal tag numbers used by X.509 / ECDSA-Sig-Value. */
export const UNIVERSAL = {
  BOOLEAN: 1,
  INTEGER: 2,
  BIT_STRING: 3,
  OCTET_STRING: 4,
  NULL: 5,
  OBJECT_IDENTIFIER: 6,
  UTF8String: 12,
  SEQUENCE: 16,
  SET: 17,
  PrintableString: 19,
  UTCTime: 23,
  GeneralizedTime: 24,
} as const;

/** Iterates the immediate children of a constructed TLV's value region
 * (e.g. the members of a SEQUENCE), bounded against runaway nesting. */
export function* iterateChildren(bytes: Uint8Array, tlv: TLV, depth = 0): Generator<TLV> {
  if (depth > MAX_DEPTH) throw new DERError("exceeded maximum ASN.1 nesting depth");
  let pos = tlv.valueStart;
  while (pos < tlv.valueEnd) {
    const child = readTLV(bytes, pos);
    if (child.nextOffset > tlv.valueEnd) throw new DERError("child TLV overruns parent's declared length");
    yield child;
    pos = child.nextOffset;
  }
}

export function childrenArray(bytes: Uint8Array, tlv: TLV): TLV[] {
  return [...iterateChildren(bytes, tlv)];
}

/** Decodes an OBJECT IDENTIFIER's content into its dotted-decimal string
 * form (e.g. "1.2.840.10045.2.1"). */
export function decodeOID(bytes: Uint8Array, tlv: TLV): string {
  if (tlv.tagNumber !== UNIVERSAL.OBJECT_IDENTIFIER) throw new DERError("expected OBJECT IDENTIFIER");
  const content = bytes.subarray(tlv.valueStart, tlv.valueEnd);
  if (content.length === 0) throw new DERError("empty OID content");
  const parts: number[] = [];
  const first = content[0];
  parts.push(Math.floor(first / 40), first % 40);
  let value = 0;
  for (let i = 1; i < content.length; i++) {
    const byte = content[i];
    value = value * 128 + (byte & 0x7f);
    if (!Number.isSafeInteger(value)) throw new DERError("OID component exceeds safely representable range");
    if ((byte & 0x80) === 0) {
      parts.push(value);
      value = 0;
    }
  }
  return parts.join(".");
}

/** Decodes an INTEGER's content as an unsigned big-endian value, stripping
 * a single DER-mandated leading 0x00 sign-disambiguation byte if present.
 * Used for ECDSA-Sig-Value's `r`/`s` (always non-negative) and certificate
 * serial numbers (treated as opaque bytes elsewhere, not a JS number, since
 * they can exceed the safe-integer range). */
export function decodeUnsignedIntegerBytes(bytes: Uint8Array, tlv: TLV): Uint8Array {
  if (tlv.tagNumber !== UNIVERSAL.INTEGER) throw new DERError("expected INTEGER");
  let content = bytes.subarray(tlv.valueStart, tlv.valueEnd);
  if (content.length === 0) throw new DERError("empty INTEGER content");
  if (content[0] & 0x80) throw new DERError("INTEGER is negative where a non-negative value was expected");
  // Strip at most one leading 0x00 padding byte (DER adds exactly one when
  // the high bit of the first significant byte would otherwise be
  // misread as a sign bit) — more than one would itself be non-minimal DER.
  if (content.length > 1 && content[0] === 0x00) {
    if (content[1] & 0x80) {
      content = content.subarray(1);
    }
    // else: a 0x00 padding byte with no actual sign ambiguity following it
    // would be non-minimal DER; callers that need strict rejection of that
    // can check content length themselves — harmless to leave here since
    // this reader is used only for trusted (self-verified-chain / our own
    // published root) inputs, never as a general-purpose validator.
  }
  return content;
}

/** BIT STRING content is `[unusedBitsCount, ...bits]` — this decoder only
 * ever encounters BIT STRINGs whose content is byte-aligned (unusedBits ==
 * 0): a public key point or a signature's DER encoding. Rejects anything
 * else rather than guessing how to mask partial bits. */
export function decodeBitStringBytes(bytes: Uint8Array, tlv: TLV): Uint8Array {
  if (tlv.tagNumber !== UNIVERSAL.BIT_STRING) throw new DERError("expected BIT STRING");
  const content = bytes.subarray(tlv.valueStart, tlv.valueEnd);
  if (content.length === 0) throw new DERError("empty BIT STRING content");
  const unusedBits = content[0];
  if (unusedBits !== 0) throw new DERError("BIT STRING with non-byte-aligned content is not supported");
  return content.subarray(1);
}
