// Persistent, per-key monotonic counter enforcement for App Attest
// assertions — the security-critical replay defense the App Attest
// protocol requires the relying party (this Worker) to implement itself
// (Apple's SDK/hardware only guarantees the counter it EMBEDS increases;
// nothing stops a captured assertion with an old counter from being
// resent unless the server remembers the last value it saw and rejects
// anything not strictly greater).
//
// ============================================================================
// RESOLVED FINDING: plain Cloudflare Workers KV was evaluated and REJECTED
// as the backing store for this invariant (a `get`-then-`put` sequence has
// no atomic compare-and-swap, so two concurrent requests for the same App
// Attest key could both read the same prior counter and both pass a check
// for the same or a replayed value — see the git history of this file for
// the original, fuller analysis). The production implementation is now
// `DurableObjectAppAttestCounterStore` (`appAttestReplayDurableObject.ts`),
// which uses one Durable Object instance per App Attest key: Cloudflare's
// actor-model guarantee (no two requests to the SAME Durable Object
// instance are ever processed concurrently, including across an `await`)
// makes "read counter, compare, write" genuinely atomic with no explicit
// compare-and-swap API needed. No KV-backed conformer remains in this
// file — KV is no longer authoritative for this invariant anywhere in this
// Worker.
// ============================================================================

/** Persists, per App Attest key identifier, the last-accepted assertion
 * counter. `keyID` scoping means one key's counter state can never affect
 * another's. */
export interface AppAttestCounterStore {
  /**
   * Atomically: if `newCounter` is acceptable for `keyID` (strictly
   * greater than whatever was last recorded — or `newCounter` is the very
   * first value ever seen for this key, which is always accepted and
   * becomes the new baseline), records it and returns `true`. Otherwise (a
   * replay, a stale/non-increasing counter, or a concurrent update this
   * store's backing primitive cannot safely order) returns `false` and
   * MUST NOT record anything.
   *
   * Never trusts a caller-supplied "previous counter" — implementations
   * always re-derive the true prior value from their own storage, never
   * from client or caller input, since trusting a caller-supplied claim
   * about what came before would let a replayed request simply lie about it.
   */
  recordIfAcceptable(keyID: string, newCounter: number): Promise<boolean>;
}

/**
 * Deterministic, single-process in-memory implementation — the correct
 * choice for unit tests (see `test/appAttestCounterStore.test.ts` and
 * `test/appAttestProduction.test.ts`): truly atomic within one JS
 * execution context (no `await` between the read and the write), so it
 * exercises the INTENDED invariant precisely, without needing to simulate
 * network-level eventual consistency to prove the calling code handles a
 * `false` return correctly.
 *
 * **`#if DEBUG`-equivalent boundary**: this class exists only in this
 * Worker's source, never referenced by `selectAppAttestVerifier`'s
 * production path (`appAttest.ts`) — the same "a test double cannot become
 * a Release authorization path" discipline this codebase already applies
 * to `FakeAppAttestProvider` (Swift) and `DevAppAttestVerifier` (Worker).
 */
export class InMemoryAppAttestCounterStore implements AppAttestCounterStore {
  private counters = new Map<string, number>();

  async recordIfAcceptable(keyID: string, newCounter: number): Promise<boolean> {
    const previous = this.counters.get(keyID);
    if (previous !== undefined && newCounter <= previous) return false;
    this.counters.set(keyID, newCounter);
    return true;
  }

  /** Test/debug only — never part of the interface real callers rely on. */
  currentValue(keyID: string): number | undefined {
    return this.counters.get(keyID);
  }
}

/**
 * The production fail-closed default: used when no Durable Object binding
 * is configured (true today — `wrangler.jsonc`'s `durable_objects` block is
 * local test/dev-simulation configuration only; no real namespace has been
 * created or deployed). Every call rejects — this is NOT a bug or an
 * oversight, it is what "fail closed when the required binding is absent"
 * means concretely: rather than silently falling back to an in-memory
 * store (which would forget all state on every isolate restart, making
 * replay protection an illusion) or to KV (the rejected primitive above),
 * this store refuses to accept ANY assertion until the real Durable Object
 * binding exists.
 */
export class UnavailableAppAttestCounterStore implements AppAttestCounterStore {
  async recordIfAcceptable(_keyID: string, _newCounter: number): Promise<boolean> {
    return false;
  }
}
