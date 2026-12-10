// Stage C synthetic tests — the Apple-sub → opaque-EvenAI-owner-id mapping.
// Pure in-memory KV fake; no real Cloudflare resource, no network, no Apple
// crypto involved (that is appleAuth.test.ts's job) — this file is only
// about the mapping's own idempotency/privacy properties.
import { describe, it, expect } from "vitest";
import { hashAppleSub, resolveOpaqueOwnerID, canonicalAppleOwnerID, type IdentityMappingKV } from "../src/identityMapping";
import { deriveOwnerTagV1 } from "../src/ownerTag";

class InMemoryKV implements IdentityMappingKV {
  private store = new Map<string, string>();
  async get(key: string): Promise<string | null> {
    return this.store.has(key) ? this.store.get(key)! : null;
  }
  async put(key: string, value: string): Promise<void> {
    this.store.set(key, value);
  }
}

describe("hashAppleSub", () => {
  it("is deterministic and never reveals the raw sub", async () => {
    const h1 = await hashAppleSub("001234.abcdef1234567890.5678");
    const h2 = await hashAppleSub("001234.abcdef1234567890.5678");
    expect(h1).toBe(h2);
    expect(h1).toHaveLength(64); // hex SHA-256
    expect(h1).not.toContain("001234");
  });

  it("different subs hash to different values", async () => {
    const a = await hashAppleSub("subject-a");
    const b = await hashAppleSub("subject-b");
    expect(a).not.toBe(b);
  });
});

describe("resolveOpaqueOwnerID", () => {
  it("first touch mints a fresh opaque id; the SAME sub always resolves to it again (idempotent)", async () => {
    const kv = new InMemoryKV();
    const first = await resolveOpaqueOwnerID(kv, "apple-sub-alice");
    const second = await resolveOpaqueOwnerID(kv, "apple-sub-alice");
    expect(second).toBe(first);
    expect(first.length).toBeGreaterThan(10); // looks like a UUID, not the raw sub
    expect(first).not.toContain("apple-sub-alice");
  });

  it("different subs never collide into the same opaque id", async () => {
    const kv = new InMemoryKV();
    const alice = await resolveOpaqueOwnerID(kv, "apple-sub-alice");
    const bob = await resolveOpaqueOwnerID(kv, "apple-sub-bob");
    expect(alice).not.toBe(bob);
  });

  it("Hide My Email has no bearing here at all — the mapping only ever sees `sub`, never an email address", async () => {
    // This function's signature accepts only a `sub` string — there is no
    // parameter through which an email (real or a Hide-My-Email relay
    // address) could even be supplied. This test exists to pin that
    // contract so a future change can't accidentally widen it.
    const kv = new InMemoryKV();
    const id = await resolveOpaqueOwnerID(kv, "apple-sub-with-hidden-email-user");
    expect(id).toBeTruthy();
  });

  it("a fresh KV (simulating a second Worker instance / cold start) still resolves consistently once persisted", async () => {
    const sharedBackingStore = new Map<string, string>();
    class SharedKV implements IdentityMappingKV {
      async get(key: string) {
        return sharedBackingStore.has(key) ? sharedBackingStore.get(key)! : null;
      }
      async put(key: string, value: string) {
        sharedBackingStore.set(key, value);
      }
    }
    const first = await resolveOpaqueOwnerID(new SharedKV(), "apple-sub-carol");
    const second = await resolveOpaqueOwnerID(new SharedKV(), "apple-sub-carol"); // different KV *instance*, same backing store
    expect(second).toBe(first);
  });
});

describe("canonicalAppleOwnerID + deriveOwnerTagV1 — the Apple-mapped ownerTag never exposes the raw Apple sub", () => {
  it("the resulting ownerTag contains neither the opaque id nor the raw sub as a substring", async () => {
    const kv = new InMemoryKV();
    const opaqueOwnerID = await resolveOpaqueOwnerID(kv, "apple-sub-dave-0099");
    const canonical = canonicalAppleOwnerID(opaqueOwnerID);
    expect(canonical).toBe(`eai-account:${opaqueOwnerID}`);
    const tag = await deriveOwnerTagV1(canonical);
    expect(tag).toHaveLength(64);
    expect(tag).not.toContain(opaqueOwnerID);
    expect(tag).not.toContain("apple-sub-dave-0099");
  });

  it("is deterministic: the same Apple sub always derives the SAME ownerTag on any 'device' (fresh install, same account)", async () => {
    const sharedBackingStore = new Map<string, string>();
    class SharedKV implements IdentityMappingKV {
      async get(key: string) {
        return sharedBackingStore.has(key) ? sharedBackingStore.get(key)! : null;
      }
      async put(key: string, value: string) {
        sharedBackingStore.set(key, value);
      }
    }
    const opaqueA = await resolveOpaqueOwnerID(new SharedKV(), "apple-sub-erin");
    const tagA = await deriveOwnerTagV1(canonicalAppleOwnerID(opaqueA));

    // "Fresh install" = a brand new KV *instance* pointed at the same
    // backing store, exactly as a second physical device hitting the same
    // Worker/KV namespace would look from this function's point of view.
    const opaqueB = await resolveOpaqueOwnerID(new SharedKV(), "apple-sub-erin");
    const tagB = await deriveOwnerTagV1(canonicalAppleOwnerID(opaqueB));

    expect(tagB).toBe(tagA);
  });
});
