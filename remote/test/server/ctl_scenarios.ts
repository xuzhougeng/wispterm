// Device-control relay behaviour, written once and run against both relay
// implementations (Node `RemoteSession`, Worker `WorkerRelaySession`). Each
// test file supplies a harness that wraps its own kind of fake socket.

import test from "node:test";
import assert from "node:assert/strict";

import { CTL_MAX_CONTROLLERS, CTL_MAX_FRAME_BYTES, type ControllerAdmission } from "../../src/server/ctl_relay";

/** The far end of one fake socket. */
export type FakeEnd = {
  /** Payloads the relay sent to this socket, oldest first. */
  sent: string[];
  /** Set once the relay closes the socket. */
  closed: { code?: number; reason?: string } | null;
  /** The far end sends one text message. */
  receive(text: string): void;
  /** The far end goes away. */
  hangUp(): void;
};

export type Harness = {
  host(): FakeEnd;
  browser(): FakeEnd;
  controller(device?: string): FakeEnd;
  admit(device?: string | null): ControllerAdmission;
};

const OPEN = { type: "ctl-open", v: 1, keyId: "630dcd2966c43366", nc: "11111111111111111111111111111111" };

function messages(end: FakeEnd): Array<Record<string, unknown>> {
  return end.sent.map((payload) => JSON.parse(payload) as Record<string, unknown>);
}

function ctlMessages(end: FakeEnd): Array<Record<string, unknown>> {
  return messages(end).filter((m) => typeof m.type === "string" && m.type.startsWith("ctl-"));
}

function last(end: FakeEnd): Record<string, unknown> {
  return JSON.parse(end.sent.at(-1) ?? "{}") as Record<string, unknown>;
}

/** Open a control session from `controller` and return the peer id the relay gave it. */
function peerOf(host: FakeEnd, controller: FakeEnd): string {
  const before = host.sent.length;
  controller.receive(JSON.stringify(OPEN));
  assert.equal(host.sent.length, before + 1, "ctl-open should reach WispTerm");
  const peer = last(host).peer;
  assert.equal(typeof peer, "string");
  return peer as string;
}

export function defineCtlScenarios(label: string, makeHarness: () => Harness): void {
  test(`${label}: a controller learns on connect whether WispTerm is there`, () => {
    const h = makeHarness();
    const early = h.controller();
    assert.deepEqual(messages(early), [{ type: "peer-status", wisptermConnected: false }]);

    h.host();
    assert.deepEqual(last(early), { type: "peer-status", wisptermConnected: true });

    const late = h.controller();
    assert.deepEqual(messages(late), [{ type: "peer-status", wisptermConnected: true }]);
  });

  test(`${label}: ctl-open and ctl-req reach WispTerm stamped with the connection's peer id`, () => {
    const h = makeHarness();
    const host = h.host();
    const controller = h.controller("laptop-b");
    const sentBefore = host.sent.length;

    controller.receive(JSON.stringify(OPEN));
    controller.receive(JSON.stringify({ type: "ctl-req", seq: 1, data: "c2VhbGVk" }));

    const [open, req] = messages(host).slice(sentBefore);
    assert.match(String(open?.peer), /^[0-9a-f]{8}$/);
    assert.deepEqual(open, { ...OPEN, peer: open?.peer });
    // Every other field passes through untouched: the relay cannot read them.
    assert.deepEqual(req, { type: "ctl-req", seq: 1, data: "c2VhbGVk", peer: open?.peer });
  });

  test(`${label}: a controller cannot speak as another peer`, () => {
    const h = makeHarness();
    const host = h.host();
    const victim = h.controller();
    const attacker = h.controller();
    const victimPeer = peerOf(host, victim);

    attacker.receive(JSON.stringify({ type: "ctl-req", peer: victimPeer, seq: 2, data: "eA==" }));

    const forwarded = last(host);
    assert.equal(forwarded.type, "ctl-req");
    assert.notEqual(forwarded.peer, victimPeer);
    assert.equal(forwarded.peer, peerOf(host, attacker));
  });

  test(`${label}: a reply goes only to the controller it names, never to browsers`, () => {
    const h = makeHarness();
    const host = h.host();
    const browser = h.browser();
    const first = h.controller();
    const second = h.controller();
    const firstPeer = peerOf(host, first);
    const secondPeer = peerOf(host, second);
    assert.notEqual(firstPeer, secondPeer);
    const browserBefore = browser.sent.length;

    const ack = { type: "ctl-open-ack", peer: firstPeer, nh: "22222222222222222222222222222222", data: "YWNr" };
    const res = { type: "ctl-res", peer: secondPeer, seq: 1, part: 0, last: true, data: "cmVz" };
    const err = { type: "ctl-error", peer: firstPeer, seq: 3, code: "bad-session" };
    host.receive(JSON.stringify(ack));
    host.receive(JSON.stringify(res));
    host.receive(JSON.stringify(err));

    assert.deepEqual(ctlMessages(first), [ack, err]);
    assert.deepEqual(ctlMessages(second), [res]);
    assert.equal(browser.sent.length, browserBefore);
  });

  test(`${label}: a reply for an unknown peer is dropped`, () => {
    const h = makeHarness();
    const host = h.host();
    const browser = h.browser();
    const controller = h.controller();
    peerOf(host, controller);
    const browserBefore = browser.sent.length;

    host.receive(JSON.stringify({ type: "ctl-res", peer: "ffffffff", seq: 1, part: 0, last: true, data: "" }));
    host.receive(JSON.stringify({ type: "ctl-res", seq: 1, part: 0, last: true, data: "" }));
    host.receive(JSON.stringify({ type: "ctl-res", peer: 7, seq: 1, part: 0, last: true, data: "" }));

    assert.deepEqual(ctlMessages(controller), []);
    assert.equal(browser.sent.length, browserBefore);
  });

  test(`${label}: WispTerm cannot send controller-side or unknown ctl types to anyone`, () => {
    const h = makeHarness();
    const host = h.host();
    const browser = h.browser();
    const controller = h.controller();
    const peer = peerOf(host, controller);
    const browserBefore = browser.sent.length;

    host.receive(JSON.stringify({ ...OPEN, peer }));
    host.receive(JSON.stringify({ type: "ctl-req", peer, seq: 1, data: "" }));
    host.receive(JSON.stringify({ type: "ctl-peer-closed", peer }));
    host.receive(JSON.stringify({ type: "ctl-future", peer }));

    assert.deepEqual(ctlMessages(controller), []);
    assert.equal(browser.sent.length, browserBefore);
  });

  test(`${label}: a controller can send nothing but ctl-open and ctl-req`, () => {
    const h = makeHarness();
    const host = h.host();
    const other = h.controller();
    const controller = h.controller();
    const otherPeer = peerOf(host, other);
    const hostBefore = host.sent.length;
    const otherBefore = other.sent.length;

    controller.receive(JSON.stringify({ type: "input-bytes", surfaceId: "s1", encoding: "hex", data: "0d" }));
    controller.receive(JSON.stringify({ type: "ctl-peer-closed", peer: otherPeer }));
    controller.receive(JSON.stringify({ type: "ctl-res", peer: otherPeer, seq: 1, part: 0, last: true, data: "" }));
    controller.receive(JSON.stringify({ type: "ctl-open-ack", peer: otherPeer, nh: "00", data: "" }));
    controller.receive(JSON.stringify({ type: "layout", tabs: [] }));
    controller.receive("not json");
    controller.receive("[1,2,3]");
    controller.receive("null");

    assert.equal(host.sent.length, hostBefore);
    assert.equal(other.sent.length, otherBefore);
    assert.equal(controller.closed, null);
  });

  test(`${label}: a browser cannot send ctl frames`, () => {
    const h = makeHarness();
    const host = h.host();
    const browser = h.browser();
    const hostBefore = host.sent.length;

    browser.receive(JSON.stringify(OPEN));
    browser.receive(JSON.stringify({ type: "ctl-req", seq: 1, data: "" }));

    assert.equal(host.sent.length, hostBefore);
  });

  test(`${label}: WispTerm hears ctl-peer-closed when a controller leaves`, () => {
    const h = makeHarness();
    const host = h.host();
    const staying = h.controller();
    const leaving = h.controller();
    const stayingPeer = peerOf(host, staying);
    const leavingPeer = peerOf(host, leaving);
    const hostBefore = host.sent.length;

    leaving.hangUp();
    leaving.hangUp();

    assert.deepEqual(messages(host).slice(hostBefore), [{ type: "ctl-peer-closed", peer: leavingPeer }]);

    // The id is gone: a late reply for it is dropped, the other peer still works.
    host.receive(JSON.stringify({ type: "ctl-res", peer: leavingPeer, seq: 1, part: 0, last: true, data: "" }));
    host.receive(JSON.stringify({ type: "ctl-res", peer: stayingPeer, seq: 1, part: 0, last: true, data: "" }));
    assert.equal(ctlMessages(leaving).length, 0);
    assert.equal(ctlMessages(staying).length, 1);
  });

  test(`${label}: a session admits ${CTL_MAX_CONTROLLERS} controllers and refuses the next with 429`, () => {
    const h = makeHarness();
    h.host();
    const controllers: FakeEnd[] = [];
    for (let i = 0; i < CTL_MAX_CONTROLLERS; i += 1) {
      assert.deepEqual(h.admit(`device-${i}`), { ok: true, device: `device-${i}` });
      controllers.push(h.controller(`device-${i}`));
    }

    assert.deepEqual(h.admit("one-too-many"), { ok: false, status: 429, error: "too many controllers" });

    // An upgrade that slips past the admission check is closed, not served.
    const extra = h.controller("one-too-many");
    assert.equal(extra.closed?.code, 1013);
    assert.deepEqual(extra.sent, []);

    controllers[0]?.hangUp();
    assert.deepEqual(h.admit("replacement"), { ok: true, device: "replacement" });
  });

  test(`${label}: an unusable device name is refused with 400`, () => {
    const h = makeHarness();
    assert.deepEqual(h.admit(null), { ok: true, device: "" });
    assert.deepEqual(h.admit("  laptop-b  "), { ok: true, device: "laptop-b" });
    assert.deepEqual(h.admit("书房的电脑"), { ok: true, device: "书房的电脑" });
    assert.deepEqual(h.admit("x".repeat(65)), { ok: false, status: 400, error: "invalid device name" });
    assert.deepEqual(h.admit("line\nbreak"), { ok: false, status: 400, error: "invalid device name" });
  });

  test(`${label}: controllers follow WispTerm going away and coming back`, () => {
    const h = makeHarness();
    const host = h.host();
    const controller = h.controller();
    peerOf(host, controller);

    host.hangUp();
    assert.deepEqual(last(controller), { type: "peer-status", wisptermConnected: false });

    // A request sent while WispTerm is away is answered at once instead of
    // being left to time out.
    const before = controller.sent.length;
    controller.receive(JSON.stringify({ type: "ctl-req", seq: 2, data: "" }));
    assert.deepEqual(messages(controller).slice(before), [{ type: "peer-status", wisptermConnected: false }]);

    const back = h.host();
    assert.deepEqual(last(controller), { type: "peer-status", wisptermConnected: true });
    controller.receive(JSON.stringify(OPEN));
    assert.equal(last(back).type, "ctl-open");
  });

  test(`${label}: a replaced WispTerm reads as offline, then online`, () => {
    const h = makeHarness();
    const first = h.host();
    const controller = h.controller();
    peerOf(first, controller);
    const before = controller.sent.length;

    const second = h.host();

    assert.deepEqual(messages(controller).slice(before), [
      { type: "peer-status", wisptermConnected: false },
      { type: "peer-status", wisptermConnected: true },
    ]);
    // The old connection's late close must not mark the new one offline.
    first.hangUp();
    assert.deepEqual(last(controller), { type: "peer-status", wisptermConnected: true });
    controller.receive(JSON.stringify(OPEN));
    assert.equal(last(second).type, "ctl-open");
  });

  test(`${label}: an oversized controller frame closes that controller`, () => {
    const h = makeHarness();
    const host = h.host();
    const controller = h.controller();
    const peer = peerOf(host, controller);
    const hostBefore = host.sent.length;

    // The largest frame that still fits once the relay has stamped the peer id.
    const envelope = JSON.stringify({ type: "ctl-req", seq: 1, data: "", peer }).length;
    const fits = { type: "ctl-req", seq: 1, data: "A".repeat(CTL_MAX_FRAME_BYTES - envelope) };
    controller.receive(JSON.stringify(fits));
    assert.equal(host.sent.length, hostBefore + 1);
    assert.equal(host.sent.at(-1)?.length, CTL_MAX_FRAME_BYTES);
    assert.equal(controller.closed, null);

    const tooBig = { type: "ctl-req", seq: 2, data: `${fits.data}A` };
    controller.receive(JSON.stringify(tooBig));
    assert.equal(host.sent.length, hostBefore + 1);
    assert.equal(controller.closed?.code, 1009);
  });

  test(`${label}: an oversized reply is dropped`, () => {
    const h = makeHarness();
    const host = h.host();
    const controller = h.controller();
    const peer = peerOf(host, controller);

    const envelope = JSON.stringify({ type: "ctl-res", peer, seq: 1, part: 0, last: true, data: "" }).length;
    const reply = (extra: number): string =>
      JSON.stringify({
        type: "ctl-res",
        peer,
        seq: 1,
        part: 0,
        last: true,
        data: "A".repeat(CTL_MAX_FRAME_BYTES - envelope + extra),
      });

    host.receive(reply(1));
    assert.equal(ctlMessages(controller).length, 0);
    host.receive(reply(0));
    assert.equal(ctlMessages(controller).length, 1);
    // Forwarded byte for byte.
    assert.equal(controller.sent.at(-1), reply(0));
  });

  test(`${label}: a controller's ping is answered`, () => {
    const h = makeHarness();
    const host = h.host();
    const controller = h.controller();
    const hostBefore = host.sent.length;

    controller.receive(JSON.stringify({ type: "ping", at: 42 }));
    assert.deepEqual(last(controller), { type: "pong", at: 42 });
    controller.receive(JSON.stringify({ type: "ping" }));
    assert.deepEqual(last(controller), { type: "pong" });
    assert.equal(host.sent.length, hostBefore);
  });

  test(`${label}: the existing browser channel is unchanged by a controller`, () => {
    const h = makeHarness();
    const host = h.host();
    const browser = h.browser();
    const controller = h.controller();
    const controllerBefore = controller.sent.length;

    host.receive(JSON.stringify({ type: "output-bytes", surfaceId: "s1", encoding: "hex", data: "6869" }));
    assert.deepEqual(last(browser), { type: "output-bytes", surfaceId: "s1", encoding: "hex", data: "6869" });

    browser.receive(JSON.stringify({ type: "input-bytes", surfaceId: "s1", encoding: "hex", data: "0d" }));
    assert.deepEqual(last(host), { type: "input-bytes", surfaceId: "s1", encoding: "hex", data: "0d" });

    // Terminal output is not copied to controllers.
    assert.equal(controller.sent.length, controllerBefore);
  });
}
