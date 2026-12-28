// The relay state of one session, as held by its Durable Object.
//
// It lives apart from `worker.ts` so that nothing here imports
// `cloudflare:workers`: the Node test runner can load this file and drive it
// with fake sockets. `worker.ts` owns the HTTP side (login, WebSocketPair).

import { CtlRelay, type ControllerAdmission } from "./server/ctl_relay";
import { ViewerNotice } from "./server/viewers";

export type RelayMessage = {
  type?: string;
  at?: number;
  data?: string;
  encoding?: string;
  surfaceId?: string;
  message?: string;
  wisptermConnected?: boolean;
};

export type RelayRole = "browser" | "wispterm" | "controller";

export class WorkerRelaySession {
  private wispterm: WebSocket | null = null;
  private browsers = new Set<WebSocket>();
  private lastLayout: RelayMessage | null = null;
  // Device control: other WispTerm instances driving this one. See ctl_relay.ts.
  private readonly ctl = new CtlRelay<WebSocket>({
    hostConnected: () => this.wispterm !== null,
    sendToHost: (payload) => sendText(this.wispterm, payload),
    sendTo: (socket, payload) => sendText(socket, payload),
    close: (socket, code, reason) => {
      try {
        socket.close(code, reason);
      } catch {
        // ignore
      }
    },
  });

  private readonly viewers = new ViewerNotice((payload) => sendText(this.wispterm, payload));

  attachWispTerm(socket: WebSocket): void {
    if (this.wispterm) {
      // A replacement may be a restarted app that has forgotten every control
      // session, so controllers see it go before they see it come back.
      this.ctl.notifyHostStatus(false);
    }
    this.wispterm?.close(1012, "replaced by a new WispTerm connection");
    this.wispterm = socket;
    this.broadcast({ type: "notice", message: "WispTerm connected" });
    this.broadcastPeerStatus();
    this.viewers.hostAttached(this.browsers.size > 0);

    socket.addEventListener("message", (event) => {
      if (typeof event.data !== "string") return;
      const message = safeJson(event.data);
      if (!message) return;

      if (message.type === "ping") {
        try { socket.send(JSON.stringify(pongMessage(message))); } catch { /* ignore */ }
        return;
      }
      if (message.type === "pong") return;
      if (this.ctl.routeFromHost(event.data, message)) return;

      if (message.type === "output" && typeof message.data === "string") {
        this.broadcast({ type: "output", data: message.data });
      } else if (message.type === "output-bytes" && typeof message.data === "string") {
        this.broadcast({
          type: "output-bytes",
          surfaceId: message.surfaceId,
          encoding: message.encoding,
          data: message.data,
        });
      } else if (message.type === "layout") {
        this.lastLayout = message;
        this.broadcast(message);
      }
    });

    socket.addEventListener("close", () => {
      if (this.wispterm !== socket) return;
      this.wispterm = null;
      this.broadcast({ type: "notice", message: "WispTerm disconnected" });
      this.broadcastPeerStatus();
    });
  }

  attachBrowser(socket: WebSocket): void {
    this.browsers.add(socket);
    socket.send(JSON.stringify({ type: "notice", message: "Browser paired; input enabled" }));
    // Cached layout first, peer status last (see server/session.ts): a stale
    // layout must not leave an offline host looking connected.
    if (this.lastLayout) socket.send(JSON.stringify(this.lastLayout));
    if (this.wispterm) socket.send(JSON.stringify({ type: "notice", message: "WispTerm connected" }));
    this.sendPeerStatus(socket);
    this.updateViewers();

    socket.addEventListener("message", (event) => {
      if (typeof event.data !== "string") return;
      const message = safeJson(event.data);
      if (!message) return;

      if (message.type === "ping") {
        try { socket.send(JSON.stringify(pongMessage(message))); } catch { /* ignore */ }
        return;
      }
      if (message.type === "pong") return;

      if (
        message.type === "input-bytes" &&
        typeof message.surfaceId === "string" &&
        typeof message.data === "string"
      ) {
        this.wispterm?.send(
          JSON.stringify({
            type: "input-bytes",
            surfaceId: message.surfaceId,
            encoding: message.encoding,
            data: message.data,
          }),
        );
      }
    });

    socket.addEventListener("close", () => {
      this.removeBrowser(socket);
    });
  }

  private removeBrowser(socket: WebSocket): void {
    this.browsers.delete(socket);
    this.updateViewers();
  }

  private updateViewers(): void {
    this.viewers.update(this.browsers.size > 0);
  }

  /** Whether another controller connection fits; checked before the WebSocket is created. */
  admitController(rawDevice: string | null | undefined): ControllerAdmission {
    return this.ctl.admit(rawDevice);
  }

  attachController(socket: WebSocket, device = ""): void {
    if (this.ctl.add(socket, device) === null) return;

    socket.addEventListener("message", (event) => {
      if (typeof event.data !== "string") return;
      this.ctl.handleControllerMessage(socket, event.data);
    });
    socket.addEventListener("close", () => {
      this.ctl.remove(socket);
    });
    socket.addEventListener("error", () => {
      this.ctl.remove(socket);
    });
  }

  private broadcast(message: RelayMessage): void {
    const data = JSON.stringify(message);
    for (const browser of this.browsers) {
      try {
        browser.send(data);
      } catch {
        this.removeBrowser(browser);
      }
    }
  }

  private sendPeerStatus(socket: WebSocket): void {
    socket.send(JSON.stringify({ type: "peer-status", wisptermConnected: this.wispterm !== null }));
  }

  private broadcastPeerStatus(): void {
    const connected = this.wispterm !== null;
    this.broadcast({ type: "peer-status", wisptermConnected: connected });
    this.ctl.notifyHostStatus(connected);
  }
}

function sendText(socket: WebSocket | null, payload: string): boolean {
  if (!socket) return false;
  try {
    socket.send(payload);
    return true;
  } catch {
    return false;
  }
}

function pongMessage(message: RelayMessage): RelayMessage {
  return typeof message.at === "number" ? { type: "pong", at: message.at } : { type: "pong" };
}

function safeJson(data: string): RelayMessage | null {
  try {
    return JSON.parse(data) as RelayMessage;
  } catch {
    return null;
  }
}
