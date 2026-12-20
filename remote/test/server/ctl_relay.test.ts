import test from "node:test";
import assert from "node:assert/strict";

import {
  CLOSE_FRAME_TOO_LARGE,
  CLOSE_TRY_AGAIN_LATER,
  CTL_MAX_CONTROLLERS,
  CTL_MAX_DEVICE_LEN,
  CTL_MAX_FRAME_BYTES,
  CtlRelay,
  exceedsFrameLimit,
  normalizeDevice,
} from "../../src/server/ctl_relay";

type Sock = { name: string; sent: string[]; closed: { code: number; reason: string } | null };

function sock(name: string): Sock {
  return { name, sent: [], closed: null };
}

function setup(ids?: string[]) {
  const state = { hostUp: true, host: [] as string[] };
  const queue = ids ? [...ids] : null;
  const relay = new CtlRelay<Sock>(
    {
      hostConnected: () => state.hostUp,
      sendToHost: (payload) => {
        if (!state.hostUp) return false;
        state.host.push(payload);
        return true;
      },
      sendTo: (socket, payload) => {
        socket.sent.push(payload);
        return true;
      },
      close: (socket, code, reason) => {
        socket.closed = { code, reason };
      },
    },
    queue ? () => queue.shift() ?? "exhausted" : undefined,
  );
  return { relay, state };
}

test("exceedsFrameLimit counts UTF-8 bytes, not UTF-16 units", () => {
  assert.equal(exceedsFrameLimit(""), false);
  assert.equal(exceedsFrameLimit("a".repeat(CTL_MAX_FRAME_BYTES)), false);
  assert.equal(exceedsFrameLimit("a".repeat(CTL_MAX_FRAME_BYTES + 1)), true);

  // "é" is one unit and two bytes; "中" is one unit and three bytes.
  assert.equal(exceedsFrameLimit("é".repeat(CTL_MAX_FRAME_BYTES / 2)), false);
  assert.equal(exceedsFrameLimit("é".repeat(CTL_MAX_FRAME_BYTES / 2 + 1)), true);
  const threeByte = Math.floor(CTL_MAX_FRAME_BYTES / 3);
  assert.equal(exceedsFrameLimit("中".repeat(threeByte)), false);
  assert.equal(exceedsFrameLimit("中".repeat(threeByte + 1)), true);
  // An astral character is two units and four bytes.
  assert.equal(exceedsFrameLimit("😀".repeat(CTL_MAX_FRAME_BYTES / 4)), false);
  assert.equal(exceedsFrameLimit("😀".repeat(CTL_MAX_FRAME_BYTES / 4 + 1)), true);
});

test("normalizeDevice trims, bounds and rejects control characters", () => {
  assert.equal(normalizeDevice(undefined), "");
  assert.equal(normalizeDevice(null), "");
  assert.equal(normalizeDevice("   "), "");
  assert.equal(normalizeDevice(" ws-a "), "ws-a");
  assert.equal(normalizeDevice("a".repeat(CTL_MAX_DEVICE_LEN)), "a".repeat(CTL_MAX_DEVICE_LEN));
  assert.equal(normalizeDevice("a".repeat(CTL_MAX_DEVICE_LEN + 1)), null);
  assert.equal(normalizeDevice("tab\there"), null);
  assert.equal(normalizeDevice("del\x7f"), null);
  assert.equal(normalizeDevice("nul\0"), null);
});

test("peer ids are 8 lowercase hex characters and distinct", () => {
  const { relay } = setup();
  const peers = new Set<string>();
  for (let i = 0; i < CTL_MAX_CONTROLLERS; i += 1) {
    const peer = relay.add(sock(`c${i}`), "");
    assert.match(peer ?? "", /^[0-9a-f]{8}$/);
    peers.add(peer ?? "");
  }
  assert.equal(peers.size, CTL_MAX_CONTROLLERS);
});

test("a colliding peer id is drawn again", () => {
  const { relay } = setup(["aaaaaaaa", "aaaaaaaa", "aaaaaaaa", "bbbbbbbb"]);
  assert.equal(relay.add(sock("first"), "one"), "aaaaaaaa");
  assert.equal(relay.add(sock("second"), "two"), "bbbbbbbb");
  assert.deepEqual(relay.controllers(), [
    { peer: "aaaaaaaa", device: "one" },
    { peer: "bbbbbbbb", device: "two" },
  ]);
});

test("add closes the socket instead of registering it when the session is full", () => {
  const { relay, state } = setup();
  for (let i = 0; i < CTL_MAX_CONTROLLERS; i += 1) relay.add(sock(`c${i}`), "");
  assert.equal(relay.isFull(), true);

  const extra = sock("extra");
  assert.equal(relay.add(extra, ""), null);
  assert.deepEqual(extra.closed, { code: CLOSE_TRY_AGAIN_LATER, reason: "too many controllers" });
  assert.equal(relay.controllers().length, CTL_MAX_CONTROLLERS);

  // Its messages are ignored: it was never given a peer id.
  relay.handleControllerMessage(extra, JSON.stringify({ type: "ctl-open" }));
  relay.handleControllerMessage(extra, JSON.stringify({ type: "ping" }));
  assert.deepEqual(extra.sent, []);
  assert.deepEqual(state.host, []);
});

test("remove tells WispTerm once and frees the slot", () => {
  const { relay, state } = setup(["aaaaaaaa"]);
  const controller = sock("c");
  relay.add(controller, "");

  relay.remove(controller);
  relay.remove(controller);
  relay.remove(sock("never-added"));

  assert.deepEqual(state.host, ['{"type":"ctl-peer-closed","peer":"aaaaaaaa"}']);
  assert.deepEqual(relay.controllers(), []);
});

test("remove while WispTerm is away still frees the slot", () => {
  const { relay, state } = setup();
  const controller = sock("c");
  relay.add(controller, "");
  state.hostUp = false;

  relay.remove(controller);

  assert.deepEqual(state.host, []);
  assert.equal(relay.controllers().length, 0);
});

test("the stamped frame keeps the controller's fields and their order", () => {
  const { relay, state } = setup(["a1b2c3d4"]);
  const controller = sock("c");
  relay.add(controller, "");

  relay.handleControllerMessage(
    controller,
    '{"type":"ctl-open","v":1,"keyId":"630dcd2966c43366","nc":"11111111111111111111111111111111"}',
  );
  relay.handleControllerMessage(controller, '{"type":"ctl-req","peer":"spoofed0","seq":9007199254740991,"data":"QUJD"}');

  assert.deepEqual(state.host, [
    '{"type":"ctl-open","v":1,"keyId":"630dcd2966c43366","nc":"11111111111111111111111111111111","peer":"a1b2c3d4"}',
    '{"type":"ctl-req","peer":"a1b2c3d4","seq":9007199254740991,"data":"QUJD"}',
  ]);
});

test("a frame that only fits before the peer id is stamped is refused", () => {
  const { relay, state } = setup(["a1b2c3d4"]);
  const controller = sock("c");
  relay.add(controller, "");

  const envelope = '{"type":"ctl-req","seq":1,"data":""}'.length;
  const frame = JSON.stringify({ type: "ctl-req", seq: 1, data: "A".repeat(CTL_MAX_FRAME_BYTES - envelope) });
  assert.equal(frame.length, CTL_MAX_FRAME_BYTES);

  relay.handleControllerMessage(controller, frame);

  assert.deepEqual(state.host, []);
  assert.deepEqual(controller.closed, { code: CLOSE_FRAME_TOO_LARGE, reason: "frame too large" });
});

test("routeFromHost claims every ctl type and nothing else", () => {
  const { relay } = setup(["a1b2c3d4"]);
  const controller = sock("c");
  relay.add(controller, "");
  const route = (message: Record<string, unknown>): boolean => relay.routeFromHost(JSON.stringify(message), message);

  assert.equal(route({ type: "layout", tabs: [] }), false);
  assert.equal(route({ type: "output-bytes", data: "00" }), false);
  assert.equal(route({ type: "open-ai-agent-result", requestId: "r", status: "opened" }), false);
  assert.equal(route({}), false);
  assert.equal(route({ type: 5 }), false);

  assert.equal(route({ type: "ctl-res", peer: "a1b2c3d4", seq: 1, part: 0, last: true, data: "" }), true);
  assert.equal(route({ type: "ctl-res", peer: "unknown0", seq: 1, part: 0, last: true, data: "" }), true);
  assert.equal(route({ type: "ctl-open", peer: "a1b2c3d4" }), true);
  assert.equal(route({ type: "ctl-something-new", peer: "a1b2c3d4" }), true);

  assert.equal(controller.sent.filter((payload) => payload.includes("ctl-")).length, 1);
});

test("notifyHostStatus reaches every controller", () => {
  const { relay } = setup();
  const a = sock("a");
  const b = sock("b");
  relay.add(a, "");
  relay.add(b, "");

  relay.notifyHostStatus(false);

  for (const socket of [a, b]) {
    assert.equal(socket.sent.at(-1), '{"type":"peer-status","wisptermConnected":false}');
  }
});
