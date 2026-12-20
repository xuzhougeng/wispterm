/// <reference types="node" />

import type { IncomingMessage } from "node:http";
import type { Socket } from "node:net";
import type { WebSocketServer } from "ws";

import type { RemoteSession } from "./session.js";

export type UpgradeDeps = {
  wss: WebSocketServer;
  getSession(key: string): RemoteSession;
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
 * The session key is all `/ws/wispterm` and `/ws/controller` need: device
 * control is authenticated end to end by the two apps, not by the relay.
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

  const sessionKey = url.searchParams.get("session")?.trim();
  if (!sessionKey) return rejectUpgrade(socket, 400, "session key required");

  if (path === "/ws/browser" && !(await deps.isLoggedIn(req))) {
    return rejectUpgrade(socket, 401, "login required");
  }

  if (path === "/ws/controller") {
    const remote = deps.getSession(sessionKey);
    const admission = remote.admitController(url.searchParams.get("device"));
    if (!admission.ok) return rejectUpgrade(socket, admission.status, admission.error);
    deps.wss.handleUpgrade(req, socket, head, (ws) => {
      remote.attachController(ws, admission.device);
    });
    return;
  }

  deps.wss.handleUpgrade(req, socket, head, (ws) => {
    const remote = deps.getSession(sessionKey);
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
