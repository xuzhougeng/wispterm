/// <reference types="node" />

import type { IncomingMessage } from "node:http";
import type { Socket } from "node:net";
import type { WebSocketServer } from "ws";

import { relayKeyAccepts } from "./relay_key.js";
import type { RemoteSession } from "./session.js";

export type UpgradeDeps = {
  wss: WebSocketServer;
  /** Null when the relay has as many sessions as it may. */
  getSession(key: string): RemoteSession | null;
  /** `RELAY_KEY`: what `/ws/wispterm` and `/ws/controller` have to send. */
  relayKey?: string;
  /** Whether the request carries a valid browser login. */
  isLoggedIn(req: IncomingMessage): Promise<boolean>;
};

/**
 * Route a WebSocket upgrade to its role:
 *
 * - `/ws/browser`    a logged-in browser console
 * - `/ws/wispterm`   the desktop app sharing its terminals
 * - `/ws/controller` another desktop app driving that one (device control)
 *
 * The last two need the relay key, if there is one (see relay_key.ts), and a
 * session key. Device control is authenticated end to end by the two apps, not
 * by the relay.
 */
export async function handleRelayUpgrade(
  req: IncomingMessage,
  socket: Socket,
  head: Buffer,
  deps: UpgradeDeps,
): Promise<void> {
  const url = new URL(req.url ?? "/", "http://localhost");
  const path = url.pathname;
  if (path !== "/ws/browser" && path !== "/ws/wispterm" && path !== "/ws/controller") {
    return rejectUpgrade(socket, 404, "not found");
  }

  // First of all: whoever may not use the relay learns nothing else from it.
  if (path !== "/ws/browser" && !relayKeyAccepts(deps.relayKey, req.headers.authorization)) {
    return rejectUpgrade(socket, 401, "relay key required");
  }

  const sessionKey = url.searchParams.get("session")?.trim();
  if (!sessionKey) return rejectUpgrade(socket, 400, "session key required");

  if (path === "/ws/browser" && !(await deps.isLoggedIn(req))) {
    return rejectUpgrade(socket, 401, "login required");
  }

  const remote = deps.getSession(sessionKey);
  if (!remote) return rejectUpgrade(socket, 503, "too many sessions");

  if (path === "/ws/controller") {
    const admission = remote.admitController(url.searchParams.get("device"));
    if (!admission.ok) return rejectUpgrade(socket, admission.status, admission.error);
    deps.wss.handleUpgrade(req, socket, head, (ws) => {
      remote.attachController(ws, admission.device);
    });
    return;
  }

  deps.wss.handleUpgrade(req, socket, head, (ws) => {
    if (path === "/ws/wispterm") remote.attachWispTerm(ws);
    else remote.attachBrowser(ws);
  });
}

export function rejectUpgrade(socket: Socket, status: number, message: string): void {
  const statusText = `${status} ${message}`;
  const body = message;
  socket.write(
    `HTTP/1.1 ${statusText}\r\n` +
      `Content-Type: text/plain; charset=utf-8\r\n` +
      `Content-Length: ${Buffer.byteLength(body)}\r\n` +
      `Connection: close\r\n\r\n${body}`,
  );
  socket.destroy();
}
