// Routing for device-control (`ctl-*`) frames: between the controller sockets
// of a session and that session's one WispTerm socket.
//
// The frames are end-to-end encrypted between the two WispTerm instances; the
// relay reads only `type` and `peer`. Nothing here is a security boundary: the
// relay stamps the peer id so one controller cannot answer for another, and it
// bounds sizes and counts so a session cannot be used to exhaust it.
//
// No Node or Cloudflare API is used, so the Node relay (`session.ts`) and the
// Worker (`../worker_session.ts`) share this file.

/** One WebSocket text message, in UTF-8 bytes. Matches `max_frame_bytes` in `src/ctl/remote_frame.zig`. */
export const CTL_MAX_FRAME_BYTES = 256 * 1024;
/**
 * Controllers per session. Matches the host's session table in the desktop
 * app. Each `wisptermctl --remote` that is running holds one.
 */
export const CTL_MAX_CONTROLLERS = 16;
/** Length of the `device` query parameter, in UTF-16 units. */
export const CTL_MAX_DEVICE_LEN = 64;

/** WebSocket close code "message too big". */
export const CLOSE_FRAME_TOO_LARGE = 1009;
/** WebSocket close code "try again later". */
export const CLOSE_TRY_AGAIN_LATER = 1013;

const CONTROLLER_TYPES = new Set(["ctl-open", "ctl-req"]);
const HOST_TYPES = new Set(["ctl-open-ack", "ctl-res", "ctl-error"]);

/** How a session reaches its sockets. `S` is the socket type of the runtime. */
export type CtlIo<S> = {
  hostConnected(): boolean;
  /** False when the WispTerm socket is gone or the send failed. */
  sendToHost(payload: string): boolean;
  sendTo(socket: S, payload: string): boolean;
  close(socket: S, code: number, reason: string): void;
};

export type ControllerAdmission =
  | { ok: true; device: string }
  | { ok: false; status: 400 | 429; error: string };

export type ControllerInfo = { peer: string; device: string };

type ParsedMessage = { type?: unknown; peer?: unknown };

export class CtlRelay<S> {
  private readonly io: CtlIo<S>;
  private readonly newPeerId: () => string;
  private readonly peers = new Map<string, { socket: S; device: string }>();
  private readonly peerOf = new Map<S, string>();

  constructor(io: CtlIo<S>, newPeerId: () => string = randomPeerId) {
    this.io = io;
    this.newPeerId = newPeerId;
  }

  isFull(): boolean {
    return this.peers.size >= CTL_MAX_CONTROLLERS;
  }

  isEmpty(): boolean {
    return this.peers.size === 0;
  }

  controllers(): ControllerInfo[] {
    return [...this.peers.entries()].map(([peer, entry]) => ({ peer, device: entry.device }));
  }

  /** Decide a `/ws/controller` request before the WebSocket upgrade. */
  admit(rawDevice: string | null | undefined): ControllerAdmission {
    const device = normalizeDevice(rawDevice);
    if (device === null) return { ok: false, status: 400, error: "invalid device name" };
    if (this.isFull()) return { ok: false, status: 429, error: "too many controllers" };
    return { ok: true, device };
  }

  /**
   * Register an upgraded controller socket and tell it whether WispTerm is
   * there. Returns its peer id, or null when the session is full (the socket
   * is closed; `admit` normally catches this before the upgrade).
   */
  add(socket: S, device: string): string | null {
    if (this.isFull()) {
      this.io.close(socket, CLOSE_TRY_AGAIN_LATER, "too many controllers");
      return null;
    }
    let peer = this.newPeerId();
    while (this.peers.has(peer)) peer = this.newPeerId();
    this.peers.set(peer, { socket, device });
    this.peerOf.set(socket, peer);
    this.sendStatus(socket, this.io.hostConnected());
    return peer;
  }

  /** Forget a controller and tell WispTerm, which drops that peer's session. Safe to call twice. */
  remove(socket: S): void {
    const peer = this.peerOf.get(socket);
    if (peer === undefined) return;
    this.peerOf.delete(socket);
    this.peers.delete(peer);
    this.io.sendToHost(JSON.stringify({ type: "ctl-peer-closed", peer }));
  }

  /** Everything a controller socket sends goes through here. */
  handleControllerMessage(socket: S, text: string): void {
    const peer = this.peerOf.get(socket);
    if (peer === undefined) return;
    if (exceedsFrameLimit(text)) {
      this.io.close(socket, CLOSE_FRAME_TOO_LARGE, "frame too large");
      return;
    }
    const message = parseObject(text);
    if (!message) return;

    if (message.type === "ping") {
      const at = (message as { at?: unknown }).at;
      this.io.sendTo(socket, JSON.stringify(typeof at === "number" ? { type: "pong", at } : { type: "pong" }));
      return;
    }
    if (typeof message.type !== "string" || !CONTROLLER_TYPES.has(message.type)) return;

    // The connection's own id replaces whatever the controller wrote, so a
    // controller can neither speak nor close for another peer.
    const stamped = JSON.stringify({ ...message, peer });
    if (exceedsFrameLimit(stamped)) {
      this.io.close(socket, CLOSE_FRAME_TOO_LARGE, "frame too large");
      return;
    }
    // Without this the controller would wait out its own timeout.
    if (!this.io.sendToHost(stamped)) this.sendStatus(socket, false);
  }

  /**
   * Route a message WispTerm sent. Returns true for every `ctl-*` type, routed
   * or dropped, so the caller never broadcasts one to browsers.
   */
  routeFromHost(text: string, message: ParsedMessage): boolean {
    if (typeof message.type !== "string" || !message.type.startsWith("ctl-")) return false;
    if (!HOST_TYPES.has(message.type)) return true;
    if (typeof message.peer !== "string") return true;
    const entry = this.peers.get(message.peer);
    if (!entry) return true;
    if (exceedsFrameLimit(text)) return true;
    this.io.sendTo(entry.socket, text);
    return true;
  }

  /** Tell every controller that WispTerm came or went. */
  notifyHostStatus(connected: boolean): void {
    for (const entry of this.peers.values()) this.sendStatus(entry.socket, connected);
  }

  private sendStatus(socket: S, connected: boolean): void {
    this.io.sendTo(socket, JSON.stringify({ type: "peer-status", wisptermConnected: connected }));
  }
}

/**
 * The `device` query parameter is a label for the relay's own bookkeeping; the
 * host learns who is calling from the pairing key, not from this. Returns ""
 * when absent and null when it cannot be a name.
 */
export function normalizeDevice(raw: string | null | undefined): string | null {
  const device = (raw ?? "").trim();
  if (device.length > CTL_MAX_DEVICE_LEN) return null;
  for (let i = 0; i < device.length; i += 1) {
    const code = device.charCodeAt(i);
    if (code < 0x20 || code === 0x7f) return null;
  }
  return device;
}

export function exceedsFrameLimit(text: string): boolean {
  // A UTF-16 unit is one to three UTF-8 bytes, so only the band in between
  // needs the real count.
  if (text.length > CTL_MAX_FRAME_BYTES) return true;
  if (text.length * 3 <= CTL_MAX_FRAME_BYTES) return false;
  return new TextEncoder().encode(text).length > CTL_MAX_FRAME_BYTES;
}

function randomPeerId(): string {
  const bytes = new Uint8Array(4);
  globalThis.crypto.getRandomValues(bytes);
  let id = "";
  for (const byte of bytes) id += byte.toString(16).padStart(2, "0");
  return id;
}

function parseObject(text: string): ParsedMessage | null {
  try {
    const value: unknown = JSON.parse(text);
    if (typeof value !== "object" || value === null || Array.isArray(value)) return null;
    return value as ParsedMessage;
  } catch {
    return null;
  }
}
