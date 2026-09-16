// Durable Object — the production-grade backing store for App Attest
// assertion replay protection (see `appAttestCounterStore.ts`'s header
// comment for why plain Workers KV was rejected for this specific
// invariant). One Durable Object INSTANCE exists per App Attest key
// identifier: Cloudflare's runtime guarantees every request routed to the
// SAME Durable Object id is processed one at a time (its "actor model" —
// input/output gates ensure no two invocations on one instance ever
// interleave, including across an `await`), which is exactly the
// serialization "read counter, compare, write" needs and is precisely why
// this closes the race a `get`-then-`put` against shared KV cannot.
//
// This file is CODE ONLY. No Durable Object namespace is created, no
// `wrangler deploy` is run, and `wrangler.jsonc`'s binding/migration
// declaration here is purely local dev/test configuration that
// `@cloudflare/vitest-plugin`'s Miniflare simulation reads to run this
// class in-memory — it provisions nothing in any real Cloudflare account.
import { DurableObject } from "cloudflare:workers";
import type { AppAttestCounterStore } from "./appAttestCounterStore";

const COUNTER_KEY = "counter";

/**
 * One instance per App Attest key identifier (see
 * `DurableObjectAppAttestCounterStore.idFor` for how the instance id is
 * derived — never a raw personal identifier, Recovery Code, or Apple
 * subject; `keyID` is already the non-reversible `SHA-256(attested public
 * key)` value this Worker's own verifier computes).
 */
export class AppAttestReplayDurableObject extends DurableObject {
  /**
   * The one operation this object exists to make atomic: accept
   * `newCounter` if and only if it is strictly greater than whatever this
   * SPECIFIC instance last recorded (or is the very first value ever seen).
   * Wrapped in `storage.transaction` for explicitness and defense in depth
   * — the actor-model guarantee above already makes a bare
   * `get`-then-`put` safe against concurrent requests to this same
   * instance, since no second invocation can begin until this one
   * (including its awaited storage calls) completes.
   */
  async recordIfAcceptable(newCounter: number): Promise<boolean> {
    return this.ctx.storage.transaction(async (txn) => {
      const previous = await txn.get<number>(COUNTER_KEY);
      if (previous !== undefined && newCounter <= previous) return false;
      await txn.put(COUNTER_KEY, newCounter);
      return true;
    });
  }

  /** Test/diagnostic only — never part of the `AppAttestCounterStore`
   * interface real callers depend on. */
  async currentValue(): Promise<number | undefined> {
    return this.ctx.storage.get<number>(COUNTER_KEY);
  }
}

/** Minimal binding surface this module needs — matches
 * `DurableObjectNamespace`'s real shape so no other typing is required at
 * call sites; kept narrow so a test fake can conform without pulling in
 * the full Workers runtime types. */
export interface AppAttestReplayNamespace {
  idFromName(name: string): { toString(): string };
  get(id: { toString(): string }): { recordIfAcceptable(newCounter: number): Promise<boolean> };
}

/**
 * `AppAttestCounterStore` conformer backed by `AppAttestReplayDurableObject`
 * — the production implementation `selectAppAttestVerifier` wires when the
 * `APP_ATTEST_REPLAY` binding exists (never today — see `types.ts`).
 *
 * Durable Object identity/scope: exactly one instance per App Attest
 * `keyID`, derived via `namespace.idFromName(keyID)` — a deterministic,
 * one-way mapping from name to instance id that Cloudflare's own runtime
 * performs (this Worker never invents or stores a separate id). `keyID` is
 * already a non-reversible, opaque value (`SHA-256` of the attested public
 * key, computed by `appAttestVerification.ts`) — never a raw Apple
 * subject, Recovery Code, recovery secret, or other personal identifier,
 * so the Durable Object name itself exposes nothing beyond "some specific
 * device's attested key", exactly as much as the existing KV-based
 * `adopt:attested:<keyID>` keys already do.
 */
export class DurableObjectAppAttestCounterStore implements AppAttestCounterStore {
  constructor(private readonly namespace: AppAttestReplayNamespace) {}

  async recordIfAcceptable(keyID: string, newCounter: number): Promise<boolean> {
    const id = this.namespace.idFromName(keyID);
    const stub = this.namespace.get(id);
    return stub.recordIfAcceptable(newCounter);
  }
}
