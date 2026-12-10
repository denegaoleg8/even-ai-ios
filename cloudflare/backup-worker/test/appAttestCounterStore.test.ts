// AppAttestCounterStore tests — the deterministic in-memory implementation
// (the one actually used for App Attest verification tests) plus the
// fail-closed default. The real production store is now
// `DurableObjectAppAttestCounterStore` — see
// `test/appAttestReplayDurableObject.test.ts` for its concurrency proofs
// against a REAL Miniflare-simulated Durable Object.
import { describe, it, expect } from "vitest";
import { InMemoryAppAttestCounterStore, UnavailableAppAttestCounterStore } from "../src/appAttestCounterStore";

describe("InMemoryAppAttestCounterStore", () => {
  it("first-ever counter for a key is always accepted", async () => {
    const store = new InMemoryAppAttestCounterStore();
    expect(await store.recordIfAcceptable("key-1", 1)).toBe(true);
    expect(store.currentValue("key-1")).toBe(1);
  });

  it("a strictly greater counter is accepted and updates the stored value", async () => {
    const store = new InMemoryAppAttestCounterStore();
    await store.recordIfAcceptable("key-1", 5);
    expect(await store.recordIfAcceptable("key-1", 6)).toBe(true);
    expect(store.currentValue("key-1")).toBe(6);
  });

  it("a replayed (equal) counter is rejected and does not update state", async () => {
    const store = new InMemoryAppAttestCounterStore();
    await store.recordIfAcceptable("key-1", 5);
    expect(await store.recordIfAcceptable("key-1", 5)).toBe(false);
    expect(store.currentValue("key-1")).toBe(5); // unchanged
  });

  it("a stale (lower) counter is rejected", async () => {
    const store = new InMemoryAppAttestCounterStore();
    await store.recordIfAcceptable("key-1", 10);
    expect(await store.recordIfAcceptable("key-1", 3)).toBe(false);
    expect(store.currentValue("key-1")).toBe(10); // unchanged
  });

  it("different keyIDs have completely independent counter state", async () => {
    const store = new InMemoryAppAttestCounterStore();
    await store.recordIfAcceptable("key-A", 100);
    expect(await store.recordIfAcceptable("key-B", 1)).toBe(true); // unaffected by key-A's much higher value
    expect(store.currentValue("key-A")).toBe(100);
    expect(store.currentValue("key-B")).toBe(1);
  });

  it("a rapid, repeated sequence of increasing counters all succeed in order", async () => {
    const store = new InMemoryAppAttestCounterStore();
    for (let i = 1; i <= 20; i++) {
      expect(await store.recordIfAcceptable("key-1", i)).toBe(true);
    }
    expect(store.currentValue("key-1")).toBe(20);
  });
});

describe("UnavailableAppAttestCounterStore — the fail-closed production default when no Durable Object binding exists", () => {
  it("rejects every counter, including the very first one", async () => {
    const store = new UnavailableAppAttestCounterStore();
    expect(await store.recordIfAcceptable("key-1", 0)).toBe(false);
    expect(await store.recordIfAcceptable("key-1", 1)).toBe(false);
  });
});

describe("HISTORICAL: why a naive KV-shaped get-then-put store was rejected", () => {
  // This class is intentionally NOT imported from `src/` — no such
  // implementation ships in production code anymore. It is reconstructed
  // here, self-contained, purely to keep this specific race concretely
  // demonstrated (not just asserted in a comment) for anyone auditing why
  // `DurableObjectAppAttestCounterStore` (see
  // `appAttestReplayDurableObject.ts` / `test/appAttestReplayDurableObject.test.ts`)
  // is the real production store instead.
  class NaiveGetThenPutStore {
    private store = new Map<string, string>();
    async recordIfAcceptable(keyID: string, newCounter: number): Promise<boolean> {
      const raw = this.store.has(keyID) ? this.store.get(keyID)! : null;
      if (raw !== null) {
        const previous = Number(raw);
        if (newCounter <= previous) return false;
      }
      // NOT atomic with the read above — the exact shape Workers KV's
      // `get`/`put` pair has, and exactly what a Durable Object's
      // per-instance request serialization closes.
      await Promise.resolve(); // simulate the network round trip a real KV.put has
      this.store.set(keyID, String(newCounter));
      return true;
    }
  }

  it("DOCUMENTS THE RACE: two concurrent calls with the SAME replayed counter can BOTH succeed", async () => {
    const store = new NaiveGetThenPutStore();
    await store.recordIfAcceptable("key-1", 5);
    const [first, second] = await Promise.all([store.recordIfAcceptable("key-1", 6), store.recordIfAcceptable("key-1", 6)]);
    // Both reads happen before either write lands — this is the exact
    // failure mode that made KV unacceptable as the production replay
    // store, and the reason DurableObjectAppAttestCounterStore exists.
    expect(first && second).toBe(true);
  });
});
