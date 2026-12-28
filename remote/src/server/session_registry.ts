// The sessions of the Node relay: how many there may be, and when one that
// nobody uses is forgotten. The Worker needs none of this, since each of its
// sessions is a Durable Object that Cloudflare unloads by itself.

import { RemoteSession } from "./session.js";

/** Sessions at a time, unless `RELAY_MAX_SESSIONS` says otherwise. */
export const DEFAULT_MAX_SESSIONS = 1000;
/**
 * How long a session outlives its last connection. A WispTerm that restarts,
 * or a browser that reconnects, finds the last layout still there.
 */
export const SESSION_IDLE_MS = 10 * 60 * 1000;
const SWEEP_INTERVAL_MS = 60 * 1000;

/** Whether the WeChat bridge runs, and the session it is set to ("" for none yet). */
export type BridgeTarget = { enabled: boolean; target: string };

type Entry = { session: RemoteSession; idleSince: number | null };

export class SessionRegistry {
  private readonly entries = new Map<string, Entry>();
  private readonly maxSessions: number;
  private readonly now: () => number;
  private bridge: BridgeTarget = { enabled: false, target: "" };

  constructor(maxSessions: number = DEFAULT_MAX_SESSIONS, now: () => number = Date.now) {
    this.maxSessions = maxSessions;
    this.now = now;
  }

  /** The session called `key`, made if need be. Null when the relay is full. */
  acquire(key: string): RemoteSession | null {
    const existing = this.entries.get(key);
    if (existing) {
      existing.idleSince = null;
      return existing.session;
    }
    if (this.entries.size >= this.maxSessions && !this.dropLongestIdle()) return null;
    const session = new RemoteSession(key);
    session.setBridgeWatching(this.bridgeWatches(key));
    this.entries.set(key, { session, idleSince: null });
    return session;
  }

  list(): Array<{ key: string; connected: boolean }> {
    return [...this.entries].map(([key, { session }]) => ({
      key,
      connected: session.isWispTermConnected(),
    }));
  }

  connected(): Array<{ key: string; session: RemoteSession }> {
    return [...this.entries]
      .filter(([, { session }]) => session.isWispTermConnected())
      .map(([key, { session }]) => ({ key, session }));
  }

  /** Keep layouts coming for the session the WeChat bridge may be asked about. */
  setBridge(bridge: BridgeTarget): void {
    this.bridge = bridge;
    for (const [key, { session }] of this.entries) session.setBridgeWatching(this.bridgeWatches(key));
  }

  private bridgeWatches(key: string): boolean {
    // Without a target the bridge takes whichever session is the only one.
    return this.bridge.enabled && (this.bridge.target === "" || this.bridge.target === key);
  }

  /** Forget the sessions that have been idle for `SESSION_IDLE_MS`. */
  sweep(): void {
    this.markIdle();
    const now = this.now();
    for (const [key, { idleSince }] of this.entries) {
      if (idleSince !== null && now - idleSince >= SESSION_IDLE_MS) this.entries.delete(key);
    }
  }

  startSweeping(): void {
    setInterval(() => this.sweep(), SWEEP_INTERVAL_MS).unref();
  }

  private markIdle(): void {
    const now = this.now();
    for (const entry of this.entries.values()) {
      if (!entry.session.isIdle()) entry.idleSince = null;
      else entry.idleSince ??= now;
    }
  }

  private dropLongestIdle(): boolean {
    this.markIdle();
    let oldest: { key: string; since: number } | null = null;
    for (const [key, { idleSince }] of this.entries) {
      if (idleSince !== null && (oldest === null || idleSince < oldest.since)) oldest = { key, since: idleSince };
    }
    return oldest !== null && this.entries.delete(oldest.key);
  }
}

/** `RELAY_MAX_SESSIONS`, or null when it is not a number of sessions. */
export function parseMaxSessions(value: string | undefined): number | null {
  const text = value?.trim() ?? "";
  if (text === "") return DEFAULT_MAX_SESSIONS;
  if (!/^[0-9]+$/.test(text)) return null;
  const count = Number(text);
  return Number.isSafeInteger(count) && count > 0 ? count : null;
}
