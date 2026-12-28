import { RemoteSession } from "../../src/server/session";
import { defineCtlScenarios, type FakeEnd } from "./ctl_scenarios";
import { defineViewerScenarios } from "./viewer_scenarios";

/** A `ws` socket as far as `RemoteSession` uses one. */
class FakeWsSocket implements FakeEnd {
  readyState = 1;
  sent: string[] = [];
  closed: { code?: number; reason?: string } | null = null;
  private listeners = new Map<string, Array<(arg?: unknown) => void>>();

  send(payload: string): void {
    if (this.readyState !== 1) throw new Error("socket is not open");
    this.sent.push(payload);
  }
  close(code?: number, reason?: string): void {
    this.closed = { code, reason };
    this.readyState = 3;
  }
  terminate(): void {
    this.readyState = 3;
  }
  ping(): void {}
  on(event: string, fn: (arg?: unknown) => void): void {
    const list = this.listeners.get(event) ?? [];
    list.push(fn);
    this.listeners.set(event, list);
  }

  receive(text: string): void {
    for (const fn of this.listeners.get("message") ?? []) fn(Buffer.from(text, "utf8"));
  }
  hangUp(): void {
    this.readyState = 3;
    for (const fn of this.listeners.get("close") ?? []) fn();
  }
}

function harness() {
  const session = new RemoteSession("ctl-test");
  return {
    host() {
      const socket = new FakeWsSocket();
      session.attachWispTerm(socket as never);
      return socket;
    },
    browser() {
      const socket = new FakeWsSocket();
      session.attachBrowser(socket as never);
      return socket;
    },
    controller(device = "") {
      const socket = new FakeWsSocket();
      session.attachController(socket as never, device);
      return socket;
    },
    admit: (device?: string | null) => session.admitController(device),
  };
}

defineCtlScenarios("Node relay", harness);
defineViewerScenarios("Node relay", harness);
