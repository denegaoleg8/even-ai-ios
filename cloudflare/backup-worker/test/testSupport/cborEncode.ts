// Minimal CBOR ENCODING helpers — TEST-ONLY, mirroring `derEncode.ts`'s
// role. Production code (`src/cbor.ts`) only ever DECODES CBOR; this file
// exists purely to build synthetic Apple App Attest attestation/assertion
// objects and COSE_Key structures for deterministic, in-process tests.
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

function encodeHeader(majorType: number, length: number): Uint8Array {
  if (length < 24) return Uint8Array.of((majorType << 5) | length);
  if (length < 256) return Uint8Array.of((majorType << 5) | 24, length);
  if (length < 65536) return Uint8Array.of((majorType << 5) | 25, length >> 8, length & 0xff);
  return Uint8Array.of((majorType << 5) | 26, (length >>> 24) & 0xff, (length >>> 16) & 0xff, (length >>> 8) & 0xff, length & 0xff);
}

export function cborUnsignedInt(n: number): Uint8Array {
  return encodeHeader(0, n);
}
export function cborNegativeInt(n: number): Uint8Array {
  // CBOR major type 1 encodes -1-n as n.
  return encodeHeader(1, -1 - n);
}
export function cborInt(n: number): Uint8Array {
  return n >= 0 ? cborUnsignedInt(n) : cborNegativeInt(n);
}
export function cborBytes(bytes: Uint8Array): Uint8Array {
  return concat(encodeHeader(2, bytes.length), bytes);
}
export function cborText(s: string): Uint8Array {
  const encoded = new TextEncoder().encode(s);
  return concat(encodeHeader(3, encoded.length), encoded);
}
export function cborArray(items: Uint8Array[]): Uint8Array {
  return concat(encodeHeader(4, items.length), ...items);
}
/** `entries` are pre-encoded `[key, value]` CBOR byte pairs — caller
 * decides key type (int or text) by using `cborInt`/`cborText` on the key. */
export function cborMap(entries: [Uint8Array, Uint8Array][]): Uint8Array {
  return concat(encodeHeader(5, entries.length), ...entries.flat());
}

/** Encodes a COSE_Key for a P-256 EC2 credential public key — the exact
 * shape `decodeCOSEP256PublicKey` (src/appAttestVerification.ts) expects:
 * {1: 2 (EC2), 3: -7 (ES256), -1: 1 (P-256), -2: x, -3: y}. */
export function encodeCOSEP256PublicKey(x: Uint8Array, y: Uint8Array): Uint8Array {
  return cborMap([
    [cborInt(1), cborInt(2)],
    [cborInt(3), cborInt(-7)],
    [cborInt(-1), cborInt(1)],
    [cborInt(-2), cborBytes(x)],
    [cborInt(-3), cborBytes(y)],
  ]);
}

/** Builds the raw (non-CBOR) WebAuthn `authenticatorData` layout for an
 * ATTESTATION: rpIdHash(32) + flags(1) + counter(4 BE) + aaguid(16) +
 * credentialIdLength(2 BE) + credentialId + COSE public key. */
export function buildAttestationAuthData(params: {
  rpIdHash: Uint8Array;
  counter: number;
  aaguid: Uint8Array;
  credentialId: Uint8Array;
  cosePublicKey: Uint8Array;
}): Uint8Array {
  const counterBytes = Uint8Array.of(
    (params.counter >>> 24) & 0xff,
    (params.counter >>> 16) & 0xff,
    (params.counter >>> 8) & 0xff,
    params.counter & 0xff
  );
  const credIdLen = Uint8Array.of((params.credentialId.length >> 8) & 0xff, params.credentialId.length & 0xff);
  return concat(
    params.rpIdHash,
    Uint8Array.of(0x40), // flags: attested-credential-data-present bit set (bit 6); irrelevant to this verifier's checks but realistic
    counterBytes,
    params.aaguid,
    credIdLen,
    params.credentialId,
    params.cosePublicKey
  );
}

/** Builds the raw ASSERTION authData: rpIdHash(32) + flags(1) + counter(4 BE) — exactly 37 bytes. */
export function buildAssertionAuthData(params: { rpIdHash: Uint8Array; counter: number }): Uint8Array {
  const counterBytes = Uint8Array.of(
    (params.counter >>> 24) & 0xff,
    (params.counter >>> 16) & 0xff,
    (params.counter >>> 8) & 0xff,
    params.counter & 0xff
  );
  return concat(params.rpIdHash, Uint8Array.of(0x00), counterBytes);
}

export function encodeAttestationObject(params: { x5c: Uint8Array[]; receipt: Uint8Array; authData: Uint8Array }): Uint8Array {
  return cborMap([
    [cborText("fmt"), cborText("apple-appattest")],
    [
      cborText("attStmt"),
      cborMap([
        [cborText("x5c"), cborArray(params.x5c.map(cborBytes))],
        [cborText("receipt"), cborBytes(params.receipt)],
      ]),
    ],
    [cborText("authData"), cborBytes(params.authData)],
  ]);
}

export function encodeAssertionObject(params: { signature: Uint8Array; authenticatorData: Uint8Array }): Uint8Array {
  return cborMap([
    [cborText("signature"), cborBytes(params.signature)],
    [cborText("authenticatorData"), cborBytes(params.authenticatorData)],
  ]);
}
