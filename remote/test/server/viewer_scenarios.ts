// When WispTerm is told that somebody watches, written once and run against
// both relay implementations, like `ctl_scenarios.ts`.

import test from "node:test";
import assert from "node:assert/strict";

import type { FakeEnd, Harness } from "./ctl_scenarios";

/** What the relay told this WispTerm connection, oldest first. */
export function viewerNotices(host: FakeEnd): unknown[] {
  return host.sent
    .map((payload) => JSON.parse(payload) as { type?: string; watching?: unknown })
    .filter((message) => message.type === "viewers")
    .map((message) => message.watching);
}

export function defineViewerScenarios(label: string, makeHarness: () => Harness): void {
  test(`${label}: WispTerm hears when the first browser comes and the last one goes`, () => {
    const h = makeHarness();
    const host = h.host();
    assert.deepEqual(viewerNotices(host), [false]);

    const first = h.browser();
    const second = h.browser();
    assert.deepEqual(viewerNotices(host), [false, true]);

    first.hangUp();
    assert.deepEqual(viewerNotices(host), [false, true]);
    second.hangUp();
    assert.deepEqual(viewerNotices(host), [false, true, false]);
  });

  test(`${label}: a WispTerm that connects while somebody watches just streams`, () => {
    const h = makeHarness();
    const browser = h.browser();
    assert.deepEqual(viewerNotices(h.host()), []);

    // The next connection knows nothing of what the last one was told.
    browser.hangUp();
    assert.deepEqual(viewerNotices(h.host()), [false]);
  });

  test(`${label}: a controller is not a viewer`, () => {
    const h = makeHarness();
    const host = h.host();
    h.controller().hangUp();
    assert.deepEqual(viewerNotices(host), [false]);
  });
}
