// The Node relay's WebSocket routes over real sockets: an HTTP server, the
// relay's own upgrade handler, and `ws` clients playing each role.

import test from "node:test";
import assert from "node:assert/strict";
import { createServer, type Server } from "node:http";
import type { AddressInfo, Socket } from "node:net";
import { WebSocket } from "ws";

import { CTL_MAX_CONTROLLERS } from "../../src/server/ctl_relay.js";
import { SessionRegistry } from "../../src/server/session_registry.js";
import { handleRelayUpgrade } from "../../src/server/upgrade.js";
import { createRelayWebSocketServer } from "../../src/server/websocket.js";

type Relay = { url: string; close(): Promise<void> };

async function startRelay(options: { relayKey?: string; maxSessions?: number } = {}): Promise<Relay> {
  const sessions = new SessionRegistry(options.maxSessions);
  const wss = createRelayWebSocketServer();
  const server: Server = createServer();
  server.on("upgrade", (req, socket, head) => {
    void handleRelayUpgrade(req, socket as Socket, head as Buffer, {
      wss,
      getSession: (key) => sessions.acquire(key),
      relayKey: options.relayKey,
      isLoggedIn: async (request) => request.headers.cookie === "login=yes",
    });
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  const { port } = server.address() as AddressInfo;
  return {
    url: `ws://127.0.0.1:${port}`,
    async close() {
      for (const client of wss.clients) client.terminate();
      wss.close();
      await new Promise<void>((resolve) => server.close(() => resolve()));
    },
  };
}

/** A connected client that queues what it receives. */
class Client {
  readonly socket: WebSocket;
  private queue: Array<Record<string, unknown>> = [];
  private waiters: Array<(message: Record<string, unknown>) => void> = [];

  constructor(socket: WebSocket) {
    this.socket = socket;
    socket.on("message", (raw) => {
      const message = JSON.parse(raw.toString()) as Record<string, unknown>;
      const waiter = this.waiters.shift();
      if (waiter) waiter(message);
      else this.queue.push(message);
    });
  }

  send(message: unknown): void {
    this.socket.send(JSON.stringify(message));
  }

  /** The next message, skipping `notice` (to browsers) and `viewers` (to WispTerm). */
  async next(): Promise<Record<string, unknown>> {
    for (;;) {
      const message = this.queue.shift() ?? (await this.wait());
      if (message.type !== "notice" && message.type !== "viewers") return message;
    }
  }

  private wait(): Promise<Record<string, unknown>> {
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error("timed out waiting for a relay message")), 2000);
      this.waiters.push((message) => {
        clearTimeout(timer);
        resolve(message);
      });
    });
  }

  closed(): Promise<number> {
    return new Promise((resolve) => this.socket.once("close", (code) => resolve(code)));
  }
}

function connect(url: string, headers: Record<string, string> = {}): Promise<Client> {
  return new Promise((resolve, reject) => {
    const socket = new WebSocket(url, { headers });
    const client = new Client(socket);
    socket.once("open", () => resolve(client));
    socket.once("error", reject);
    socket.once("unexpected-response", (_req, res) => reject(new Error(`HTTP ${res.statusCode}`)));
  });
}

/** The HTTP status a refused upgrade answers with. */
function refusal(url: string, headers: Record<string, string> = {}): Promise<{ status: number; body: string }> {
  return new Promise((resolve, reject) => {
    const socket = new WebSocket(url, { headers });
    socket.once("open", () => {
      socket.terminate();
      reject(new Error("upgrade was accepted"));
    });
    socket.once("error", reject);
    socket.once("unexpected-response", (_req, res) => {
      let body = "";
      res.setEncoding("utf8");
      res.on("data", (chunk: string) => {
        body += chunk;
      });
      res.on("end", () => resolve({ status: res.statusCode ?? 0, body }));
    });
  });
}

test("relay upgrade: a control session round-trips between a controller and WispTerm", async () => {
  const relay = await startRelay();
  try {
    const host = await connect(`${relay.url}/ws/wispterm?session=Workstation`);
    const browser = await connect(`${relay.url}/ws/browser?session=Workstation`, { cookie: "login=yes" });
    assert.deepEqual(await browser.next(), { type: "peer-status", wisptermConnected: true });

    const controller = await connect(`${relay.url}/ws/controller?session=Workstation&device=laptop-b`);
    assert.deepEqual(await controller.next(), { type: "peer-status", wisptermConnected: true });

    const open = { type: "ctl-open", v: 1, keyId: "630dcd2966c43366", nc: "11111111111111111111111111111111" };
    controller.send(open);
    const forwarded = await host.next();
    assert.match(String(forwarded.peer), /^[0-9a-f]{8}$/);
    assert.deepEqual(forwarded, { ...open, peer: forwarded.peer });

    const ack = { type: "ctl-open-ack", peer: forwarded.peer, nh: "22222222222222222222222222222222", data: "YWNr" };
    host.send(ack);
    assert.deepEqual(await controller.next(), ack);

    controller.send({ type: "ctl-req", seq: 1, data: "cmVx" });
    assert.deepEqual(await host.next(), { type: "ctl-req", seq: 1, data: "cmVx", peer: forwarded.peer });

    // A two-part reply arrives in order; the browser sees none of this.
    host.send({ type: "ctl-res", peer: forwarded.peer, seq: 1, part: 0, last: false, data: "YQ==" });
    host.send({ type: "ctl-res", peer: forwarded.peer, seq: 1, part: 1, last: true, data: "Yg==" });
    assert.deepEqual(await controller.next(), {
      type: "ctl-res", peer: forwarded.peer, seq: 1, part: 0, last: false, data: "YQ==",
    });
    assert.deepEqual(await controller.next(), {
      type: "ctl-res", peer: forwarded.peer, seq: 1, part: 1, last: true, data: "Yg==",
    });
    host.send({ type: "output-bytes", surfaceId: "s1", encoding: "hex", data: "6869" });
    assert.deepEqual(await browser.next(), { type: "output-bytes", surfaceId: "s1", encoding: "hex", data: "6869" });

    controller.socket.close();
    assert.deepEqual(await host.next(), { type: "ctl-peer-closed", peer: forwarded.peer });
  } finally {
    await relay.close();
  }
});

test("relay upgrade: a controller sees WispTerm disconnect", async () => {
  const relay = await startRelay();
  try {
    const controller = await connect(`${relay.url}/ws/controller?session=Workstation`);
    assert.deepEqual(await controller.next(), { type: "peer-status", wisptermConnected: false });

    const host = await connect(`${relay.url}/ws/wispterm?session=Workstation`);
    assert.deepEqual(await controller.next(), { type: "peer-status", wisptermConnected: true });

    host.socket.close();
    assert.deepEqual(await controller.next(), { type: "peer-status", wisptermConnected: false });
  } finally {
    await relay.close();
  }
});

test("relay upgrade: sessions are separate", async () => {
  const relay = await startRelay();
  try {
    const hostA = await connect(`${relay.url}/ws/wispterm?session=A`);
    const hostB = await connect(`${relay.url}/ws/wispterm?session=B`);
    const controller = await connect(`${relay.url}/ws/controller?session=B`);
    await controller.next();

    controller.send({ type: "ctl-req", seq: 1, data: "" });
    assert.equal((await hostB.next()).type, "ctl-req");

    hostA.send({ type: "ping", at: 1 });
    assert.deepEqual(await hostA.next(), { type: "pong", at: 1 });
  } finally {
    await relay.close();
  }
});

test(`relay upgrade: the controller after the ${CTL_MAX_CONTROLLERS}th is refused with 429`, async () => {
  const relay = await startRelay();
  try {
    const controllers: Client[] = [];
    for (let i = 0; i < CTL_MAX_CONTROLLERS; i += 1) {
      controllers.push(await connect(`${relay.url}/ws/controller?session=Workstation&device=d${i}`));
    }

    assert.deepEqual(await refusal(`${relay.url}/ws/controller?session=Workstation`), {
      status: 429,
      body: "too many controllers",
    });
    // The limit is per session.
    await connect(`${relay.url}/ws/controller?session=Other`);

    const gone = controllers[0]!.closed();
    controllers[0]!.socket.close();
    await gone;
    // The server learns of the close on its own tick.
    await new Promise((resolve) => setTimeout(resolve, 20));
    await connect(`${relay.url}/ws/controller?session=Workstation`);
  } finally {
    await relay.close();
  }
});

test("relay upgrade: an oversized controller frame closes the connection with 1009", async () => {
  const relay = await startRelay();
  try {
    const host = await connect(`${relay.url}/ws/wispterm?session=Workstation`);
    const controller = await connect(`${relay.url}/ws/controller?session=Workstation`);
    await controller.next();

    const closed = controller.closed();
    controller.send({ type: "ctl-req", seq: 1, data: "A".repeat(256 * 1024) });

    assert.equal(await closed, 1009);
    // The frame itself was never forwarded: the first WispTerm hears of this
    // peer is that it left.
    const next = await host.next();
    assert.equal(next.type, "ctl-peer-closed");
    assert.match(String(next.peer), /^[0-9a-f]{8}$/);
  } finally {
    await relay.close();
  }
});

test("relay upgrade: refusals", async () => {
  const relay = await startRelay();
  try {
    assert.deepEqual(await refusal(`${relay.url}/ws/elsewhere?session=k`), { status: 404, body: "not found" });
    assert.deepEqual(await refusal(`${relay.url}/ws/controller`), { status: 400, body: "session key required" });
    assert.deepEqual(await refusal(`${relay.url}/ws/controller?session=%20`), {
      status: 400,
      body: "session key required",
    });
    assert.deepEqual(await refusal(`${relay.url}/ws/controller?session=k&device=${"x".repeat(65)}`), {
      status: 400,
      body: "invalid device name",
    });
    assert.deepEqual(await refusal(`${relay.url}/ws/browser?session=k`), { status: 401, body: "login required" });
    // A controller needs no browser login, and a login does not make a browser a controller.
    await connect(`${relay.url}/ws/controller?session=k`);
  } finally {
    await relay.close();
  }
});

test("relay upgrade: with a relay key, nobody relays without it", async () => {
  const relayKey = "correct-horse-battery";
  const relay = await startRelay({ relayKey });
  const wanted = { status: 401, body: "relay key required" };
  try {
    for (const role of ["wispterm", "controller"]) {
      const url = `${relay.url}/ws/${role}?session=k`;
      assert.deepEqual(await refusal(url), wanted);
      assert.deepEqual(await refusal(url, { authorization: "Bearer correct-horse-batterz" }), wanted);
      assert.deepEqual(await refusal(url, { authorization: `Basic ${relayKey}` }), wanted);
      // Not even what is wrong with the rest of the request; nor does a
      // browser login, or the key in the address, stand in for the header.
      assert.deepEqual(await refusal(`${relay.url}/ws/${role}`), wanted);
      assert.deepEqual(await refusal(`${url}&key=${relayKey}`, { cookie: "login=yes" }), wanted);
    }

    const authorization = `Bearer ${relayKey}`;
    const host = await connect(`${relay.url}/ws/wispterm?session=k`, { authorization });
    const controller = await connect(`${relay.url}/ws/controller?session=k`, { authorization });
    assert.deepEqual(await controller.next(), { type: "peer-status", wisptermConnected: true });
    controller.send({ type: "ctl-req", seq: 1, data: "" });
    assert.equal((await host.next()).type, "ctl-req");

    // The browser console has its login, and needs no key.
    await connect(`${relay.url}/ws/browser?session=k`, { cookie: "login=yes" });
    assert.deepEqual(await refusal(`${relay.url}/ws/browser?session=k`, { authorization }), {
      status: 401,
      body: "login required",
    });
  } finally {
    await relay.close();
  }
});

test("relay upgrade: a full relay takes no new session but still serves the ones it has", async () => {
  const relay = await startRelay({ maxSessions: 1 });
  try {
    const host = await connect(`${relay.url}/ws/wispterm?session=A`);
    for (const role of ["wispterm", "controller"]) {
      assert.deepEqual(await refusal(`${relay.url}/ws/${role}?session=B`), { status: 503, body: "too many sessions" });
    }
    await connect(`${relay.url}/ws/controller?session=A`);

    host.socket.close();
  } finally {
    await relay.close();
  }
});
