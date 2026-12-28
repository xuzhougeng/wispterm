import test from "node:test";
import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import type { WebSocket } from "ws";

import { DEFAULT_MAX_SESSIONS, SESSION_IDLE_MS, SessionRegistry, parseMaxSessions } from "../../src/server/session_registry.js";

class FakeSocket extends EventEmitter {
  readyState = 1;
  send(): void {}
  close(): void {}
}

function socket(): FakeSocket & WebSocket {
  return new FakeSocket() as unknown as FakeSocket & WebSocket;
}

const keys = (registry: SessionRegistry): string[] => registry.list().map(({ key }) => key);

test("session registry: a session is forgotten once nobody has used it for a while", () => {
  let now = 0;
  const registry = new SessionRegistry(10, () => now);
  const session = registry.acquire("a")!;
  assert.equal(registry.acquire("a"), session);

  const host = socket();
  session.attachWispTerm(host);
  registry.sweep();
  now += SESSION_IDLE_MS * 2;
  registry.sweep();
  assert.deepEqual(keys(registry), ["a"], "in use");

  host.emit("close");
  registry.sweep();
  now += SESSION_IDLE_MS - 1;
  registry.sweep();
  assert.deepEqual(keys(registry), ["a"], "it may come back");
  now += 1;
  registry.sweep();
  assert.deepEqual(keys(registry), []);
});

test("session registry: whoever is connected or waiting keeps the session", () => {
  let now = 0;
  const registry = new SessionRegistry(10, () => now);
  registry.acquire("browser")!.attachBrowser(socket());
  registry.acquire("controller")!.attachController(socket(), "laptop");
  const unsubscribe = registry.acquire("listener")!.onLayout(() => {});
  registry.sweep();
  now += SESSION_IDLE_MS;
  registry.sweep();
  assert.deepEqual(keys(registry), ["browser", "controller", "listener"]);

  unsubscribe();
  registry.sweep();
  now += SESSION_IDLE_MS;
  registry.sweep();
  assert.deepEqual(keys(registry), ["browser", "controller"]);
});

test("session registry: a full one makes room by dropping the longest idle session", () => {
  let now = 0;
  const registry = new SessionRegistry(2, () => now);
  registry.acquire("old");
  registry.sweep();
  now += 1;
  registry.acquire("new");
  registry.sweep();

  const third = registry.acquire("third")!;
  assert.deepEqual(keys(registry), ["new", "third"]);

  third.attachWispTerm(socket());
  registry.acquire("new")!.attachWispTerm(socket());
  assert.equal(registry.acquire("fourth"), null);
  assert.deepEqual(registry.connected().map(({ key }) => key), ["new", "third"]);
});

test("session registry: RELAY_MAX_SESSIONS", () => {
  assert.equal(parseMaxSessions(undefined), DEFAULT_MAX_SESSIONS);
  assert.equal(parseMaxSessions(" "), DEFAULT_MAX_SESSIONS);
  assert.equal(parseMaxSessions("20"), 20);
  for (const bad of ["0", "-1", "1.5", "many", "1e3"]) assert.equal(parseMaxSessions(bad), null, bad);
});

test("session registry: the WeChat bridge watches its target, also one that comes later", () => {
  const registry = new SessionRegistry();
  const notices = (key: string): boolean[] => {
    const heard: boolean[] = [];
    const host = socket();
    host.send = ((payload: string) => {
      const message = JSON.parse(payload) as { type?: string; watching?: boolean };
      if (message.type === "viewers") heard.push(message.watching === true);
    }) as never;
    registry.acquire(key)!.attachWispTerm(host);
    return heard;
  };

  const a = notices("a");
  registry.setBridge({ enabled: true, target: "" });
  assert.deepEqual(a, [false, true], "no target yet: it may be any of them");
  registry.setBridge({ enabled: true, target: "b" });
  assert.deepEqual(a, [false, true, false]);
  assert.deepEqual(notices("b"), [], "streams from the start");
  registry.setBridge({ enabled: false, target: "b" });
  assert.deepEqual(notices("b"), [false]);
});
