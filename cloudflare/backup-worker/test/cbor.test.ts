// Minimal CBOR decoder tests. Fixtures are hand-encoded per RFC 8949 —
// no library, no network, fully deterministic.
import { describe, it, expect } from "vitest";
import { decodeCBOR, CBORError } from "../src/cbor";

function bytes(...values: number[]): Uint8Array {
  return new Uint8Array(values);
}

describe("decodeCBOR — supported forms", () => {
  it("small unsigned integer (single byte)", () => {
    const { value } = decodeCBOR(bytes(0x05)); // 5
    expect(value).toBe(5);
  });

  it("unsigned integer requiring 1/2/4/8 extra bytes", () => {
    expect(decodeCBOR(bytes(0x18, 0xff)).value).toBe(255); // 24 -> 1 byte
    expect(decodeCBOR(bytes(0x19, 0x01, 0x00)).value).toBe(256); // 25 -> 2 bytes
    expect(decodeCBOR(bytes(0x1a, 0x00, 0x01, 0x00, 0x00)).value).toBe(65536); // 26 -> 4 bytes
  });

  it("negative integer", () => {
    // major type 1, value 9 -> -1-9 = -10
    expect(decodeCBOR(bytes(0x29)).value).toBe(-10);
  });

  it("definite-length byte string", () => {
    const { value } = decodeCBOR(bytes(0x43, 0x01, 0x02, 0x03)); // 0x43 = byte string, len 3
    expect(value).toEqual(new Uint8Array([1, 2, 3]));
  });

  it("definite-length text string", () => {
    const { value } = decodeCBOR(bytes(0x63, 0x66, 0x6d, 0x74)); // "fmt"
    expect(value).toBe("fmt");
  });

  it("definite-length array", () => {
    const { value } = decodeCBOR(bytes(0x82, 0x01, 0x02)); // [1, 2]
    expect(value).toEqual([1, 2]);
  });

  it("definite-length map with integer keys (COSE_Key shape)", () => {
    // {1: 2, 3: -7} — kty: EC2, alg: ES256
    const { value } = decodeCBOR(bytes(0xa2, 0x01, 0x02, 0x03, 0x26));
    const map = value as Map<number, number>;
    expect(map.get(1)).toBe(2);
    expect(map.get(3)).toBe(-7);
  });

  it("map with text-string keys (attestation object shape)", () => {
    // {"fmt": "x"} = a1 63 666d74 61 78
    const { value } = decodeCBOR(bytes(0xa1, 0x63, 0x66, 0x6d, 0x74, 0x61, 0x78));
    const map = value as Map<string, string>;
    expect(map.get("fmt")).toBe("x");
  });

  it("nested structures up to the depth bound succeed", () => {
    // [[[[1]]]] — 4 levels deep, well under MAX_DEPTH
    const nested = bytes(0x81, 0x81, 0x81, 0x81, 0x01);
    const { value } = decodeCBOR(nested);
    expect(value).toEqual([[[[1]]]]);
  });

  it("bytesConsumed reports exactly how much of the buffer the item used", () => {
    const buf = bytes(0x05, 0xff, 0xff); // one item (5), then trailing garbage
    const { value, bytesConsumed } = decodeCBOR(buf);
    expect(value).toBe(5);
    expect(bytesConsumed).toBe(1);
  });
});

describe("decodeCBOR — rejects malformed/unsupported/ambiguous input", () => {
  it("empty input", () => {
    expect(() => decodeCBOR(bytes())).toThrow(CBORError);
  });

  it("indefinite-length byte string is rejected, not guessed", () => {
    expect(() => decodeCBOR(bytes(0x5f))).toThrow(CBORError); // major 2, additionalInfo 31
  });

  it("indefinite-length array is rejected", () => {
    expect(() => decodeCBOR(bytes(0x9f))).toThrow(CBORError);
  });

  it("reserved additional-info values (28-30) are rejected", () => {
    expect(() => decodeCBOR(bytes(0x1c))).toThrow(CBORError); // major 0, additionalInfo 28
  });

  it("CBOR tags (major type 6) are rejected outright", () => {
    expect(() => decodeCBOR(bytes(0xc0, 0x00))).toThrow(CBORError);
  });

  it("floats/simple values (major type 7) are rejected outright", () => {
    expect(() => decodeCBOR(bytes(0xfa, 0x00, 0x00, 0x00, 0x00))).toThrow(CBORError);
  });

  it("a byte string claiming a length longer than the remaining buffer is rejected, never over-read", () => {
    expect(() => decodeCBOR(bytes(0x5a, 0x00, 0x10, 0x00, 0x00))).toThrow(CBORError); // claims 1MB+, buffer has 0 bytes left
  });

  it("a byte string claiming a length beyond MAX_ITEM_LENGTH is rejected regardless of actual buffer size", () => {
    // 4-byte length header claiming 0xFFFFFFFF bytes.
    expect(() => decodeCBOR(bytes(0x5a, 0xff, 0xff, 0xff, 0xff))).toThrow(CBORError);
  });

  it("truncated input (header present, no data) is rejected", () => {
    expect(() => decodeCBOR(bytes(0x43, 0x01))).toThrow(CBORError); // claims 3 bytes, only 1 present
  });

  it("nesting beyond the depth bound is rejected — cannot exhaust the stack", () => {
    // 20 nested single-element arrays: 0x81 repeated 20 times, then a 0x00 leaf.
    const depth = 20;
    const buf = new Uint8Array(depth + 1);
    buf.fill(0x81, 0, depth);
    buf[depth] = 0x00;
    expect(() => decodeCBOR(buf)).toThrow(CBORError);
  });

  it("a map/array item count beyond the collection bound is rejected before allocating entries", () => {
    // additionalInfo 26 (4-byte length) claiming a huge but in-range count.
    const buf = bytes(0x9a, 0x00, 0x01, 0x00, 0x00); // array, count = 65536
    expect(() => decodeCBOR(buf)).toThrow(CBORError);
  });

  it("invalid UTF-8 in a text string is rejected, never silently replaced", () => {
    expect(() => decodeCBOR(bytes(0x61, 0xff))).toThrow(); // text string len 1, invalid UTF-8 byte
  });
});
