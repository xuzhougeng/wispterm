# Device control protocol

How one WispTerm drives the terminals of another through the relay. For setting
it up and using it, see
[Control another device](../agent-control.md#control-another-device). The
commands themselves are the JSON lines of the local control API
(`src/ctl/protocol.zig`); this page covers how they travel.

In this page the **host** is the WispTerm being controlled and the
**controller** is the `wisptermctl --remote` that controls it.

```
wisptermctl --remote ws-a … ─ /ws/controller ─ relay ─ /ws/wispterm ─ host WispTerm
```

`wisptermctl` reads the pairing file and connects by itself, one connection per
running command (`src/ctl/remote_link.zig` over
`src/platform/remote_transport_std.zig`). It needs no WispTerm on its machine.
The host runs the request (`src/ctl/remote_host.zig`) through the same
`src/ctl/dispatch.zig` that serves a local one.

The `wisptermctl` that came with older WispTerm releases instead sent the
request to the WispTerm on its own machine, which forwarded it. WispTerm still
does that for it.

## Relay envelope

The relay routes these frames by `type` and `peer` and reads nothing else. The
frame list and the relay's rules are in
[remote/README.md](../../remote/README.md#device-control).

A relay may have a key of its own (`RELAY_KEY`). Host and controller then send
it as `Authorization: Bearer <key>` when they connect, and get `401` without it.
It decides who may use the relay and is no part of the encryption below. The
host has it in `remote-relay-key`. The controller gets it with the pairing code
(field `r`) and keeps it with the target (`relayKey` in the pairing file).

`data` is standard Base64 with padding. `nc` and `nh` are lowercase hex.
`ctl-error` carries one of `bad-session`, `unsupported-version` or `busy`. A
controller treats a code it does not know as a generic failure.

## Handshake

A pairing is one random 32-byte key `K`, stored on both machines.

1. The controller sends `ctl-open` with the protocol version, a random 16-byte
   `nc`, and `keyId`, the first 8 bytes of `SHA-256(K)`, which tells the host
   which pairing to use.
2. The host picks a random 16-byte `nh` and derives the session key
   `Ks = HKDF-SHA256(ikm = K, salt = nc ‖ nh, info = "wispterm-ctl-v1")`. Its
   `ctl-open-ack` carries `nh` and, sealed with `Ks`, its device name, the
   access it grants and `instance`, a random name for this run of WispTerm.
3. The controller derives the same `Ks`. Opening the sealed part proves that the
   host holds `K`.

A host never answers an unknown `keyId`, or any `ctl-open` while
`agent-control-remote` is off. After 5 failed attempts it ignores every
`ctl-open` for 60 seconds.

## Requests and replies

Each request line is sealed with XChaCha20-Poly1305 under `Ks` with a random
24-byte nonce. The associated data is `wctl1:ack` for the handshake,
`wctl1:c2h:<seq>` for a request and `wctl1:h2c:<seq>:<part>` for a reply.

- `seq` starts at 1 and each request must be exactly one higher than the last.
  Anything else ends the session.
- A reply over 96 KiB is sent in parts. A reply may total 4 MiB.
- Several requests can be in flight on one session. Replies are matched by `seq`
  and may arrive in any order.
- A request that was sent but not answered is never sent again by the link, so a
  command cannot run twice. `wisptermctl` repeats only the reads of a wait, see
  [Lost contact](#lost-contact).

| Attempt | Result |
| --- | --- |
| The relay, or someone with the session key, reads the traffic | Sees sizes, timing, `seq` and device labels only |
| Forging a request | Fails authentication without `Ks` |
| Replaying or reordering within a session | `seq` does not match, and the session ends |
| Replaying a request from an earlier session | `nh` is new each time, so the old `Ks` does not apply |
| Reflecting a reply back as a request | The direction is part of the associated data |

The key does not protect availability. Anyone with the session key can occupy
the controller slots or disconnect the host. It also gives no forward secrecy:
someone who recorded the traffic and later obtains `K` can read it.

## Held waits

Polling across the relay several times a second would be slow and costly, so
`agent-state` and `get-text` requests may carry `waitMs` (at most 25,000) and a
condition. The host checks it every 100 ms and answers when it is met or the
time is up. The client checks the answer itself, so it also works with a host
that answers at once.

## Lost contact

A wait only reads, so when contact is lost `wisptermctl` opens a new session and
asks again, pausing 1 second at first and up to 15.

Surface ids start over in every run of WispTerm. The controller therefore
compares `instance` with the one from before, and ends the wait if it differs. A
host that sends no `instance` (WispTerm 1.52 and earlier) is asked again only if
the wait names its pane by label.

A host that does not answer the handshake is asked again every 30 seconds and at
most four times in a row, which is below the five failures that make it ignore
everyone.

## Limits

| Limit | Value |
| --- | --- |
| Controllers per host | 16 (4 if the relay or the host is WispTerm 1.51 or earlier) |
| Waits a host holds | 32 per controller, 128 in all |
| Requests for paired devices in flight on a controller instance | 32 |
| Host session with no request | Ends after 30 minutes |
| Idle controller link | Closes after 10 minutes |

## Files

Both live in the [config directory](../configuration.md) and are readable by
the owner only.

- `agent-control-peers.json` holds the pairings and their keys. `accept` lists
  the devices that may control this one; `targets` lists those it can control.
  The host looks for changes before each request, and ends the sessions of a
  device that is gone.
- `agent-control-remote.log` on the host records each session and each command
  that changes something, with the time, device, command, surface id, byte count
  and result. It never records the input itself. Sessions of
  one device less than 30 seconds apart are recorded as one.
