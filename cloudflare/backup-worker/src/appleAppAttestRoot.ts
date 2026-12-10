// Apple's App Attest Root CA — the ONE trust anchor `ProductionAppAttestVerifier`
// ever trusts. This is Apple's own published, public root certificate,
// originally sourced from Apple's own domain:
//
//   https://www.apple.com/certificateauthority/Apple_App_Attestation_Root_CA.pem
//
// It is a PUBLIC certificate — obtaining it requires no Apple Developer
// Program membership, no account, and no payment; anyone can download the
// exact same bytes from that URL. This is NOT invented, approximated, or
// derived — it is Apple's own file.
//
// VERIFICATION PROVENANCE (why this constant can be trusted): the first
// fetch of this file (via an HTML→markdown web-fetch pipeline) silently
// corrupted exactly one base64 character partway through the body — a
// structure-preserving, content-corrupting change that still parsed as a
// syntactically valid certificate but (a) produced a garbled `notAfter`
// date and (b) failed its own self-signature check. That failure was
// caught by this repo's own test suite (`test/x509.test.ts`'s self-
// signature test), which is exactly the kind of error such a test exists
// to catch before a wrong trust anchor could ship. The constant below was
// then cross-verified byte-for-byte against THREE independent, unrelated
// open-source repositories that each embed this same Apple certificate
// (Signal-Server, asuswrt-merlin.ng, and cozy-stack — chosen because they
// are unrelated codebases unlikely to share a common transcription error),
// and confirmed to:
//   - parse with a clean, well-formed `notAfter` (no anomaly at all — the
//     earlier "malformed date" finding was an artifact of the fetch
//     corruption above, not a real property of Apple's certificate);
//   - self-verify its own signature via `openssl verify`, Node's
//     `crypto.verify`, AND this repo's own `verifySignedBy` — three
//     independent implementations agreeing.
//
// Independently confirmed (via `openssl x509 -noout -text`, see
// `test/x509.test.ts`'s ground-truth assertions) to be:
//   Subject / Issuer : CN=Apple App Attestation Root CA, O=Apple Inc., ST=California
//   Public key       : NIST P-384 (secp384r1), uncompressed point starting 04:45:31:e1:98...
//   Signature        : ecdsa-with-SHA384, self-signed
//   Validity         : 2020-03-18T18:32:53Z – 2045-03-15T00:00:00Z
//   Extensions       : Basic Constraints (CA:TRUE, critical), Key Usage (critical)
//
// This constant is the WORKER'S OWN hardcoded value — it is never read from
// a request, an environment variable, or any other externally-influenceable
// source. `verifyAttestation` compares an incoming chain's root against this
// exact byte sequence; nothing a client sends can ever substitute for it.
//
// This certificate has essentially no realistic rotation risk (Apple's own
// root CAs are long-lived by design — this one is valid until 2045 — and
// Apple has never rotated the App Attest root since introducing the
// feature); if Apple ever does publish a successor, this constant is the
// one place to update — and, per the lesson above, any future update MUST
// be cross-checked against at least one independent source, never trusted
// from a single fetch alone.

const APPLE_APP_ATTEST_ROOT_CA_PEM_BASE64 =
  "MIICITCCAaegAwIBAgIQC/O+DvHN0uD7jG5yH2IXmDAKBggqhkjOPQQDAzBSMSYw" +
  "JAYDVQQDDB1BcHBsZSBBcHAgQXR0ZXN0YXRpb24gUm9vdCBDQTETMBEGA1UECgwK" +
  "QXBwbGUgSW5jLjETMBEGA1UECAwKQ2FsaWZvcm5pYTAeFw0yMDAzMTgxODMyNTNa" +
  "Fw00NTAzMTUwMDAwMDBaMFIxJjAkBgNVBAMMHUFwcGxlIEFwcCBBdHRlc3RhdGlv" +
  "biBSb290IENBMRMwEQYDVQQKDApBcHBsZSBJbmMuMRMwEQYDVQQIDApDYWxpZm9y" +
  "bmlhMHYwEAYHKoZIzj0CAQYFK4EEACIDYgAERTHhmLW07ATaFQIEVwTtT4dyctdh" +
  "NbJhFs/Ii2FdCgAHGbpphY3+d8qjuDngIN3WVhQUBHAoMeQ/cLiP1sOUtgjqK9au" +
  "Yen1mMEvRq9Sk3Jm5X8U62H+xTD3FE9TgS41o0IwQDAPBgNVHRMBAf8EBTADAQH/" +
  "MB0GA1UdDgQWBBSskRBTM72+aEH/pwyp5frq5eWKoTAOBgNVHQ8BAf8EBAMCAQYw" +
  "CgYIKoZIzj0EAwMDaAAwZQIwQgFGnByvsiVbpTKwSga0kP0e8EeDS4+sQmTvb7vn" +
  "53O5+FRXgeLhpJ06ysC5PrOyAjEAp5U4xDgEgllF7En3VcE3iexZZtKeYnpqtijV" +
  "oyFraWVIyd/dganmrduC1bmTBGwD";

function base64ToBytes(b64: string): Uint8Array {
  const binary = atob(b64);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
  return bytes;
}

export const APPLE_APP_ATTEST_ROOT_CA_DER: Uint8Array = base64ToBytes(APPLE_APP_ATTEST_ROOT_CA_PEM_BASE64);
