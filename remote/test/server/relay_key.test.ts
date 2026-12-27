import test from "node:test";
import assert from "node:assert/strict";

import { RELAY_KEY_MAX_LEN, RELAY_KEY_MIN_LEN, relayKeyAccepts, relayKeyProblem } from "../../src/server/relay_key.js";

const key = "0123456789abcdef";

test("relay key: without one the relay is open", () => {
  for (const none of [undefined, "", "  \n"]) {
    assert.equal(relayKeyProblem(none), null);
    assert.equal(relayKeyAccepts(none, undefined), true);
    assert.equal(relayKeyAccepts(none, "Bearer whatever"), true);
  }
});

test("relay key: only the exact key is accepted", () => {
  assert.equal(relayKeyAccepts(key, `Bearer ${key}`), true);
  assert.equal(relayKeyAccepts(` ${key}\n`, `bearer  ${key} `), true);
  for (const wrong of [undefined, null, "", "Bearer", "Bearer ", key, `Bearer ${key}0`, `Bearer ${key.slice(1)}`, `Bearer ${key.toUpperCase()}`]) {
    assert.equal(relayKeyAccepts(key, wrong), false, String(wrong));
  }
});

test("relay key: one that no client can send closes the relay rather than opening it", () => {
  for (const bad of ["x".repeat(RELAY_KEY_MIN_LEN - 1), "x".repeat(RELAY_KEY_MAX_LEN + 1), "sixteen or more, spaced", "\"quoted-and-long-enough\"", "口令口令口令口令口令口令口令口令"]) {
    assert.notEqual(relayKeyProblem(bad), null, bad);
    assert.equal(relayKeyAccepts(bad, `Bearer ${bad}`), false, bad);
  }
  assert.equal(relayKeyProblem("x".repeat(RELAY_KEY_MAX_LEN)), null);
});
