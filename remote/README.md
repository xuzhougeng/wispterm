# WispTerm Remote Console

Relay server for WispTerm remote access. Provides:

- Single-user login API.
- Signed login cookie.
- Static `xterm.js` browser console.
- WebSocket relay between WispTerm and one or more browsers.
- Browser input forwarding after the session is paired.

The browser mirrors WispTerm tabs and split panels from layout snapshots, then
routes input back to the selected surface.

## Deployment Options

Two parallel deployment targets are supported. Pick either one — they share
the same client (`src/client/`), the same routes, and the same on-the-wire
protocol, so the WispTerm client and browser behave identically.

| Option            | Runtime                | TLS / Routing                                        | State                           |
|-------------------|------------------------|------------------------------------------------------|---------------------------------|
| Cloudflare        | Cloudflare Workers     | Cloudflare-managed domain                            | Durable Object per session key  |
| Docker            | Node.js in a container | Platform-managed HTTPS, *or* your own nginx in front | In-memory map per session key   |

Both can be served on the same domain — just point DNS at whichever one you
want active. The Docker variant does **not** persist relay state across
container restarts; the WispTerm client reconnects and re-sends layout, so
this is harmless in practice.

---

## Option A — Cloudflare Workers

Install dependencies:

```powershell
npm install
```

Create a local Wrangler config from the example:

```powershell
Copy-Item .\wrangler.toml.example .\wrangler.toml
```

For deployment to your custom domain, uncomment and set this route in the local
`wrangler.toml`:

```toml
[[routes]]
pattern = "remote.example.com"
custom_domain = true
```

Set Worker secrets:

```powershell
wrangler secret put ADMIN_USERNAME
wrangler secret put ADMIN_PASSWORD_HASH
wrangler secret put SESSION_SIGNING_SECRET
wrangler secret put RELAY_KEY                # recommended, see "Keep others off your relay"
```

`ADMIN_PASSWORD_HASH` currently uses:

```text
sha256:<lowercase-hex-sha256-of-password>
```

On Linux, generate it without adding a newline or losing backslashes:

```bash
IFS= read -r -s -p "Admin password: " PW; echo
printf '%s' "$PW" | sha256sum | awk '{print "sha256:" $1}'
unset PW
```

Build and deploy:

```powershell
npm run build
wrangler deploy
```

---

## Option B — Docker

Same login/relay logic as the Cloudflare Worker, packaged as a Node.js
container. TLS is **not** done in-process — something in front of the
container has to terminate HTTPS.

At runtime the container needs three secrets — same format as the Worker:

| Variable                  | Format / how to generate                                                |
|---------------------------|-------------------------------------------------------------------------|
| `ADMIN_USERNAME`          | plain string                                                            |
| `ADMIN_PASSWORD_HASH`     | `sha256:<hex>` — `printf '%s' "$PW" \| sha256sum`                       |
| `SESSION_SIGNING_SECRET`  | random — `openssl rand -hex 32`                                         |

Two more are optional:

| Variable                  | Meaning                                                                 |
|---------------------------|-------------------------------------------------------------------------|
| `RELAY_KEY`               | Only clients with this key may use the relay — `openssl rand -hex 32`. Recommended for any relay on the internet, see [Keep others off your relay](#keep-others-off-your-relay) |
| `RELAY_MAX_SESSIONS`      | Session keys in use at the same time, 1000 by default. A new one beyond that is answered `503` |

How those reach the container depends on which sub-path you take.

### B1 — Build locally, push to a registry, host pulls

For container hosts that pull images from Docker Hub / GHCR / etc. and provide
their own HTTPS + port forwarding. The build runs on your machine; the host
only sees the published image.

```bash
# Replace <user>/<image> with your registry path.
docker build -t <user>/wispterm-remote:0.1.0 -t <user>/wispterm-remote:latest .

docker push <user>/wispterm-remote:0.1.0
docker push <user>/wispterm-remote:latest
```

If your host architecture might differ from your build machine, build
multi-arch instead:

```bash
docker buildx build \
  --platform linux/amd64,linux/arm64 \
  -t <user>/wispterm-remote:0.1.0 \
  --push .
```

Then in the host's control panel:

- Point the service at `<user>/wispterm-remote:<tag>`.
- Set the env vars from the table above (in the host's secret/env UI — do
  **not** bake them into the image).
- Forward the host's public HTTPS port to container port `8787`.

The image already exposes `8787` and listens on `0.0.0.0`, so no extra
configuration is needed.

### B2 — VPS / self-hosted with docker compose + nginx

For when you run the box yourself. `docker-compose.yml` and
`nginx.conf.example` are wired up for this:

```bash
cp .env.example .env && $EDITOR .env   # fill in the three secrets
docker compose up -d --build           # binds 127.0.0.1:8787
```

Then put nginx in front (see `nginx.conf.example` — covers HTTP→HTTPS
redirect, TLS, and the WebSocket upgrade headers needed for `/ws/*`):

```bash
sudo cp nginx.conf.example /etc/nginx/sites-available/wispterm-remote
sudo $EDITOR /etc/nginx/sites-available/wispterm-remote   # set server_name + cert paths
sudo ln -s /etc/nginx/sites-available/wispterm-remote /etc/nginx/sites-enabled/
sudo nginx -t && sudo systemctl reload nginx
```

Update with `git pull && docker compose up -d --build`.

### Local development without Docker

```bash
npm install
npm run dev          # static client (Vite, port 5173)
ADMIN_USERNAME=admin \
ADMIN_PASSWORD_HASH=sha256:... \
SESSION_SIGNING_SECRET=$(openssl rand -hex 32) \
REMOTE_COOKIE_SECURE=false \
npm run dev:server   # relay server, port 8787
```

For a local all-in-one mock login, build and run the Node relay with built-in
development credentials:

```bash
npm run dev:mock
# Open http://127.0.0.1:8787
# username: admin
# password: password
```

`dev:mock` only fills missing local environment variables for this command.
Production starts must still provide real `ADMIN_USERNAME`,
`ADMIN_PASSWORD_HASH`, and `SESSION_SIGNING_SECRET` values.

Set `REMOTE_COOKIE_SECURE=false` only for plain-HTTP local testing —
production must keep cookies marked `Secure` and front the server with HTTPS.

---

## Keep others off your relay

Without a `RELAY_KEY`, anyone who knows the address can connect their own
computers through your relay and use your traffic. They cannot reach your
terminals that way, but you pay for it. With one, `/ws/wispterm` and
`/ws/controller` answer `401` to a client that does not send the key, before any
connection is opened or anything is forwarded. The browser console does not need
it: it has the admin login.

1. Make a key and set it as `RELAY_KEY` (in `.env`, in your host's environment
   settings, or with `wrangler secret put RELAY_KEY`), then restart the relay:

   ```bash
   openssl rand -hex 32
   ```

   It must be 16 to 256 printable ASCII characters, without spaces or double
   quotes. The Node server does not start with an invalid one, and the Worker
   refuses every client. At start the Node server logs whether a key is
   required.
2. On each computer that shares its WispTerm, copy the key to the clipboard and
   run `wisptermctl host enable --relay-key clipboard`, or enter it in
   **Settings → Remote → Relay key**. Restart WispTerm.
3. Pair the controlling devices again (`wisptermctl pair NAME --replace`). The
   pairing code carries the key.

This needs a WispTerm later than 1.52.0 on the shared computer and `wisptermctl`
1.1.0 or later. Older ones cannot send a key and are refused.

To change the key, do the same with a new one. Everyone who holds a pairing code
from you also holds the key, so change it when you stop trusting a device.
Unpairing alone does not take the key back.

The key is sent in an `Authorization: Bearer` header, so it does not appear in
access logs, but over plain `http://` anyone on the way can read it. A reverse
proxy must pass that header on; nginx does so by default. If the proxy asks for
its own password in the same header, the two get in each other's way.

---

## Routes (both deployments)

- `GET /` serves the browser app.
- `POST /api/login` signs in the single configured user.
- `POST /api/logout` clears the login cookie.
- `GET /api/me` checks login state.
- `GET /ws/browser?session=<key>` connects the browser after login.
- `GET /ws/wispterm?session=<key>` connects the shared WispTerm RemoteClient.
- `GET /ws/controller?session=<key>&device=<name>` connects a device
  that drives the shared WispTerm (see [Device control](#device-control)).
  `device` is an optional label of at most 64 characters. Answers `429` once the
  session has 16 controllers.

With a `RELAY_KEY`, the last two answer `401` unless the request has the header
`Authorization: Bearer <key>`. The Node server answers `503` when it already has
`RELAY_MAX_SESSIONS` sessions, and forgets a session 10 minutes after its last
connection has closed. The Worker has no such limit: there a session is a Durable
Object, which Cloudflare unloads by itself. Both close a connection that sends a
message over 32 MiB.

## Weixin iLink Bridge

The Node.js Remote server can host a Weixin iLink Bot bridge. This is a Node
deployment feature in v1; Cloudflare Worker deployment does not run the Weixin
poller.

Runtime state is stored under `REMOTE_DATA_DIR` (default `./data`):

- `weixin/binding.json` stores the iLink bot token and bound user identifiers.
- `weixin/settings.json` stores bridge enablement and target Remote session.
- `weixin/sync_buf` stores the iLink update cursor.

This Remote server binding is separate from the desktop Zig direct binding
stored in WispTerm's config directory as `weixin.json`; enabling or unbinding
one does not disable or clear the other.

Authenticated routes:

- `GET /api/weixin/settings`
- `PUT /api/weixin/settings`
- `POST /api/weixin/bind/start`
- `GET /api/weixin/bind/status?qrcode=<session>`
- `DELETE /api/weixin/bind`

Send `/ping` from Weixin to confirm that the binding and server reply path are
working; the server replies `pong` without touching AI Chat. Plain Weixin text
is routed to the selected Remote session's AI Chat surface. If that session has
no AI Chat surface, the relay asks WispTerm to open a default Agent tab first;
WispTerm uses the desktop `New Agent` default profile path and reports a setup
message if no AI profile exists. After the prompt is routed to an AI Chat
surface, the server confirms receipt; setup, offline, or timeout errors can be
returned instead. The server checks the AI Chat snapshot at 10, 30, 60, and 120
seconds for progress, and also listens for later AI Chat snapshot updates. Tool
activity returns a still-processing reply; a completed AI answer returns the
latest assistant message. Direct terminal input requires `/term <command>` or
`/keys <text>`.

## Relay Messages

These same messages are also served directly over the local network by the
desktop app's `WISP2` channel (no relay, no WebSocket); the handshake and
framing are documented in
[`docs/configuration.md` → LAN direct protocol](../docs/configuration.md#lan-direct-protocol).

The WispTerm client sends PTY bytes as:

```json
{ "type": "output-bytes", "surfaceId": "0000000000000001", "encoding": "hex", "data": "..." }
```

WispTerm also sends layout snapshots so the browser can render tabs and split
panels separately. Each surface may include a snapshot of its screen plus recent
scrollback (up to 10,000 history rows), so a newly opened browser can show the
latest terminal content and scroll back through it:

```json
{ "type": "layout", "activeTab": 0, "tabs": [{ "surfaces": [{ "cols": 120, "rows": 32, "cursorX": 0, "cursorY": 31, "snapshot": "..." }] }] }
```

Output and layouts are most of a session's traffic: a layout carries the text of
every terminal and goes out again, at most four times a second, whenever
something on screen changes. So the relay tells WispTerm whether anyone is
looking, and WispTerm sends neither while nobody is:

```json
{ "type": "viewers", "watching": false }
```

- A WispTerm connection streams until it is told otherwise. The relay sends
  `false` right after the connection if nobody is watching, then `true` when the
  first viewer comes and `false` when the last one goes.
- A viewer is a browser connected to the session (a console left open in a
  background tab counts), or the Weixin bridge while it is on: for its target
  session, or for every session until it has a target. A `wisptermctl`
  controller is not a viewer; it needs neither message.
- When someone starts to watch, WispTerm answers with a full layout that has
  `"resync": true`. The browser then drops what it shows, which came from the
  relay's older copy, and starts from this one.
- Either side may be older. A relay that does not send `viewers` gets
  everything, and a WispTerm that does not know it keeps sending. Traffic is
  saved only when both are new enough.

Browser input is routed back to the selected surface:

```json
{ "type": "input-bytes", "surfaceId": "0000000000000001", "encoding": "hex", "data": "0d" }
```

The relay can also ask WispTerm to create an Agent tab when Weixin input has no
AI Chat target:

```json
{ "type": "open-ai-agent", "requestId": "weixin-ai-1" }
```

WispTerm replies with the matching request id and a status of `opened`,
`no-profile`, or `failed`:

```json
{ "type": "open-ai-agent-result", "requestId": "weixin-ai-1", "status": "opened" }
```

The browser also accepts the older mock format:

```json
{ "type": "output", "data": "hello from mock WispTerm\r\n" }
```

### Device control

`wisptermctl` on another machine can drive the shared WispTerm with the same
commands it offers locally. It connects to `/ws/controller` with the shared
WispTerm's session key; the relay gives each such connection a `peer` id (8 hex
characters) and routes these frames by it:

```json
{ "type": "ctl-open",        "peer": "a1b2c3d4", "v": 1, "keyId": "...", "nc": "..." }
{ "type": "ctl-open-ack",    "peer": "a1b2c3d4", "nh": "...", "data": "..." }
{ "type": "ctl-req",         "peer": "a1b2c3d4", "seq": 7, "data": "..." }
{ "type": "ctl-res",         "peer": "a1b2c3d4", "seq": 7, "part": 0, "last": true, "data": "..." }
{ "type": "ctl-error",       "peer": "a1b2c3d4", "seq": 7, "code": "bad-session" }
{ "type": "ctl-peer-closed", "peer": "a1b2c3d4" }
```

The relay reads only `type` and `peer`. Everything else passes through as sent:
`data` is sealed end to end with a key the two WispTerm instances share from
pairing, so the relay can neither read a request nor forge one.

- Controller to WispTerm: only `ctl-open` and `ctl-req` are forwarded, and the
  relay overwrites `peer` with the connection's own id.
- WispTerm to controller: `ctl-open-ack`, `ctl-res` and `ctl-error` go to the
  one connection `peer` names, and are dropped if it is gone. Browsers never
  receive a `ctl-*` frame and cannot send one.
- When a controller disconnects, WispTerm receives `ctl-peer-closed`.
- A controller receives `peer-status` when it connects and whenever WispTerm
  connects or disconnects. A WispTerm connection that replaces another is
  reported as `false` then `true`, because the new one knows none of the old
  one's control sessions. A frame sent while WispTerm is away is answered with
  `peer-status` (`false`) instead of being queued.
- A frame is at most 256 KiB, counted after the relay has written `peer`. A
  controller that sends a larger one is closed with code `1009`; a larger frame
  from WispTerm is dropped.

Both deployments share this routing (`src/server/ctl_relay.ts`). A relay built
before this route existed does not upgrade `/ws/controller`: the Node server
answers `404`, and the Worker hands the request to the static site. A
controller should read any answer other than `101` as "this relay has no device
control".

## Security Notes

- Do not commit Worker secrets or the Docker `.env` file.
- Do not load third-party browser scripts into the console page.
- Replace the Phase 1 password hash format with a slow KDF before production.
- Set a `RELAY_KEY` on a relay that is reachable from the internet. Without one,
  the session key is all it takes to connect to `/ws/wispterm` and
  `/ws/controller`, and any session key will do for relaying one's own traffic.
- The relay key only decides who may use the relay. Device control does not rely on the relay for its security;
  WispTerm ignores a controller that does not hold a pairing key. What the key
  does not protect is availability: anyone who may use the relay and has the
  session key can occupy the 16 controller slots.
- The Docker container speaks plain HTTP — never expose its port to the public
  internet directly. Always front it with a TLS terminator (your platform's
  proxy, or your own nginx) so browsers see HTTPS and the `Secure` cookie flag
  is honored.
