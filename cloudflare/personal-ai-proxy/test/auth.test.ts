import { describe, expect, it } from "vitest";
import { checkAuth, isAuthorized } from "../src/auth";
import type { Env } from "../src/types";

function req(authHeader?: string): Request {
  const headers: Record<string, string> = {};
  if (authHeader !== undefined) headers["authorization"] = authHeader;
  return new Request("https://proxy.example.invalid/personal-ai/generate", { method: "POST", headers });
}

describe("app -> proxy authorization (fails closed)", () => {
  it("rejects when APP_PROXY_SHARED_SECRET is not configured, even with a bearer token", () => {
    const env: Env = { OPENAI_API_KEY: "unused-in-this-test" };
    expect(isAuthorized(req("Bearer anything"), env)).toBe(false);
  });

  it("rejects a missing Authorization header", () => {
    const env: Env = { OPENAI_API_KEY: "unused", APP_PROXY_SHARED_SECRET: "dev-secret" };
    expect(isAuthorized(req(undefined), env)).toBe(false);
  });

  it("rejects a non-Bearer scheme", () => {
    const env: Env = { OPENAI_API_KEY: "unused", APP_PROXY_SHARED_SECRET: "dev-secret" };
    expect(isAuthorized(req("Basic dev-secret"), env)).toBe(false);
  });

  it("rejects a mismatched token", () => {
    const env: Env = { OPENAI_API_KEY: "unused", APP_PROXY_SHARED_SECRET: "dev-secret" };
    expect(isAuthorized(req("Bearer wrong-token"), env)).toBe(false);
  });

  it("accepts an exact matching bearer token", () => {
    const env: Env = { OPENAI_API_KEY: "unused", APP_PROXY_SHARED_SECRET: "dev-secret" };
    expect(isAuthorized(req("Bearer dev-secret"), env)).toBe(true);
  });

  // The comparison in `isAuthorized` is `token === env.APP_PROXY_SHARED_SECRET`
  // — exact, no trim, no normalization. BUT the value it compares has
  // already been through the platform `Headers` implementation (both
  // Node/undici in these tests and the real Cloudflare Workers runtime),
  // which normalizes a header value by stripping *leading and trailing*
  // HTTP whitespace, including tabs and newlines. So the contamination
  // modes that actually reach `===` and break it are: quotes that became
  // part of the value, whitespace that is *interior* to the value (not at
  // the ends), an empty value, or simply a different / stale value.
  it("a trailing space in the transmitted header is normalized away — auth still passes (so trailing whitespace on the wire is NOT a 401 cause)", () => {
    const env: Env = { OPENAI_API_KEY: "unused", APP_PROXY_SHARED_SECRET: "dev-secret" };
    expect(isAuthorized(req("Bearer dev-secret "), env)).toBe(true);
  });

  it("a trailing newline in the transmitted header is normalized away — auth still passes", () => {
    const env: Env = { OPENAI_API_KEY: "unused", APP_PROXY_SHARED_SECRET: "dev-secret" };
    expect(isAuthorized(req("Bearer dev-secret\n"), env)).toBe(true);
  });

  it("rejects a value wrapped in quotes (quotes become interior characters of the token)", () => {
    const env: Env = { OPENAI_API_KEY: "unused", APP_PROXY_SHARED_SECRET: "dev-secret" };
    expect(isAuthorized(req('Bearer "dev-secret"'), env)).toBe(false);
  });

  it("rejects a value with an interior leading space (an extra space after 'Bearer ')", () => {
    const env: Env = { OPENAI_API_KEY: "unused", APP_PROXY_SHARED_SECRET: "dev-secret" };
    // "Bearer  dev-secret" has no leading/trailing whitespace to normalize;
    // slice("Bearer ".length) -> " dev-secret" (interior space kept)
    expect(isAuthorized(req("Bearer  dev-secret"), env)).toBe(false);
  });

  it("rejects an empty token even though the 'Bearer ' prefix is present (blank Xcode value)", () => {
    const env: Env = { OPENAI_API_KEY: "unused", APP_PROXY_SHARED_SECRET: "dev-secret" };
    expect(isAuthorized(req("Bearer "), env)).toBe(false);
  });

  it("rejects a stale / different value (e.g. the Xcode value was not updated after a server-side secret rotation)", () => {
    const env: Env = { OPENAI_API_KEY: "unused", APP_PROXY_SHARED_SECRET: "new-rotated-secret" };
    expect(isAuthorized(req("Bearer old-secret"), env)).toBe(false);
  });
});

describe("checkAuth — classified rejection reason + content-free diagnostic metadata", () => {
  it("configured secret missing → reason configuredSecretMissing", () => {
    const r = checkAuth(req("Bearer anything"), { OPENAI_API_KEY: "unused" });
    expect(r.authorized).toBe(false);
    expect(r.reason).toBe("configuredSecretMissing");
    expect(r.diag.expectedSecretConfigured).toBe(false);
  });

  it("header missing → reason authHeaderMissing", () => {
    const env: Env = { OPENAI_API_KEY: "unused", APP_PROXY_SHARED_SECRET: "dev-secret" };
    const r = checkAuth(req(undefined), env);
    expect(r.reason).toBe("authHeaderMissing");
    expect(r.diag.incomingAuthHeaderPresent).toBe(false);
  });

  it("wrong scheme → reason authSchemeInvalid", () => {
    const env: Env = { OPENAI_API_KEY: "unused", APP_PROXY_SHARED_SECRET: "dev-secret" };
    const r = checkAuth(req("Basic dev-secret"), env);
    expect(r.reason).toBe("authSchemeInvalid");
    expect(r.diag.incomingAuthHeaderSchemeCorrect).toBe(false);
  });

  it("a blank Xcode value ('Bearer ' with nothing after) → the runtime Headers strips the trailing space, so this surfaces as authSchemeInvalid, not credentialEmpty", () => {
    const env: Env = { OPENAI_API_KEY: "unused", APP_PROXY_SHARED_SECRET: "dev-secret" };
    // `new Request` / the Workers runtime normalize "Bearer " -> "Bearer",
    // which no longer starts with "Bearer " (trailing space required).
    const r = checkAuth(req("Bearer "), env);
    expect(r.authorized).toBe(false);
    expect(r.reason).toBe("authSchemeInvalid");
    expect(r.diag.incomingAuthHeaderSchemeCorrect).toBe(false);
  });

  it("credentialEmpty is a defensive branch: a well-formed 'Bearer ' + empty token classifies as credentialEmpty when it does reach checkAuth intact", () => {
    // Not reachable through a real HTTP Request (see the test above), but
    // the branch must still classify safely if the runtime ever changes.
    const env: Env = { OPENAI_API_KEY: "unused", APP_PROXY_SHARED_SECRET: "dev-secret" };
    const fakeRequest = { headers: { get: (_: string) => "Bearer " } } as unknown as Request;
    const r = checkAuth(fakeRequest, env);
    expect(r.reason).toBe("credentialEmpty");
    expect(r.diag.incomingCredentialLength).toBe(0);
  });

  it("mismatched credential → reason credentialMismatch, and the diagnostic reports both lengths + credentialsEqual=false", () => {
    const env: Env = { OPENAI_API_KEY: "unused", APP_PROXY_SHARED_SECRET: "the-configured-secret" };
    const r = checkAuth(req("Bearer a-different-value"), env);
    expect(r.reason).toBe("credentialMismatch");
    expect(r.diag.credentialsEqual).toBe(false);
    expect(r.diag.incomingCredentialLength).toBe("a-different-value".length);
    expect(r.diag.configuredCredentialLength).toBe("the-configured-secret".length);
  });

  it("matching credential → authorized, reason null, credentialsEqual=true", () => {
    const env: Env = { OPENAI_API_KEY: "unused", APP_PROXY_SHARED_SECRET: "dev-secret" };
    const r = checkAuth(req("Bearer dev-secret"), env);
    expect(r.authorized).toBe(true);
    expect(r.reason).toBe(null);
    expect(r.diag.credentialsEqual).toBe(true);
    expect(r.diag.incomingCredentialLength).toBe(r.diag.configuredCredentialLength);
  });

  it("the diag object contains no secret value, no header string, no hash — only booleans, integers, and the path/method/reason", () => {
    const env: Env = { OPENAI_API_KEY: "unused", APP_PROXY_SHARED_SECRET: "ZebraQuokkaSecretValue123" };
    const r = checkAuth(req("Bearer PlatypusOcelotWrongValue456"), env);
    const serialized = JSON.stringify(r.diag);
    expect(serialized).not.toContain("ZebraQuokkaSecretValue123");
    expect(serialized).not.toContain("PlatypusOcelotWrongValue456");
    expect(serialized).not.toContain("Bearer");
    // only the declared safe keys
    expect(Object.keys(r.diag).sort()).toEqual([
      "configuredCredentialLength",
      "credentialsEqual",
      "expectedSecretConfigured",
      "incomingAuthHeaderPresent",
      "incomingAuthHeaderSchemeCorrect",
      "incomingCredentialLength",
      "incomingCredentialNonEmpty"
    ]);
  });
});
