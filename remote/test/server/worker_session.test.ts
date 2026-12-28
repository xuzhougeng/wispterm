import test from "node:test";
import assert from "node:assert/strict";

import { WorkerRelaySession } from "../../src/worker_session";
import { defineCtlScenarios, type FakeEnd } from "./ctl_scenarios";
import { defineViewerScenarios } from "./viewer_scenarios";

/** The server half of a Cloudflare `WebSocketPair` as far as the relay uses one. */
class FakeWorkerSocket implements FakeEnd {
  sent: string[] = [];
  closed: { code?: number; reason?: string } | null = null;
  private gone = false;
  private listeners = new Map<string, Array<(event: { data?: unknown }) => void>>();

  send(payload: string): void {
    if (this.gone) throw new TypeError("WebSocket send() after close");
    this.sent.push(payload);
  }
  close(code?: number, reason?: string): void {
    this.closed = { code, reason };
    this.gone = true;
  }
  addEventListener(type: string, fn: (event: { data?: unknown }) => void): void {
    const list = this.listeners.get(type) ?? [];
    list.push(fn);
    this.listeners.set(type, list);
  }

  receive(text: string): void {
    for (const fn of this.listeners.get("message") ?? []) fn({ data: text });
  }
  receiveBinary(bytes: ArrayBuffer): void {
    for (const fn of this.listeners.get("message") ?? []) fn({ data: bytes });
  }
  hangUp(): void {
    this.gone = true;
    for (const fn of this.listeners.get("close") ?? []) fn({});
  }
  fail(): void {
    this.gone = true;
    for (const fn of this.listeners.get("error") ?? []) fn({});
  }
}

function harness() {
  const session = new WorkerRelaySession();
  return {
    host() {
      const socket = new FakeWorkerSocket();
      session.attachWispTerm(socket as never);
      return socket;
    },
    browser() {
      const socket = new FakeWorkerSocket();
      session.attachBrowser(socket as never);
      return socket;
    },
    controller(device = "") {
      const socket = new FakeWorkerSocket();
      session.attachController(socket as never, device);
      return socket;
    },
    admit: (device?: string | null) => session.admitController(device),
  };
}

defineCtlScenarios("Worker relay", harness);
defineViewerScenarios("Worker relay", harness);

// The browser and WispTerm roles moved out of worker.ts unchanged; these pin
// the behaviour the Node relay already has tests for.

test("Worker relay: a browser gets the cached layout before the peer status", () => {
  const h = harness();
  const host = h.host();
  host.receive(JSON.stringify({ type: "layout", activeTab: 0, tabs: [] }));
  host.hangUp();

  const browser = h.browser();

  assert.deepEqual(
    browser.sent.map((payload) => JSON.parse(payload)),
    [
      { type: "notice", message: "Browser paired; input enabled" },
      { type: "layout", activeTab: 0, tabs: [] },
      { type: "peer-status", wisptermConnected: false },
    ],
  );
});

test("Worker relay: pings are answered and binary frames ignored", () => {
  const h = harness();
  const host = h.host();
  const browser = h.browser();
  const controller = h.controller();
  const browserBefore = browser.sent.length;
  const hostBefore = host.sent.length;

  host.receive(JSON.stringify({ type: "ping", at: 7 }));
  assert.deepEqual(JSON.parse(host.sent.at(-1) ?? "{}"), { type: "pong", at: 7 });
  browser.receive(JSON.stringify({ type: "ping" }));
  assert.deepEqual(JSON.parse(browser.sent.at(-1) ?? "{}"), { type: "pong" });

  controller.receiveBinary(new ArrayBuffer(8));
  host.receiveBinary(new ArrayBuffer(8));
  assert.equal(browser.sent.length, browserBefore + 1);
  assert.equal(host.sent.length, hostBefore + 1);
});

test("Worker relay: a controller socket error frees its slot", () => {
  const h = harness();
  const host = h.host();
  const controller = h.controller();
  controller.receive(JSON.stringify({ type: "ctl-open", v: 1, keyId: "00", nc: "00" }));
  const peer = (JSON.parse(host.sent.at(-1) ?? "{}") as { peer?: string }).peer;

  controller.fail();
  controller.hangUp();

  const closed = host.sent
    .map((payload) => JSON.parse(payload) as { type?: string; peer?: string })
    .filter((message) => message.type === "ctl-peer-closed");
  assert.deepEqual(closed, [{ type: "ctl-peer-closed", peer }]);
});
