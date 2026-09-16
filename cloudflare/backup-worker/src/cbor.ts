// Minimal, auditable CBOR (RFC 8949) decoder — ONLY the subset Apple App
// Attest actually uses: unsigned/negative integers, definite-length byte
// strings, definite-length text strings, definite-length arrays, and
// definite-length maps. Used for (a) the top-level attestation object
// ({fmt, attStmt: {x5c, receipt}, authData}), (b) the assertion object
// ({signature, authenticatorData}), and (c) the COSE_Key map embedded in
// attestation `authData`.
//
// Deliberately narrow, not a general-purpose CBOR library:
//   - NO indefinite-length items (0x1f additional-info) — Apple's structures
//     never use them; accepting them would mean guessing where a "break"
//     marker belongs, exactly the ambiguity this decoder refuses to resolve.
//   - NO floating point, NO tags (major type 6), NO simple values other than
//     what's explicitly listed — anything else is `unsupported`, never
//     silently coerced or skipped.
//   - Every length is checked against the REMAINING buffer before any
//     allocation/slice — a byte string or array claiming a length longer
//     than what's actually left in the buffer is rejected immediately,
//     never used to over-read or pre-allocate.
//   - A fixed recursion-depth bound prevents a maliciously nested
//     array-of-arrays-of-arrays from exhausting the stack.

export class CBORError extends Error {
  constructor(message: string) {
    super(message);
  }
}

const MAX_DEPTH = 16;
/** Apple's real structures are at most a few KB; this is a generous but
 * finite ceiling against a claimed-length-based memory amplification
 * attack (e.g. a 5-byte input claiming a 4 GB byte string). */
const MAX_ITEM_LENGTH = 1024 * 1024; // 1 MiB
/** Bounds total collection fan-out (array/map entry counts), independent of
 * byte length, against a pathological "many empty items" input. */
const MAX_COLLECTION_ITEMS = 4096;

export type CBORValue = number | Uint8Array | string | CBORValue[] | Map<CBORValue, CBORValue>;

class Cursor {
  constructor(
    public readonly bytes: Uint8Array,
    public offset: number = 0
  ) {}
  remaining(): number {
    return this.bytes.length - this.offset;
  }
  readByte(): number {
    if (this.remaining() < 1) throw new CBORError("unexpected end of input");
    return this.bytes[this.offset++];
  }
  readBytes(n: number): Uint8Array {
    if (n < 0 || n > MAX_ITEM_LENGTH) throw new CBORError("item length out of bounds");
    if (this.remaining() < n) throw new CBORError("declared length exceeds remaining input");
    const slice = this.bytes.subarray(this.offset, this.offset + n);
    this.offset += n;
    return slice;
  }
}

/** Decodes exactly one CBOR data item starting at `bytes[0]`. Throws
 * `CBORError` on anything malformed, ambiguous, unsupported, or
 * out-of-bounds — never returns a partial/best-effort result. Does NOT
 * require the item to consume the whole buffer (Apple's authData embeds a
 * COSE key CBOR item followed by nothing else in practice, but callers that
 * care should check `bytesConsumed`). */
export function decodeCBOR(bytes: Uint8Array): { value: CBORValue; bytesConsumed: number } {
  const cursor = new Cursor(bytes);
  const value = readValue(cursor, 0);
  return { value, bytesConsumed: cursor.offset };
}

function readValue(cursor: Cursor, depth: number): CBORValue {
  if (depth > MAX_DEPTH) throw new CBORError("exceeded maximum nesting depth");
  const initial = cursor.readByte();
  const majorType = initial >> 5;
  const additionalInfo = initial & 0x1f;

  switch (majorType) {
    case 0: // unsigned integer
      return readLength(cursor, additionalInfo, "integer");
    case 1: {
      // negative integer: value = -1 - n
      const n = readLength(cursor, additionalInfo, "integer");
      const result = -1 - n;
      if (!Number.isSafeInteger(result)) throw new CBORError("negative integer out of safe range");
      return result;
    }
    case 2: {
      // byte string, definite length only
      const length = readLength(cursor, additionalInfo, "byte string length");
      return Uint8Array.from(cursor.readBytes(length));
    }
    case 3: {
      // text string, definite length only
      const length = readLength(cursor, additionalInfo, "text string length");
      const raw = cursor.readBytes(length);
      return new TextDecoder("utf-8", { fatal: true, ignoreBOM: false }).decode(raw);
    }
    case 4: {
      // array, definite length only
      const count = readLength(cursor, additionalInfo, "array length");
      if (count > MAX_COLLECTION_ITEMS) throw new CBORError("array exceeds maximum item count");
      const out: CBORValue[] = [];
      for (let i = 0; i < count; i++) out.push(readValue(cursor, depth + 1));
      return out;
    }
    case 5: {
      // map, definite length only
      const count = readLength(cursor, additionalInfo, "map length");
      if (count > MAX_COLLECTION_ITEMS) throw new CBORError("map exceeds maximum item count");
      const out = new Map<CBORValue, CBORValue>();
      for (let i = 0; i < count; i++) {
        const key = readValue(cursor, depth + 1);
        const val = readValue(cursor, depth + 1);
        out.set(normalizeMapKey(key), val);
      }
      return out;
    }
    case 6:
      throw new CBORError("CBOR tags (major type 6) are not supported");
    case 7:
      throw new CBORError("CBOR simple values/floats (major type 7) are not supported");
    default:
      // unreachable — majorType is a 3-bit field, all 8 cases handled above
      throw new CBORError("unreachable major type");
  }
}

/** Reads the "argument" that follows the initial byte for additionalInfo in
 * [0,27], per RFC 8949 §3. Rejects indefinite-length (31) and reserved
 * (28–30) forms outright — never guesses what they might mean. */
function readLength(cursor: Cursor, additionalInfo: number, what: string): number {
  if (additionalInfo <= 23) return additionalInfo;
  let byteCount: number;
  switch (additionalInfo) {
    case 24: byteCount = 1; break;
    case 25: byteCount = 2; break;
    case 26: byteCount = 4; break;
    case 27: byteCount = 8; break;
    case 31:
      throw new CBORError(`indefinite-length ${what} is not supported`);
    default:
      throw new CBORError(`reserved additional-info value in ${what}`);
  }
  const raw = cursor.readBytes(byteCount);
  let value = 0;
  for (const b of raw) {
    value = value * 256 + b;
    if (!Number.isSafeInteger(value)) throw new CBORError(`${what} exceeds safely representable range`);
  }
  return value;
}

/** Map keys in COSE structures are small integers or (at the top level)
 * short ASCII strings — both hash/compare correctly as native `Map` keys
 * without normalization. `Uint8Array`/array/nested-map keys are refused:
 * Apple's structures never use them, and allowing them would require
 * defining byte-for-byte key equality this decoder doesn't need. */
function normalizeMapKey(key: CBORValue): CBORValue {
  if (typeof key === "number" || typeof key === "string") return key;
  throw new CBORError("unsupported CBOR map key type");
}
