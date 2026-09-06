import type { Env } from "./types";

/**
 * App → proxy authorization only — a completely different trust domain
 * from `OPENAI_API_KEY` (proxy → OpenAI, see `src/openai.ts`). No
 * production identity system exists yet; this is a deliberately temporary
 * dev-only shared-secret check. Fails closed: unconfigured, missing, or
 * mismatched → rejected. Never "allow by default."
 */

export type AuthRejectionReason =
  | "configuredSecretMissing"
  | "authHeaderMissing"
  | "authSchemeInvalid"
  | "credentialEmpty"
  | "credentialMismatch";

/**
 * Content-free structured metadata about one app→proxy auth attempt —
 * booleans and integer *lengths* only. No secret value, no hash/fingerprint,
 * no Authorization header string. Logging two lengths (e.g. `incoming=45`
 * vs `configured=44`) reveals nothing about a ~256-bit random base64
 * secret but pinpoints a contamination that a boolean alone cannot.
 */
export interface AuthDiag {
  expectedSecretConfigured: boolean;
  incomingAuthHeaderPresent: boolean;
  incomingAuthHeaderSchemeCorrect: boolean;
  incomingCredentialNonEmpty: boolean;
  incomingCredentialLength: number;
  configuredCredentialLength: number;
  credentialsEqual: boolean;
}

export interface AuthResult {
  authorized: boolean;
  reason: AuthRejectionReason | null;
  diag: AuthDiag;
}

/**
 * The single source of truth for the app→proxy check. `isAuthorized`
 * below is a thin wrapper preserving the original boolean signature; the
 * comparison and its outcome are **byte-identical** to the previous
 * implementation (`token.length > 0 && token === env.APP_PROXY_SHARED_SECRET`,
 * with an unset/blank secret rejecting first). This function additionally
 * classifies *why* a rejection happened.
 */
export function checkAuth(request: Request, env: Env): AuthResult {
  const configured = env.APP_PROXY_SHARED_SECRET ?? "";
  const header = request.headers.get("authorization");
  const headerPresent = header !== null && header !== undefined;
  const schemeCorrect = headerPresent && header.startsWith("Bearer ");
  const token = schemeCorrect ? header.slice("Bearer ".length) : "";
  const nonEmpty = token.length > 0;
  const equal = nonEmpty && configured.length > 0 && token === configured;

  let reason: AuthRejectionReason | null = null;
  if (configured.length === 0) reason = "configuredSecretMissing";
  else if (!headerPresent) reason = "authHeaderMissing";
  else if (!schemeCorrect) reason = "authSchemeInvalid";
  else if (!nonEmpty) reason = "credentialEmpty";
  else if (!equal) reason = "credentialMismatch";

  return {
    authorized: reason === null,
    reason,
    diag: {
      expectedSecretConfigured: configured.length > 0,
      incomingAuthHeaderPresent: headerPresent,
      incomingAuthHeaderSchemeCorrect: schemeCorrect,
      incomingCredentialNonEmpty: nonEmpty,
      incomingCredentialLength: token.length,
      configuredCredentialLength: configured.length,
      credentialsEqual: equal
    }
  };
}

export function isAuthorized(request: Request, env: Env): boolean {
  return checkAuth(request, env).authorized;
}
