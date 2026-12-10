// R2 Durability V1 — the account-wide purge route (POST /delete-all) and the
// client-nonce replay tightening. Local Miniflare only (R2 + KV simulated;
// no real Cloudflare resource). The Worker deletes via its own R2 binding —
// it never hands a caller a capability to a whole namespace.
//
// Each test uses a fresh random dev subject so the shared in-memory R2 / KV
// state carried between tests in this pool cannot cross-contaminate.
import { SELF, env } from "cloudflare:test";
import { describe, it, expect } from "vitest";
import { deriveOwnerTagV1 } from "../src/ownerTag";
import { ownerNamespacePrefix } from "../src/scope";

interface Account {
  subject: string;
  token: string;
  tag: string;
}

async function freshAccount(): Promise<Account> {
  const subject = `acct-${crypto.randomUUID()}`;
  return { subject, token: `Bearer dev-test:${subject}`, tag: await deriveOwnerTagV1(`dev:${subject}`) };
}

async function seedObjects(ownerTag: string, count: number): Promise<void> {
  const prefix = ownerNamespacePrefix(ownerTag);
  await env.BACKUP_BUCKET.put(`${prefix}catalog.json`, JSON.stringify({ version: 1, handles: [] }));
  for (let i = 0; i < count; i++) {
    await env.BACKUP_BUCKET.put(`${prefix}objects/${i}-daily-${crypto.randomUUID()}.eapb`, `ciphertext-${i}`);
  }
}

async function objectCount(ownerTag: string): Promise<number> {
  const listing = await env.BACKUP_BUCKET.list({ prefix: ownerNamespacePrefix(ownerTag), limit: 1000 });
  return listing.objects.length;
}

async function deleteAll(body: Record<string, unknown>, authorization?: string): Promise<Response> {
  return SELF.fetch("https://worker.invalid/delete-all", {
    method: "POST",
    headers: { "Content-Type": "application/json", ...(authorization ? { Authorization: authorization } : {}) },
    body: JSON.stringify(body),
  });
}

async function presign(body: Record<string, unknown>, authorization: string): Promise<Response> {
  return SELF.fetch("https://worker.invalid/presign", {
    method: "POST",
    headers: { "Content-Type": "application/json", Authorization: authorization },
    body: JSON.stringify(body),
  });
}

describe("POST /delete-all", () => {
  it("removes every object under the authenticated owner's namespace and reports the count", async () => {
    const a = await freshAccount();
    await seedObjects(a.tag, 3);
    expect(await objectCount(a.tag)).toBe(4); // 3 objects + catalog

    const resp = await deleteAll({ ownerTag: a.tag }, a.token);
    expect(resp.status).toBe(200);
    const body = (await resp.json()) as { ok: boolean; deleted: number };
    expect(body.ok).toBe(true);
    expect(body.deleted).toBe(4);
    expect(await objectCount(a.tag)).toBe(0);
  });

  it("is idempotent — a second purge of an already-empty owner is a 200 with deleted:0", async () => {
    const a = await freshAccount();
    await seedObjects(a.tag, 2);
    await deleteAll({ ownerTag: a.tag }, a.token);
    const again = await deleteAll({ ownerTag: a.tag }, a.token);
    expect(again.status).toBe(200);
    expect(((await again.json()) as { deleted: number }).deleted).toBe(0);
  });

  it("one account's purge cannot touch another account's objects", async () => {
    const a = await freshAccount();
    const b = await freshAccount();
    await seedObjects(a.tag, 2);
    await seedObjects(b.tag, 3);

    await deleteAll({ ownerTag: a.tag }, a.token);

    expect(await objectCount(a.tag)).toBe(0);
    expect(await objectCount(b.tag)).toBe(4); // b untouched (3 + catalog)
  });

  it("ignores the client's claimed ownerTag — refuses a foreign target rather than acting on it", async () => {
    const a = await freshAccount();
    const b = await freshAccount();
    await seedObjects(b.tag, 2);

    // Signed in as A, but claiming B's tag → refused, B untouched.
    const resp = await deleteAll({ ownerTag: b.tag }, a.token);
    expect(resp.status).toBe(403);
    expect(await objectCount(b.tag)).toBe(3);
  });

  it("an unauthenticated purge is rejected", async () => {
    const resp = await deleteAll({ ownerTag: "whatever" });
    expect(resp.status).toBe(401);
  });

  it("a replayed purge (same nonce) is rejected 409", async () => {
    const a = await freshAccount();
    await seedObjects(a.tag, 1);
    const nonce = crypto.randomUUID();
    const first = await deleteAll({ ownerTag: a.tag, nonce }, a.token);
    expect(first.status).toBe(200);
    const second = await deleteAll({ ownerTag: a.tag, nonce }, a.token);
    expect(second.status).toBe(409);
  });
});

describe("client nonce replay tightening (POST /presign)", () => {
  it("a captured request body (same nonce) is rejected on re-send", async () => {
    const a = await freshAccount();
    const key = `${a.tag}/objects/${crypto.randomUUID()}.eapb`;
    const nonce = crypto.randomUUID();
    const first = await presign({ operation: "put", key, ownerTag: a.tag, nonce }, a.token);
    expect(first.status).toBe(200);
    const replay = await presign({ operation: "put", key, ownerTag: a.tag, nonce }, a.token);
    expect(replay.status).toBe(409);
  });

  it("a legitimate retry of the SAME key with a FRESH nonce is allowed", async () => {
    const a = await freshAccount();
    const key = `${a.tag}/objects/${crypto.randomUUID()}.eapb`;
    const first = await presign({ operation: "put", key, ownerTag: a.tag, nonce: crypto.randomUUID() }, a.token);
    const retry = await presign({ operation: "put", key, ownerTag: a.tag, nonce: crypto.randomUUID() }, a.token);
    expect(first.status).toBe(200);
    expect(retry.status).toBe(200);
  });

  it("no nonce → the coarse (subject, op, key) window dedupe still applies", async () => {
    const a = await freshAccount();
    const key = `${a.tag}/objects/${crypto.randomUUID()}.eapb`;
    const first = await presign({ operation: "put", key, ownerTag: a.tag }, a.token);
    const second = await presign({ operation: "put", key, ownerTag: a.tag }, a.token);
    expect(first.status).toBe(200);
    expect(second.status).toBe(409);
  });
});
